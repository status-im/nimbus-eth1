# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## leanSPHINCS's helpers: where things are, and what they are called.
## - the signature layout
## - FIPS 205 addresses, and those of one-time keys and FORS trees
## - what a message digest picks
## - a codeword's chunks
## - tree nodes: levels, roots, authentication paths

{.push raises: [], gcsafe, checks: off.} # checks: off, see `primitives`

import ./primitives

# Signature layout
# ------------------------------------------------------------
#
# R | 24 FORS openings | 3 layers, bottom first
# - FORS opening: secret | 10 path nodes
# - layer: counter BE_32(c) | 64 chain values | h path nodes
#
# Every offset comes from here and the constants of `primitives`:
# a layout change is a change there only.

func layerOffset*(layer: int): int =
  ## Where layer `layer` starts, with its counter.
  ## `layerOffset(Layers)` is the signature's size.
  var offset = ForsEnd
  for l in 0 ..< layer:
    offset += CounterLen + V * N + LayerHeights[l] * N

  offset

func chainsOffset*(layer: int): int =
  layerOffset(layer) + CounterLen

func pathOffset*(layer: int): int =
  chainsOffset(layer) + V * N

static:
  doAssert layerOffset(Layers) == LeanSphincsSignatureSize

# Addresses
# ------------------------------------------------------------

func initAdrs*(layer: int, tree: uint64): Adrs =
  ## Tree `tree` of layer `layer`, type WOTS_HASH (0)
  var adrs: Adrs
  adrs.raw.writeBE(0, uint32 layer)
  adrs.raw.writeBE(8, tree) # the last 8 of the tree's 12 bytes

  adrs

func withWord(a: Adrs, at: int, w: uint32): Adrs =
  var adrs = a
  adrs.raw.writeBE(at, w)
  adrs

func withType*(a: Adrs, t: uint32): Adrs =
  ## `setTypeAndClear`: type `t`, the last three words zero
  var adrs = a
  for i in 20 ..< AdrsLen:
    adrs.raw[i] = 0
  adrs.raw.writeBE(16, t)

  adrs

func withKeyPair*(a: Adrs, i: uint32): Adrs =
  a.withWord(20, i)
func withChain*(a: Adrs, i: uint32): Adrs =
  a.withWord(24, i)
func withTreeHeight*(a: Adrs, z: uint32): Adrs =
  a.withWord(24, z)
func withHash*(a: Adrs, j: uint32): Adrs =
  a.withWord(28, j)
func withTreeIndex*(a: Adrs, j: uint32): Adrs =
  a.withWord(28, j)

# One-time keys and FORS trees
# ------------------------------------------------------------

func otsKey*(layer: int, idx: uint64): OtsKey =
  ## The key of `layer` on the way up from bottom leaf `idx`:
  ## the bits below the layer dropped, the rest split into tree and leaf.
  var below = 0
  for l in 0 ..< layer:
    below += LayerHeights[l]

  let
    height = LayerHeights[layer]
    e = idx shr below

  OtsKey(layer: layer, tree: e shr height, leaf: uint32(e and ((1'u64 shl height) - 1)))

func adrs*(key: OtsKey, t: uint32): Adrs =
  ## The key's address of type `t`: its tree's, with its leaf as the key pair
  initAdrs(key.layer, key.tree).withType(t).withKeyPair(key.leaf)

func forsAdrs*(idx: uint64, t: uint32): Adrs =
  ## FORS instance `idx`'s address of type `t`:
  ## the bottom key's tree, with its leaf as the key pair
  otsKey(0, idx).adrs(t)

func forsNodeAdrs*(base: Adrs, c, z, j: int): Adrs =
  ## Node `j` at height `z` of tree `c`. Tree indices count across the trees.
  base.withTreeHeight(uint32 z).withTreeIndex(uint32((c shl (ForsHeight - z)) + j))

# The message digest
# ------------------------------------------------------------

func digestFields*(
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

# Codewords
# ------------------------------------------------------------

func chunkSum*(codeword: Digest): int =
  ## The sum of the codeword's 2-bit chunks, four per byte
  var sum = 0
  for b in codeword:
    sum += int(b shr 6) + int((b shr 4) and 3) + int((b shr 2) and 3) + int(b and 3)

  sum

func chunks*(codeword: Digest): array[V, int] =
  ## `base_2b(codeword, w, v)` (FIPS 205 Algorithm 4): most significant first
  var c {.noinit.}: array[V, int]
  for i in 0 ..< V:
    c[i] = int((codeword[i div 4] shr (6 - 2 * (i mod 4))) and 3)

  c

# Tree nodes
# ------------------------------------------------------------

func levelStart*(height, z: int): int =
  ## Where level `z` starts in `TreeNodes`, for a tree of height `height`:
  ## the 2^height leaves first, then each level, the root last.
  (2 shl height) - (2 shl (height - z))

func root*(nodes: TreeNodes, height: int): Digest =
  nodes[levelStart(height, height)]

func copyPath*(dst: var openArray[byte], nodes: TreeNodes, height, leaf: int) =
  ## The authentication path of `leaf`, from the leaf up
  for z in 0 ..< height:
    dst.writeDigest(z * N, nodes[levelStart(height, z) + ((leaf shr z) xor 1)])

{.pop.}
