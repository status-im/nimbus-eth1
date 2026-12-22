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
## - the top tree: its kept part and the surrogates above it
## - the randomizer's search
## - the API: `init`, `clear`, `publicKey`, `keyGen`, `sign`, `verify`
##
## Only the API is exported. `parallel` imports the rest with `{.all.}`.

{.push raises: [], gcsafe, checks: off.} # checks: off, see `primitives`

import
  stew/endians2,
  results,
  ./[helpers, primitives]

const
  LowerHeight = LayerHeights[0] # the trees below the top one

static:
  doAssert LayerHeights[1] == LowerHeight

type
  TreeNodes = array[2 shl LowerHeight, Digest]
    ## Every level of a tree below the top one, leaves first (`levelStart`)

  ForsNodes = array[2 shl ForsHeight, Digest] ## Every level of a FORS tree

  LeanSphincsSigningKey* = object
    ## A secret key with the kept part of its top tree.
    ## - Every signature needs it: for the root, and the top layer's path.
    ## - Building it is all of key generation's work.
    ## - A signing key builds it once: keep one to sign several messages.
    ## Prepare it with `init` or `initParallel`, and `clear` it after use:
    ## it holds the secret key.
    ## - It cannot be copied: a copy would be one more secret to clear.
    ## - Threads: many may sign with it at once. `init`, `initParallel` and
    ##   `clear` only while none does: `clear` frees what they read.
    ## - Its nodes: 40 KiB for the standard profile, 40 MiB for the automated one.
    sk: ExpandedKey
    keptHeight: int # b
    kept: seq[Digest] # every level of the kept part, leaves first; empty: not prepared
    surrogates: array[TopHeight, Digest] # the nodes above it: TopHeight - b
    root: Digest

proc `=copy`(
  dst: var LeanSphincsSigningKey, src: LeanSphincsSigningKey
) {.error: "a signing key holds the secret key: pass it by reference".}

func prepared(signingKey: LeanSphincsSigningKey): bool =
  ## Set by `init` and `initParallel`, unset by `clear`
  signingKey.kept.len > 0

# WOTS+C, the one-time signature
# ------------------------------------------------------------
#
# A key signs 40 digits that sum to T.
# - Two digit strings of equal sum cannot be ordered digit by digit.
# - So revealing position x_i on every chain gives a forger nothing.
# Most values do not encode: the signer searches for a counter that does,
# and the signature carries it.

const
  ChainStarts = default(array[V, int]) # position 0 on every chain
  ChainEnds = block: # the last position on every chain
    var ends: array[V, int]
    for e in ends.mitems:
      e = W - 1
    ends

func encoder(pkSeed: Digest, key: OtsKey, message: Digest): State =
  ## The digits' input before its counter: P | ADRS_enc(K) | M
  seeded(pkSeed, key.adrs(Encoding), message)

func withCounter(encoder: State, c: uint32): State =
  ## The digits' input for counter `c`: BE_32(c) after M
  var s = encoder
  s.put(Prefix + N, c.toBytesBE())
  s

func encode(encoder: State, c: uint32): Digest =
  ## The digits of counter `c`: the first n bytes of
  ## Keccak-256(P | ADRS_enc(K) | M | BE_32(c))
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

    let values = states.hashGroup(count, EncLen)
    for i in 0 ..< count:
      if values[i].digitSum() == TargetSum:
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
  let chainAdrs = key.adrs(Chain)
  var states {.noinit.}: array[Width, State]

  for pos in 0 ..< W - 1:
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
          pkSeed, chainAdrs.withChain(uint32 chain).withHash(uint32 pos), values[chain]
        )

      let digests = states.hashGroup(n, FLen)
      for i in 0 ..< n:
        values[active[k + i]] = digests[i]

  when secret:
    states.wipe()

func wotsChains(
    chains: var openArray[byte], sk: ExpandedKey, key: OtsKey, value: Digest
) =
  ## The 40 chain values that signed digits open, written into `chains`:
  ## chain i from its secret up to position `digits[i]`.
  var
    states: array[Width, State]
    values {.noinit.}: array[Width, ChainValues] # only the first is used
  states[0] = seeded(sk.pkSeed, key.adrs(WotsPrf), sk.skSeed)
  states.shakeGroup(1, values)
  states.wipe() # it absorbed S

  values[0].walkChains(sk.pkSeed, key, ChainStarts, value.digits(), secret = true)
  copyMem(chains[0].addr, values[0][0].addr, V * N)

func wotsSign(
    chains: var openArray[byte], sk: ExpandedKey, key: OtsKey, message: Digest
): Opt[uint32] =
  ## `message`'s one-time signature: its chain values, written into `chains`,
  ## and its counter, returned.
  ## - The counter is the LEAST admissible one: a resumed or randomized search
  ##   would sign two incomparable digit strings with one key.
  ## - None only if no counter of the 2^32 is admissible: about 2^-3070000.
  let
    enc = encoder(sk.pkSeed, key, message)
    counter = wotsSearch(enc, 0, uint32(Attempts - 1)).valueOr:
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
  let value = encode(encoder(pkSeed, key, message), counter)
  if value.digitSum() != TargetSum:
    return Opt.none(Digest)

  var values {.noinit.}: ChainValues
  copyMem(values[0].addr, chainValues[0].addr, V * N)
  values.walkChains(pkSeed, key, value.digits(), ChainEnds, secret = false)

  Opt.some(hashT(pkSeed, key.adrs(WotsPk), values))

func wotsPublicLeaves(sk: ExpandedKey, first: OtsKey): array[Width, Digest] =
  ## The Merkle leaves of `Width` one-time keys, from `first` on in its tree:
  ## T_v over each key's chain ends.
  ## Their 613 permutations each go in a group, one of each key.
  var
    inputs {.noinit.}: array[Width, array[Prefix + V * N, byte]] # T_v's
    values {.noinit.}: array[Width, ChainValues]
    chainAdrs {.noinit.}: array[Width, Adrs]
    states: array[Width, State]
  for i in 0 ..< Width:
    let
      key = OtsKey(layer: first.layer, tree: first.tree, leaf: first.leaf + uint32 i)
      pkAdrs = key.adrs(WotsPk)
    states[i] = seeded(sk.pkSeed, key.adrs(WotsPrf), sk.skSeed)
    chainAdrs[i] = key.adrs(Chain)
    inputs[i].writeDigest(0, sk.pkSeed)
    copyMem(inputs[i][N].addr, pkAdrs.raw[0].addr, AdrsLen)

  # The secrets, then every chain up to its end
  states.shakeGroup(Width, values)
  for chain in 0 ..< V:
    for pos in 0 ..< W - 1:
      for i in 0 ..< Width:
        let adrs = chainAdrs[i].withChain(uint32 chain).withHash(uint32 pos)
        states[i] = seeded(sk.pkSeed, adrs, values[i][chain])
      let digests = states.hashGroup(Width, FLen)
      for i in 0 ..< Width:
        values[i][chain] = digests[i]

    for i in 0 ..< Width:
      inputs[i].writeDigest(Prefix + chain * N, values[i][chain])
  states.wipe() # they give back secrets, or chain values below the ends

  hashTGroup(inputs)

# The hypertree's Merkle trees
# ------------------------------------------------------------

func hashLevel(
    nodes: var openArray[Digest],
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

func treeLevels(
    nodes: var openArray[Digest],
    pkSeed: Digest,
    base: Adrs,
    height, firstLevel, lastLevel, firstLeaf, numLeaves: int,
    forsTree = 0,
) =
  ## Levels `firstLevel .. lastLevel` of a tree of height `height`,
  ## above leaves `firstLeaf ..< firstLeaf + numLeaves`.
  ## - `base`: its nodes' address, `treeAdrs` or `forsAdrs(idx, ForsTree)`
  ## - `forsTree`: FORS tree c's number, as tree indices count across the trees
  for z in firstLevel .. lastLevel:
    nodes.hashLevel(
      pkSeed,
      height,
      z,
      base.withTreeHeight(uint32 z),
      forsTree shl (height - z),
      firstLeaf shr z,
      (firstLeaf + numLeaves) shr z,
    )

func treeLeaves(
    nodes: var openArray[Digest],
    sk: ExpandedKey,
    layer: int,
    tree: uint64,
    first, last: int,
) =
  ## Leaves `first ..< last` of a tree: one-time public keys.
  ## `Width` at a time: `first` and `last` are multiples of it.
  static:
    doAssert (1 shl LowerHeight) mod Width == 0

  for leaf in countup(first, last - 1, Width):
    let leaves =
      wotsPublicLeaves(sk, OtsKey(layer: layer, tree: tree, leaf: uint32 leaf))
    for i in 0 ..< Width:
      nodes[leaf + i] = leaves[i]

func buildTree(
    nodes: var openArray[Digest], sk: ExpandedKey, layer: int, tree: uint64, height: int
) =
  ## Every level of a tree, or of the top tree's kept part.
  ## The leaves, one-time public keys, are 99.8% of the permutations.
  nodes.treeLeaves(sk, layer, tree, 0, 1 shl height)
  nodes.treeLevels(sk.pkSeed, treeAdrs(layer, tree), height, 1, height, 0, 1 shl height)

func treeFold(
    pkSeed: Digest, key: OtsKey, leaf: Digest, path: openArray[byte]
): Digest =
  ## The root that the key's leaf and its authentication path reach
  let
    tree = treeAdrs(key.layer, key.tree)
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
# The instance of bottom leaf `idx` has 17 trees of height 10.
# - A tree's 1024 secrets are one SHAKE256 read.
# - Each leaf is F of a secret.
# - The message digest picks one leaf per tree.
# - The signature opens it: its secret, then its path.
# - The FORS public key is T_k over the 17 roots. The bottom one-time key signs it.
#
# Trees go in groups of up to `Width`: the last group has the one tree left over.

static:
  doAssert ForsLeaves mod Width == 0

func forsSecrets(
    secrets: var openArray[ForsSecrets], sk: ExpandedKey, idx: uint64, first: int
) =
  ## The secrets of trees `first ..< first + secrets.len`, read side by side:
  ## of at most `Width` trees
  let base = forsAdrs(idx, ForsPrf)
  var states: array[Width, State]
  for i in 0 ..< secrets.len:
    # The address of the tree's first leaf
    states[i] = seeded(sk.pkSeed, forsNodeAdrs(base, first + i, 0, 0), sk.skSeed)

  states.shakeGroup(secrets.len, secrets)
  states.wipe() # they absorbed S

func forsLeaves(
    nodes: var openArray[Digest],
    pkSeed: Digest,
    idx: uint64,
    c: int,
    secrets: ForsSecrets,
    first, last: int,
) =
  ## Leaves `first ..< last` of tree `c`: F of each leaf's secret.
  ## `Width` at a time: `first` and `last` are multiples of it.
  let base = forsAdrs(idx, ForsTree)
  var states {.noinit.}: array[Width, State]

  for leaf in countup(first, last - 1, Width):
    for i in 0 ..< Width:
      states[i] = seeded(pkSeed, forsNodeAdrs(base, c, 0, leaf + i), secrets[leaf + i])
    let digests = states.hashGroup(Width, FLen)
    for i in 0 ..< Width:
      nodes[leaf + i] = digests[i]

  states.wipe() # the last ones give back secrets

func forsOpen(
    opening: var openArray[byte], nodes: openArray[Digest], secret: Digest, s: int
) =
  ## The opening of leaf `s` of a tree built in `nodes`: its secret, then its path
  opening.writeDigest(0, secret)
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
  ## Returns the FORS public key.
  ## Each tree is built once; the secrets of up to `Width` trees at a time (80 KiB).
  let base = forsAdrs(idx, ForsTree)
  var
    secrets {.noinit.}: array[Width, ForsSecrets]
    nodes {.noinit.}: ForsNodes
    roots {.noinit.}: array[ForsTrees, Digest]

  for first in countup(0, ForsTrees - 1, Width):
    let count = min(Width, ForsTrees - first)
    secrets.toOpenArray(0, count - 1).forsSecrets(sk, idx, first)
    for i in 0 ..< count:
      let
        c = first + i
        at = c * ForsOpeningSize
      nodes.forsLeaves(sk.pkSeed, idx, c, secrets[i], 0, ForsLeaves)
      nodes.treeLevels(sk.pkSeed, base, ForsHeight, 1, ForsHeight, 0, ForsLeaves, c)
      openings.toOpenArray(at, at + ForsOpeningSize - 1).forsOpen(
        nodes, secrets[i][leaves[c]], leaves[c]
      )
      roots[c] = nodes.root(ForsHeight)
  secrets.wipe()

  forsKey(sk.pkSeed, idx, roots)

func forsRecover(
    pkSeed: Digest,
    idx: uint64,
    leaves: array[ForsTrees, int],
    openings: openArray[byte],
): Digest =
  ## The FORS public key that the openings reach at `leaves`.
  ## Up to `Width` trees at a time.
  let base = forsAdrs(idx, ForsTree)
  var
    roots {.noinit.}: array[ForsTrees, Digest]
    states {.noinit.}: array[Width, State]

  for first in countup(0, ForsTrees - 1, Width):
    let count = min(Width, ForsTrees - first)

    # The leaves: F of the opened secrets
    for i in 0 ..< count:
      let c = first + i
      states[i] = seeded(
        pkSeed,
        forsNodeAdrs(base, c, 0, leaves[c]),
        openings.readDigest(c * ForsOpeningSize),
      )
    var nodes = states.hashGroup(count, FLen)

    # Up the paths: H of each node and its sibling, in the path's order
    for z in 0 ..< ForsHeight:
      for i in 0 ..< count:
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
      nodes = states.hashGroup(count, HLen)

    for i in 0 ..< count:
      roots[first + i] = nodes[i]

  forsKey(pkSeed, idx, roots)

# The top tree
# ------------------------------------------------------------
#
# A key keeps the first 2^b leaves of the top tree, and every node above them.
# - The nodes above the kept part's root are surrogates: one SHAKE256 read.
# - The root is the kept part's, folded up with them, at tree index 0.

func finishTop(signingKey: var LeanSphincsSigningKey) =
  ## The surrogates above the kept part, and the root they lead to
  template sk(): untyped =
    signingKey.sk

  let b = signingKey.keptHeight
  var root = signingKey.kept.root(b)
  if b < TopHeight:
    # Reads all TopHeight: the first TopHeight - b are the same
    var
      states: array[Width, State]
      outputs {.noinit.}: array[Width, array[TopHeight, Digest]]
    states[0] =
      seeded(sk.pkSeed, initAdrs(Layers - 1, 0).withType(Surrogate), sk.skSeed)
    states.shakeGroup(1, outputs)
    states.wipe() # it absorbed S

    let nodes = treeAdrs(Layers - 1, 0)
    for j in 0 ..< TopHeight - b:
      signingKey.surrogates[j] = outputs[0][j]
      root =
        hashH(sk.pkSeed, nodes.withTreeHeight(uint32(b + j + 1)), root, outputs[0][j])

  signingKey.root = root

# Signatures
# ------------------------------------------------------------

func plus(r: Digest, i: uint64): Digest =
  ## (R + i) mod 2^(8n), R big-endian
  var
    sum = r
    carry = i
  for k in countdown(N - 1, 0):
    if carry == 0:
      break
    let t = uint64(sum[k]) + (carry and 0xFF)
    sum[k] = byte(t and 0xFF)
    carry = (carry shr 8) + (t shr 8)

  sum

func findRandomizer(
    input: State, r0: Digest, keptHeight: int
): Opt[tuple[r: Digest, digest: MessageDigest]] =
  ## The first of R0, R0 + 1, ... whose index lands in the kept leaves,
  ## with its digest. Tries them in groups, in order.
  ## - Standard profile: 1024 tries on average. Automated: every one lands.
  ## - None only if none of 2^32 lands: about 2^-6050000, standard.
  ## - Variable-time: the time reveals the number of tries i, roughly, so R0.
  ##   Harmless, see the facade's "Timing".
  var
    states {.noinit.}: array[Width, State]
    tried = 0'u64
  while tried < Attempts:
    let count = int min(uint64 Width, Attempts - tried)
    for i in 0 ..< count:
      states[i] = input.withRandomizer(r0.plus(tried + uint64 i))

    let digests = states.digestGroup(count)
    for i in 0 ..< count:
      let top = otsKey(Layers - 1, digests[i].digestIndex())
      if top.leaf < (1'u32 shl keptHeight):
        return Opt.some((r: r0.plus(tried + uint64 i), digest: digests[i]))
    tried += uint64 count

  Opt.none(tuple[r: Digest, digest: MessageDigest])

func startSignature(
    signature: var LeanSphincsSignature,
    signingKey: LeanSphincsSigningKey,
    message: array[LeanSphincsMessageSize, byte],
): Opt[tuple[idx: uint64, leaves: array[ForsTrees, int]]] =
  ## R, written into the signature, and what the message digest picks.
  ## Deterministic: R0 hashes SK.prf, P and the message.
  template sk(): untyped =
    signingKey.sk

  let
    r0 = randomizerBase(sk.skPrf, sk.pkSeed, message)
    input = digestInput(sk.pkSeed, signingKey.root, message)
    found = findRandomizer(input, r0, signingKey.keptHeight).valueOr:
      return Opt.none(tuple[idx: uint64, leaves: array[ForsTrees, int]])
  signature.raw.writeDigest(0, found.r)

  Opt.some((idx: found.digest.digestIndex(), leaves: found.digest.digestLeaves()))

func writePath(
    signature: var LeanSphincsSignature, layer: int, nodes: TreeNodes, leaf: uint32
) =
  ## The authentication path of `leaf` in `nodes`, a tree below the top one
  let at = pathOffset(layer)
  signature.raw.toOpenArray(at, at + LowerHeight * N - 1).copyPath(
    nodes, LowerHeight, int leaf
  )

func writeTopPath(
    signature: var LeanSphincsSignature, signingKey: LeanSphincsSigningKey, leaf: uint32
) =
  ## The top layer's path: b nodes of the kept part, then the surrogates
  let
    at = pathOffset(Layers - 1)
    b = signingKey.keptHeight
  signature.raw.toOpenArray(at, at + b * N - 1).copyPath(signingKey.kept, b, int leaf)
  for j in 0 ..< TopHeight - b:
    signature.raw.writeDigest(at + (b + j) * N, signingKey.surrogates[j])

# Public API
# ------------------------------------------------------------

func clear*(signingKey: var LeanSphincsSigningKey) =
  ## Zero the signing key's secrets, S, SK.prf and P, and free its nodes.
  ## It signs nothing more until prepared again.
  ## Only while no thread signs with it: they would read freed memory.
  signingKey.sk.wipe()
  signingKey.reset()

func startInit(signingKey: var LeanSphincsSigningKey, secretKey: LeanSphincsSecretKey) =
  ## `init`'s first step, and `initParallel`'s: a clean key, the expanded key,
  ## and room for the kept part.
  ## Clearing first: a key prepared before keeps nothing of its old one,
  ## e.g. an automated key, the surrogates of a standard one.
  let b = secretKey.profile.keptHeight
  signingKey.clear()
  signingKey.sk.expand(secretKey)
  signingKey.keptHeight = b
  signingKey.kept = newSeqUninit[Digest](2 shl b)

func init*(signingKey: var LeanSphincsSigningKey, secretKey: LeanSphincsSecretKey) =
  ## Prepare a secret key for signing: as costly as `keyGen`.
  ## A key prepared before is cleared first.
  signingKey.startInit(secretKey)
  signingKey.kept.buildTree(signingKey.sk, Layers - 1, 0, signingKey.keptHeight)
  signingKey.finishTop()

func publicKey*(
    publicKey: var LeanSphincsPublicKey, signingKey: LeanSphincsSigningKey
) =
  ## P | root, of a prepared signing key
  publicKey.raw.writeDigest(0, signingKey.sk.pkSeed)
  publicKey.raw.writeDigest(N, signingKey.root)

func keyGen*(publicKey: var LeanSphincsPublicKey, secretKey: LeanSphincsSecretKey) =
  ## The public key of a secret key: builds the top tree's kept part.
  var signingKey: LeanSphincsSigningKey
  signingKey.init(secretKey)
  publicKey.publicKey(signingKey)

  signingKey.clear()

func sign*(
    signature: var LeanSphincsSignature,
    signingKey: LeanSphincsSigningKey,
    message: array[LeanSphincsMessageSize, byte],
): bool =
  ## Sign a 40-byte message.
  ## - Deterministic: the same key and message give the same signature.
  ## - Its time reveals R0, roughly: harmless, see the facade's "Timing".
  ## - Builds the FORS instance and the two trees below the top one,
  ##   with about 130 KiB of stack.
  ## - False if the signing key is not prepared, or cleared.
  ## - Else false only if a search of the signer finds nothing in 2^32 tries:
  ##   negligible. The signature is then incomplete.
  template sk(): untyped =
    signingKey.sk

  if not signingKey.prepared():
    return false

  let (idx, leaves) = signature.startSignature(signingKey, message).valueOr:
    return false
  var
    toSign =
      # the FORS key, then each layer's root: what the next layer signs
      forsSign(signature.raw.toOpenArray(ForsStart, ForsEnd - 1), sk, idx, leaves)
    nodes {.noinit.}: TreeNodes
  for layer in 0 ..< Layers:
    let
      key = otsKey(layer, idx)
      chains = chainsOffset(layer)
      counter = wotsSign(
        signature.raw.toOpenArray(chains, chains + V * N - 1), sk, key, toSign
      ).valueOr:
        return false
    signature.raw.writeBE(layerOffset(layer), counter)

    if layer == Layers - 1:
      signature.writeTopPath(signingKey, key.leaf)
    else:
      nodes.buildTree(sk, layer, key.tree, LowerHeight)
      signature.writePath(layer, nodes, key.leaf)
      toSign = nodes.root(LowerHeight)

  true

func sign*(
    signature: var LeanSphincsSignature,
    secretKey: LeanSphincsSecretKey,
    message: array[LeanSphincsMessageSize, byte],
): bool =
  ## Sign from the secret key alone: builds the top tree's kept part first,
  ## most of the time. To sign several messages, use a `LeanSphincsSigningKey`.
  var signingKey: LeanSphincsSigningKey
  signingKey.init(secretKey)
  let signed = signature.sign(signingKey, message)

  signingKey.clear()
  signed

func verifyRaw*(publicKey, message, signature: openArray[byte]): bool =
  ## Verify raw bytes, e.g. slices of a precompile's input, without copies.
  ## - False if a length is wrong: 40, 40 and 6772 bytes, as the spec says.
  ## - Of any profile. Variable-time: everything it computes is public.

  # Checks are off in this module: these keep every read in bounds
  if publicKey.len != LeanSphincsPublicKeySize or
      message.len != LeanSphincsMessageSize or
      signature.len != LeanSphincsSignatureSize:
    return false

  let
    pkSeed = publicKey.readDigest(0)
    pkRoot = publicKey.readDigest(N)
    r = signature.readDigest(0)
  var input = digestInput(pkSeed, pkRoot, message).withRandomizer(r)
  let
    digest = input.digestOf()
    idx = digest.digestIndex()
    leaves = digest.digestLeaves()

  var recovered =
    # the FORS key, then each layer's root
    forsRecover(pkSeed, idx, leaves, signature.toOpenArray(ForsStart, ForsEnd - 1))

  for layer in 0 ..< Layers:
    let
      key = otsKey(layer, idx)
      at = layerOffset(layer)
      chains = chainsOffset(layer)
      leaf = wotsLeaf(
        pkSeed,
        key,
        recovered,
        uint32.fromBytesBE(signature.toOpenArray(at, at + CounterLen - 1)),
        signature.toOpenArray(chains, chains + V * N - 1),
      ).valueOr:
        return false
      path = pathOffset(layer)
    recovered = treeFold(
      pkSeed,
      key,
      leaf,
      signature.toOpenArray(path, path + LayerHeights[layer] * N - 1),
    )

  recovered == pkRoot

func verify*(
    publicKey: LeanSphincsPublicKey,
    message: array[LeanSphincsMessageSize, byte],
    signature: LeanSphincsSignature,
): bool =
  ## Verify a signature of a 40-byte message, of any profile.
  ## Variable-time: everything it computes is public.
  verifyRaw(publicKey.raw, message, signature.raw)

{.pop.}
