# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## leanSPHINCS on one thread:
## - WOTS+C: the counter search, the chains, the one-time public keys
## - the hypertree's Merkle trees: built, or folded up a path
## - FORS: its trees built and opened, or its public key recovered
## - the API: `init`, `clear`, `publicKey`, `keyGen`, `sign`, `verify`
##
## Only the API is exported. `parallel` imports the rest with `{.all.}`.

{.push raises: [], gcsafe, checks: off.} # checks: off, see `primitives`

import stew/endians2, results, ./[helpers, primitives]

type LeanSphincsSigningKey* = object
  ## A secret key with the top tree of its hypertree.
  ## - Every signature needs the top tree: for PK.root and the top layer's path.
  ## - Building it (1024 one-time keys) is about half of signing.
  ## - A signing key builds it once: keep one to sign several messages.
  ## Prepare it with `init` or `initParallel`, and `clear` it after use:
  ## it holds the secret key. About 32 KiB.
  sk: ExpandedKey
  top: TreeNodes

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
  s.hashOne(EncLen)

func wotsSearch(encoder: State, first, last: uint32): Opt[uint32] =
  ## The least admissible counter in `first .. last`.
  ## Tries counters in groups, in increasing order.
  var
    c = int64 first # an int64: `last` may be high(uint32)
    states {.noinit.}: array[Width, State]
  while c <= int64 last:
    let count = int min(int64 Width, int64(last) - c + 1)
    for i in 0 ..< count:
      states[i] = encoder.withCounter(uint32(c) + uint32(i))

    let digests = states.hashGroup(count, EncLen)
    for i in 0 ..< count:
      if digests[i].chunkSum() == TargetSum:
        return Opt.some(uint32(c) + uint32(i))
    c += count

  Opt.none(uint32)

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
  ## - `secret`: wipe the states after, as they held chain values.
  let hashAdrs = key.adrs(WotsHash)
  var states {.noinit.}: array[Width, State]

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
      for i in 0 ..< n:
        let chain = active[k + i]
        states[i] = seeded(
          pkSeed, hashAdrs.withChain(uint32 chain).withHash(uint32 pos), values[chain]
        )

      let digests = states.hashGroup(n, FLen)
      for i in 0 ..< n:
        values[active[k + i]] = digests[i]

  when secret:
    states.wipe()

func wotsChains(
    chains: var openArray[byte], sk: ExpandedKey, key: OtsKey, codeword: Digest
) =
  ## The 64 chain values a codeword opens, written into `chains`:
  ## chain i from its secret up to position `chunks[i]`.
  static:
    doAssert V mod Width == 0

  let prfAdrs = key.adrs(WotsPrf)
  var
    values {.noinit.}: ChainValues
    states {.noinit.}: array[Width, State]
  for first in countup(0, V - 1, Width):
    for i in 0 ..< Width:
      states[i] = seeded(sk.pkSeed, prfAdrs.withChain(uint32(first + i)), sk.skSeed)

    let secrets = states.hashGroup(Width, PrfLen)
    for i in 0 ..< Width:
      values[first + i] = secrets[i]
  states.wipe() # they give back SK.seed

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
  let
    enc = encoder(sk.pkSeed, key, message)
    counter = wotsSearch(enc, 0, high(uint32)).valueOr:
      return Opt.none(uint32)

  chains.wotsChains(sk, key, encode(enc, counter))
  Opt.some(counter)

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
    states {.noinit.}: array[Width, State]
  for i in 0 ..< Width:
    let
      key = OtsKey(layer: first.layer, tree: first.tree, leaf: first.leaf + uint32 i)
      pkAdrs = key.adrs(WotsPk)
    prfAdrs[i] = key.adrs(WotsPrf)
    hashAdrs[i] = key.adrs(WotsHash)
    inputs[i].writeDigest(0, sk.pkSeed)
    copyMem(inputs[i][N].addr, pkAdrs.raw[0].addr, AdrsLen)

  for chain in 0 ..< V:
    for i in 0 ..< Width:
      states[i] = seeded(sk.pkSeed, prfAdrs[i].withChain(uint32 chain), sk.skSeed)
    var values = states.hashGroup(Width, PrfLen)

    for pos in 0 ..< ChainLen - 1:
      for i in 0 ..< Width:
        let adrs = hashAdrs[i].withChain(uint32 chain).withHash(uint32 pos)
        states[i] = seeded(sk.pkSeed, adrs, values[i])
      values = states.hashGroup(Width, FLen)

    for i in 0 ..< Width:
      inputs[i].writeDigest(Prefix + chain * N, values[i])
  states.wipe() # the last ones give back secrets

  hashTGroup(inputs)

# The hypertree's Merkle trees
# ------------------------------------------------------------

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
  var states {.noinit.}: array[Width, State]

  for j in countup(first, last - 1, Width):
    let count = min(Width, last - j)
    for i in 0 ..< count:
      let node = j + i
      states[i] = hInput(
        pkSeed,
        level.withTreeIndex(uint32(offset + node)),
        nodes[below + 2 * node],
        nodes[below + 2 * node + 1],
      )

    let digests = states.hashGroup(count, HLen)
    for i in 0 ..< count:
      nodes[here + j + i] = digests[i]

func treeLevels(nodes: var TreeNodes, pkSeed: Digest, key: OtsKey) =
  ## The levels above the leaves of the tree holding `key`, its root last
  let
    height = LayerHeights[key.layer]
    tree = initAdrs(key.layer, key.tree).withType(Tree)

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
    tree = initAdrs(key.layer, key.tree).withType(Tree)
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
  var states {.noinit.}: array[Width, State]

  for leaf in countup(first, last - 1, Width):
    for i in 0 ..< Width:
      states[i] = seeded(sk.pkSeed, forsNodeAdrs(prfBase, c, 0, leaf + i), sk.skSeed)
    let secrets = states.hashGroup(Width, PrfLen)

    for i in 0 ..< Width:
      states[i] = seeded(sk.pkSeed, forsNodeAdrs(treeBase, c, 0, leaf + i), secrets[i])
    let digests = states.hashGroup(Width, FLen)
    for i in 0 ..< Width:
      nodes[leaf + i] = digests[i]

  states.wipe() # the last ones give back secrets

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
    nodes.forsLeaves(sk, idx, c, 0, 1 shl ForsHeight)
    nodes.forsLevels(sk.pkSeed, idx, c)
    openings.toOpenArray(at, at + ForsOpeningSize - 1).forsOpen(
      nodes, sk, idx, c, leaves[c]
    )
    roots[c] = nodes.root(ForsHeight)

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
    var nodes = states.hashGroup(Width, FLen)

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
      nodes = states.hashGroup(Width, HLen)

    for i in 0 ..< Width:
      roots[first + i] = nodes[i]

  forsKey(pkSeed, idx, roots)

# Signatures
# ------------------------------------------------------------

func startSignature(
    signature: var LeanSphincsSignature,
    signingKey: LeanSphincsSigningKey,
    message: array[LeanSphincsMessageSize, byte],
): tuple[idx: uint64, leaves: array[ForsTrees, int]] =
  ## R, written into the signature, and what the message digest picks.
  ## Deterministic: opt_rand is PK.seed (`slh_sign_internal`'s deterministic variant).
  let
    pkRoot = signingKey.top.root(LayerHeights[Layers - 1])
    r = prfMsg(signingKey.sk.skPrf, signingKey.sk.pkSeed, message)
  signature.raw.writeDigest(0, r)

  digestFields(hMsg(r, signingKey.sk.pkSeed, pkRoot, message))

func writePath(
    signature: var LeanSphincsSignature, layer: int, nodes: TreeNodes, leaf: uint32
) =
  ## The authentication path of `leaf` in `nodes`, the tree of layer `layer`
  let
    height = LayerHeights[layer]
    at = pathOffset(layer)
  signature.raw.toOpenArray(at, at + height * N - 1).copyPath(nodes, height, int leaf)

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
  ## - Deterministic: the same key and message give the same signature.
  ## - Builds the FORS instance and the two trees below the top one,
  ##   with about 70 KiB of stack.
  ## - False only if a one-time signature finds no admissible counter among 2^32:
  ##   probability below 2^-378193. The signature is then incomplete.
  ## A key signs at most 2^30 messages.
  template sk(): untyped =
    signingKey.sk

  let (idx, leaves) = signature.startSignature(signingKey, message)
  var
    signed =
      forsSign(signature.raw.toOpenArray(ForsStart, ForsEnd - 1), sk, idx, leaves)
    nodes {.noinit.}: TreeNodes
  for layer in 0 ..< Layers:
    let
      key = otsKey(layer, idx)
      chains = chainsOffset(layer)
      counter = wotsSign(
        signature.raw.toOpenArray(chains, chains + V * N - 1), sk, key, signed
      ).valueOr:
        return false
    signature.raw.writeBE(layerOffset(layer), counter)

    if layer == Layers - 1:
      signature.writePath(layer, signingKey.top, key.leaf)
    else:
      nodes.buildTree(sk, key)
      signature.writePath(layer, nodes, key.leaf)
      signed = nodes.root(LayerHeights[layer])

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
      at = layerOffset(layer)
      chains = chainsOffset(layer)
      leaf = wotsLeaf(
        pkSeed,
        key,
        signed,
        uint32.fromBytesBE(signature.raw.toOpenArray(at, at + CounterLen - 1)),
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

{.pop.}
