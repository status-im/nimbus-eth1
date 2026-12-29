# Nimbus
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

import
  std/[algorithm, tables],
  stew/byteutils,
  stint,
  eth/common/[addresses, transactions],
  eth/keccak/rapidhash,
  ../concurrency/shared_types

export addresses

type
  SlotKey = object
    address: ptr Address
    slot: ptr UInt256
    addressHash: uint64

  AddressEntry = object
    address: Address
    bucket: int32

  SlotEntry = object
    address: Address
    bucket: int32
    slot: UInt256
    addressHash: uint64

  AccessListSnapshot* = object
    addresses: int32
    slots: int32
    selfDestruct: int32

  LedgerAccessList* = object
    addresses: PosTable[Address, AddressEntry]
    slots: PosTable[SlotKey, SlotEntry]
    selfDestruct: PosTable[Address, AddressEntry]

# ------------------------------------------------------------------------------
# Private helpers
# ------------------------------------------------------------------------------

template hashOf(a: Address): uint64 =
  cast[uint64](hash(a))

template slotKey(a: Address, s: UInt256, h: uint64): SlotKey =
  SlotKey(address: unsafeAddr a, slot: unsafeAddr s, addressHash: h)

template indexKey(entry: AddressEntry): Address =
  entry.address

template indexKey(entry: SlotEntry): SlotKey =
  slotKey(entry.address, entry.slot, entry.addressHash)

func `==`(a, b: SlotKey): bool {.inline.} =
  a.slot[] == b.slot[] and a.address[] == b.address[]

template indexHash(key: Address): uint64 =
  hashOf(key)

template indexHash(key: SlotKey): uint64 =
  rapidhashNano(cast[ptr array[32, byte]](key.slot)[], key.addressHash)

template init(T: type AddressEntry, key: Address, b: int32): AddressEntry =
  AddressEntry(address: key, bucket: b)

func init(T: type SlotEntry, key: SlotKey, bucket: int32): T =
  result = SlotEntry(bucket: bucket, addressHash: key.addressHash)
  result.address = key.address[]
  result.slot = key.slot[]

# ------------------------------------------------------------------------------
# Public functions
# ------------------------------------------------------------------------------

func contains*(al: LedgerAccessList, address: Address): bool {.inline.} =
  al.addresses.find(address) >= 0

# returnValue: (addressPresent, slotPresent)
func contains*(al: LedgerAccessList, address: Address, slot: UInt256): bool =
  al.slots.len > 0 and al.slots.find(slotKey(address, slot, hashOf(address))) >= 0

func add*(al: var LedgerAccessList, address: Address) =
  discard al.addresses.getOrAdd(address)

func add*(al: var LedgerAccessList, address: Address, slot: UInt256) =
  discard al.slots.getOrAdd(slotKey(address, slot, hashOf(address)))

template snapshot*(al: LedgerAccessList): AccessListSnapshot =
  AccessListSnapshot(
    addresses: al.addresses.len,
    slots: al.slots.len,
    selfDestruct: al.selfDestruct.len)

func selfDestruct*(al: var LedgerAccessList, address: Address) =
  discard al.selfDestruct.getOrAdd(address)

template selfDestructLen*(al: LedgerAccessList): int =
  int(al.selfDestruct.len)

func rollback*(al: var LedgerAccessList, snapshot: AccessListSnapshot, noSelfDestruct: static[bool] = false) =
  doAssert snapshot.addresses in 0'i32 .. al.addresses.len
  doAssert snapshot.slots in 0'i32 .. al.slots.len
  doAssert snapshot.selfDestruct in 0'i32 .. al.selfDestruct.len
  when noSelfDestruct:
    doAssert snapshot.selfDestruct == al.selfDestruct.len
  al.addresses.truncate(snapshot.addresses)
  al.slots.truncate(snapshot.slots)
  al.selfDestruct.truncate(snapshot.selfDestruct)

func clear*(al: var LedgerAccessList) =
  al.addresses.dispose()
  al.slots.dispose()
  al.selfDestruct.dispose()

# ------------------------------------------------------------------------------
# Public functions for eth_createAccessList
# ------------------------------------------------------------------------------

func getAccessList*(al: LedgerAccessList): AccessList =
  ## The access list sorted by address, and the storage keys of each address
  ## sorted by value.
  var
    pairs: AccessList
    index: Table[Address, int]
  for entry in al.slots:
    let i = index.mgetOrPut(entry.address, pairs.len)
    if i == pairs.len:
      pairs.add transactions.AccessPair(address: entry.address)
    pairs[i].storageKeys.add entry.slot.to(Bytes32)
  for entry in al.addresses:
    if entry.address notin index:
      pairs.add transactions.AccessPair(address: entry.address)
  for pair in pairs.mitems:
    pair.storageKeys.sort(proc(x, y: Bytes32): int = cmp(x.data, y.data))
  pairs.sort(proc(x, y: AccessPair): int = cmp(x.address.data, y.address.data))
  move(pairs)

func equal*(al: LedgerAccessList, other: LedgerAccessList): bool =
  # Only compare addresses and storageKeys
  # selfDestruct is ignored
  if al.addresses.len != other.addresses.len or al.slots.len != other.slots.len:
    return false
  for entry in al.addresses:
    if entry.address notin other:
      return false
  for entry in al.slots:
    if not other.contains(entry.address, entry.slot):
      return false
  true
