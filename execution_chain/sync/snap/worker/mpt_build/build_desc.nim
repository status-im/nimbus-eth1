# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  std/[tables, typetraits],
  pkg/eth/trie/nibbles,
  ../../../../db/aristo/[aristo_constants, aristo_desc/desc_identifiers],
  ../../../wire_protocol/snap/snap_types,
  ../extra_types

export
  EmptyBlob,
  VOID_NODE_KEY,
  desc_identifiers, # `NodeKey` and friends
  extra_types,
  snap_types

const
  EmptyPath* = NibblesBuf()

type
  NodeType* = enum
    Branch
    Leaf
    Stop

  NodeBaseRef* {.acyclic.} = ref object of RootRef
    ## Base node object for building a temporary, partial hexary MPT.
    kind*: NodeType                                 ## sub-type (see below)
    selfKey*: NodeKey                               ## owned node key

  BranchNodeRef* {.acyclic.} = ref object of NodeBaseRef
    ## Branch and/or extension node.
    ##
    ## * Pure extension node
    ##   + `xtData`  == `rlp(extension-node-data)`
    ##   + `xtPfx` != `""`, set to path extension segment
    ##   + `selfKey` == `hash32(xtData)`
    ##   + `brData` is unset
    ##   + `brKey` is unset
    ##   + `brLinks[]` entry `0` is set, all others are `nil`
    ##
    ## * Pure branch node
    ##   + `xtData` is unset
    ##   + `xtPfx` is nunset
    ##   + `brData` == `rlp(branch-node-data)`
    ##   + `brKey` is unset
    ##   + `selfKey` == `hash32(brData)`
    ##   + `brLinks[]` has at least two non-`nil` entries
    ##
    ## * Combined branch and extension node.
    ##   + `xtData`  == `rlp(extension-node-data)`
    ##   + `xtPfx`  != `""`, set to path extension segment
    ##   + `selfKey` == `hash32(xtData)`
    ##   + `brData` == `rlp(branch-node-data)`
    ##   + `brKey` == `hash32(brData)`
    ##   + `brLinks[]` has at least two non-`nil` entries
    ##
    xtPfx*: NibblesBuf                              ## portion of path segment
    xtData*: seq[byte]                              ## rlp encoded extension
    brKey*: NodeKey                                 ## if `xtPfx` is non-empty
    brLinks*: array[16,NodeBaseRef]                 ## down links
    brData*: seq[byte]                              ## rlp encoded branch node

  LeafNodeRef* = ref object of NodeBaseRef
    lfPfx*: NibblesBuf                              ## portion of path segment
    lfData*: seq[byte]                              ## rlp encoded leaf node
    lfPayload*: seq[byte]                           ## leaf data

  StopNodeRef* = ref object of NodeBaseRef
    path*: NibblesBuf                               ## partial path
    parent*: NodeBaseRef                            ## unique parent node
    inx*: byte                                      ## index (for branch parent)
    sub*: NodeBaseRef                               ## start of a sub-MPT

  NodeTrieRef* = ref object of RootRef
    root*: NodeBaseRef                              ## start of in-memory MPT
    stops*: Table[NodeKey,StopNodeRef]              ## sub-MPT to complete
    dangling*: seq[(NodeKey,StopNodeRef)]           ## dangling link keys
    leafs*: seq[(Hash32,LeafNodeRef)]               ## leaf pairs `(path,node)`
    atRightEnd*: bool                               ## no more right leafs

  KnPair* = tuple
    ## Key-node pair
    key: seq[byte]
    node: seq[byte]

  KpPair* = tuple
    ## Partial paths (<32 bytes) will be compact encoded per the Ethereum
    ## wire protocol, full paths will be plain binary encoded.
    key: seq[byte]
    path: seq[byte]

  KppTriple* = tuple
    ## Partial paths (<32 bytes) will be compact encoded per the Ethereum
    ## wire protocol, full paths will be plain binary encoded.
    key: seq[byte]
    path: Hash32
    payload: seq[byte]

  KkpTriple* = tuple
    ## Variant of `KppTripler`
    key1: seq[byte]
    key2: seq[byte]
    path: seq[byte]

# ------------------------------------------------------------------------------
# Public helpers
# ------------------------------------------------------------------------------

func append*(w: var RlpWriter, key: NodeKey) =
  ## Append a node key as an MPT node link: a hash key becomes its 33 byte
  ## RLP blob encoding, a short key its inline RLP encoding, and the void
  ## key an empty blob.
  w.appendRawBytes key.rlpData

template to*(h: StateRoot|StoreRoot|BlockHash; _: type NodeKey): NodeKey =
  ## Variant of `desc_identifiers.to()`
  h.Hash32.to(NodeKey)

func digestToOrPlain*(node: ProofNode, _: type NodeKey, root: NodeKey): Opt[NodeKey] =
  ## Variant of `desc_identifiers.digestTo()`
  ## It returns `err()` for a `node` shorter than 32 bytes that does not start
  ## with an RLP list header for its length.
  let key32 = node.distinctBase.keccak256.to(NodeKey)
  if 32 <= node.distinctBase.len or key32 == root:
    return ok(key32)
  NodeKey.fromBytes(node.distinctBase)

func digestToOrPlain*(node: openArray[byte], _: type NodeKey, root: NodeKey): NodeKey =
  ## Variant of `desc_identifiers.digestTo()`
  let key32 = node.keccak256.to(NodeKey)
  if 32 <= node.len or key32 == root:
    return key32
  NodeKey.fromBytes(node).value

func digestToOrPlain*(node: openArray[byte], _: type NodeKey): NodeKey =
  ## Variant of `desc_identifiers.digestTo()`
  if 32 <= node.len:
    let key32 = node.keccak256.to(NodeKey)
    return key32
  NodeKey.fromBytes(node).value

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
