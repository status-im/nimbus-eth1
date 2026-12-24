# nimbus-eth1
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

{.push raises: [].}

import
  eth/common/[accounts_rlp, base_rlp, hashes_rlp], eth/trie/nodekeys_rlp, ./aristo_desc

export accounts_rlp, base_rlp, hashes_rlp, nodekeys_rlp

# ------------------------------------------------------------------------------
# RLP encoding for MPT nodes
# ------------------------------------------------------------------------------

type AccountEncoder = object
  # Localised helper for encoding an acocunt without creating an eth.common.Account
  # instance
  acc: ptr AristoAccount
  sto: Hash32

template isRlpObject*(_: type AccountEncoder): bool = true

template appendFields*(w: var RlpBufWriter, v: AccountEncoder) =
  mixin append
  w.append(v.acc[].nonce)
  w.append(v.acc[].balance)
  w.append(v.sto)
  w.append(v.acc[].codeHash)

template appendBranch(w: var RlpBufWriter, vtx: BranchRef, subKeyForN: untyped) =
  mixin append
  w.withListLen(ww):
    for (n {.inject.}, subvid {.inject.}) in vtx.allPairs():
      ww.append(subKeyForN)
    ww.append EmptyBlob

template toEncoder(aa: AristoAccount, storageKey: NodeKey): AccountEncoder =
  AccountEncoder(acc: addr aa, sto: storageKey.to(Hash32))

func encodeLeaf*(
    _: type NodeKey, pfx: NibblesBuf, acc: AristoAccount, storageKey: NodeKey
): NodeKey =
  let
    pfx = pfx.toHexPrefix(isLeaf = true)
    account = acc.toEncoder(storageKey)
  RlpBuf.withNodeKey(ww):
    ww.appendLeaf(pfx.data(), account)

func encodeLeaf*(_: type NodeKey, pfx: NibblesBuf, stoData: UInt256): NodeKey =
  let pfx = pfx.toHexPrefix(isLeaf = true)

  RlpBuf.withNodeKey(ww):
    ww.appendLeaf(pfx.data(), stoData)

template encodeBranch*(_: type NodeKey, vtx: BranchRef, subKeyForN: untyped): NodeKey =
  RlpBuf.withNodeKey(ww):
    ww.appendBranch(vtx, subKeyForN)

func encodeExt*(_: type NodeKey, pfx: NibblesBuf, branchKey: NodeKey): NodeKey =
  let pfx = pfx.toHexPrefix(isLeaf = false)

  RlpBuf.withNodeKey(ww):
    ww.appendExt(pfx.data(), branchKey)

template withSeq(
    _: type RlpBuf, res: var seq[byte], ww: untyped{nkIdent}, body: untyped
) =
  mixin append
  RlpBuf.withBook(RlpBuf, book, lenW):
    lenW.apply(ww, body)
    res.setLenUninit(lenW.buf.len)

    RlpBuf.withPreallocated(book, res, w):
      w.apply(ww, body)

func encodeLeaf*(
    _: type RlpBuf, pfx: NibblesBuf, acc: AristoAccount, storageKey: NodeKey
): seq[byte] =
  let
    account = acc.toEncoder(storageKey)
    pfx = pfx.toHexPrefix(isLeaf = true)

  RlpBuf.withSeq(result, ww):
    ww.appendLeaf(pfx.data(), account)

func encodeLeaf*(_: type RlpBuf, pfx: NibblesBuf, stoData: UInt256): seq[byte] =
  let pfx = pfx.toHexPrefix(isLeaf = true)

  RlpBuf.withSeq(result, ww):
    ww.appendLeaf(pfx.data(), stoData)

func encodeBranch*(
    _: type RlpBuf, vtx: BranchRef, keys: array[16, NodeKey]
): seq[byte] =
  RlpBuf.withSeq(result, ww):
    ww.appendBranch(vtx, keys[n])

func encodeExt*(_: type RlpBuf, pfx: NibblesBuf, branchKey: NodeKey): seq[byte] =
  let pfx = pfx.toHexPrefix(isLeaf = false)

  RlpBuf.withSeq(result, ww):
    ww.appendExt(pfx.data(), branchKey)

# ------------------------------------------------------------------------------
# Public RLP transcoder mixins
# ------------------------------------------------------------------------------

func to*(node: NodeRef, T: type array[2, seq[byte]]): T =
  ## Convert the argument pait `w` to a single or a double item list item of
  ## `<rlp-encoded-node>` type entries. Only in case of a combined extension
  ## and branch vertex argument, there will be a double item list result.
  ##
  case node.vtx.vType
  of BoundaryNode:
    let ev = BoundaryNodeRef(node.vtx)
    [RlpBuf.encodeExt(ev.pfx, ev.childKey), @[]]
  of Branches:
    let brData = RlpBuf.encodeBranch(BranchRef(node.vtx), node.key)
    if node.vtx.vType == ExtBranch:
      let brKey = brData.digestTo(NodeKey).value
      [RlpBuf.encodeExt(ExtBranchRef(node.vtx).pfx, brKey), brData]
    else:
      [brData, @[]]
  of AccLeaf:
    let vtx = AccLeafRef(node.vtx)
    [RlpBuf.encodeLeaf(vtx.pfx, vtx.account, node.key[0]), @[]]
  of StoLeaf:
    let vtx = StoLeafRef(node.vtx)
    [RlpBuf.encodeLeaf(vtx.pfx, vtx.stoData), @[]]

func digestTo*(node: NodeRef, T: type NodeKey): T =
  ## Convert the argument `node` to the corresponding Merkle hash key. Note
  ## that a `Dummy` node is encoded as as a `Leaf`.
  ##
  case node.vtx.vType
  of BoundaryNode:
    let ev = BoundaryNodeRef(node.vtx)
    NodeKey.encodeExt(ev.pfx, ev.childKey)
  of Branches:
    let brKey = NodeKey.encodeBranch(BranchRef(node.vtx), node.key[n])
    if node.vtx.vType == ExtBranch:
      NodeKey.encodeExt(ExtBranchRef(node.vtx).pfx, brKey)
    else:
      brKey
  of AccLeaf:
    let vtx = AccLeafRef(node.vtx)
    NodeKey.encodeLeaf(vtx.pfx, vtx.account, node.key[0])
  of StoLeaf:
    let vtx = StoLeafRef(node.vtx)
    NodeKey.encodeLeaf(vtx.pfx, vtx.stoData)

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
