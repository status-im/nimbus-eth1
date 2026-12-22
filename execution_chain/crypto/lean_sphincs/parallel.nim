# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## leanSPHINCS on a taskpool: the keys and signatures of `sphincs`, sooner.
##
## What can run in parallel:
## - Tree leaves are independent: a one-time public key is 613 permutations,
##   and 99.8% of a tree's.
## - The trees a signature opens depend only on the message digest.
## - A FORS tree's secrets are one SHAKE256 read, so they come first:
##   up to four trees per task, side by side. A short step: ~3% of the work.
## - Then the FORS trees and the bottom and middle trees are built together,
##   in subtrees: one step, so no thread waits on another's trees.
## - The 3 counter searches (~2 000 tries each) run in chunks, in parallel.
##   They still keep the least admissible counter: same signature as `sign`.
## - Then the 3 one-time signatures' chains, one task each.
##
## Every task writes through pointers into memory the caller keeps alive.
## The caller syncs every task it spawned before returning.
## The randomizer's search (~1 000 permutations) and verification (920)
## are too small to split.

{.push raises: [], gcsafe, checks: off.} # checks: off, see `primitives`

import
  std/[atomics, importutils],
  results,
  taskpools,
  ./[helpers, primitives]

# `sphincs`' private steps, and the signing key's fields
import
  ./sphincs {.all.}
  
privateAccess(LeanSphincsSigningKey)

const
  MinSubtreeHeight = 3
    # A tree goes by subtrees, one task each: their leaves and the levels up to
    # their roots. At least 8 leaves (~4 900 permutations)...
  MaxTaskBits = 11 # ...and at most 2^11 = 2048 tasks
  ForsSubtreeHeight = 7
    # FORS trees go by subtrees of 128 leaves: 255 permutations per task.
    # Only each tree's top 7 nodes are left for after.
  SearchChunk = 64 # counters a search task takes at once

static:
  doAssert (1 shl MinSubtreeHeight) mod Width == 0
  doAssert (1 shl ForsSubtreeHeight) mod Width == 0
  doAssert LowerHeight >= MinSubtreeHeight

func subtreeHeight(height: int): int =
  max(MinSubtreeHeight, height - MaxTaskBits)

# Tasks
# ------------------------------------------------------------
#
# Every task returns a dummy `true`: `sync` needs a value to wait on.

proc syncTasks(futs: var seq[Flowvar[bool]]) =
  for f in futs.mitems():
    discard sync(f)
  futs.setLen(0)

proc subtreeTask(
    nodes: ptr UncheckedArray[Digest],
    len: int,
    sk: ptr ExpandedKey,
    layer: int,
    tree: uint64,
    height, first: int,
): bool {.nimcall.} =
  ## The subtree of a tree of height `height` from leaf `first`
  let
    sub = subtreeHeight(height)
    numLeaves = 1 shl sub
  nodes.toOpenArray(0, len - 1).treeLeaves(sk[], layer, tree, first, first + numLeaves)
  nodes.toOpenArray(0, len - 1).treeLevels(
    sk.pkSeed, treeAdrs(layer, tree), height, 1, sub, first, numLeaves
  )
  true

proc spawnTree(
    tp: Taskpool,
    futs: var seq[Flowvar[bool]],
    nodes: var openArray[Digest],
    sk: ptr ExpandedKey,
    layer: int,
    tree: uint64,
    height: int,
) =
  ## The subtrees of a tree, a task each.
  ## Compute its upper levels after syncing, with `upperLevels`.
  let base = cast[ptr UncheckedArray[Digest]](nodes[0].addr)
  for first in countup(0, (1 shl height) - 1, 1 shl subtreeHeight(height)):
    futs.add tp.spawn subtreeTask(base, nodes.len, sk, layer, tree, height, first)

func upperLevels(
    nodes: var openArray[Digest], pkSeed: Digest, layer: int, tree: uint64, height: int
) =
  ## A tree's levels above its subtrees, the root last
  let base = treeAdrs(layer, tree)
  nodes.treeLevels(
    pkSeed, base, height, subtreeHeight(height) + 1, height, 0, 1 shl height
  )

proc forsSecretsTask(
    secrets: ptr UncheckedArray[ForsSecrets],
    sk: ptr ExpandedKey,
    idx: uint64,
    first, count: int,
): bool {.nimcall.} =
  ## The secrets of FORS trees `first ..< first + count`: at most `Width`
  secrets.toOpenArray(first, first + count - 1).forsSecrets(sk[], idx, first)
  true

proc forsSubtreeTask(
    trees: ptr UncheckedArray[ForsNodes],
    secrets: ptr UncheckedArray[ForsSecrets],
    pkSeed: ptr Digest,
    idx: uint64,
    c, firstLeaf: int,
): bool {.nimcall.} =
  ## FORS tree `c`'s subtree from leaf `firstLeaf`
  const NumLeaves = 1 shl ForsSubtreeHeight
  let base = forsAdrs(idx, ForsTree)
  trees[c].forsLeaves(pkSeed[], idx, c, secrets[c], firstLeaf, firstLeaf + NumLeaves)
  trees[c].treeLevels(
    pkSeed[], base, ForsHeight, 1, ForsSubtreeHeight, firstLeaf, NumLeaves, c
  )
  true

proc counterSearchTask(
    encoder: ptr State, next, least: ptr Atomic[int64]
): bool {.nimcall.} =
  ## Search chunks of counters, taken in increasing order from `next`.
  ## - Stop once a chunk would start past `least`, the least counter found.
  ## - The chunk holding the least admissible counter L is always searched,
  ##   and nothing below L is admissible: the least found is L, as in `sign`.
  const NumChunks = int64(Attempts div SearchChunk)

  while true:
    let k = next[].fetchAdd(1, moRelaxed)
    if k >= NumChunks or k * SearchChunk > least[].load(moRelaxed):
      break
    let
      first = uint32(k * SearchChunk)
      found = wotsSearch(encoder[], first, first + SearchChunk - 1)
    if found.isSome():
      # Keep the least: a task with an earlier chunk may still find a smaller one
      let c = int64(found.get())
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
    value: ptr Digest,
): bool {.nimcall.} =
  chains.toOpenArray(0, V * N - 1).wotsChains(sk[], otsKey(layer, idx), value[])
  true

# Public API
# ------------------------------------------------------------

proc initParallel*(
    tp: Taskpool, signingKey: var LeanSphincsSigningKey, secretKey: LeanSphincsSecretKey
) =
  ## `init`, with the top tree's kept part built on the taskpool
  signingKey.startInit(secretKey)
  let b = signingKey.keptHeight

  var futs: seq[Flowvar[bool]]
  tp.spawnTree(futs, signingKey.kept, signingKey.sk.addr, Layers - 1, 0, b)
  syncTasks(futs)

  signingKey.kept.upperLevels(signingKey.sk.pkSeed, Layers - 1, 0, b)
  signingKey.finishTop()

proc keyGenParallel*(
    tp: Taskpool, publicKey: var LeanSphincsPublicKey, secretKey: LeanSphincsSecretKey
) =
  ## `keyGen`, with the top tree's kept part built on the taskpool
  var signingKey: LeanSphincsSigningKey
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
  ## Its time reveals R0, roughly, as `sign`'s does.
  if not signingKey.prepared():
    return false

  let
    sk = signingKey.sk.addr
    raw = cast[ptr UncheckedArray[byte]](signature.raw.addr)
    (idx, leaves) = signature.startSignature(signingKey, message).valueOr:
      return false

  # 1. The FORS secrets
  var
    futs: seq[Flowvar[bool]]
    trees {.noinit.}: array[Layers - 1, TreeNodes]
    forsSecrets = newSeqUninit[ForsSecrets](ForsTrees) # 340 KiB: on the heap
    forsTrees = newSeqUninit[ForsNodes](ForsTrees) # 680 KiB
  let
    secretsPtr = cast[ptr UncheckedArray[ForsSecrets]](forsSecrets[0].addr)
    forsPtr = cast[ptr UncheckedArray[ForsNodes]](forsTrees[0].addr)
  for first in countup(0, ForsTrees - 1, Width):
    futs.add tp.spawn forsSecretsTask(
      secretsPtr, sk, idx, first, min(Width, ForsTrees - first)
    )
  syncTasks(futs)

  # 2. Every tree's subtrees: the trees below the top one first, the largest tasks
  for layer in 0 ..< Layers - 1:
    tp.spawnTree(futs, trees[layer], sk, layer, otsKey(layer, idx).tree, LowerHeight)
  for c in 0 ..< ForsTrees:
    for firstLeaf in countup(0, ForsLeaves - 1, 1 shl ForsSubtreeHeight):
      futs.add tp.spawn forsSubtreeTask(
        forsPtr, secretsPtr, sk.pkSeed.addr, idx, c, firstLeaf
      )
  syncTasks(futs)

  for layer in 0 ..< Layers - 1:
    trees[layer].upperLevels(sk.pkSeed, layer, otsKey(layer, idx).tree, LowerHeight)

  # 3. The FORS trees' tops, openings and roots: 7 nodes each
  const FirstTopLevel = ForsSubtreeHeight + 1
  let forsBase = forsAdrs(idx, ForsTree)
  var roots {.noinit.}: array[ForsTrees, Digest]
  for c in 0 ..< ForsTrees:
    let at = ForsStart + c * ForsOpeningSize
    forsTrees[c].treeLevels(
      sk.pkSeed, forsBase, ForsHeight, FirstTopLevel, ForsHeight, 0, ForsLeaves, c
    )
    signature.raw.toOpenArray(at, at + ForsOpeningSize - 1).forsOpen(
      forsTrees[c], forsSecrets[c][leaves[c]], leaves[c]
    )
    roots[c] = forsTrees[c].root(ForsHeight)
  for secrets in forsSecrets.mitems:
    secrets.wipe()

  # 4. The counters: each one-time signature signs the root below it
  var encoders {.noinit.}: array[Layers, State]
  encoders[0] = encoder(sk.pkSeed, otsKey(0, idx), forsKey(sk.pkSeed, idx, roots))
  for layer in 1 ..< Layers:
    let below = trees[layer - 1].root(LowerHeight)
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

  # 5. The chains, one task per layer
  var values {.noinit.}: array[Layers, Digest]
  for layer in 0 ..< Layers:
    let c = least[layer].load(moRelaxed)
    if c == NotFound:
      return false
    signature.raw.writeBE(layerOffset(layer), uint32 c)
    values[layer] = encode(encoders[layer], uint32 c)
  for layer in 0 ..< Layers:
    let chains = cast[ptr UncheckedArray[byte]](raw[chainsOffset(layer)].addr)
    futs.add tp.spawn chainsTask(chains, sk, idx, layer, values[layer].addr)
  syncTasks(futs)

  # 6. The paths
  for layer in 0 ..< Layers - 1:
    signature.writePath(layer, trees[layer], otsKey(layer, idx).leaf)
  signature.writeTopPath(signingKey, otsKey(Layers - 1, idx).leaf)

  true

proc signParallel*(
    tp: Taskpool,
    signature: var LeanSphincsSignature,
    secretKey: LeanSphincsSecretKey,
    message: array[LeanSphincsMessageSize, byte],
): bool =
  ## `sign` from the secret key alone, on the taskpool.
  ## To sign several messages, use a `LeanSphincsSigningKey`.
  var signingKey: LeanSphincsSigningKey
  tp.initParallel(signingKey, secretKey)
  let signed = tp.signParallel(signature, signingKey, message)

  signingKey.clear()
  signed

{.pop.}
