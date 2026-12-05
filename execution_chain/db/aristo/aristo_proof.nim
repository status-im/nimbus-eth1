# nimbus-eth1
# Copyright (c) 2024-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

## Aristo DB -- Create and verify MPT proofs
## ===========================================================
##

{.push raises: [].}

import
  std/[tables, sets, sequtils],
  eth/common/[hashes, accounts_rlp],
  results,
  ./[aristo_desc, aristo_fetch, aristo_get, aristo_serialise, aristo_utils, aristo_vid, aristo_layers]

const
  ChainRlpNodesNoEntry* = {
    PartChnLeafPathMismatch, PartChnExtPfxMismatch, PartChnBranchVoidEdge}
    ## Partial path errors that can be used to proof that a path does
    ## not exists.

  TrackRlpNodesNoEntry* = {PartTrkLinkExpected, PartTrkLeafPfxMismatch}
    ## This is the opposite of `ChainRlpNodesNoEntry` when verifying that a
    ## node does not exist.

type
  NodesCache = Table[RootedVertexID, array[2, seq[byte]]]
    ## Caches up to two rlp encoded trie nodes in each value

proc chainRlpNodes(
    db: AristoTxRef,
    rvid: RootedVertexID,
    path: NibblesBuf,
    chain: var seq[seq[byte]],
    nodesCache: var NodesCache): Result[void, AristoError] =
  ## Inspired by the `getBranchAux()` function from `hexary.nim`
  let (vtx, _) = ?db.getVtxRc(rvid)

  var rlpNodes: array[2, seq[byte]]
  nodesCache.withValue(rvid, value):
    rlpNodes = value[]
  do:
    let node = vtx.toNode(rvid.root, db).valueOr:
      return err(PartChnNodeConvError)
    rlpNodes = node.to(array[2, seq[byte]])
    nodesCache[rvid] = rlpNodes

  # Follow up child node
  case vtx.vType:
  of BoundaryNode:
    # Proof generation is only called on full nodes; BoundaryNode (stateless
    # boundary) must never appear here.
    raiseAssert "BoundaryNode in proof generation"

  of Leaves:
    chain.add(rlpNodes[0])
    if path != vtx.pfx:
      err(PartChnLeafPathMismatch)
    else:
      ok()

  of Branches:
    let vtx = BranchRef(vtx)
    let nChewOff = sharedPrefixLen(vtx.pfx, path)

    # Extension node always added
    chain.add(rlpNodes[0])
    # Branch node added only when path enters the branch (prefix fully matches).
    # For diverging paths the extension alone proves non-membership so the
    # branch is omitted
    if rlpNodes[1].len() > 0 and nChewOff == vtx.pfx.len:
      chain.add(rlpNodes[1])

    if nChewOff != vtx.pfx.len:
      return err(PartChnExtPfxMismatch)

    if path.len == nChewOff:
      return err(PartChnBranchPathExhausted)

    let
      nibble = path[nChewOff]
      rest = path.slice(nChewOff+1)
    if not vtx.bVid(nibble).isValid:
      return err(PartChnBranchVoidEdge)
    # Recursion!
    db.chainRlpNodes((rvid.root,vtx.bVid(nibble)), rest, chain, nodesCache)

proc makeProof(
    db: AristoTxRef;
    root: VertexID;
    path: NibblesBuf;
    nodesCache: var NodesCache;
    chain: var seq[seq[byte]];
      ): Result[bool, AristoError] =
  ## This function returns a chain of rlp-encoded nodes along the argument
  ## path `(root,path)` followed by a `true` value if the `path` argument
  ## exists in the database. If the argument `path` is not on the database,
  ## a partial path will be returned follwed by a `false` value.
  ##
  ## Errors will only be returned for invalid paths.
  ##
  let rc = db.chainRlpNodes((root,root), path, chain, nodesCache)
  if rc.isOk:
    ok(true)
  elif rc.error in ChainRlpNodesNoEntry:
    ok(false)
  else:
    err(rc.error)

proc makeAccountProof*(
    db: AristoTxRef;
    accPath: Hash32;
      ): Result[(seq[seq[byte]], bool), AristoError] =
  var
    nodesCache: NodesCache
    proof: seq[seq[byte]]
  let exists = ?db.makeProof(STATE_ROOT_VID, accPath.to(NibblesBuf), nodesCache, proof)
  ok((proof, exists))

proc makeStorageProof*(
    db: AristoTxRef;
    accPath: Hash32;
    stoPath: Hash32;
      ): Result[(seq[seq[byte]], bool), AristoError] =
  ## Note that the function returns an error unless
  ## the argument `accPath` is valid.
  let vid = ?db.fetchStorageID(accPath)

  if not vid.isValid():
    return ok((@[],false))

  var
    nodesCache: NodesCache
    proof: seq[seq[byte]]
  let exists = ?db.makeProof(vid, stoPath.to(NibblesBuf), nodesCache, proof)
  ok((proof, exists))

proc makeStorageProofs*(
    db: AristoTxRef;
    accPath: Hash32;
    stoPaths: openArray[Hash32];
      ): Result[seq[seq[seq[byte]]], AristoError] =
  ## Note that the function returns an error unless
  ## the argument `accPath` is valid.
  let vid = ?db.fetchStorageID(accPath)

  var proofs = newSeq[seq[seq[byte]]](stoPaths.len())

  if vid.isValid():
    var nodesCache: NodesCache
    for i, stoPath in stoPaths:
      discard
        ?db.makeProof(vid, stoPath.to(NibblesBuf), nodesCache, proofs[i])

  ok(proofs)

template inclHashed(proofNodes: var HashSet[seq[byte]], node: seq[byte]) =
  # Embedded (<32 byte) nodes are left out as in the spec, their parent holds
  # them. The root nodes of the account and storage tries are always larger.
  # TODO: Doing this in `chainRlpNodes` would also align eth_getProof with
  # other clients, but the chain-based verifier then needs to decode
  # embedded nodes from their parent.
  if node.len >= 32:
    proofNodes.incl(node)

proc makeStorageMultiProof(
    db: AristoTxRef;
    accPath: Hash32;
    stoPaths: openArray[Hash32];
    nodesCache: var NodesCache;
    multiProof: var HashSet[seq[byte]]
      ): Result[void, AristoError] =
  ## Note that the function returns an error unless
  ## the argument `accPath` is valid.
  let vid = ?db.fetchStorageID(accPath)

  if vid.isValid():
    for stoPath in stoPaths:
      var proof: seq[seq[byte]]
      discard ?db.makeProof(vid, stoPath.to(NibblesBuf), nodesCache, proof)
      for node in proof:
        multiProof.inclHashed(node)

  ok()

proc makeMultiProof*(
    db: AristoTxRef;
    paths: Table[Hash32, seq[Hash32]], # maps each account path to a list of storage paths
    topNodes: openArray[RootedVertexID]; # vertices whose top node alone is added
    multiProof: var seq[seq[byte]]
      ): Result[void, AristoError] =
  # Short path for empty pre-state trie, no nodes exist
  # Also, without the check the makeProof will fail when trying to get the root
  # vertex as it is empty.
  let stateRoot = ?db.fetchStateRoot()
  if stateRoot == emptyRoot:
    return ok()

  var
    nodesCache: NodesCache
    proofNodes: HashSet[seq[byte]]

  for accPath, stoPaths in paths:
    var accProof: seq[seq[byte]]
    let exists = ?db.makeProof(STATE_ROOT_VID, accPath.to(NibblesBuf), nodesCache, accProof)
    for node in accProof:
      proofNodes.inclHashed(node)

    if exists:
      ?db.makeStorageMultiProof(accPath, stoPaths, nodesCache, proofNodes)

  for rvid in topNodes:
    # The extension of an ExtBranch, or the node itself for other vertices
    let vtx = db.getVtx(rvid)
    if vtx.isValid:
      let node = vtx.toNode(rvid.root, db).valueOr:
        return err(PartChnNodeConvError)
      proofNodes.inclHashed(node.to(array[2, seq[byte]])[0])

  multiProof = proofNodes.toSeq()

  ok()

template rlpNodeToBytes(node: Rlp): seq[byte] =
  if node.isList():
    node.rawData.toSeq()
  else:
    node.toBytes()

template verifyAgainstKey(node: openArray[byte], topKey: HashKey, start: bool): auto =
  let digest = node.digestTo(HashKey)
  if start:
    if topKey.to(Hash32) != digest.to(Hash32):
      return err(PartTrkFollowUpKeyMismatch)
  else:
    if topKey != digest:
      return err(PartTrkFollowUpKeyMismatch)

template verifyRlp(node: openArray[byte]): (HashKey, NibblesBuf) =
  var
    rlpNode = rlpFromBytes(node)
    nChewOff = 0
    link: seq[byte]

  # Decode rlp-node and prepare for recursion
  case rlpNode.listLen()
  of 2:
    let (isLeaf, segm) = NibblesBuf.fromHexPrefix(rlpNode.listElem(0).toBytes())
    nChewOff = sharedPrefixLen(path, segm)
    link = rlpNode.listElem(1).rlpNodeToBytes() # link or payload
    if isLeaf:
      if nChewOff == path.len:
        return ok(link)
      return err(PartTrkLeafPfxMismatch)
    if nChewOff < segm.len:
      # The path leaves the extension, so the key is not in the trie
      return err(PartTrkLeafPfxMismatch)
  of 17:
    nChewOff = 1
    link = rlpNode.listElem(path[0].int).rlpNodeToBytes()
    if link.len == 0:
      # The branch has no child for the path, so the key is not in the trie
      return err(PartTrkLinkExpected)
  else:
    return err(PartTrkGarbledNode)

  let nextKey = HashKey.fromBytes(link).valueOr:
    return err(PartTrkGarbledNode)

  (nextKey, path.slice(nChewOff))

proc trackRlpNodes(
    chain: openArray[seq[byte]];
    nextIndex: int;
    topKey: HashKey;
    path: NibblesBuf;
    start = false;
     ): Result[seq[byte], AristoError]
     {.gcsafe, raises: [RlpError]} =
  ## Verify rlp-encoded node chain created by `chainRlpNodes()`.
  if nextIndex > chain.high:
    # A node on the path is missing, which proves nothing about the key
    return err(PartTrkFollowUpKeyMismatch)
  if path.len == 0:
    return err(PartTrkEmptyPath)

  # Verify key against rlp-node
  let nextNode = chain[nextIndex]
  nextNode.verifyAgainstKey(topKey, start)

  let (nextKey, path) = nextNode.verifyRlp()
  trackRlpNodes(chain, nextIndex + 1, nextKey, path)

proc trackRlpNodes(
    nodes: Table[Hash32, seq[byte]];
    visitedNodes: var HashSet[Hash32];
    topKey: HashKey;
    path: NibblesBuf;
    start = false;
     ): Result[seq[byte], AristoError]
     {.gcsafe, raises: [RlpError]} =
  ## Verify rlp-encoded node chain created by `chainRlpNodes()`.
  let nextNode =
    if 0 < topKey.len and topKey.len < 32:
      @(topKey.data) # embedded node, held by its parent
    else:
      let nodeHash = topKey.to(Hash32)
      if visitedNodes.contains(nodeHash):
        return err(PartTrkFollowUpKeyMismatch)
      if nodeHash notin nodes:
        # A node on the path is missing, which proves nothing about the key
        return err(PartTrkFollowUpKeyMismatch)
      visitedNodes.incl(nodeHash)
      nodes.getOrDefault(nodeHash)
  if path.len == 0:
    return err(PartTrkEmptyPath)

  # Verify key against rlp-node
  nextNode.verifyAgainstKey(topKey, start)

  let (nextKey, path) = nextNode.verifyRlp()
  trackRlpNodes(nodes, visitedNodes, nextKey, path)

template handleTrackRlpNodesResult(blk: untyped): auto =
  try:
    let rc = blk
    if rc.isOk():
      return ok(Opt.some rc.value)
    if rc.error() in TrackRlpNodesNoEntry:
      return ok(Opt.none seq[byte])
    return err(rc.error())
  except RlpError:
    return err(PartTrkRlpError)

proc verifyProof*(
    chain: openArray[seq[byte]];
    root: Hash32;
    path: Hash32): Result[Opt[seq[byte]], AristoError] =
  if chain.len() == 0:
    return err(PartTrkEmptyProof)

  handleTrackRlpNodesResult():
    let nibbles = path.to(NibblesBuf)
    trackRlpNodes(chain, 0, root.to(HashKey), nibbles, start = true)

proc verifyProof*(
    nodes: Table[Hash32, seq[byte]];
    root: Hash32;
    path: Hash32;
    visitedNodes: var HashSet[Hash32]
      ): Result[Opt[seq[byte]], AristoError] =
  if nodes.len() == 0:
    return err(PartTrkEmptyProof)

  handleTrackRlpNodesResult():
    let nibbles = path.to(NibblesBuf)
    trackRlpNodes(nodes, visitedNodes, root.to(HashKey), nibbles, start = true)

proc verifyProof*(
    nodes: Table[Hash32, seq[byte]];
    root: Hash32;
    path: Hash32;
      ): Result[Opt[seq[byte]], AristoError] =
  var visitedNodes: HashSet[Hash32]
  verifyProof(nodes, root, path, visitedNodes)

proc convertLeaf(
    leafNode: openArray[byte],
    segm: NibblesBuf,
    isStorage: bool): Result[NodeRef, AristoError] {.gcsafe, raises: [RlpError]} =

  let node =
    if isStorage:
      let slotValue = rlp.decode(leafNode, UInt256)
      NodeRef(vtx: StoLeafRef.init(segm, slotValue))
    else: # Account leaf
      let
        acc = rlp.decode(leafNode, Account)
        aristoAcc = AristoAccount(
          nonce: acc.nonce,
          balance: acc.balance,
          codeHash: acc.codeHash)
        stoID = (acc.storageRoot != EMPTY_ROOT_HASH, default(VertexID))
        n = NodeRef(vtx: AccLeafRef.init(segm, aristoAcc, stoID))

      n.key[0] = HashKey.fromBytes(acc.storageRoot.data).valueOr:
        return err(PartTrkLinkExpected)
      n

  ok(node)

const keyNibbles = 64 # account and storage trie keys are 32-byte hashes

func hexPrefixLen(hexPrefix: openArray[byte]): int =
  ## Path length in nibbles. 0 when empty.
  if hexPrefix.len == 0:
    0
  else:
    2 * (hexPrefix.len - 1) + int((hexPrefix[0] and 0x10) != 0)

func childRef(elem: Rlp): Result[HashKey, AristoError] {.raises: [RlpError].} =
  ## A child reference: empty, a 32-byte hash, or an embedded node.
  if elem.isList:
    if elem.rawData.len >= 32:
      return err(PartTrkGarbledNode)
  elif elem.blobLen notin [0, 32]:
    return err(PartTrkLinkExpected)
  HashKey.fromRlpItem(elem).mapErr(proc(_: void): AristoError = PartTrkLinkExpected)

proc convertSubtrie(
    key: HashKey,
    src: Table[Hash32, seq[byte]],
    dst: var Table[HashKey, NodeRef],
    depth: int,
    isStorage: static bool): Result[void, AristoError] {.gcsafe, raises: [RlpError]} =
  ## `depth`: number of key nibbles consumed above this node.
  # Precondition: trieNodes have already been validated using verifyProof
  # Does not allocate any vertex ids when creating the VertexRef types.
  var nodeLen: int
  var rlpNode =
    if key.len < 32:
      # Embedded node: decode it from its own bytes, the witness need not list it
      nodeLen = key.len
      rlpFromBytes(key.data)
    else:
      let h = key.to(Hash32)
      if h notin src:
        # Since we are processing a subtrie some nodes are expected to be missing
        return ok()
      let bytes = src.getOrDefault(h)
      # A node shorter than a hash is embedded in its parent, so only a trie
      # root is referenced by hash regardless of its length.
      if depth > 0 and bytes.len < 32:
        return err(PartTrkGarbledNode)
      nodeLen = bytes.len
      rlpFromBytes(bytes)

  if rlpNode.currentElemEnd() != nodeLen:
    return err(PartTrkRlpError) # trailing bytes after the node

  let node =
    case rlpNode.listLen()
    of 2:
      rlpNode.tryEnterList()
      let
        (isLeaf, segm) = NibblesBuf.fromHexPrefix(rlpNode.blobView)
        segmLen = hexPrefixLen(rlpNode.blobView)
      rlpNode.skipElem() # now at the link or payload

      if isLeaf:
        if depth + segmLen != keyNibbles:
          return err(PartTrkPathLength)
        let n = ?convertLeaf(rlpNode.blobView, segm, isStorage)
        if not isStorage and AccLeafRef(n.vtx).stoID.isValid:
          # Convert the storage subtrie
          ?convertSubtrie(n.key[0], src, dst, 0, isStorage = true)
        n
      else: # Extension node
        # The branch below takes one more nibble
        if segmLen == 0 or depth + segmLen >= keyNibbles:
          return err(PartTrkPathLength)
        let k = ?childRef(rlpNode)
        if k.len == 0:
          return err(PartTrkGarbledNode) # an extension's child is a branch

        # Convert the child branch node which will be merged with this extension node
        ?convertSubtrie(k, src, dst, depth + segmLen, isStorage)

        if dst.contains(k):
          let childNode = dst.getOrDefault(k)
          if childNode.vtx.vType != Branch:
            return err(PartTrkGarbledNode)
          # The child stays in `dst`: the same branch may also hang directly
          # under another branch elsewhere in the witness.
          let childBranch = BranchRef(childNode.vtx)

          NodeRef(
            key: childNode.key,
            vtx: ExtBranchRef.init(segm, childBranch.startVid, childBranch.used))
        else:
          # Child absent from witness (proof boundary): represent as a
          # BoundaryNode carrying the child hash as childKey.
          NodeRef(
            key: default(array[16, HashKey]),
            vtx: BoundaryNodeRef.init(segm, k))

    of 17: # Branch node
      if depth >= keyNibbles:
        return err(PartTrkPathLength)
      var
        key: array[16, HashKey]
        i = 0
      let branch = BranchRef.init(default(VertexID), 0)
      for elem in rlpNode:
        if i == 16:
          # Value slot: always empty in account and storage tries
          if not (elem.isBlob() and elem.isEmpty()):
            return err(PartTrkGarbledNode)
          break
        let k = ?childRef(elem)
        if k.len() > 0:
          discard branch.setUsed(i.uint8, true)
          ?convertSubtrie(k, src, dst, depth + 1, isStorage)
        key[i] = k
        inc i
      # Without a value, a branch needs at least two children
      if branch.used.countOnes < 2:
        return err(PartTrkGarbledNode)
      NodeRef(key: key, vtx: branch)

    else:
      return err(PartTrkGarbledNode)

  dst[key] = node

  ok()

proc putSubtrie(
    db: AristoTxRef,
    key: HashKey,
    nodes: Table[HashKey, NodeRef],
    rvid: RootedVertexID = (STATE_ROOT_VID, STATE_ROOT_VID)): Result[void, AristoError] =
  if key notin nodes:
    return err(PartTrkFollowUpKeyMismatch)

  let node = nodes.getOrDefault(key)
  case node.vtx.vType:
    of AccLeaf:
      let accVtx = AccLeafRef(node.vtx)
      if accVtx.stoID.isValid:
        let stoVid = db.vidFetch()
        accVtx.stoID = (true, stoVid)

        let
          k = node.key[0]
          r = (stoVid, stoVid)
        if nodes.contains(k):
          # Write the storage subtrie
          ?db.putSubtrie(k, nodes, r)
        else:
          # Write the known hash key setting the vtx to nil
          db.layersPutKey(r, BranchRef(nil), k)

    of StoLeaf:
      discard

    of BoundaryNode:
      # Store vertex and pre-computed extension hash
      db.layersPutKey(rvid, BoundaryNodeRef(node.vtx), key)
      return ok()

    of Branch, ExtBranch:
      let bvtx = BranchRef(node.vtx)
      bvtx.startVid = db.vidFetch(16)

      for n, subvid in node.vtx.pairs():
        let
          r = (rvid.root, subvid)
          k = node.key[n]
        if nodes.contains(k):
          ?db.putSubtrie(k, nodes, r)
        else:
          # Write the known hash key setting the vtx to nil
          db.layersPutKey(r, BranchRef(nil), k)

  # When writing into a storage trie, duplicate vertices before putting in
  # the database to avoid sharing mutable NodeRef instances between different
  # accounts that happen to share the same storage root hash in the witness.
  if rvid.root != STATE_ROOT_VID:
    db.layersPutVtx(rvid, node.vtx.dup())
  else:
    db.layersPutVtx(rvid, node.vtx)

  # `key` is the hash of this node's witness bytes, i.e. the key computeKey would
  # derive, so keep it: otherwise the first state root re-encodes and re-hashes
  # every branch just loaded. Leaf keys are not cached.
  if key.len == 32 and node.vtx.vType in Branches:
    db.layersMergeKey(rvid, key)

  ok()

proc putSubtrie*(
    db: AristoTxRef,
    stateRoot: Hash32,
    nodes: Table[Hash32, seq[byte]]): Result[void, AristoError] =
  if stateRoot == emptyRoot:
    # Short path for empty pre-state: fetchStateRoot returns emptyRoot when
    # GetVtxNotFound, so nothing needed to store here.
    # And HashKey.fromBytes(emptyRoot.data) would create an invalid 32-byte key
    # as isValid has a emptyRoot check
    return ok()

  let key = HashKey.fromBytes(stateRoot.data).valueOr:
    return err(PartTrkLinkExpected)

  if nodes.len() == 0:
    # Valid case: no state was accessed (e.g. a block with no transactions).
    # Still need to store the known state root so that fetchStateRoot returns
    # the correct pre-state root.
    db.layersPutKey((STATE_ROOT_VID, STATE_ROOT_VID), BranchRef(nil), key)
    return ok()

  try:
    var convertedNodes: Table[HashKey, NodeRef]
    ?convertSubtrie(key, nodes, convertedNodes, 0, isStorage = false)
    ?db.putSubtrie(key, convertedNodes)
  except RlpError:
    return err(PartTrkRlpError)

  ok()
