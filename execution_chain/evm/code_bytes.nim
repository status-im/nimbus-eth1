# Nimbus
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except according to those terms.

import
  std/atomics,
  stew/byteutils,
  stew/assign2,
  stew/endians2,
  results,
  ../constants,
  ../common/evmforks,
  ../concurrency/[allocs, shared_types],
  ./interpreter/op_codes

export results

type
  CodeBuf = object
    refs: Atomic[int]
    bytes: SharedBytes
    jumpdests: SharedBytes # bit seq of valid JUMPDEST positions
    persisted: bool ## This code stream has been persisted to the database

  CodeBytes* = object
    ## Code buffer that caches the valid jump destinations - `bytes` is
    ## immutable once instances is created while `jumpdests` is either supplied
    ## at creation or computed in full on the first jump
    p: ptr CodeBuf

proc `=copy`*(
  dest: var CodeBytes, src: CodeBytes
) {.error: "Copying CodeBytes is forbidden, use share".}

template bitpos(pos: int): (int, byte) =
  (pos shr 3, 1'u8 shl (pos and 0x07))

template jumpdestsLen(codeLen: int): int =
  (codeLen + 7) div 8

template isNil*(c: CodeBytes): bool =
  c.p.isNil()

template len*(c: CodeBytes): int =
  c.p.bytes.len

template codePtr*(c: CodeBytes): ptr UncheckedArray[byte] =
  cast[ptr UncheckedArray[byte]](unsafeAddr c.p.bytes[0])

template bytes*(c: CodeBytes): openArray[byte] =
  c.p.bytes.toOpenArray(0)

template persisted*(c: CodeBytes): bool =
  c.p.persisted

template `persisted=`*(c: CodeBytes, v: bool) =
  c.p.persisted = v

func share*(c: CodeBytes): CodeBytes =
  if not c.p.isNil():
    {.cast(noSideEffect).}:
      discard c.p.refs.fetchAdd(1, moRelaxed)
  CodeBytes(p: c.p)

func dispose*(c: var CodeBytes) =
  if not c.p.isNil():
    {.cast(noSideEffect).}:
      if c.p.refs.fetchSub(1, moAcquireRelease) == 1:
        c.p.bytes.dispose()
        c.p.jumpdests.dispose()
        cDealloc(c.p)
    c.p = nil

func init*(
    T: type CodeBytes, bytes: openArray[byte], persisted = false
): CodeBytes =
  {.cast(noSideEffect).}:
    let p = cCreate(CodeBuf)
    p.refs.store(1, moRelaxed)
    p.bytes = SharedBytes.init(bytes)
  p.persisted = persisted
  CodeBytes(p: p)

func init*(
    T: type CodeBytes,
    bytes: openArray[byte],
    jumpdests: openArray[byte],
    persisted = false,
): CodeBytes =
  ## Create a code buffer from `bytes` and the `jumpdestBitmap` of the same
  ## bytes, which is used as is
  doAssert jumpdests.len == jumpdestsLen(bytes.len)
  let code = CodeBytes.init(bytes, persisted)
  {.cast(noSideEffect).}:
    code.p.jumpdests = SharedBytes.init(jumpdests)
  code

func init*(T: type CodeBytes, bytes: openArray[char]): CodeBytes =
  CodeBytes.init(bytes.toOpenArrayByte(0, bytes.high()))

func fromHex*(T: type CodeBytes, hex: string): Opt[CodeBytes] =
  try:
    Opt.some(CodeBytes.init(hexToSeqByte(hex)))
  except ValueError:
    Opt.none(CodeBytes)

# Bounds checking done manually - this is a hotspot in the EVM
{.push checks: off.}

func isPushOpcode(b: byte): bool =
  ## PUSH1..PUSH32 (0x60..0x7f) are exactly the bytes whose top three bits
  ## are `0b011`.
  (b and 0xe0'u8) == 0x60'u8

func hasPushOpcode(word: uint64): bool =
  ## Whether any of the eight bytes packed into `word` is a PUSH opcode.
  ##
  ## Applying the `isPushOpcode` mask-and-compare to all eight bytes at once
  ## leaves a zero byte wherever a PUSH was, turning the question into "is any
  ## byte zero". That is the usual SWAR test: `(v - 1) and not v` keeps the
  ## high bit of a byte only when that byte was zero. Masking first leaves
  ## every byte a multiple of 0x20, so only a zero byte can borrow into its
  ## neighbour and the test yields no false positives.
  const
    topThreeBits = 0xe0e0e0e0e0e0e0e0'u64
    pushBits = 0x6060606060606060'u64
    lowBitOfEach = 0x0101010101010101'u64
    highBitOfEach = 0x8080808080808080'u64
  let v = (word and topThreeBits) xor pushBits
  ((v - lowBitOfEach) and not v and highBitOfEach) != 0

func jumpdestBits(word: uint64): byte =
  ## One bit per JUMPDEST among the eight bytes packed into `word`, lowest
  ## byte first.
  ##
  ## The xor turns every JUMPDEST into a zero byte. Adding 0x7f to the low
  ## seven bits of each byte and or-ing the byte back in sets the high bit of
  ## exactly the nonzero bytes without carrying into a neighbour, and the
  ## multiply gathers the eight remaining high bits into the top byte.
  const
    jumpdestBytes = 0x5b5b5b5b5b5b5b5b'u64
    lowSevenBits = 0x7f7f7f7f7f7f7f7f'u64
    highBitOfEach = 0x8080808080808080'u64
    gather = 0x0102040810204080'u64
  let
    v = word xor jumpdestBytes
    zeroBytes = not (((v and lowSevenBits) + lowSevenBits) or v) and highBitOfEach
  byte(((zeroBytes shr 7) * gather) shr 56)

func markPushFreeWords(
    bytes: openArray[byte], bitmap: var openArray[byte], start: int
): int =
  ## Marks the JUMPDESTs of the eight-byte words from the aligned instruction
  ## start `start` up to the first word holding a PUSH, and returns where the
  ## walk resumes. Every byte of a word without a PUSH is an opcode.
  var i = start
  while i + 8 <= bytes.len:
    var word: uint64
    copyMem(addr word, unsafeAddr bytes[i], 8)
    if hasPushOpcode(word):
      break
    bitmap[i shr 3] = jumpdestBits(fromLE(word))
    i += 8
  i

func fillJumpdests(bytes: openArray[byte], bitmap: var openArray[byte]) =
  var i = 0
  while i < bytes.len:
    var
      op = bytes[i]
      stop = min((i + 31) and not 7, bytes.len)
    # Runs of single-byte opcodes step `i` without depending on the loaded
    # byte, so the next load does not wait on this one. A run that reaches
    # `stop`, the first aligned position 24 bytes in, goes on a word at a time
    while not isPushOpcode(op):
      if op == byte(JumpDest):
        let (bpos, bbit) = bitpos(i)
        bitmap[bpos] = bitmap[bpos] or bbit
      i += 1
      if i >= stop:
        i = markPushFreeWords(bytes, bitmap, i)
        if i >= bytes.len:
          return
        stop = bytes.len
      op = bytes[i]
    i += op.int - 94

func jumpdestBitmap*(bytes: openArray[byte]): seq[byte] =
  ## Bit seq of the valid jump destinations in `bytes`: the JUMPDEST opcodes
  ## that are not PUSH data
  result = newSeq[byte](jumpdestsLen(bytes.len))
  fillJumpdests(bytes, result)

func computeJumpdests(c: CodeBytes) =
  {.cast(noSideEffect).}:
    c.p.jumpdests = SharedBytes.init(jumpdestsLen(c.len))
  fillJumpdests(c.bytes, c.p.jumpdests.toOpenArray(0))

func isExact7702Delegation*(code: openArray[byte]): bool =
  ## Returns true if `code` is a well-formed EIP-7702 delegation designator: the
  ## EIP7702_DELEGATION_PREFIX (0xef0100) followed by a 20-byte address, for
  ## EIP7702_DELEGATION_SIZE (23) bytes total.
  code.len == EIP7702_DELEGATION_SIZE and
    code[0] == EIP7702_DELEGATION_PREFIX[0] and
    code[1] == EIP7702_DELEGATION_PREFIX[1] and
    code[2] == EIP7702_DELEGATION_PREFIX[2]

template isExact7702Delegation*(code: CodeBytes): bool =
  isExact7702Delegation(code.bytes())

func isDelegation*(code: openArray[byte], fork: EVMFork): bool =
  ## Returns true if `code` is a well-formed delegation designator: a 3-byte
  ## prefix followed by a 20-byte address, EIP7702_DELEGATION_SIZE (23) bytes
  ## total. The prefix is 0xef0100 (EIP-7702) and, from Bogota, also 0xef0101
  ## (EIP-7851).
  if fork >= FkBogota:
    code.len == EIP7702_DELEGATION_SIZE and
      code[0] == EIP7702_DELEGATION_PREFIX[0] and
      code[1] == EIP7702_DELEGATION_PREFIX[1] and
      (code[2] == EIP7702_DELEGATION_PREFIX[2] or
       code[2] == EIP7851_DELEGATION_PREFIX[2])
  else:
    isExact7702Delegation(code)

template isDelegation*(code: CodeBytes, fork: EVMFork): bool =
  isDelegation(code.bytes(), fork)

func isEcdsaDisabledDelegation*(code: openArray[byte]): bool =
  code.len == EIP7702_DELEGATION_SIZE and
    code[0] == EIP7851_DELEGATION_PREFIX[0] and
    code[1] == EIP7851_DELEGATION_PREFIX[1] and
    code[2] == EIP7851_DELEGATION_PREFIX[2]

template isEcdsaDisabledDelegation*(code: CodeBytes): bool =
  isEcdsaDisabledDelegation(code.bytes())

func isCommonDelegation(code: openArray[byte]): bool =
  code.len == EIP7702_DELEGATION_SIZE and
    code[0] == EIP7702_DELEGATION_PREFIX[0] and
    code[1] == EIP7702_DELEGATION_PREFIX[1] and
    (code[2] == EIP7702_DELEGATION_PREFIX[2] or
     code[2] == EIP7851_DELEGATION_PREFIX[2])

template isCommonDelegation(code: CodeBytes): bool =
  isCommonDelegation(code.bytes())

func storedJumpdests*(code: openArray[byte]): seq[byte] =
  if not isCommonDelegation(code):
    result = jumpdestBitmap(code)

func ensureStoredJumpdests(c: CodeBytes) =
  if c.p.jumpdests.len == 0 and not isCommonDelegation(c):
    c.computeJumpdests()

template storedJumpdests*(c: CodeBytes): openArray[byte] =
  ensureStoredJumpdests(c)
  c.p.jumpdests.toOpenArray(0)

func isValidJumpdest*(c: CodeBytes, position: int): bool =
  if uint(position) >= uint(len(c)):
    return false

  if c.p.jumpdests.len == 0:
    c.computeJumpdests()

  let (bpos, bbit) = bitpos(position)
  (c.p.jumpdests[bpos] and bbit) != 0

{.pop.}

template `==`*(a: CodeBytes, b: openArray[byte]): bool =
  bytes(a) == b

template hasPrefix*(a: CodeBytes, b: openArray[byte]): bool =
  let prefixLen = b.len
  prefixLen <= len(a) and bytes(a).toOpenArray(0, prefixLen - 1) == b

template slice*[N: static[int]](a: CodeBytes, b, c: int): array[N, byte] =
  var r: array[N, byte]
  assign(r, bytes(a).toOpenArray(b, c))
  r
