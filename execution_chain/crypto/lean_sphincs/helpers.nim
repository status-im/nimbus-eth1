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
## - compressed addresses, and those of one-time keys and FORS trees
## - what a message digest picks
## - a signed value's digits
## - tree nodes: levels, roots, authentication paths

{.push raises: [], gcsafe, checks: off.} # checks: off, see `primitives`

import
  ./primitives

# Signature layout
# ------------------------------------------------------------
#
# R | 17 FORS openings | 3 layers, bottom first
# - FORS opening: secret | 10 path nodes
# - layer: counter BE_32(c) | 40 chain values | h path nodes
# - the top layer's path: b kept nodes, then 20 - b surrogates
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
#
# layer (byte 0) | tree (1 .. 8) | type (9) | three words (10, 14, 18)

func initAdrs*(layer: int, tree: uint64): Adrs =
  ## Tree `tree` of layer `layer`, type CHAIN (0)
  var adrs: Adrs
  adrs.raw[0] = byte(layer)
  adrs.raw.writeBE(1, tree)

  adrs

func withWord(a: Adrs, at: int, w: uint32): Adrs =
  var adrs = a
  adrs.raw.writeBE(at, w)
  adrs

func withType*(a: Adrs, t: AdrsType): Adrs =
  ## `setTypeAndClear`: type `t`, the three words zero
  var adrs = a
  adrs.raw[9] = byte(t)
  for i in 10 ..< AdrsLen:
    adrs.raw[i] = 0

  adrs

func withKeyPair*(a: Adrs, i: uint32): Adrs =
  a.withWord(10, i)
func withChain*(a: Adrs, i: uint32): Adrs =
  a.withWord(14, i)
func withTreeHeight*(a: Adrs, z: uint32): Adrs =
  a.withWord(14, z)
func withHash*(a: Adrs, j: uint32): Adrs =
  a.withWord(18, j)
func withTreeIndex*(a: Adrs, j: uint32): Adrs =
  a.withWord(18, j)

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

func adrs*(key: OtsKey, t: AdrsType): Adrs =
  ## The key's address of type `t`: its tree's, with its leaf as the key pair
  initAdrs(key.layer, key.tree).withType(t).withKeyPair(key.leaf)

func treeAdrs*(layer: int, tree: uint64): Adrs =
  ## The nodes of a hypertree tree: type TREE, key pair 0
  initAdrs(layer, tree).withType(Tree)

func forsAdrs*(idx: uint64, t: AdrsType): Adrs =
  ## FORS instance `idx`'s address of type `t`:
  ## the bottom key's tree, with its leaf as the key pair
  otsKey(0, idx).adrs(t)

func forsNodeAdrs*(base: Adrs, c, z, j: int): Adrs =
  ## Node `j` at height `z` of tree `c`. Tree indices count across the trees.
  base.withTreeHeight(uint32 z).withTreeIndex(uint32((c shl (ForsHeight - z)) + j))

# The message digest
# ------------------------------------------------------------
#
# What a message digest picks (FIPS 205 Algorithm 19), from its first 27 bytes:
# - one leaf per FORS tree: `a` bits each, most significant first.
#   170 bits: the last 6 bits of their 22 bytes are unused.
# - the index: the bottom layer's tree, then its leaf,
#   big-endian integers cut to their bits

func digestIndex*(digest: MessageDigest): uint64 =
  var tree = 0'u64
  for i in MdBytes ..< MdBytes + TreeIndexBytes:
    tree = (tree shl 8) or uint64(digest[i])
  tree = tree and ((1'u64 shl (H - LayerHeights[0])) - 1)

  var leaf = 0'u64
  for i in MdBytes + TreeIndexBytes ..< MdBytes + TreeIndexBytes + LeafIndexBytes:
    leaf = (leaf shl 8) or uint64(digest[i])
  leaf = leaf and ((1'u64 shl LayerHeights[0]) - 1)

  (tree shl LayerHeights[0]) or leaf

func digestLeaves*(digest: MessageDigest): array[ForsTrees, int] =
  var leaves: array[ForsTrees, int]
  for c in 0 ..< ForsTrees:
    for j in 0 ..< ForsHeight:
      let p = ForsHeight * c + j
      leaves[c] = (leaves[c] shl 1) or int((digest[p div 8] shr (7 - p mod 8)) and 1)

  leaves

# Digits
# ------------------------------------------------------------
#
# A one-time key signs the first 40 hexadecimal digits of a Keccak-256 digest:
# its first n bytes, the high half of each byte first.

static:
  doAssert 2 * N == V

func digitSum*(value: Digest): int =
  var sum = 0
  for b in value:
    sum += int(b shr 4) + int(b and 15)

  sum

func digits*(value: Digest): array[V, int] =
  var d {.noinit.}: array[V, int]
  for i in 0 ..< V:
    d[i] = int((value[i div 2] shr (4 - 4 * (i mod 2))) and 15)

  d

# Tree nodes
# ------------------------------------------------------------
#
# A tree of height h fills 2^(h+1) - 1 nodes: its leaves first, then each
# level, the root last.

func levelStart*(height, z: int): int =
  ## Where level `z` starts
  (2 shl height) - (2 shl (height - z))

func root*(nodes: openArray[Digest], height: int): Digest =
  nodes[levelStart(height, height)]

func copyPath*(dst: var openArray[byte], nodes: openArray[Digest], height, leaf: int) =
  ## The authentication path of `leaf`, from the leaf up
  for z in 0 ..< height:
    dst.writeDigest(z * N, nodes[levelStart(height, z) + ((leaf shr z) xor 1)])

{.pop.}
