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
## - constants: the parameters, with FIPS 205's names (n, w, v, d, h, k, a, m),
##   the address types, the sizes
## - types: keys, signatures, digests, addresses, Keccak states
## - Keccak-256 on one block, alone or in groups of up to four
## - the tweakable hashes F, H, PRF and T_l, key derivation, the message hashes
##
## Hashing uses `eth/keccak/keccak_xkcp` only.
## Never `eth/common/hashes.keccak256`: its digest cache would keep
## short inputs, SK.seed included, in a process-wide table.

# checks: off, as in nim-eth's Keccak:
# - runtime checks make signing about 20% slower
# - every index comes from the constants below and the fixed signature layout
# - the tests walk every path, against the known answers
{.push raises: [], gcsafe, checks: off.}

import std/volatile, stew/endians2, eth/keccak/keccak_xkcp

static:
  doAssert cpuEndian == littleEndian, "keccak_xkcp is little-endian only"

# Constants
# ------------------------------------------------------------
#
# Source: leanVM's `doc/lean_sphincs/main.tex`, https://github.com/leanEthereum/leanVM

const
  N* = 16 # n: bytes of every hash value, PK.seed and tree node
  AdrsLen* = 32 # bytes of an address (FIPS 205 §4.2)

  # WOTS+C, the one-time signature
  W* = 2 # w: bits per chunk
  ChainLen* = 1 shl W # positions on a hash chain: 0 .. ChainLen-1
  V* = 64 # v: chunks, one hash chain each
  TargetSum* = 128 # T: every codeword's chunks sum to this
  CounterLen* = 4 # bytes of an encoding counter

  # The hypertree
  Layers* = 3 # d
  LayerHeights* = [8, 8, 10] # tree height of each layer, bottom first
  H* = 26 # h: bits of an index, a bottom leaf and its FORS instance
  MaxTreeHeight* = 10

  # FORS, the few-time signature
  ForsTrees* = 24 # k
  ForsHeight* = 10 # a
  ForsOpeningSize* = N + ForsHeight * N # a tree's opening: secret | path

  # The message digest (FIPS 205 Algorithm 19)
  MdBytes* = (ForsTrees * ForsHeight + 7) div 8 # the FORS leaves
  TreeIndexBytes* = (H - LayerHeights[0] + 7) div 8
  LeafIndexBytes* = (LayerHeights[0] + 7) div 8
  DigestBytes* = MdBytes + TreeIndexBytes + LeafIndexBytes # m
  DigestCalls* = (DigestBytes + 31) div 32 # Keccak-256 calls for m bytes

  SeedTag* = block:
    # The scheme's tag:
    # - hashed before SK.seed, so no other scheme derives the same keys
    # - the context that frames the message in PRF_msg
    const tag = "leanSPHINCS"
    var bytes: array[tag.len, byte]
    for i in 0 ..< tag.len:
      bytes[i] = byte(tag[i])

    bytes

  # Address types (FIPS 205 §4.2), plus WOTS+C's encoding
  WotsHash* = 0'u32
  WotsPk* = 1'u32
  Tree* = 2'u32
  ForsTree* = 3'u32
  ForsRoots* = 4'u32
  WotsPrf* = 5'u32
  ForsPrf* = 6'u32
  WotsEnc* = 7'u32

  # Where the FORS openings are in a signature: see `helpers` for the rest
  ForsStart* = N # after R
  ForsEnd* = ForsStart + ForsTrees * ForsOpeningSize

  # Sizes
  LeanSphincsSecretKeySize* = 32
  LeanSphincsPublicKeySize* = 2 * N
  LeanSphincsMessageSize* = 32
  LeanSphincsSignatureSize* = ForsEnd + Layers * (CounterLen + V * N) + H * N

static:
  doAssert W * V == 8 * N
  doAssert TargetSum < V * (ChainLen - 1)
  doAssert H == LayerHeights[0] + LayerHeights[1] + LayerHeights[2]
  doAssert MaxTreeHeight >= max(ForsHeight, max(LayerHeights))
  doAssert DigestBytes == 34 and DigestCalls == 2
  doAssert LeanSphincsSignatureSize == 7740

# Types
# ------------------------------------------------------------

type
  LeanSphincsSecretKey* = object
    ## SK.seed: the only secret. PK.seed and SK.prf derive from it.
    seed*: array[LeanSphincsSecretKeySize, byte]

  LeanSphincsPublicKey* = object ## PK.seed | PK.root
    raw*: array[LeanSphincsPublicKeySize, byte]

  LeanSphincsSignature* = object
    ## The specification's serialization, see `helpers`' "Signature layout"
    raw*: array[LeanSphincsSignatureSize, byte]

  Seed* = array[LeanSphincsSecretKeySize, byte]
  Digest* = array[N, byte]
  ChainValues* = array[V, Digest]
  State* = array[25, uint64] ## A Keccak-f[1600] state: lane x + 5y holds A[x, y]

  Adrs* = object
    ## FIPS 205's address: 32 bytes, eight big-endian words.
    ## - layer, tree (three words), type
    ## - then three words the type gives meaning to:
    ##   key pair, chain or tree height, hash or tree index
    raw*: array[AdrsLen, byte]

  ExpandedKey* = object
    ## SK.seed with what derives from it:
    ## - PK.seed = Trunc_n(Keccak-256(tag | SK.seed | 0))
    ## - SK.prf = Keccak-256(tag | SK.seed | 1), 32 bytes
    skSeed*: Seed
    skPrf*: array[32, byte]
    pkSeed*: Digest

  OtsKey* = object ## A one-time key of the hypertree
    layer*: int # counted from the bottom
    tree*: uint64 # the tree on that layer
    leaf*: uint32 # the leaf in that tree

  TreeNodes* = array[2 shl MaxTreeHeight, Digest]
    ## Every level of a tree of height up to 10, leaves first (`levelStart`)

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
  ## - `KeccakCtx.clear` is a plain reset, which it may drop.
  when sizeof(T) mod 8 == 0 and alignof(T) mod 8 == 0:
    let words = cast[ptr UncheckedArray[uint64]](x.addr)
    for i in 0 ..< sizeof(T) div 8:
      volatileStore(words[i].addr, 0'u64)
  else:
    let bytes = cast[ptr UncheckedArray[byte]](x.addr)
    for i in 0 ..< sizeof(T):
      volatileStore(bytes[i].addr, 0'u8)

# Keccak, one block at a time
# ------------------------------------------------------------
#
# Almost every hash is PK.seed | ADRS | M, with M of 16, 20 or 32 bytes.
# - It fits one block of Keccak-256's 136-byte rate.
# - So it fills the state's lanes directly, pads, and permutes once.
# - Its fields start on lane boundaries. Lanes are little-endian.
#
# Independent hashes go in groups of up to four, through `keccakFx4`:
# - x86-64 with AVX2: all four at once
# - Apple silicon: two pairs, each at once
#
# A permuted state still holds its input: the permutation can be undone.
# Wipe the states that hashed secrets, once their caller is done with them.

const
  Rate = 136 # Keccak-256's rate, in bytes
  Width* = 4 # the most hashes in a group: `keccakFx4`'s states
  Prefix* = N + AdrsLen # PK.seed | ADRS, which every tweakable hash starts with

  # Input lengths, by what follows the prefix
  FLen* = Prefix + N # F: one digest
  HLen* = Prefix + 2 * N # H: two digests
  PrfLen* = Prefix + LeanSphincsSecretKeySize # PRF: SK.seed
  EncLen* = Prefix + N + CounterLen # Enc: a digest and a counter

func absorb(s: var State, lane: int, data: openArray[byte]) =
  ## XOR `data`, whole 8-byte lanes, into the state from lane `lane`
  for i in 0 ..< data.len div 8:
    var w {.noinit.}: uint64
    copyMem(w.addr, data[8 * i].addr, 8)
    s[lane + i] = s[lane + i] xor w

func seeded*(pkSeed: Digest, adrs: Adrs, m: openArray[byte]): State =
  ## A state holding PK.seed | ADRS | M
  var s: State
  s.absorb(0, pkSeed)
  s.absorb(2, adrs.raw)
  s.absorb(6, m)

  s

func pad(s: var State, len: int) =
  ## Keccak-256's padding, after `len` bytes of the last block
  s[len div 8] = s[len div 8] xor (0x01'u64 shl (8 * (len mod 8)))
  s[Rate div 8 - 1] = s[Rate div 8 - 1] xor (0x80'u64 shl 56)

func squeeze(s: State): Digest =
  ## Trunc_n: the digest's first n bytes
  var d {.noinit.}: Digest
  copyMem(d[0].addr, s[0].addr, N)
  d

func hashOne*(s: var State, len: static int): Digest =
  ## Pad after `len` bytes, permute, squeeze
  static:
    doAssert len < Rate

  s.pad(len)
  keccakF(s)
  s.squeeze()

func permute(states: var array[Width, State], count: int) =
  ## `keccakF` of `states[0 ..< count]`, in one call.
  ## Three states pass the last one twice: `keccakFx4` permutes it once.
  case count
  of 1:
    keccakF(states[0])
  of 2:
    keccakFx2(states[0], states[1])
  else:
    keccakFx4(states[0], states[1], states[2], states[count - 1])

func hashGroup*(
    states: var array[Width, State], count: int, len: static int
): array[Width, Digest] =
  ## `hashOne` of `states[0 ..< count]`, permuted together.
  ## Digest i is state i's; the others are undefined.
  static:
    doAssert len < Rate

  for i in 0 ..< count:
    states[i].pad(len)
  states.permute(count)

  var digests {.noinit.}: array[Width, Digest]
  for i in 0 ..< count:
    digests[i] = states[i].squeeze()

  digests

# Tweakable hashes (FIPS 205 §11.2)
# ------------------------------------------------------------
#
# Each is Trunc_n(Keccak-256(PK.seed | ADRS | M)). By the size of M:
# - F, one digest: a chain step, or a FORS leaf from its secret
# - H, two digests: a tree node from its children
# - PRF, SK.seed: a chain's or a FORS leaf's secret
# - T_l, many digests: a one-time key's chain ends, or the FORS roots
#
# F, H and PRF fill one state, which `seeded` or `hInput` builds.
# Groups of them go through `hashGroup`.

func hInput*(pkSeed: Digest, adrs: Adrs, left, right: Digest): State =
  ## H's input: PK.seed | ADRS | left | right
  var s = seeded(pkSeed, adrs, left)
  s.absorb(8, right)
  s

func hashH*(pkSeed: Digest, adrs: Adrs, left, right: Digest): Digest =
  var s = hInput(pkSeed, adrs, left, right)
  s.hashOne(HLen)

func prf*(pkSeed: Digest, adrs: Adrs, skSeed: Seed): Digest =
  var s = seeded(pkSeed, adrs, skSeed)
  let digest = s.hashOne(PrfLen)
  s.wipe() # it gives back SK.seed

  digest

func hashT*(pkSeed: Digest, adrs: Adrs, m: openArray[Digest]): Digest =
  ## T_l over public digests, absorbed a lane at a time
  var
    s: State
    lane = 0

  template absorbLanes(data: openArray[byte]) =
    for i in 0 ..< data.len div 8:
      var w {.noinit.}: uint64
      copyMem(w.addr, data[8 * i].addr, 8)
      s[lane] = s[lane] xor w
      lane += 1
      if lane == Rate div 8:
        keccakF(s)
        lane = 0

  absorbLanes(pkSeed)
  absorbLanes(adrs.raw)
  for d in m:
    absorbLanes(d)
  s.pad(8 * lane)
  keccakF(s)

  s.squeeze()

func hashTGroup*[L: static int](
    inputs: array[Width, array[L, byte]]
): array[Width, Digest] =
  ## T_l of `Width` whole inputs, each PK.seed | ADRS | M, absorbed together.
  ## Their length `L` is a multiple of 8 bytes.
  static:
    doAssert L mod 8 == 0

  const
    Blocks = L div Rate # whole blocks, before the padded one
    Tail = L mod Rate # bytes in the padded block
  var states: array[Width, State]
  for b in 0 ..< Blocks:
    for i in 0 ..< Width:
      states[i].absorb(0, inputs[i].toOpenArray(b * Rate, b * Rate + Rate - 1))
    states.permute(Width)

  for i in 0 ..< Width:
    states[i].absorb(0, inputs[i].toOpenArray(L - Tail, L - 1))
  states.hashGroup(Width, Tail)

# Key derivation and the message hashes
# ------------------------------------------------------------

func expand*(sk: LeanSphincsSecretKey): ExpandedKey =
  ## `slh_keygen_internal`'s derivation of PK.seed and SK.prf.
  ## Builds `result` in place: no other copy of SK.prf is left on the stack.
  result.skSeed = sk.seed
  for domain in 0'u8 .. 1'u8:
    var ctx: KeccakCtx
    ctx.init()
    ctx.update(SeedTag)
    ctx.update(sk.seed)
    ctx.update([domain])
    var digest {.noinit.}: array[32, byte]
    ctx.finish(digest)
    ctx.wipe() # it absorbed SK.seed

    if domain == 0:
      result.pkSeed = digest.readDigest(0)
    else:
      result.skPrf = digest
    digest.wipe() # SK.prf, or the unused half of PK.seed's hash

func prfMsg*(
    skPrf: array[32, byte],
    optRand: Digest,
    message: array[LeanSphincsMessageSize, byte],
): Digest =
  ## PRF_msg: Trunc_n(Keccak-256(SK.prf | opt_rand | M')).
  ## M' = 0x00 | len(ctx) | ctx | M, pure SLH-DSA's framing,
  ## with the scheme's tag as the context (FIPS 205 Algorithms 22 and 24).
  var ctx: KeccakCtx
  ctx.init()
  ctx.update(skPrf)
  ctx.update(optRand)
  ctx.update([0'u8, byte(SeedTag.len)])
  ctx.update(SeedTag)
  ctx.update(message)

  var digest {.noinit.}: array[32, byte]
  ctx.finish(digest)
  ctx.wipe() # it absorbed SK.prf

  digest.readDigest(0)

func hMsg*(
    r, pkSeed, pkRoot: Digest, message: array[LeanSphincsMessageSize, byte]
): array[32 * DigestCalls, byte] =
  ## H_msg in counter mode: Keccak-256(R | PK.seed | PK.root | M | BE_32(i)).
  ## Its first `DigestBytes` bytes are the digest. M is not framed.
  var z: KeccakCtx
  z.init()
  z.update(r)
  z.update(pkSeed)
  z.update(pkRoot)
  z.update(message)

  var digests {.noinit.}: array[32 * DigestCalls, byte]
  for i in 0 ..< DigestCalls:
    var call = z
    call.update(toBytesBE(uint32 i))
    call.finish(digests.toOpenArray(32 * i, 32 * i + 31))

  digests

{.pop.}
