# Nimbus
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

{.push raises: [].}

import
  std/typetraits,
  pkg/[chronicles, eth/common/eth_types_rlp],
  ../../../constants

from ../../../core/chain/forked_chain import ForkedChainRef

# Borrow from eth71 and later
from ../eth/eth_types import
  RawBlockAccessList,
  BlockAccessListsPacket,
  append, read, isRlpObject

export
  RawBlockAccessList,
  BlockAccessListsPacket,
  append, read, eth_types_rlp

logScope:
  topics = "snap-wire"

type
  SnapPeerStateRef* = ref object of RootRef
    ## Internal state

  SnapWireStateRef* = ref object of RootRef
    ## Internal state
    chain*: ForkedChainRef

  # ---------

  SnapDistinctBlobs* = ProofNode | CodeItem | AccountOrSlotPath | NodeItem

  ProofNode* = distinct seq[byte]
    ## Rlp coded node data, to be handled different from a generic `seq[byte]

  CodeItem* = distinct seq[byte]
    ## Ditto

  AccountOrSlotPath* = distinct seq[byte]
    ## Ditto

  NodeItem* = distinct seq[byte]
    ## Ditto


  SnapDistinctHashes* =
    SnapRootHash | SnapCodeHash | SnapStartHash | SnapLimitHash

  SnapRootHash* = distinct Hash32
    ## Subject to optimised `RLP`, empty hash: `EMPTY_ROOT_HASH`

  SnapCodeHash* = distinct Hash32
    ## Subject to optimised `RLP`, empty hash: `EMPTY_SHA3`

  SnapStartHash* = distinct Hash32
    ## `startingHash` of `GetStorageRanges`, typed `B` in the spec. Decoded
    ## from empty as the first slot (zero hash).

  SnapLimitHash* = distinct Hash32
    ## `limitHash` of `GetStorageRanges`, typed `B` in the spec. Decoded from
    ## empty as the last slot (`0xff..ff`).

  # ---------

  AccBody* = object
    ## Re-organised `Account` object, subject to optimised `RLP`
    nonce*: AccountNonce
    balance*: UInt256
    storageRoot*: SnapRootHash
    codeHash*: SnapCodeHash

  SnapAccount* = object
    accHash*: Hash32
    accBody*: AccBody

  AccountRangeRequest* = object
    rootHash*: Hash32
    startingHash*: Hash32
    limitHash*: Hash32
    responseBytes*: uint64

  AccountRangePacket* = object
    accounts*: seq[SnapAccount]
    proof*: seq[ProofNode]


  StorageRangesRequest* = object
    rootHash*: Hash32
    accountHashes*: seq[Hash32]
    startingHash*: SnapStartHash
    limitHash*: SnapLimitHash
    responseBytes*: uint64

  StorageItem* = object
    slotHash*: Hash32
    slotData*: seq[byte]

  StorageRangesPacket* = object
    slots*: seq[seq[StorageItem]]
    proof*: seq[ProofNode]


  ByteCodesRequest* = object
    hashes*: seq[Hash32]
    bytes*: uint64

  ByteCodesPacket* = object
    codes*: seq[CodeItem]


  TrieNodesRequest* = object
    rootHash*: Hash32
    paths*: seq[seq[AccountOrSlotPath]]
    bytes*: uint64

  TrieNodesPacket* = object
    nodes*: seq[NodeItem]

  SnapBalRequest* = object
    blockHashes*: seq[Hash32]
    bytes*: uint64

const
  lastSlotHash =
    hash32"ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"

# ------------------------------------------------------------------------------
# Private helpers
# ------------------------------------------------------------------------------

proc snapRd(r: var Rlp, T: type SnapRootHash): T {.gcsafe, raises: [RlpError]} =
  ## RLP mixin, decoding
  if r.isBlob() and r.isEmpty():
    r.skipElem()
    EMPTY_ROOT_HASH.T                       # optimised snap encoding
  else:
    r.read(Hash32).T

proc snapRd(r: var Rlp, T: type SnapCodeHash): T {.gcsafe, raises: [RlpError]} =
  ## RLP mixin, decoding
  if r.isBlob() and r.isEmpty():
    r.skipElem()
    EMPTY_CODE_HASH.T                       # optimised snap encoding
  else:
    r.read(Hash32).T

proc append*(w: var RlpBufWriter, val: SnapRootHash) =
  if Hash32(val) == EMPTY_ROOT_HASH:
    w.append default(seq[byte])             # optimised snap encoding
  else:
    w.append Hash32(val)

proc append*(w: var RlpBufWriter, val: SnapCodeHash) =
  if Hash32(val) == EMPTY_CODE_HASH:
    w.append default(seq[byte])             # optimised snap encoding
  else:
    w.append Hash32(val)

# ------------------------------------------------------------------------------
# Public helpers
# ------------------------------------------------------------------------------

func `==`*(a,b: SnapDistinctBlobs|SnapDistinctHashes): bool =
  a.distinctBase == b.distinctBase

func isEmpty*(a: SnapRootHash): bool =
  Hash32(a) == EMPTY_ROOT_HASH or Hash32(a) == zeroHash32

func isEmpty*(a: SnapCodeHash): bool =
  Hash32(a) == EMPTY_CODE_HASH or Hash32(a) == zeroHash32

func to*(a: SnapDistinctHashes; _: type Hash32): Hash32 =
  Hash32(a)

# ------------------------------------------------------------------------------
# Public serialisation helpers
# ------------------------------------------------------------------------------

proc read*(
    r: var Rlp;
    T: type SnapDistinctBlobs;
      ): T
      {.gcsafe, raises: [RlpError].} =
  ## RLP decoding for a sequence of some `distinct` type.
  r.read(seq[byte]).T

proc read*(r: var Rlp, T: type AccBody): T {.gcsafe, raises: [RlpError]} =
  r.consumeList:
    let
      nonce = r.read(AccountNonce)
      balance = r.read(UInt256)
      storageRoot = r.snapRd(SnapRootHash)
      codeHash = r.snapRd(SnapCodeHash)
  T(
    nonce: nonce,
    balance: balance,
    storageRoot: storageRoot,
    codeHash: codeHash,
  )

proc read*(r: var Rlp, T: type SnapStartHash): T {.gcsafe, raises: [RlpError]} =
  ## Empty or exactly 32 bytes, any other length is a decoding error.
  if r.isEmpty():
    r.skipElem()
    zeroHash32.T
  else:
    r.read(Hash32).T

proc read*(r: var Rlp, T: type SnapLimitHash): T {.gcsafe, raises: [RlpError]} =
  ## Empty or exactly 32 bytes, any other length is a decoding error.
  if r.isEmpty():
    r.skipElem()
    lastSlotHash.T
  else:
    r.read(Hash32).T

proc append*(w: var RlpBufWriter; val: SnapStartHash|SnapLimitHash) =
  ## Always 32 bytes, accepted by all clients.
  w.append Hash32(val)

proc append*(w: var RlpBufWriter; val: SnapDistinctBlobs) =
  ## RLP encoding for a sequence of some `distinct` type.
  w.append val.distinctBase

type RlpObjects =
  AccBody | SnapAccount | StorageItem | AccountRangePacket | StorageRangesRequest |
  StorageRangesPacket
template isRlpObject*(_: type[RlpObjects]): bool =
  true

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
