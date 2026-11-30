# nimbus-eth1
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

## Aristo DB -- Patricia Trie structural data types
## ================================================
##

{.push raises: [].}

import
  std/[hashes as std_hashes, strutils, tables],
  stint,
  eth/common/[accounts, base, hashes],
  eth/trie/nibbles,
  ./desc_identifiers

export stint, tables, accounts, base, hashes

type
  VertexType* = enum
    ## Type of `Aristo Trie` vertex
    AccLeaf
    StoLeaf
    Branch
    ExtBranch
    BoundaryNode # Stateless only type

  AristoAccount* = object
    ## Application relevant part of an Ethereum account. Note that the storage
    ## data/tree reference is not part of the account (see `LeafPayload` below.)
    nonce*:     AccountNonce         ## Some `uint64` type
    balance*:   UInt256
    codeHash*:  Hash32

  StorageID* = tuple
    ## Once a storage tree is allocated, its root vertex ID is registered in
    ## the leaf payload of an acoount. After subsequent storage tree deletion
    ## the root vertex ID will be kept in the leaf payload for re-use but set
    ## disabled (`.isValid` = `false`).
    isValid: bool                    ## See also `isValid()` for `VertexID`
    vid: VertexID                    ## Storage root vertex ID

  VertexRef* {.inheritable, pure.} = ref object
    ## Vertex for building a hexary Patricia or Merkle Patricia Trie
    vType*: VertexType

  BranchRef* = ref object of VertexRef
    used*: uint16
    startVid*: VertexID

  ExtBranchRef* = ref object of BranchRef
    pfx*: NibblesBuf

  BoundaryNodeRef* = ref object of VertexRef
    ## Stateless-only type. Represents a path prefix leading to an absent
    ## subtrie whose hash is known. Used in two scenarios:
    ##   1. Non-membership proof boundaries: `putSubtrie` puts a BoundaryNode
    ##      where the witness ends at a known hash but the subtrie is absent.
    ##   2. Branch collapse during delete: when a branch collapses to a single
    ##      nil vtx boundary child, the branch is replaced by a BoundaryNode
    ##      (prefix + boundary hash) with `unprovenCollapse` set.
    ## Should never be created or used during full-node execution.
    pfx*: NibblesBuf
    childKey*: HashKey
    unprovenCollapse*: bool
      ## Replaces a collapsed branch whose only remaining child, at the last
      ## nibble of `pfx`, is absent from the witness. The witness must include
      ## that child, unless a later insert restores the branch.

  LeafRef* = ref object of VertexRef
    pfx*: NibblesBuf

  AccLeafRef* = ref object of LeafRef
    account*: AristoAccount
    stoID*: StorageID              ## Storage vertex ID (if any)
    stoHint*: uint8
      ## One more than the static level to start probing slot leaves at,
      ## 0 when the storage trie was not built with static vids

  StoLeafRef* = ref object of LeafRef
    stoData*: UInt256

  ## NOTE: Leaf cache values are stored as value types so the cache can be safely 
  ## written from background pre-fetch threads under refc (which uses thread-local heaps).
  
  CachedAccLeaf* = object
    account*: AristoAccount
    stoVid: VertexID
    stoValid: bool
    stoHint*: uint8
    pfxLen*: uint8
    empty*: bool

  CachedStoLeaf* = object
    stoData*: UInt256
    pfxLen*: uint8

  NodeRef* = ref object of RootRef
    ## Combined record for a *traditional* ``Merkle Patricia Tree` node merged
    ## with a structural `VertexRef` type object.
    vtx*: VertexRef
    key*: array[16, HashKey]          ## Merkle hash/es for vertices

  # ----------------------

  SavedState* = object
    ## Last saved state
    vTop*: VertexID                   ## Top used VertexID
    serial*: uint64                  ## Generic identifier from application

  GetVtxFlag* = enum
    PeekCache
      ## Peek into, but don't update cache - useful on work loads that are
      ## unfriendly to caches
    FillCache
      ## When fetching keys, cache the leaves found in place of a key even if
      ## that evicts other entries - useful for warming the cache ahead of a
      ## state root computation

static:
  doAssert sizeof(CachedAccLeaf) == 88

const
  Leaves* = {VertexType.AccLeaf, VertexType.StoLeaf}
  Branches* = {VertexType.Branch, VertexType.ExtBranch}
  VertexTypes* = Leaves + Branches + {VertexType.BoundaryNode}

# ------------------------------------------------------------------------------
# Public helpers (misc)
# ------------------------------------------------------------------------------

template to*(v: NibblesBuf, _: type Hash32): Hash32 =
  Hash32(getBytes(v))

template to*(v: Hash32, _: type NibblesBuf): NibblesBuf =
  NibblesBuf.fromBytes(v.data())

template init*(
    _: type AccLeafRef, pfxp: NibblesBuf, accountp: AristoAccount, stoIDp: StorageID,
    stoHintp: uint8 = 0
): AccLeafRef =
  AccLeafRef(vType: AccLeaf, pfx: pfxp, account: accountp, stoID: stoIDp, stoHint: stoHintp)

template init*(_: type StoLeafRef, pfxp: NibblesBuf, stoDatap: UInt256): StoLeafRef =
  StoLeafRef(vType: StoLeaf, pfx: pfxp, stoData: stoDatap)

template init*(_: type BranchRef, startVidp: VertexID, usedp: uint16): BranchRef =
  BranchRef(vType: Branch, startVid: startVidp, used: usedp)

template init*(
    _: type ExtBranchRef, pfxp: NibblesBuf, startVidp: VertexID, usedp: uint16
): ExtBranchRef =
  ExtBranchRef(vType: ExtBranch, pfx: pfxp, startVid: startVidp, used: usedp)

template init*(
    _: type BoundaryNodeRef, pfxp: NibblesBuf, childKeyp: HashKey,
    unprovenCollapsep = false,
): BoundaryNodeRef =
  BoundaryNodeRef(
    vType: BoundaryNode, pfx: pfxp, childKey: childKeyp, unprovenCollapse: unprovenCollapsep)

template init*(
    T: type CachedAccLeaf, pfxp: NibblesBuf, accountp: AristoAccount, stoIDp: StorageID,
    stoHintp: uint8 = 0): T =
  let stoID = stoIDp
  T(account: accountp, stoVid: stoID.vid, stoValid: stoID.isValid, stoHint: stoHintp,
    pfxLen: uint8(pfxp.len), empty: false)

template stoID*(c: CachedAccLeaf): StorageID =
  (isValid: c.stoValid, vid: c.stoVid)

template init*(
    T: type CachedStoLeaf, pfxp: NibblesBuf, stoDatap: UInt256): T =
  T(stoData: stoDatap, pfxLen: uint8(pfxp.len))

const
  emptyCachedAccLeaf* = CachedAccLeaf(empty: true)
  emptyCachedStoLeaf* = CachedStoLeaf(stoData: 0.u256)

template isEmpty*(c: CachedAccLeaf): bool =
  c.empty

template isEmpty*(c: CachedStoLeaf): bool =
  c.stoData.isZero()

template leafPfx(path: Hash32, pfxLen: uint8): NibblesBuf =
  path.to(NibblesBuf).slice(64 - int(pfxLen))

func toLeaf*(c: CachedAccLeaf, accPath: Hash32): AccLeafRef =
  if c.isEmpty(): 
    AccLeafRef(nil) 
  else: 
    AccLeafRef.init(leafPfx(accPath, c.pfxLen), c.account, c.stoID, c.stoHint)

func toLeaf*(c: CachedStoLeaf, stoPath: Hash32): StoLeafRef =
  if c.isEmpty(): 
    StoLeafRef(nil) 
  else: 
    StoLeafRef.init(leafPfx(stoPath, c.pfxLen), c.stoData)

func toStoData*(c: CachedStoLeaf): UInt256 =
  c.stoData

func toStoData*(v: StoLeafRef): UInt256 =
  if v.isNil():
    0'u256
  else:
    v.stoData

const emptyNibbles = NibblesBuf()

# template used*(vtx: VertexRef): uint16 = BranchRef(vtx).used
# template startVid*(vtx: VertexRef): VertexID = BranchRef(vtx).startVid
template pfx*(vtx: VertexRef): NibblesBuf =
  case vtx.vType
  of Leaves:
    LeafRef(vtx).pfx
  of ExtBranch:
    ExtBranchRef(vtx).pfx
  of BoundaryNode:
    BoundaryNodeRef(vtx).pfx
  of Branch:
    emptyNibbles

template pfx*(vtx: BranchRef): NibblesBuf =
  if vtx.vType == ExtBranch:
    ExtBranchRef(vtx).pfx
  else:
    emptyNibbles

func bVid*(vtx: BranchRef, nibble: uint8): VertexID =
  if (vtx.used and (1'u16 shl nibble)) > 0:
    VertexID(uint64(vtx.startVid) + nibble)
  else:
    default(VertexID)

func setUsed*(vtx: BranchRef, nibble: uint8, used: static bool): VertexID =
  vtx.used =
    when used:
      vtx.used or (1'u16 shl nibble)
    else:
      vtx.used and (not (1'u16 shl nibble))
  vtx.bVid(nibble)

func hash*(node: NodeRef): Hash =
  ## Table/KeyedQueue/HashSet mixin
  cast[pointer](node).hash

# ------------------------------------------------------------------------------
# Public helpers: `NodeRef` and `VertexRef`
# ------------------------------------------------------------------------------

proc `==`*(a, b: VertexRef): bool =
  ## Beware, potential deep comparison
  if a.isNil:
    return b.isNil
  if b.isNil:
    return false

  if unsafeAddr(a[]) != unsafeAddr(b[]):
    if a.vType != b.vType:
      return false
    case a.vType
    of AccLeaf:
      AccLeafRef(a)[] == AccLeafRef(b)[]
    of StoLeaf:
      StoLeafRef(a)[] == StoLeafRef(b)[]
    of Branch:
      BranchRef(a)[] == BranchRef(b)[]
    of ExtBranch:
      ExtBranchRef(a)[] == ExtBranchRef(b)[]
    of BoundaryNode:
      BoundaryNodeRef(a)[] == BoundaryNodeRef(b)[]
  else:
    true

iterator pairs*(vtx: VertexRef): tuple[nibble: uint8, vid: VertexID] =
  ## Iterates over the sub-vids of a branch (does nothing for leaves or BoundaryNode)
  case vtx.vType
  of Leaves, BoundaryNode:
    discard
  of Branches:
    let vtx = BranchRef(vtx)
    for n in 0'u8 .. 15'u8:
      if (vtx.used and (1'u16 shl n)) > 0:
        yield (n, VertexID(uint64(vtx.startVid) + n))

iterator allPairs*(vtx: VertexRef): tuple[nibble: uint8, vid: VertexID] =
  ## Iterates over the sub-vids of a branch (does nothing for leaves or BoundaryNode)
  ## including currently unset nodes
  case vtx.vType
  of Leaves, BoundaryNode:
    discard
  of Branches:
    let vtx = BranchRef(vtx)
    for n in 0'u8 .. 15'u8:
      if (vtx.used and (1'u16 shl n)) > 0:
        yield (n, VertexID(uint64(vtx.startVid) + n))
      else:
        yield (n, default(VertexID))

proc `==`*(a, b: NodeRef): bool =
  ## Beware, potential deep comparison
  if a.vtx != b.vtx:
    return false
  case a.vtx.vType
  of Branch:
    for n in 0'u8..15'u8:
      if BranchRef(a.vtx).bVid(n) != VertexID(0):
        if a.key[n] != b.key[n]:
          return false
  else:
    discard
  true

# ------------------------------------------------------------------------------
# Public helpers, miscellaneous functions
# ------------------------------------------------------------------------------

func dup*(vtx: VertexRef): VertexRef =
  ## Duplicate vertex.
  # Not using `deepCopy()` here (some `gc` needs `--deepcopy:on`.)
  if vtx.isNil:
    VertexRef(nil)
  else:
    case vtx.vType
    of AccLeaf:
      let vtx = AccLeafRef(vtx)
      AccLeafRef.init(vtx.pfx, vtx.account, vtx.stoID, vtx.stoHint)
    of StoLeaf:
      let vtx = StoLeafRef(vtx)
      StoLeafRef.init(vtx.pfx, vtx.stoData)
    of Branch:
      let vtx = BranchRef(vtx)
      BranchRef.init(vtx.startVid, vtx.used)
    of ExtBranch:
      let vtx = ExtBranchRef(vtx)
      ExtBranchRef.init(vtx.pfx, vtx.startVid, vtx.used)
    of BoundaryNode:
      let vtx = BoundaryNodeRef(vtx)
      BoundaryNodeRef.init(vtx.pfx, vtx.childKey, vtx.unprovenCollapse)

template dup*(vtx: StoLeafRef): StoLeafRef =
  StoLeafRef(VertexRef(vtx).dup())

template dup*(vtx: AccLeafRef): AccLeafRef =
  AccLeafRef(VertexRef(vtx).dup())

template dup*(vtx: BranchRef): BranchRef =
  BranchRef(VertexRef(vtx).dup())

template dup*(vtx: ExtBranchRef): ExtBranchRef =
  ExtBranchRef(VertexRef(vtx).dup())

template dup*(vtx: BoundaryNodeRef): BoundaryNodeRef =
  BoundaryNodeRef(VertexRef(vtx).dup())

func `$`*(aa: AristoAccount): string =
  $aa.nonce & "," & $aa.balance & "," &
    (if aa.codeHash == EMPTY_CODE_HASH: ""
    else: $aa.codeHash)

func `$`*(stoID: StorageID): string =
  if stoID.isValid:
    $stoID.vid
  else:
    $default(VertexID)

func `$`*(vtx: AccLeafRef): string =
  if vtx == nil:
    "A(nil)"
  else:
    "A(" & $vtx.pfx & ":" & $vtx.account & "," & $vtx.stoID & ")"

func `$`*(vtx: StoLeafRef): string =
  if vtx == nil:
    "S(nil)"
  else:
    "S(" & $vtx.pfx & ":" & $vtx.stoData & ")"

func `$`*(vtx: BranchRef): string =
  if vtx == nil:
    "B(nil)"
  else:
    "B(" & $vtx.startVid & "+" & toBin(BiggestInt(vtx.used), 16) & ")"

func `$`*(vtx: ExtBranchRef): string =
  if vtx == nil:
    "E(nil)"
  else:
    "E(" & $vtx.pfx & ":"  & $vtx.startVid & "+" & toBin(BiggestInt(vtx.used), 16) & ")"

func `$`*(vtx: BoundaryNodeRef): string =
  if vtx == nil:
    "BN(nil)"
  else:
    "BN(" & $vtx.pfx & ":" & $vtx.childKey & ")"

func `$`*(vtx: VertexRef): string =
  if vtx == nil:
    "V(nil)"
  else:
    case vtx.vType
    of AccLeaf:
      $(AccLeafRef(vtx)[])
    of StoLeaf:
      $(StoLeafRef(vtx)[])
    of Branch:
      $(BranchRef(vtx)[])
    of ExtBranch:
      $(ExtBranchRef(vtx)[])
    of BoundaryNode:
      $(BoundaryNodeRef(vtx)[])


# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
