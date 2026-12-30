# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## leanSPHINCS's declarations and primitives:
## - constants: the parameters, the address types, the sizes
## - types: profiles, keys, signatures, hash values, addresses, Keccak states
## - Keccak-256 and SHAKE256 on one block of input, alone or in groups of up to four
## - the tweakable hashes, the key derivation, the randomizer, the digest
##
## Hashing uses `eth/keccak/keccak_xkcp`'s permutations only.
## Never `eth/common/hashes.keccak256`: its digest cache would keep
## short inputs in a process-wide table.

# checks: off, as in nim-eth's Keccak:
# - runtime checks make signing about 20% slower
# - every index comes from the constants below and the fixed signature layout
# - the tests walk every path, against the known answers
{.push raises: [], gcsafe, checks: off.}

import
  std/volatile,
  stew/endians2,
  eth/keccak/keccak_xkcp

static:
  doAssert cpuEndian == littleEndian, "keccak_xkcp is little-endian only"

# Constants
# ------------------------------------------------------------
#
# Source: the specification, `formal/Scheme/Spec.lean` of
# https://github.com/ethereum/lean-sphincs

func toBytes(s: static string): array[s.len, byte] =
  var bytes: array[s.len, byte]
  for i in 0 ..< s.len:
    bytes[i] = byte(s[i])

  bytes

const
  N* = 20 # bytes of a hash value: P, a tree node, a chain value
  AdrsLen* = 22 # bytes of an address: FIPS 205's compressed ADRSc

  # WOTS+C, the one-time signature
  W* = 16 # positions on a chain, 0 .. W-1: a 4-bit digit
  V* = 40 # chains: the digits of a signed value
  TargetSum* = 375 # T: the digits of every signed value sum to this
  CounterLen* = 4 # bytes of a WOTS+C counter

  # The hypertree
  Layers* = 3
  LayerHeights* = [5, 5, 20] # tree height of each layer, bottom first
  H* = 30 # bits of an index: a bottom leaf and its FORS instance
  TopHeight* = LayerHeights[Layers - 1]

  # FORS, the few-time signature
  ForsTrees* = 17 # k
  ForsHeight* = 10 # a
  ForsLeaves* = 1 shl ForsHeight
  ForsOpeningSize* = N + ForsHeight * N # a tree's opening: secret | path

  # The digest's fields (FIPS 205 Algorithm 19)
  MdBytes* = (ForsTrees * ForsHeight + 7) div 8 # the FORS leaves, in whole bytes
  TreeIndexBytes* = (H - LayerHeights[0] + 7) div 8
  LeafIndexBytes* = (LayerHeights[0] + 7) div 8

  Attempts* = 1'u64 shl 32
    # Each search of the signer stops after this many tries:
    # the randomizer's, and each one-time signature's counter

  Tag* = toBytes("leanSPHINCS") # in P's place in the key derivation
  Frame* = block:
    # FIPS 205's framing of a message: 0x00 | len(ctx) | ctx.
    # The context names the parameter set.
    const context = toBytes("leanSPHINCS:160-v1")
    var frame: array[2 + context.len, byte]
    frame[1] = byte(context.len)
    for i in 0 ..< context.len:
      frame[2 + i] = context[i]

    frame

  # Sizes
  LeanSphincsSecretKeySize* = 32
  LeanSphincsPublicKeySize* = 2 * N
  LeanSphincsMessageSize* = 40

  # Where the FORS openings are in a signature: see `helpers` for the rest
  ForsStart* = N # after R
  ForsEnd* = ForsStart + ForsTrees * ForsOpeningSize

  LeanSphincsSignatureSize* = ForsEnd + Layers * (CounterLen + V * N) + H * N

static:
  doAssert 4 * V <= 8 * N # the digits are a hash value's first bits
  doAssert TargetSum < V * (W - 1)
  doAssert H == LayerHeights[0] + LayerHeights[1] + LayerHeights[2]
  doAssert MdBytes + TreeIndexBytes + LeafIndexBytes <= 32
  doAssert Frame.len == 20
  doAssert LeanSphincsSignatureSize == 6772

# Types
# ------------------------------------------------------------

type
  LeanSphincsProfile* = enum
    ## How much of the top tree a key keeps: its first 2^b leaves.
    ## - The nodes above them are surrogates, pseudorandom.
    ## - The signer grinds the randomizer until it lands in them.
    ## b goes into the key derivation: a seed has a key per profile.
    standard
      ## b = 10: 130 687 signing requests, repeated ones included.
      ## Keys: ~629 000 permutations. Signing: ~85 000.
    automated
      ## b = 20: 33 981 680 signing requests.
      ## Keys: ~644 million permutations, and a 40 MiB signing key.

  LeanSphincsSecretKey* = object
    ## S, the seed: the only secret. P and SK.prf derive from it.
    seed*: array[LeanSphincsSecretKeySize, byte]
    profile*: LeanSphincsProfile

  LeanSphincsPublicKey* = object ## P | root
    raw*: array[LeanSphincsPublicKeySize, byte]

  LeanSphincsSignature* = object
    ## The specification's serialization, see `helpers`' "Signature layout"
    raw*: array[LeanSphincsSignatureSize, byte]

  Seed* = array[LeanSphincsSecretKeySize, byte]
  Digest* = array[N, byte] ## A hash value
  MessageDigest* = array[32, byte] ## H_msg's whole Keccak-256 digest
  Message* = array[LeanSphincsMessageSize, byte]
  ChainValues* = array[V, Digest]
  ForsSecrets* = array[ForsLeaves, Digest] ## A FORS tree's secrets, by leaf
  State* = array[25, uint64] ## A Keccak-f[1600] state: lane x + 5y holds A[x, y]

  AdrsType* = enum
    ## What an address is for: 0 to 6 are FIPS 205's
    Chain = 0 # a WOTS+C chain step
    WotsPk = 1 # T_v over a one-time key's chain ends
    Tree = 2 # a node of a hypertree tree
    ForsTree = 3 # a FORS tree's leaf or node
    ForsRoots = 4 # T_k over the FORS roots
    WotsPrf = 5 # a one-time key's secrets
    ForsPrf = 6 # a FORS tree's secrets
    Encoding = 7 # the digits a one-time key signs
    Surrogate = 8 # the top tree's nodes above the kept ones
    Keys = 9 # the key derivation

  Adrs* = object
    ## FIPS 205's compressed address, ADRSc: 22 bytes, big-endian.
    ## - layer (1), tree (8), type (1)
    ## - then three words (4 each) the type gives meaning to:
    ##   key pair, chain or tree height, hash or tree index
    raw*: array[AdrsLen, byte]

  ExpandedKey* = object
    ## S with what derives from it: P | SK.prf is
    ## SHAKE256("leanSPHINCS" | 0^8 | b | ADRS_keys | S), read to 52 bytes
    skSeed*: Seed
    skPrf*: array[32, byte]
    pkSeed*: Digest # P

  OtsKey* = object ## A one-time key of the hypertree
    layer*: int # counted from the bottom
    tree*: uint64 # the tree on that layer
    leaf*: uint32 # the leaf in that tree

func keptHeight*(profile: LeanSphincsProfile): int =
  ## b: the height of the top tree's kept part
  case profile
  of standard: 10
  of automated: TopHeight

# Bytes
# ------------------------------------------------------------

func readDigest*(src: openArray[byte], at: int): Digest =
  var d {.noinit.}: Digest
  copyMem(d[0].addr, src[at].addr, N)
  d

func writeDigest*(dst: var openArray[byte], at: int, d: Digest) =
  copyMem(dst[at].addr, d[0].addr, N)

func writeBE*(dst: var openArray[byte], at: int, x: uint32 | uint64) =
  let bytes = x.toBytesBE()
  copyMem(dst[at].addr, bytes[0].addr, bytes.len)

func wipe*[T](x: var T) =
  ## Zero `x`, which held secret data.
  ## - Volatile stores: the compiler cannot drop them as dead,
  ##   not even with the link-time optimization of release builds.
  ## - 8 bytes at a time when `x`'s address allows, whatever `alignof(T)`:
  ##   arrays of hash values have byte alignment, and are often large.
  ## - Every loop has constant bounds. A byte loop starting where the word
  ##   loop stopped made GCC 13 warn of an out-of-bounds write, falsely.
  const
    Size = sizeof(T)
    WordsEnd = Size div 8 * 8
  let
    words = cast[ptr UncheckedArray[uint64]](x.addr)
    bytes = cast[ptr UncheckedArray[byte]](x.addr)
  if (cast[uint](x.addr) and 7) == 0:
    for w in 0 ..< Size div 8:
      volatileStore(words[w].addr, 0'u64)
    for b in WordsEnd ..< Size:
      volatileStore(bytes[b].addr, 0'u8)
  else:
    for b in 0 ..< Size:
      volatileStore(bytes[b].addr, 0'u8)

# Keccak, one block of input at a time
# ------------------------------------------------------------
#
# Almost every input fits one block of the 136-byte rate.
# - It is written into the state's bytes, padded, and permuted once.
# - Lanes are little-endian: byte k of the state is byte k of the block.
#
# Independent hashes go in groups of up to four, through `keccakFx4`:
# - x86-64 with AVX2: all four at once
# - ARM64 with SHA3: two pairs, each at once
#
# A permuted state still holds its input: the permutation can be undone.
# Wipe the states that hashed secrets, once their caller is done with them.

const
  Rate = 136 # Keccak-256's and SHAKE256's rate, in bytes
  Width* = 4 # the most hashes in a group: `keccakFx4`'s states
  Prefix* = N + AdrsLen # P | ADRS, which every tweakable hash starts with

  # Input lengths
  FLen* = Prefix + N # a chain step, or a FORS leaf: one hash value
  HLen* = Prefix + 2 * N # a tree node: two hash values
  EncLen* = Prefix + N + CounterLen # WOTS+C's digits: a hash value, a counter
  SecretsLen* = Prefix + LeanSphincsSecretKeySize # SHAKE256's: P | ADRS | S
  DigestLen* = 3 * N + Frame.len + LeanSphincsMessageSize # R | P | root | M'
  RandomizerLen* = 32 + N + Frame.len + LeanSphincsMessageSize # SK.prf | P | M'

  KeccakPad = 0x01'u8 # Keccak-256's first padding byte
  ShakePad = 0x1F'u8 # SHAKE256's

static:
  doAssert DigestLen == 120 and RandomizerLen == 112 # a block each

template bytes(s: State): ptr UncheckedArray[byte] =
  cast[ptr UncheckedArray[byte]](s[0].addr)

func put*(s: var State, at: int, data: openArray[byte]) =
  ## Write `data` from byte `at`.
  ## On zero bytes, as in a new state, that absorbs it.
  copyMem(s.bytes[at].addr, data[0].addr, data.len)

func absorb(s: var State, data: openArray[byte]) =
  ## XOR `data`, at most a block, into the state's first bytes
  let lanes = data.len div 8
  for i in 0 ..< lanes:
    var w {.noinit.}: uint64
    copyMem(w.addr, data[8 * i].addr, 8)
    s[i] = s[i] xor w
  for k in 8 * lanes ..< data.len:
    s.bytes[k] = s.bytes[k] xor data[k]

func seeded*(pkSeed: Digest, adrs: Adrs, m: openArray[byte]): State =
  ## A state holding P | ADRS | M
  var s: State
  s.put(0, pkSeed)
  s.put(N, adrs.raw)
  s.put(Prefix, m)

  s

func pad(s: var State, len: int, first = KeccakPad) =
  ## The padding after `len` bytes of the last block: `first`, zeros, 0x80
  s.bytes[len] = s.bytes[len] xor first
  s.bytes[Rate - 1] = s.bytes[Rate - 1] xor 0x80

func squeeze[T](s: State): T =
  ## The output's first `sizeof(T)` bytes: Trunc_n, or a whole digest
  var output {.noinit.}: T
  copyMem(output.addr, s.bytes[0].addr, sizeof(T))
  output

func permute*(states: var array[Width, State], count: int) =
  ## `keccakF` of `states[0 ..< count]`, in one call.
  ## Three states pass the last one twice: `keccakFx4` permutes it once.
  case count
  of 1:
    keccakF(states[0])
  of 2:
    keccakFx2(states[0], states[1])
  else:
    keccakFx4(states[0], states[1], states[2], states[count - 1])

func finishOne[T](s: var State, len: int): T =
  ## Pad after `len` bytes, permute, squeeze
  s.pad(len)
  keccakF(s)
  squeeze[T](s)

func finishGroup[T](states: var array[Width, State], count, len: int): array[Width, T] =
  ## `finishOne` of `states[0 ..< count]`, permuted together.
  ## Output i is state i's; the others are undefined.
  for i in 0 ..< count:
    states[i].pad(len)
  states.permute(count)

  var outputs {.noinit.}: array[Width, T]
  for i in 0 ..< count:
    outputs[i] = squeeze[T](states[i])

  outputs

func hashOne*(s: var State, len: int): Digest =
  ## Keccak-256 of a state holding `len` bytes, truncated to n
  finishOne[Digest](s, len)

func hashGroup*(
    states: var array[Width, State], count: int, len: static int
): array[Width, Digest] =
  ## `hashOne` of `states[0 ..< count]`, permuted together
  static:
    doAssert len < Rate

  finishGroup[Digest](states, count, len)

func shakeGroup*[T](
    states: var array[Width, State], count: int, outputs: var openArray[T]
) =
  ## SHAKE256 of `states[0 ..< count]`, each holding `SecretsLen` bytes,
  ## read to `sizeof(T)` bytes: output i is state i's, for `count` outputs.
  ## - Its blocks come one after the other; the states, side by side.
  ## - A longer read starts with the shorter one: it is one stream.
  const Len = sizeof(T)
  for i in 0 ..< count:
    states[i].pad(SecretsLen, ShakePad)

  var at = 0
  while at < Len:
    states.permute(count)
    let n = min(Rate, Len - at)
    for i in 0 ..< count:
      let output = cast[ptr UncheckedArray[byte]](outputs[i].addr)
      copyMem(output[at].addr, states[i].bytes[0].addr, n)
    at += n

# Tweakable hashes (FIPS 205 §11.2)
# ------------------------------------------------------------
#
# Each is Trunc_n(Keccak-256(P | ADRS | M)). By the size of M:
# - F, one hash value: a chain step, or a FORS leaf from its secret
# - H, two hash values: a tree node from its children
# - T_l, many hash values: a one-time key's chain ends, or the FORS roots
# Secrets are SHAKE256(P | ADRS | S) instead, read to many at once.
#
# F and H fill one state, which `seeded` or `hInput` builds.
# Groups of them go through `hashGroup`.

func hInput*(pkSeed: Digest, adrs: Adrs, left, right: Digest): State =
  ## H's input: P | ADRS | left | right
  var s = seeded(pkSeed, adrs, left)
  s.put(Prefix + N, right)
  s

func hashH*(pkSeed: Digest, adrs: Adrs, left, right: Digest): Digest =
  var s = hInput(pkSeed, adrs, left, right)
  s.hashOne(HLen)

func hashT*(pkSeed: Digest, adrs: Adrs, m: openArray[Digest]): Digest =
  ## T_l over at most `V` public hash values
  var input {.noinit.}: array[Prefix + V * N, byte]
  input.writeDigest(0, pkSeed)
  copyMem(input[N].addr, adrs.raw[0].addr, AdrsLen)
  copyMem(input[Prefix].addr, m[0].addr, m.len * N)

  let len = Prefix + m.len * N
  var
    s: State
    at = 0
  while len - at >= Rate:
    s.absorb(input.toOpenArray(at, at + Rate - 1))
    keccakF(s)
    at += Rate
  s.absorb(input.toOpenArray(at, len - 1))

  s.hashOne(len - at)

func hashTGroup*[L: static int](
    inputs: array[Width, array[L, byte]]
): array[Width, Digest] =
  ## T_l of `Width` whole inputs, each P | ADRS | M, absorbed together
  const
    Blocks = L div Rate # whole blocks, before the padded one
    Tail = L mod Rate # bytes in the padded block
  var states: array[Width, State]
  for b in 0 ..< Blocks:
    for i in 0 ..< Width:
      states[i].absorb(inputs[i].toOpenArray(b * Rate, b * Rate + Rate - 1))
    states.permute(Width)

  for i in 0 ..< Width:
    states[i].absorb(inputs[i].toOpenArray(L - Tail, L - 1))
  states.hashGroup(Width, Tail)

# The key derivation, the randomizer, the digest
# ------------------------------------------------------------

func expand*(key: var ExpandedKey, sk: LeanSphincsSecretKey) =
  ## The key derivation: P and SK.prf, from one SHAKE256 read.
  ## - The tag, eight zeros and b stand in P's place: 20 bytes.
  ## - Writes `key` in place: no other copy of S or SK.prf is left on the stack.
  var
    keysAdrs: Adrs # A(0, 0, KEYS)
    states: array[Width, State]
    outputs {.noinit.}: array[Width, array[N + 32, byte]]
  keysAdrs.raw[9] = byte(Keys)
  states[0].put(0, Tag)
  states[0].bytes[N - 1] = byte(sk.profile.keptHeight)
  states[0].put(N, keysAdrs.raw)
  states[0].put(Prefix, sk.seed)

  states.shakeGroup(1, outputs)
  states.wipe() # it absorbed S

  key.skSeed = sk.seed
  key.pkSeed = outputs[0].readDigest(0)
  copyMem(key.skPrf[0].addr, outputs[0][N].addr, 32)
  outputs.wipe() # SK.prf

func randomizerBase*(skPrf: array[32, byte], pkSeed: Digest, message: Message): Digest =
  ## R0 = Trunc_n(Keccak-256(SK.prf | P | M')), with M' = FRAME | m.
  ## The randomizer's search starts from it.
  var s: State
  s.put(0, skPrf)
  s.put(32, pkSeed)
  s.put(32 + N, Frame)
  s.put(32 + N + Frame.len, message)
  let r0 = s.hashOne(RandomizerLen)
  s.wipe() # it gives back SK.prf

  r0

func digestInput*(pkSeed, pkRoot: Digest, message: openArray[byte]): State =
  ## H_msg's input R | P | root | M', but R: its n bytes are zero.
  ## `message`: 40 bytes, checked by the caller.
  var s: State
  s.put(N, pkSeed)
  s.put(2 * N, pkRoot)
  s.put(3 * N, Frame)
  s.put(3 * N + Frame.len, message)

  s

func withRandomizer*(input: State, r: Digest): State =
  var s = input
  s.put(0, r)
  s

func digestOf*(s: var State): MessageDigest =
  ## H_msg: Keccak-256 of a `digestInput` with its randomizer
  finishOne[MessageDigest](s, DigestLen)

func digestGroup*(
    states: var array[Width, State], count: int
): array[Width, MessageDigest] =
  ## `digestOf` of `states[0 ..< count]`, permuted together
  finishGroup[MessageDigest](states, count, DigestLen)

{.pop.}
