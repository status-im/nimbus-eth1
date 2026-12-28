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
  std/[tables],
  pkg/eth/trie/nibbles,
  ./build_desc

# ------------------------------------------------------------------------------
# Private functions, recursive finalisation helpers
# ------------------------------------------------------------------------------

{.push checks: off, optimization: speed, raises: [].}

template reKeyWalkerLeaf(node: LeafNodeRef) =
  node.lfData = RlpBuf.encode((node.lfPfx.toHexPrefix(true), node.lfPayload))
  node.selfKey = node.lfData.digestToOrPlain(NodeKey)

func encodeBranchData(node: BranchNodeRef): seq[byte] =
  ## RLP encode a branch node: a 17 item list with the 16 child keys (`""`
  ## for a `nil` link) and a trailing `""`.
  RlpBuf.withEncoder(w):
    w.withListLen(ww):
      for n in 0 .. 15:
        if node.brLinks[n].isNil:
          ww.append ""
        else:
          ww.append node.brLinks[n].selfKey
      ww.append ""

proc reKeyWalkerBranch(node: BranchNodeRef) =
  # Note that the recursion is exhaustive as the sub-tree
  # is always a complete MPT (i.e. no dead links)
  for n in 0 .. 15:
    if not node.brLinks[n].isNil:
      if node.brLinks[n].kind == Leaf:
        LeafNodeRef(node.brLinks[n]).reKeyWalkerLeaf()
      else:
        BranchNodeRef(node.brLinks[n]).reKeyWalkerBranch()

  node.brData = encodeBranchData(node)
  node.selfKey = node.brData.digestTo(NodeKey).value

  if 0 < node.xtPfx.len:
    node.selfKey.swap node.brKey
    node.xtData = RlpBuf.encode((node.xtPfx.toHexPrefix(false), node.brKey), seq[byte])
    node.selfKey = node.xtData.digestTo(NodeKey).value

template reKeyWalkerSub(stop: StopNodeRef) =
  ## Recursively calculate and stote rlp-data and node keys for sub-MPT
  doAssert not stop.isNil
  if stop.sub.kind == Branch:
    BranchNodeRef(stop.sub).reKeyWalkerBranch()
  else:
    LeafNodeRef(stop.sub).reKeyWalkerLeaf()

{.pop.}

# ------------------------------------------------------------------------------
# Public functions
# ------------------------------------------------------------------------------

proc finalise*(db: NodeTrieRef): uint =
  ## Finalise an MPT.
  ##
  ## Recusively calculate missing node keys and merge complete sub-MPT
  ## into the already locked and finished part of the MPT.
  ##
  ## The function returns the number of sub-MPT resolved (see also
  ## function `isComplete()`.
  ##
  ## Note: This function can savely be called any time while merging (see
  ##  `merge()`) is still ongoing. It is only inefficient because
  ##   non-finalised sub-MPTs need to be visited, again.
  ##
  var
    resolved = newSeqUninit[NodeKey](db.stops.len)
    resLen = 0
  for (key,stopNode) in db.stops.pairs:
    if not stopNode.sub.isNil:
      stopNode.reKeyWalkerSub()

      if stopNode.sub.selfKey == stopNode.selfKey:
        # Join with pre-set part, this locks this sub-tree
        if stopNode.parent.isNil:
          db.root = stopNode.sub
        else:
          BranchNodeRef(stopNode.parent).brLinks[stopNode.inx] = stopNode.sub
        resolved[resLen] = key
        resLen.inc

  if db.stops.len <= resLen:                        # check whether all done
    db.stops.clear                                  # clear all at once
  else:
    for n in 0 ..< resLen:                          # keep remaining sub-MPTs
      db.stops.del resolved[n]

  resLen.uint                                       # return value

proc finalised*(db: NodeTrieRef): Opt[NodeKey] =
  ## Finalise MPT and return the state root. This function will not verify
  ## whether the state root of the sub-MPT matches the registered key at the
  ## stop node.
  ##
  ## Note that this function requires the MPT to be initialised without proof
  ## nodes (see `init()` functions.)
  ##
  db.stops.withValue(db.root.selfKey, stop):
    if not stop.sub.isNil:
      stop[].reKeyWalkerSub()
      return ok(stop.sub.selfKey)
  err()

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
