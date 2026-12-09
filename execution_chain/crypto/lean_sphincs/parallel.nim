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
## - Tree leaves are independent: a one-time public key is 264 permutations,
##   and 99.6% of a hypertree tree's hashes.
## - The trees a signature opens depend only on the message digest:
##   the FORS trees and the bottom and middle trees are built together.
## - The 3 counter searches (~13 600 tries each) run in chunks, in parallel.
##   They still keep the least admissible counter: same signature as `sign`.
## - Then the 3 one-time signatures' chains, one task each.
##
## Every task writes through pointers into memory the caller keeps alive.
## The caller syncs every task it spawned before returning.
## Verification, 515 permutations, is too small to split.

{.push raises: [], gcsafe, checks: off.} # checks: off, see `primitives`

import std/[atomics, importutils], results, taskpools, ./[helpers, primitives]

# `sphincs`' private steps, and the signing key's fields
import ./sphincs {.all.}
privateAccess(LeanSphincsSigningKey)

const
  LeavesPerTask = 8 # one-time public keys per task: ~2100 permutations
  ForsSubtreeHeight = 6
    # FORS trees go by subtrees of 64 leaves: 191 permutations per task.
    # Only each tree's top 15 nodes are left for after.
  SearchChunk = 64 # counters a search task takes at once

static:
  doAssert LeavesPerTask mod Width == 0 and (1 shl ForsSubtreeHeight) mod Width == 0

# Tasks
# ------------------------------------------------------------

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
    codeword: ptr Digest,
): bool {.nimcall.} =
  chains.toOpenArray(0, V * N - 1).wotsChains(sk[], otsKey(layer, idx), codeword[])
  true

# Public API
# ------------------------------------------------------------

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
    (idx, leaves) = signature.startSignature(signingKey, message)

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
    signature.raw.writeBE(layerOffset(layer), uint32 c)
    codewords[layer] = encode(encoders[layer], uint32 c)
  for layer in 0 ..< Layers:
    let chains = cast[ptr UncheckedArray[byte]](raw[chainsOffset(layer)].addr)
    futs.add tp.spawn chainsTask(chains, sk, idx, layer, codewords[layer].addr)
  syncTasks(futs)

  # 5. The paths
  for layer in 0 ..< Layers - 1:
    signature.writePath(layer, trees[layer], otsKey(layer, idx).leaf)
  signature.writePath(Layers - 1, signingKey.top, otsKey(Layers - 1, idx).leaf)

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
