# Nimbus
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except according to those terms.

import stint, stew/byteutils, ./interpreter/op_codes, ./code_bytes

export code_bytes

type CodeStream* = object
  code: CodeBytes
  pc*: int

func init*(T: type CodeStream, code: sink CodeBytes): T =
  T(code: code)

func init*(T: type CodeStream, code: openArray[byte]): T =
  T(code: CodeBytes.init(code))

func init*(T: type CodeStream, code: openArray[char]): T =
  T(code: CodeBytes.init(code))

template read*(c: var CodeStream, size: int): openArray[byte] =
  let
    pos = c.pc
    last = pos + size

  if last <= c.bytes.len:
    c.pc = last
    c.code.bytes.toOpenArray(pos, last - 1)
  else:
    c.pc = c.bytes.len
    c.code.bytes.toOpenArray(pos, c.bytes.high)

func readTruncatedVmWord(c: var CodeStream, n: int): UInt256 {.noinline.} =
  ## Cold path of `readVmWord`: fewer than `n` bytes are left in the code, so
  ## the missing low-order bytes of the immediate are read as zeros.
  var buf: array[32, byte]
  let
    pos = c.pc
    codeLen = c.code.len
    bytes = c.code.codePtr
  for i in 0 ..< codeLen - pos:
    buf[i] = bytes[pos + i]
  c.pc = codeLen
  UInt256.fromBytesBE(buf.toOpenArray(0, n - 1))

template readVmWord*(c: var CodeStream, n: static int): UInt256 =
  ## Reads `n` bytes from the code stream as a big-endian word. If the code
  ## ends early, the missing bytes are read as zeros on the right.
  block:
    let
      pos = c.pc
      bytes = c.code.codePtr
      last = pos + n
    if likely(last <= c.code.len):
      c.pc = last
      when n <= 8:
        # Values of up to 8 bytes fit a single limb - folding the bytes
        # directly avoids the generic openArray conversion on this hot path
        # (PUSH1..PUSH8)
        var v = 0'u64
        {.push checks: off.}
        for i in pos ..< last:
          v = (v shl 8) or uint64(bytes[i])
        {.pop.}
        v.u256
      else:
        UInt256.fromBytesBE(bytes.toOpenArray(pos, last - 1))
    else:
      c.readTruncatedVmWord(n)

func len*(c: CodeStream): int =
  len(c.code)

template next*(c: var CodeStream): Op =
  # Retrieve the next opcode (or stop) - this is a hot spot in the interpreter
  # and must be kept small for performance
  let
    pc = c.pc
  if pc < c.code.len:
    {.push checks: off.}
    let op = Op(c.code.codePtr[pc])
    c.pc = pc + 1
    {.pop.}
    op
  else:
    Op.Stop

iterator items*(c: var CodeStream): Op =
  var nextOpcode = c.next()
  while nextOpcode != Op.Stop:
    yield nextOpcode
    nextOpcode = c.next()

func `[]`*(c: CodeStream, offset: int): Op =
  if offset >= 0 and offset < c.code.len:
    {.push checks: off.}
    let op = Op(c.code.codePtr[offset])
    {.pop.}
    op
  else:
    Op.Stop

func peek*(c: var CodeStream): Op =
  c[c.pc]

func updatePc*(c: var CodeStream, value: int) =
  c.pc = min(value, len(c))

func isValidJumpdest*(c: CodeStream, position: int): bool =
  c.code.isValidJumpdest(position)

template bytes*(c: CodeStream): openArray[byte] =
  c.code.bytes()

template share*(c: CodeStream): CodeBytes =
  c.code.share()

template dispose*(c: var CodeStream) =
  c.code.dispose()

func atEnd*(c: CodeStream): bool =
  c.pc >= c.code.len

func getImmediateByte*(c: var CodeStream): int =
  var x = 0
  if c.pc < c.code.len:
    {.push checks: off.}
    x = int(c.code.codePtr[c.pc])
    {.pop.}
    inc c.pc
  x

proc decompile*(original: CodeStream): seq[(int, Op, string)] =
  # behave as https://etherscan.io/opcode-tool
  var c = CodeStream.init(original.bytes)
  while not c.atEnd:
    var op = c.next
    if op >= Push1 and op <= Push32:
      result.add((c.pc - 1, op, "0x" & c.read(op.int - 95).toHex))
    elif op in {DupN, SwapN, Exchange}:
      result.add((c.pc - 1, op, $c.getImmediateByte))
    elif op != Op.Stop:
      result.add((c.pc - 1, op, ""))
    else:
      result.add((-1, Op.Stop, ""))
