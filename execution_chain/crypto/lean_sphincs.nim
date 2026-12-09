# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## leanSPHINCS: the stateless hash-based signature of lean Ethereum.
##
## Interface:
## - `keyGen(pk, sk)`: the 32-byte public key of a 32-byte secret key
## - `sign(sig, sk, msg)`: sign a 32-byte message; true unless signing failed
## - `verify(pk, msg, sig)`: true for a valid signature
## - many messages: `init` a `LeanSphincsSigningKey`, `sign` with it, `clear` it
## - on a `Taskpool`: `keyGenParallel`, `initParallel`, `signParallel`, same results
##
## The scheme:
## - SLH-DSA (FIPS 205) over Keccak-256, truncated to n = 16 bytes
## - WOTS+C one-time signatures: a counter replaces the checksum
## - a hypertree of 3 layers, of heights 8, 8 and 10 (bottom first)
## - FORS few-time signatures: 24 trees of height 10
##
## Sizes:
## - public key: 32 bytes
## - signature: 7740 bytes
## - verification: 515 Keccak-f[1600] permutations
##
## Signing is deterministic and stateless.
## A key signs at most 2^30 messages.
##
## Keys and signatures are byte-identical to leanVM's `crates/lean_sphincs`
## and to Constantine's `lean_sphincs`.
##
## Hashing uses `eth/keccak/keccak_xkcp` only.
## Never `eth/common/hashes.keccak256`: its digest cache would keep
## short inputs, SK.seed included, in a process-wide table.
##
## References:
## - leanVM: https://github.com/leanEthereum/leanVM
##   (`crates/lean_sphincs`, `doc/lean_sphincs/main.tex`, `formal/lean_sphincs`)
## - FIPS 205: https://nvlpubs.nist.gov/nistpubs/FIPS/NIST.FIPS.205.pdf

# checks: off, as in nim-eth's Keccak:
# - runtime checks make signing about 20% slower
# - every index comes from `lean_constants` and the fixed layout below
# - the tests walk every path, against the known answers
{.push raises: [], gcsafe, checks: off.}

import
  std/[atomics, volatile],
  stew/endians2,
  results,
  taskpools,
  eth/keccak/keccak_xkcp,
  ./lean_constants

export
  LeanSphincsSecretKeySize, LeanSphincsPublicKeySize, LeanSphincsMessageSize,
  LeanSphincsSignatureSize

static:
  doAssert cpuEndian == littleEndian, "keccak_xkcp is little-endian only"

# Signature layout
# ------------------------------------------------------------
#
# R | 24 FORS openings | 3 layers, bottom first
# - FORS opening: secret | 10 path nodes
# - layer: counter BE_32(c) | 64 chain values | h path nodes
#
# Every offset comes from here and `lean_constants`:
# a layout change is a change there only.

func layerSize(height: int): int =
  CounterLen + V * N + height * N

func layerOffset(layer: int): int =
  ## Where layer `layer` starts. `layerOffset(Layers)` is the signature's size.
  var offset = ForsEnd
  for l in 0 ..< layer:
    offset += layerSize(LayerHeights[l])

  offset

func counterOffset(layer: int): int =
  layerOffset(layer)

func chainsOffset(layer: int): int =
  layerOffset(layer) + CounterLen

func pathOffset(layer: int): int =
  chainsOffset(layer) + V * N

static:
  doAssert layerOffset(Layers) == LeanSphincsSignatureSize

# Types
# ------------------------------------------------------------

type
  LeanSphincsSecretKey* = object
    ## SK.seed: the only secret. PK.seed and SK.prf derive from it.
    seed*: array[LeanSphincsSecretKeySize, byte]

  LeanSphincsPublicKey* = object ## PK.seed | PK.root
    raw*: array[LeanSphincsPublicKeySize, byte]

  LeanSphincsSignature* = object
    ## The specification's serialization, see "Signature layout"
    raw*: array[LeanSphincsSignatureSize, byte]

  LeanSphincsSigningKey* = object
    ## A secret key with the top tree of its hypertree.
    ## - Every signature needs the top tree: for PK.root and the top layer's path.
    ## - Building it (1024 one-time keys) is about half of signing.
    ## - A signing key builds it once: keep one to sign several messages.
    ## Prepare it with `init` or `initParallel`, and `clear` it after use:
    ## it holds the secret key. About 32 KiB.
    sk: ExpandedKey
    top: TreeNodes

  Seed = array[LeanSphincsSecretKeySize, byte]
  Digest = array[N, byte]
  ChainValues = array[V, Digest]
  State = array[25, uint64] ## A Keccak-f[1600] state: lane x + 5y holds A[x, y]

  Adrs = object
    ## FIPS 205's address: 32 bytes, eight big-endian words.
    ## - layer, tree (three words), type
    ## - then three words the type gives meaning to:
    ##   key pair, chain or tree height, hash or tree index
    raw: array[AdrsLen, byte]

  ExpandedKey = object
    ## SK.seed with what derives from it:
    ## - PK.seed = Trunc_n(Keccak-256(tag | SK.seed | 0))
    ## - SK.prf = Keccak-256(tag | SK.seed | 1), 32 bytes
    skSeed: Seed
    skPrf: array[32, byte]
    pkSeed: Digest

  OtsKey = object ## A one-time key of the hypertree
    layer: int # counted from the bottom
    tree: uint64 # the tree on that layer
    leaf: uint32 # the leaf in that tree

  Encoding = object ## A WOTS+C encoding: an admissible counter and its codeword
    counter: uint32
    codeword: Digest

  TreeNodes = array[2 shl MaxTreeHeight, Digest]
    ## Every level of a tree of height up to 10, leaves first (`levelStart`)

# Bytes
# ------------------------------------------------------------

func readDigest(src: openArray[byte], at: int): Digest =
  var d {.noinit.}: Digest
  copyMem(d[0].addr, src[at].addr, N)
  d

func writeDigest(dst: var openArray[byte], at: int, d: Digest) =
  copyMem(dst[at].addr, d[0].addr, N)

func readBE32(src: openArray[byte], at: int): uint32 =
  uint32.fromBytesBE(src.toOpenArray(at, at + 3))

func writeBE(dst: var openArray[byte], at: int, x: uint32 | uint64) =
  let bytes = x.toBytesBE()
  copyMem(dst[at].addr, bytes[0].addr, bytes.len)

func wipe[T](x: var T) =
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

# Addresses
# ------------------------------------------------------------

func initAdrs(layer: int, tree: uint64): Adrs =
  ## Tree `tree` of layer `layer`, type WOTS_HASH (0)
  var adrs: Adrs
  adrs.raw.writeBE(0, uint32 layer)
  adrs.raw.writeBE(8, tree) # the last 8 of the tree's 12 bytes

  adrs

func withWord(a: Adrs, at: int, w: uint32): Adrs =
  var adrs = a
  adrs.raw.writeBE(at, w)
  adrs

func withType(a: Adrs, t: uint32): Adrs =
  ## `setTypeAndClear`: type `t`, the last three words zero
  var adrs = a
  for i in 20 ..< AdrsLen:
    adrs.raw[i] = 0
  adrs.raw.writeBE(16, t)

  adrs

func withKeyPair(a: Adrs, i: uint32): Adrs =
  a.withWord(20, i)
func withChain(a: Adrs, i: uint32): Adrs =
  a.withWord(24, i)
func withTreeHeight(a: Adrs, z: uint32): Adrs =
  a.withWord(24, z)
func withHash(a: Adrs, j: uint32): Adrs =
  a.withWord(28, j)
func withTreeIndex(a: Adrs, j: uint32): Adrs =
  a.withWord(28, j)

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
# Longer inputs use nim-eth's Keccak-256 context.

const
  Rate = 136 # Keccak-256's rate, in bytes
  Width = 4 # the most hashes in a group: `keccakFx4`'s states
  Prefix = N + AdrsLen # PK.seed | ADRS, which every tweakable hash starts with

  # Input lengths, by what follows the prefix
  FLen = Prefix + N # F: one digest
  HLen = Prefix + 2 * N # H: two digests
  PrfLen = Prefix + LeanSphincsSecretKeySize # PRF: SK.seed
  EncLen = Prefix + N + CounterLen # Enc: a digest and a counter

func absorb(s: var State, lane: int, data: openArray[byte]) =
  ## XOR `data`, whole 8-byte lanes, into the state from lane `lane`
  for i in 0 ..< data.len div 8:
    var w {.noinit.}: uint64
    copyMem(w.addr, data[8 * i].addr, 8)
    s[lane + i] = s[lane + i] xor w

func seeded(pkSeed: Digest, adrs: Adrs, m: openArray[byte]): State =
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

func hashOne(s: var State, len: static int, secret: static bool): Digest =
  ## Pad after `len` bytes, permute, squeeze.
  ## `secret`: wipe the state after, as it gives back its input.
  static:
    doAssert len < Rate

  s.pad(len)
  keccakF(s)
  let digest = s.squeeze()

  when secret:
    s.wipe()

  digest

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

func hashGroup(
    states: var array[Width, State], count: int, len: static int, secret: static bool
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
    when secret:
      states[i].wipe()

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
#
# `secret: true` wipes the Keccak state after hashing.
# Verification hashes only public values: it skips the wipe.

func hInput(pkSeed: Digest, adrs: Adrs, left, right: Digest): State =
  ## H's input: PK.seed | ADRS | left | right
  var s = seeded(pkSeed, adrs, left)
  s.absorb(8, right)
  s

func hashH(pkSeed: Digest, adrs: Adrs, left, right: Digest): Digest =
  var s = hInput(pkSeed, adrs, left, right)
  s.hashOne(HLen, secret = false)

func prf(pkSeed: Digest, adrs: Adrs, skSeed: Seed): Digest =
  var s = seeded(pkSeed, adrs, skSeed)
  s.hashOne(PrfLen, secret = true)

func finishTruncated(ctx: var KeccakCtx): Digest =
  var digest {.noinit.}: array[32, byte]
  ctx.finish(digest)
  digest.readDigest(0)

func hashT(pkSeed: Digest, adrs: Adrs, m: openArray[Digest]): Digest =
  ## T_l over public digests, through nim-eth's Keccak-256 context
  var ctx: KeccakCtx
  ctx.init()
  ctx.update(pkSeed)
  ctx.update(adrs.raw)
  for d in m:
    ctx.update(d)

  ctx.finishTruncated()

func hashTGroup[L: static int](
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
  states.hashGroup(Width, Tail, secret = false)

# Key derivation and the message hashes
# ------------------------------------------------------------

func expand(sk: LeanSphincsSecretKey): ExpandedKey =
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

func prfMsg(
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

  let r = ctx.finishTruncated()
  ctx.wipe() # it absorbed SK.prf

  r

func hMsg(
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

func digestFields(
    digest: array[32 * DigestCalls, byte]
): tuple[idx: uint64, leaves: array[ForsTrees, int]] =
  ## What a message digest picks (FIPS 205 Algorithm 19):
  ## - one leaf per FORS tree: `a` bits each, most significant first
  ## - the index: the tree, then the leaf, big-endian integers cut to their bits
  var leaves: array[ForsTrees, int]
  for c in 0 ..< ForsTrees:
    for j in 0 ..< ForsHeight:
      let p = ForsHeight * c + j
      leaves[c] = (leaves[c] shl 1) or int((digest[p div 8] shr (7 - p mod 8)) and 1)

  var tree = 0'u64
  for i in MdBytes ..< MdBytes + TreeIndexBytes:
    tree = (tree shl 8) or uint64(digest[i])
  tree = tree and ((1'u64 shl (H - LayerHeights[0])) - 1)

  var leaf = 0'u64
  for i in MdBytes + TreeIndexBytes ..< DigestBytes:
    leaf = (leaf shl 8) or uint64(digest[i])
  leaf = leaf and ((1'u64 shl LayerHeights[0]) - 1)

  (idx: (tree shl LayerHeights[0]) or leaf, leaves: leaves)

# Merkle trees
# ------------------------------------------------------------

func levelStart(height, z: int): int =
  ## Where level `z` starts in `TreeNodes`, for a tree of height `height`:
  ## the 2^height leaves first, then each level, the root last.
  (2 shl height) - (2 shl (height - z))

func root(nodes: TreeNodes, height: int): Digest =
  nodes[levelStart(height, height)]

func copyPath(dst: var openArray[byte], nodes: TreeNodes, height, leaf: int) =
  ## The authentication path of `leaf`, from the leaf up
  for z in 0 ..< height:
    dst.writeDigest(z * N, nodes[levelStart(height, z) + ((leaf shr z) xor 1)])

func hashLevel(
    nodes: var TreeNodes,
    pkSeed: Digest,
    height, z: int,
    level: Adrs,
    offset, first, last: int,
) =
  ## Nodes `first ..< last` of level `z`, each H of its two children.
  ## - Node j's address: `level` with tree index `offset + j`.
  ## - Hashed in groups.
  let
    below = levelStart(height, z - 1)
    here = levelStart(height, z)

  for j in countup(first, last - 1, Width):
    let count = min(Width, last - j)
    var states {.noinit.}: array[Width, State]
    for i in 0 ..< count:
      let node = j + i
      states[i] = hInput(
        pkSeed,
        level.withTreeIndex(uint32(offset + node)),
        nodes[below + 2 * node],
        nodes[below + 2 * node + 1],
      )

    let digests = states.hashGroup(count, HLen, secret = false)
    for i in 0 ..< count:
      nodes[here + j + i] = digests[i]

# WOTS+C, the one-time signature
# ------------------------------------------------------------
#
# A codeword is v chunks of w bits that sum to T.
# - Two codewords of equal sum cannot be ordered chunk by chunk.
# - So revealing chain position x_i on every chain gives a forger nothing.
# Most messages do not encode: the signer searches for a counter that does,
# and the signature carries it.

const
  ChainStarts = default(array[V, int]) # position 0 on every chain
  ChainEnds = block: # the last position on every chain
    var ends: array[V, int]
    for e in ends.mitems:
      e = ChainLen - 1
    ends

func otsKey(layer: int, idx: uint64): OtsKey =
  ## The key of `layer` on the way up from bottom leaf `idx`:
  ## the bits below the layer dropped, the rest split into tree and leaf.
  var below = 0
  for l in 0 ..< layer:
    below += LayerHeights[l]

  let
    height = LayerHeights[layer]
    e = idx shr below

  OtsKey(layer: layer, tree: e shr height, leaf: uint32(e and ((1'u64 shl height) - 1)))

func treeAdrs(key: OtsKey): Adrs =
  ## The key's tree, type WOTS_HASH
  initAdrs(key.layer, key.tree)

func adrs(key: OtsKey, t: uint32): Adrs =
  ## The key's address of type `t`: its tree's, with its leaf as the key pair
  key.treeAdrs().withType(t).withKeyPair(key.leaf)

func encoder(pkSeed: Digest, key: OtsKey, message: Digest): State =
  ## Enc(K, M, c) before its counter: PK.seed | ADRS_enc(K) | M
  seeded(pkSeed, key.adrs(WotsEnc), message)

func withCounter(encoder: State, c: uint32): State =
  ## Enc's input for counter `c`.
  ## BE_32(c) is bytes 64..68: the low half of lane 8.
  var s = encoder
  s[8] = s[8] xor uint64(swapBytes(c))
  s

func encode(encoder: State, c: uint32): Digest =
  ## Trunc_n(Keccak-256(PK.seed | ADRS_enc(K) | M | BE_32(c)))
  var s = encoder.withCounter(c)
  s.hashOne(EncLen, secret = false)

func chunkSum(codeword: Digest): int =
  ## The sum of the codeword's 2-bit chunks, four per byte
  var sum = 0
  for b in codeword:
    sum += int(b shr 6) + int((b shr 4) and 3) + int((b shr 2) and 3) + int(b and 3)

  sum

func chunks(codeword: Digest): array[V, int] =
  ## `base_2b(codeword, w, v)` (FIPS 205 Algorithm 4): most significant first
  var c {.noinit.}: array[V, int]
  for i in 0 ..< V:
    c[i] = int((codeword[i div 4] shr (6 - 2 * (i mod 4))) and 3)

  c

func wotsSearch(encoder: State, first, last: uint32): Opt[Encoding] =
  ## The least admissible counter in `first .. last`, and its codeword.
  ## Tries counters in groups, in increasing order.
  var c = int64 first # an int64: `last` may be high(uint32)
  while c <= int64 last:
    let count = int min(int64 Width, int64(last) - c + 1)
    var states {.noinit.}: array[Width, State]
    for i in 0 ..< count:
      states[i] = encoder.withCounter(uint32(c) + uint32(i))

    let digests = states.hashGroup(count, EncLen, secret = false)
    for i in 0 ..< count:
      if digests[i].chunkSum() == TargetSum:
        return Opt.some(Encoding(counter: uint32(c) + uint32(i), codeword: digests[i]))
    c += count

  Opt.none(Encoding)

func walkChains(
    values: var ChainValues,
    pkSeed: Digest,
    key: OtsKey,
    start, stop: array[V, int],
    secret: static bool,
) =
  ## Hash every chain i from position `start[i]` up to `stop[i]`.
  ## - A step's address is the position it leaves.
  ## - Steps at the same position are independent: they go in groups.
  let hashAdrs = key.adrs(WotsHash)

  for pos in 0 ..< ChainLen - 1:
    var
      active {.noinit.}: array[V, int] # the chains with a step at `pos`
      count = 0
    for i in 0 ..< V:
      if start[i] <= pos and pos < stop[i]:
        active[count] = i
        count += 1

    for k in countup(0, count - 1, Width):
      let n = min(Width, count - k)
      var states {.noinit.}: array[Width, State]
      for i in 0 ..< n:
        let chain = active[k + i]
        states[i] = seeded(
          pkSeed, hashAdrs.withChain(uint32 chain).withHash(uint32 pos), values[chain]
        )

      let digests = states.hashGroup(n, FLen, secret)
      for i in 0 ..< n:
        values[active[k + i]] = digests[i]

func wotsChains(
    chains: var openArray[byte], sk: ExpandedKey, key: OtsKey, codeword: Digest
) =
  ## The 64 chain values a codeword opens, written into `chains`:
  ## chain i from its secret up to position `chunks[i]`.
  static:
    doAssert V mod Width == 0

  let prfAdrs = key.adrs(WotsPrf)
  var values {.noinit.}: ChainValues
  for first in countup(0, V - 1, Width):
    var states {.noinit.}: array[Width, State]
    for i in 0 ..< Width:
      states[i] = seeded(sk.pkSeed, prfAdrs.withChain(uint32(first + i)), sk.skSeed)

    let secrets = states.hashGroup(Width, PrfLen, secret = true)
    for i in 0 ..< Width:
      values[first + i] = secrets[i]
  values.walkChains(sk.pkSeed, key, ChainStarts, codeword.chunks(), secret = true)

  copyMem(chains[0].addr, values[0].addr, V * N)

func wotsSign(
    chains: var openArray[byte], sk: ExpandedKey, key: OtsKey, message: Digest
): Opt[uint32] =
  ## `message`'s one-time signature: its chain values, written into `chains`,
  ## and its counter, returned.
  ## - The counter is the LEAST admissible one: a resumed or randomized search
  ##   would sign two incomparable codewords with one key.
  ## - None only if no counter of the 2^32 is admissible: below 2^-378193.
  let encoding = wotsSearch(encoder(sk.pkSeed, key, message), 0, high(uint32)).valueOr:
    return Opt.none(uint32)

  chains.wotsChains(sk, key, encoding.codeword)
  Opt.some(encoding.counter)

func wotsLeaf(
    pkSeed: Digest,
    key: OtsKey,
    message: Digest,
    counter: uint32,
    chainValues: openArray[byte],
): Opt[Digest] =
  ## The leaf a one-time signature recovers: T_v over its chain ends.
  ## None if the counter is not admissible for the message.
  let codeword = encode(encoder(pkSeed, key, message), counter)
  if codeword.chunkSum() != TargetSum:
    return Opt.none(Digest)

  var values {.noinit.}: ChainValues
  copyMem(values[0].addr, chainValues[0].addr, V * N)
  values.walkChains(pkSeed, key, codeword.chunks(), ChainEnds, secret = false)

  Opt.some(hashT(pkSeed, key.adrs(WotsPk), values))

func wotsPublicLeaves(sk: ExpandedKey, first: OtsKey): array[Width, Digest] =
  ## The Merkle leaves of `Width` one-time keys, from `first` on in its tree:
  ## T_v over each key's chain ends.
  ## Their 264 hashes each go in a group, one of each key.
  var
    inputs {.noinit.}: array[Width, array[Prefix + V * N, byte]] # T_v's
    prfAdrs {.noinit.}: array[Width, Adrs]
    hashAdrs {.noinit.}: array[Width, Adrs]
  for i in 0 ..< Width:
    let
      key = OtsKey(layer: first.layer, tree: first.tree, leaf: first.leaf + uint32 i)
      pkAdrs = key.adrs(WotsPk)
    prfAdrs[i] = key.adrs(WotsPrf)
    hashAdrs[i] = key.adrs(WotsHash)
    inputs[i].writeDigest(0, sk.pkSeed)
    copyMem(inputs[i][N].addr, pkAdrs.raw[0].addr, AdrsLen)

  for chain in 0 ..< V:
    var states {.noinit.}: array[Width, State]
    for i in 0 ..< Width:
      states[i] = seeded(sk.pkSeed, prfAdrs[i].withChain(uint32 chain), sk.skSeed)
    var values = states.hashGroup(Width, PrfLen, secret = true)

    for pos in 0 ..< ChainLen - 1:
      for i in 0 ..< Width:
        let adrs = hashAdrs[i].withChain(uint32 chain).withHash(uint32 pos)
        states[i] = seeded(sk.pkSeed, adrs, values[i])
      values = states.hashGroup(Width, FLen, secret = true)

    for i in 0 ..< Width:
      inputs[i].writeDigest(Prefix + chain * N, values[i])

  hashTGroup(inputs)

# The hypertree
# ------------------------------------------------------------

func treeLevels(nodes: var TreeNodes, pkSeed: Digest, key: OtsKey) =
  ## The levels above the leaves of the tree holding `key`, its root last
  let
    height = LayerHeights[key.layer]
    tree = key.treeAdrs().withType(Tree)

  for z in 1 .. height:
    nodes.hashLevel(
      pkSeed, height, z, tree.withTreeHeight(uint32 z), 0, 0, 1 shl (height - z)
    )

func treeLeaves(nodes: var TreeNodes, sk: ExpandedKey, key: OtsKey, first, last: int) =
  ## Leaves `first ..< last` of the tree holding `key`: one-time public keys.
  ## `Width` at a time: `first` and `last` are multiples of it.
  static:
    doAssert (1 shl min(LayerHeights)) mod Width == 0

  for leaf in countup(first, last - 1, Width):
    let leaves =
      wotsPublicLeaves(sk, OtsKey(layer: key.layer, tree: key.tree, leaf: uint32 leaf))
    for i in 0 ..< Width:
      nodes[leaf + i] = leaves[i]

func buildTree(nodes: var TreeNodes, sk: ExpandedKey, key: OtsKey) =
  ## Every level of the tree holding `key`.
  ## The leaves, one-time public keys, are 99.6% of the hashes.
  nodes.treeLeaves(sk, key, 0, 1 shl LayerHeights[key.layer])
  nodes.treeLevels(sk.pkSeed, key)

func treeFold(
    pkSeed: Digest, key: OtsKey, leaf: Digest, path: openArray[byte]
): Digest =
  ## The root that the key's leaf and its authentication path reach
  let
    tree = key.treeAdrs().withType(Tree)
    e = int key.leaf

  var node = leaf
  for z in 0 ..< LayerHeights[key.layer]:
    let
      sibling = path.readDigest(z * N)
      adrs = tree.withTreeHeight(uint32(z + 1)).withTreeIndex(uint32((e shr z) shr 1))
    node =
      if ((e shr z) and 1) == 0:
        hashH(pkSeed, adrs, node, sibling)
      else:
        hashH(pkSeed, adrs, sibling, node)

  node

# FORS, the few-time signature
# ------------------------------------------------------------
#
# The instance of bottom leaf `idx` has 24 trees of height 10.
# - Each leaf is F of a secret, which PRF derives from SK.seed.
# - The message digest picks one leaf per tree.
# - The signature opens it: its secret, then its path.
# - The FORS public key is T_k over the 24 roots. The bottom one-time key signs it.

func forsAdrs(idx: uint64, t: uint32): Adrs =
  ## Instance `idx`'s address of type `t`:
  ## the bottom key's tree, with its leaf as the key pair
  otsKey(0, idx).adrs(t)

func forsNodeAdrs(base: Adrs, c, z, j: int): Adrs =
  ## Node `j` at height `z` of tree `c`. Tree indices count across the trees.
  base.withTreeHeight(uint32 z).withTreeIndex(uint32((c shl (ForsHeight - z)) + j))

func forsSecret(sk: ExpandedKey, idx: uint64, c, leaf: int): Digest =
  ## `fors_skGen`: the secret of leaf `leaf` of tree `c`
  prf(sk.pkSeed, forsNodeAdrs(forsAdrs(idx, ForsPrf), c, 0, leaf), sk.skSeed)

func forsLeaves(
    nodes: var TreeNodes, sk: ExpandedKey, idx: uint64, c: int, first, last: int
) =
  ## Leaves `first ..< last` of tree `c`: F of each leaf's secret.
  ## `Width` at a time: `first` and `last` are multiples of it.
  static:
    doAssert (1 shl ForsHeight) mod Width == 0

  let
    prfBase = forsAdrs(idx, ForsPrf)
    treeBase = forsAdrs(idx, ForsTree)

  for leaf in countup(first, last - 1, Width):
    var states {.noinit.}: array[Width, State]
    for i in 0 ..< Width:
      states[i] = seeded(sk.pkSeed, forsNodeAdrs(prfBase, c, 0, leaf + i), sk.skSeed)
    let secrets = states.hashGroup(Width, PrfLen, secret = true)

    for i in 0 ..< Width:
      states[i] = seeded(sk.pkSeed, forsNodeAdrs(treeBase, c, 0, leaf + i), secrets[i])
    let digests = states.hashGroup(Width, FLen, secret = true)
    for i in 0 ..< Width:
      nodes[leaf + i] = digests[i]

func forsLevels(
    nodes: var TreeNodes,
    pkSeed: Digest,
    idx: uint64,
    c: int,
    firstLevel = 1,
    lastLevel = ForsHeight,
    firstLeaf = 0,
    numLeaves = 1 shl ForsHeight,
) =
  ## Levels `firstLevel .. lastLevel` of tree `c`,
  ## above leaves `firstLeaf ..< firstLeaf + numLeaves`.
  ## By default: every level above the leaves, the root last.
  let base = forsAdrs(idx, ForsTree)

  for z in firstLevel .. lastLevel:
    nodes.hashLevel(
      pkSeed,
      ForsHeight,
      z,
      base.withTreeHeight(uint32 z),
      c shl (ForsHeight - z),
      firstLeaf shr z,
      (firstLeaf + numLeaves) shr z,
    )

func forsOpen(
    opening: var openArray[byte],
    nodes: TreeNodes,
    sk: ExpandedKey,
    idx: uint64,
    c, s: int,
) =
  ## The opening of leaf `s` of tree `c`, built in `nodes`: its secret, then its path
  opening.writeDigest(0, forsSecret(sk, idx, c, s))
  opening.toOpenArray(N, ForsOpeningSize - 1).copyPath(nodes, ForsHeight, s)

func forsTree(
    nodes: var TreeNodes,
    opening: var openArray[byte],
    sk: ExpandedKey,
    idx: uint64,
    c, s: int,
): Digest =
  ## Tree `c` of instance `idx`: built in `nodes`, its leaf `s` opened into
  ## `opening`, its root returned
  nodes.forsLeaves(sk, idx, c, 0, 1 shl ForsHeight)
  nodes.forsLevels(sk.pkSeed, idx, c)
  opening.forsOpen(nodes, sk, idx, c, s)

  nodes.root(ForsHeight)

func forsKey(pkSeed: Digest, idx: uint64, roots: array[ForsTrees, Digest]): Digest =
  ## T_k over the trees' roots: the FORS public key
  hashT(pkSeed, forsAdrs(idx, ForsRoots), roots)

func forsSign(
    openings: var openArray[byte],
    sk: ExpandedKey,
    idx: uint64,
    leaves: array[ForsTrees, int],
): Digest =
  ## Instance `idx`'s openings at `leaves`, written into `openings`.
  ## Returns the FORS public key. Each tree is built once.
  var
    nodes {.noinit.}: TreeNodes
    roots {.noinit.}: array[ForsTrees, Digest]

  for c in 0 ..< ForsTrees:
    let at = c * ForsOpeningSize
    roots[c] = nodes.forsTree(
      openings.toOpenArray(at, at + ForsOpeningSize - 1), sk, idx, c, leaves[c]
    )

  forsKey(sk.pkSeed, idx, roots)

func forsRecover(
    pkSeed: Digest,
    idx: uint64,
    leaves: array[ForsTrees, int],
    openings: openArray[byte],
): Digest =
  ## The FORS public key that the openings reach at `leaves`.
  ## `Width` trees at a time.
  static:
    doAssert ForsTrees mod Width == 0

  let base = forsAdrs(idx, ForsTree)
  var
    roots {.noinit.}: array[ForsTrees, Digest]
    states {.noinit.}: array[Width, State]

  for first in countup(0, ForsTrees - 1, Width):
    # The leaves: F of the opened secrets
    for i in 0 ..< Width:
      let c = first + i
      states[i] = seeded(
        pkSeed,
        forsNodeAdrs(base, c, 0, leaves[c]),
        openings.readDigest(c * ForsOpeningSize),
      )
    var nodes = states.hashGroup(Width, FLen, secret = false)

    # Up the paths: H of each node and its sibling, in the path's order
    for z in 0 ..< ForsHeight:
      for i in 0 ..< Width:
        let
          c = first + i
          e = leaves[c] shr z
          sibling = openings.readDigest(c * ForsOpeningSize + N + z * N)
          adrs = forsNodeAdrs(base, c, z + 1, e shr 1)
        states[i] =
          if (e and 1) == 0:
            hInput(pkSeed, adrs, nodes[i], sibling)
          else:
            hInput(pkSeed, adrs, sibling, nodes[i])
      nodes = states.hashGroup(Width, HLen, secret = false)

    for i in 0 ..< Width:
      roots[first + i] = nodes[i]

  forsKey(pkSeed, idx, roots)

# Public API
# ------------------------------------------------------------

func init*(signingKey: var LeanSphincsSigningKey, secretKey: LeanSphincsSecretKey) =
  ## Prepare a secret key for signing: as costly as `keyGen`.
  signingKey.sk = secretKey.expand()
  signingKey.top.buildTree(signingKey.sk, otsKey(Layers - 1, 0))

func clear*(signingKey: var LeanSphincsSigningKey) =
  ## Zero the signing key's secrets: SK.seed, SK.prf and PK.seed.
  ## Prepare it again before it signs.
  signingKey.sk.wipe()

func publicKey*(
    publicKey: var LeanSphincsPublicKey, signingKey: LeanSphincsSigningKey
) =
  ## PK.seed | PK.root, the root of the top tree
  publicKey.raw.writeDigest(0, signingKey.sk.pkSeed)
  publicKey.raw.writeDigest(N, signingKey.top.root(LayerHeights[Layers - 1]))

func keyGen*(publicKey: var LeanSphincsPublicKey, secretKey: LeanSphincsSecretKey) =
  ## The public key of a secret key. Builds the top tree: 1024 one-time keys.
  var signingKey {.noinit.}: LeanSphincsSigningKey
  signingKey.init(secretKey)
  publicKey.publicKey(signingKey)

  signingKey.clear()

func sign*(
    signature: var LeanSphincsSignature,
    signingKey: LeanSphincsSigningKey,
    message: array[LeanSphincsMessageSize, byte],
): bool =
  ## Sign a 32-byte message.
  ## - Deterministic: opt_rand is PK.seed (`slh_sign_internal`'s deterministic variant).
  ## - Builds the FORS instance and the two trees below the top one,
  ##   with about 70 KiB of stack.
  ## - False only if a one-time signature finds no admissible counter among 2^32:
  ##   probability below 2^-378193. The signature is then incomplete.
  ## A key signs at most 2^30 messages.
  template sk(): untyped =
    signingKey.sk

  let
    pkRoot = signingKey.top.root(LayerHeights[Layers - 1])
    r = prfMsg(sk.skPrf, sk.pkSeed, message)
  signature.raw.writeDigest(0, r)
  let (idx, leaves) = digestFields(hMsg(r, sk.pkSeed, pkRoot, message))

  var
    signed =
      forsSign(signature.raw.toOpenArray(ForsStart, ForsEnd - 1), sk, idx, leaves)
    nodes {.noinit.}: TreeNodes
  for layer in 0 ..< Layers:
    let
      key = otsKey(layer, idx)
      height = LayerHeights[layer]
      chains = chainsOffset(layer)
      counter = wotsSign(
        signature.raw.toOpenArray(chains, chains + V * N - 1), sk, key, signed
      ).valueOr:
        return false
    signature.raw.writeBE(counterOffset(layer), counter)

    let path = pathOffset(layer)
    if layer == Layers - 1:
      signature.raw.toOpenArray(path, path + height * N - 1).copyPath(
        signingKey.top, height, int key.leaf
      )
    else:
      nodes.buildTree(sk, key)
      signature.raw.toOpenArray(path, path + height * N - 1).copyPath(
        nodes, height, int key.leaf
      )
      signed = nodes.root(height)

  true

func sign*(
    signature: var LeanSphincsSignature,
    secretKey: LeanSphincsSecretKey,
    message: array[LeanSphincsMessageSize, byte],
): bool =
  ## Sign from the secret key alone: builds the top tree first, about half
  ## the time. To sign several messages, use a `LeanSphincsSigningKey`.
  var signingKey {.noinit.}: LeanSphincsSigningKey
  signingKey.init(secretKey)
  let signed = signature.sign(signingKey, message)

  signingKey.clear()
  signed

func verify*(
    publicKey: LeanSphincsPublicKey,
    message: array[LeanSphincsMessageSize, byte],
    signature: LeanSphincsSignature,
): bool =
  ## Verify a signature of a 32-byte message.
  ## Variable-time: everything it computes is public.
  let
    pkSeed = publicKey.raw.readDigest(0)
    pkRoot = publicKey.raw.readDigest(N)
    (idx, leaves) =
      digestFields(hMsg(signature.raw.readDigest(0), pkSeed, pkRoot, message))

  var signed =
    forsRecover(pkSeed, idx, leaves, signature.raw.toOpenArray(ForsStart, ForsEnd - 1))

  for layer in 0 ..< Layers:
    let
      key = otsKey(layer, idx)
      chains = chainsOffset(layer)
      leaf = wotsLeaf(
        pkSeed,
        key,
        signed,
        signature.raw.readBE32(counterOffset(layer)),
        signature.raw.toOpenArray(chains, chains + V * N - 1),
      ).valueOr:
        return false
      path = pathOffset(layer)
    signed = treeFold(
      pkSeed,
      key,
      leaf,
      signature.raw.toOpenArray(path, path + LayerHeights[layer] * N - 1),
    )

  signed == pkRoot

# On a taskpool
# ------------------------------------------------------------
#
# What can run in parallel:
# - Tree leaves are independent: a one-time public key is 264 permutations,
#   and 99.6% of a hypertree tree's hashes.
# - The trees a signature opens depend only on the message digest:
#   the FORS trees and the bottom and middle trees are built together.
# - The 3 counter searches (~13 600 tries each) run in chunks, in parallel.
#   They still keep the least admissible counter: same signature as `sign`.
# - Then the 3 one-time signatures' chains, one task each.
#
# Every task writes through pointers into memory the caller keeps alive.
# The caller syncs every task it spawned before returning.
# Verification, 515 permutations, is too small to split.

const
  LeavesPerTask = 8 # one-time public keys per task: ~2100 permutations
  ForsSubtreeHeight = 6
    # FORS trees go by subtrees of 64 leaves: 191 permutations per task.
    # Only each tree's top 15 nodes are left for after.
  SearchChunk = 64 # counters a search task takes at once

static:
  doAssert LeavesPerTask mod Width == 0 and (1 shl ForsSubtreeHeight) mod Width == 0

proc syncTasks(futs: var seq[Flowvar[bool]]) =
  for f in futs.mitems():
    discard sync(f)
  futs.setLen(0)

proc treeLeavesTask(
    nodes: ptr TreeNodes,
    sk: ptr ExpandedKey,
    layer: int,
    tree: uint64,
    first, last: int,
): bool {.nimcall.} =
  nodes[].treeLeaves(sk[], OtsKey(layer: layer, tree: tree), first, last)
  true

proc spawnTreeLeaves(
    tp: Taskpool,
    futs: var seq[Flowvar[bool]],
    nodes: ptr TreeNodes,
    sk: ptr ExpandedKey,
    key: OtsKey,
) =
  ## The leaves of the tree holding `key`, `LeavesPerTask` per task.
  ## Compute the tree's levels after syncing.
  for first in countup(0, (1 shl LayerHeights[key.layer]) - 1, LeavesPerTask):
    futs.add tp.spawn treeLeavesTask(
      nodes, sk, key.layer, key.tree, first, first + LeavesPerTask
    )

proc forsSubtreeTask(
    trees: ptr UncheckedArray[TreeNodes],
    sk: ptr ExpandedKey,
    idx: uint64,
    c, firstLeaf: int,
): bool {.nimcall.} =
  const NumLeaves = 1 shl ForsSubtreeHeight
  trees[c].forsLeaves(sk[], idx, c, firstLeaf, firstLeaf + NumLeaves)
  trees[c].forsLevels(
    sk.pkSeed,
    idx,
    c,
    lastLevel = ForsSubtreeHeight,
    firstLeaf = firstLeaf,
    numLeaves = NumLeaves,
  )
  true

proc forsTopTask(
    trees: ptr UncheckedArray[TreeNodes],
    roots: ptr array[ForsTrees, Digest],
    openings: ptr UncheckedArray[byte],
    sk: ptr ExpandedKey,
    idx: uint64,
    c, leaf: int,
): bool {.nimcall.} =
  ## Tree `c` above its subtrees: its top levels, its root, its opening at `leaf`
  trees[c].forsLevels(sk.pkSeed, idx, c, firstLevel = ForsSubtreeHeight + 1)

  let at = c * ForsOpeningSize
  openings.toOpenArray(at, at + ForsOpeningSize - 1).forsOpen(
    trees[c], sk[], idx, c, leaf
  )
  roots[][c] = trees[c].root(ForsHeight)

  true

proc counterSearchTask(
    encoder: ptr State, next, least: ptr Atomic[int64]
): bool {.nimcall.} =
  ## Search chunks of counters, taken in increasing order from `next`.
  ## - Stop once a chunk would start past `least`, the least counter found.
  ## - The chunk holding the least admissible counter L is always searched,
  ##   and nothing below L is admissible: the least found is L, as in `sign`.
  const NumChunks = (1'i64 shl 32) div SearchChunk

  while true:
    let k = next[].fetchAdd(1, moRelaxed)
    if k >= NumChunks or k * SearchChunk > least[].load(moRelaxed):
      break
    let
      first = uint32(k * SearchChunk)
      found = wotsSearch(encoder[], first, first + SearchChunk - 1)
    if found.isSome():
      # Keep the least: a task with an earlier chunk may still find a smaller one
      let c = int64(found.get().counter)
      var current = least[].load(moRelaxed)
      while c < current and
          not least[].compareExchangeWeak(current, c, moRelaxed, moRelaxed):
        discard
      break

  true

proc chainsTask(
    chains: ptr UncheckedArray[byte],
    sk: ptr ExpandedKey,
    idx: uint64,
    layer: int,
    codeword: ptr Digest,
): bool {.nimcall.} =
  chains.toOpenArray(0, V * N - 1).wotsChains(sk[], otsKey(layer, idx), codeword[])
  true

proc initParallel*(
    tp: Taskpool, signingKey: var LeanSphincsSigningKey, secretKey: LeanSphincsSecretKey
) =
  ## `init`, with the top tree's leaves built on the taskpool
  signingKey.sk = secretKey.expand()

  let key = otsKey(Layers - 1, 0)
  var futs: seq[Flowvar[bool]]
  tp.spawnTreeLeaves(futs, signingKey.top.addr, signingKey.sk.addr, key)
  syncTasks(futs)

  signingKey.top.treeLevels(signingKey.sk.pkSeed, key)

proc keyGenParallel*(
    tp: Taskpool, publicKey: var LeanSphincsPublicKey, secretKey: LeanSphincsSecretKey
) =
  ## `keyGen`, with the top tree's leaves built on the taskpool
  var signingKey {.noinit.}: LeanSphincsSigningKey
  tp.initParallel(signingKey, secretKey)
  publicKey.publicKey(signingKey)

  signingKey.clear()

proc signParallel*(
    tp: Taskpool,
    signature: var LeanSphincsSignature,
    signingKey: LeanSphincsSigningKey,
    message: array[LeanSphincsMessageSize, byte],
): bool =
  ## `sign` on the taskpool: the same signature, false where `sign` is.
  let
    sk = signingKey.sk.addr
    raw = cast[ptr UncheckedArray[byte]](signature.raw.addr)
    pkRoot = signingKey.top.root(LayerHeights[Layers - 1])
    r = prfMsg(sk.skPrf, sk.pkSeed, message)
  signature.raw.writeDigest(0, r)
  let (idx, leaves) = digestFields(hMsg(r, sk.pkSeed, pkRoot, message))
  # 1. The leaves of every tree below the top one, together
  var
    futs: seq[Flowvar[bool]]
    trees {.noinit.}: array[Layers - 1, TreeNodes]
    forsTrees = newSeqUninit[TreeNodes](ForsTrees) # 768 KiB: on the heap
  let forsPtr = cast[ptr UncheckedArray[TreeNodes]](forsTrees[0].addr)
  for layer in 0 ..< Layers - 1:
    tp.spawnTreeLeaves(futs, trees[layer].addr, sk, otsKey(layer, idx))
  for c in 0 ..< ForsTrees:
    for firstLeaf in countup(0, (1 shl ForsHeight) - 1, 1 shl ForsSubtreeHeight):
      futs.add tp.spawn forsSubtreeTask(forsPtr, sk, idx, c, firstLeaf)
  syncTasks(futs)

  # 2. Their levels: the FORS tops on the taskpool, the hypertree's here
  var roots {.noinit.}: array[ForsTrees, Digest]
  let openings = cast[ptr UncheckedArray[byte]](raw[ForsStart].addr)
  for c in 0 ..< ForsTrees:
    futs.add tp.spawn forsTopTask(forsPtr, roots.addr, openings, sk, idx, c, leaves[c])
  for layer in 0 ..< Layers - 1:
    trees[layer].treeLevels(sk.pkSeed, otsKey(layer, idx))
  syncTasks(futs)

  # 3. The counters: each one-time signature signs the root below it
  var encoders {.noinit.}: array[Layers, State]
  encoders[0] = encoder(sk.pkSeed, otsKey(0, idx), forsKey(sk.pkSeed, idx, roots))
  for layer in 1 ..< Layers:
    let below = trees[layer - 1].root(LayerHeights[layer - 1])
    encoders[layer] = encoder(sk.pkSeed, otsKey(layer, idx), below)

  const NotFound = high(int64)
  var next, least: array[Layers, Atomic[int64]]
  for layer in 0 ..< Layers:
    next[layer].store(0, moRelaxed)
    least[layer].store(NotFound, moRelaxed)
  for task in 0 ..< Layers * tp.numThreads:
    let layer = task mod Layers
    futs.add tp.spawn counterSearchTask(
      encoders[layer].addr, next[layer].addr, least[layer].addr
    )
  syncTasks(futs)

  # 4. The chains, one task per layer
  var codewords {.noinit.}: array[Layers, Digest]
  for layer in 0 ..< Layers:
    let c = least[layer].load(moRelaxed)
    if c == NotFound:
      return false
    signature.raw.writeBE(counterOffset(layer), uint32 c)
    codewords[layer] = encode(encoders[layer], uint32 c)
  for layer in 0 ..< Layers:
    let chains = cast[ptr UncheckedArray[byte]](raw[chainsOffset(layer)].addr)
    futs.add tp.spawn chainsTask(chains, sk, idx, layer, codewords[layer].addr)
  syncTasks(futs)

  # 5. The paths
  for layer in 0 ..< Layers:
    let
      height = LayerHeights[layer]
      path = pathOffset(layer)
      leaf = int otsKey(layer, idx).leaf
      tree =
        if layer == Layers - 1:
          signingKey.top.addr
        else:
          trees[layer].addr
    signature.raw.toOpenArray(path, path + height * N - 1).copyPath(
      tree[], height, leaf
    )

  true

proc signParallel*(
    tp: Taskpool,
    signature: var LeanSphincsSignature,
    secretKey: LeanSphincsSecretKey,
    message: array[LeanSphincsMessageSize, byte],
): bool =
  ## `sign` from the secret key alone, on the taskpool.
  ## To sign several messages, use a `LeanSphincsSigningKey`.
  var signingKey {.noinit.}: LeanSphincsSigningKey
  tp.initParallel(signingKey, secretKey)
  let signed = tp.signParallel(signature, signingKey, message)

  signingKey.clear()
  signed

{.pop.}
