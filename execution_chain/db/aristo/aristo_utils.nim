# nimbus-eth1
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

## Aristo DB -- Handy Helpers
## ==========================
##
{.push raises: [].}

import results, ./[aristo_desc, aristo_compute]

# ------------------------------------------------------------------------------
# Public functions, converters
# ------------------------------------------------------------------------------

proc toNode*(
    vtx: VertexRef;                    # Vertex to convert
    root: VertexID;                    # Sub-tree root the `vtx` belongs to
    db: AristoTxRef;                   # Database
      ): Opt[NodeRef] =
  ## Convert argument the vertex `vtx` to a node type. Missing Merkle hash
  ## keys are searched for on the argument database `db`.
  ##
  ## On error, at least the vertex ID of the first missing Merkle hash key is
  ## returned. If the argument `stopEarly` is set `false`, all missing Merkle
  ## hash keys are returned.
  ##
  ## In the argument `beKeyOk` is set `false`, keys for node links are accepted
  ## only from the cache layer. This does not affect a link key for a payload
  ## storage root.
  ##

  case vtx.vType:
  of AccLeaf:
    let node = NodeRef(vtx: vtx.dup())
    # Need to resolve storage root for account leaf
    let stoID = AccLeafRef(vtx).stoID
    if stoID.isValid:
      let key = db.computeKey((stoID.vid, stoID.vid)).valueOr:
        return err()

      node.key[0] = key
    ok node

  of StoLeaf:
    let node = NodeRef(vtx: vtx.dup())
    # Need to resolve storage root for account leaf
    ok node

  of BoundaryNode:
    # No child vids to resolve as the branch child is absent by design
    let node = NodeRef(vtx: vtx.dup())
    ok node

  of Branch, ExtBranch:
    let node = NodeRef(vtx: vtx.dup())
    for n, subvid in vtx.pairs():
      let key = db.computeKey((root, subvid)).valueOr:
        return err()
      node.key[n] = key
    ok node

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
