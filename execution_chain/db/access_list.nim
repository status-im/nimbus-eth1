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
  std/[algorithm, tables, sets],
  stew/byteutils,
  stint,
  eth/common/[addresses, transactions]

export addresses

type
  SlotSet = HashSet[UInt256]

  JournalKind = enum
    AddAddress
    AddSelfDestruct
    NewSlotSet
    AddSlot

  JournalEntry = object
    kind: JournalKind
    address: Address
    slot: UInt256

  LedgerAccessList* = object
    addresses   : HashSet[Address]
    storageKeys : Table[Address, SlotSet]
    selfDestruct: HashSet[Address]
    journal     : seq[JournalEntry]

# ------------------------------------------------------------------------------
# Private helpers
# ------------------------------------------------------------------------------

func toStorageKeys(slots: SlotSet): seq[Bytes32] =
  for slot in slots:
    result.add slot.to(Bytes32)
  result.sort(proc(x, y: Bytes32): int = cmp(x.data, y.data))

func addJournal(al: var LedgerAccessList, kind: JournalKind, address: Address) =
  al.journal.add JournalEntry(kind: kind, address: address)

func addJournal(al: var LedgerAccessList, kind: JournalKind, address: Address, slot: UInt256) =
  al.journal.add JournalEntry(kind: kind, address: address, slot: slot)

# ------------------------------------------------------------------------------
# Public functions
# ------------------------------------------------------------------------------

func contains*(al: LedgerAccessList, address: Address): bool {.inline.} =
  address in al.addresses

# returnValue: (addressPresent, slotPresent)
func contains*(al: LedgerAccessList, address: Address, slot: UInt256): bool =
  al.storageKeys.withValue(address, val):
    return slot in val

func add*(al: var LedgerAccessList, address: Address) =
  if address notin al.addresses:
    al.addJournal(AddAddress, address)
  al.addresses.incl address

func add*(al: var LedgerAccessList, address: Address, slot: UInt256) =
  al.storageKeys.withValue(address, val):
    if slot notin val[]:
      al.addJournal(AddSlot, address, slot)
    val[].incl slot
  do:
    al.addJournal(NewSlotSet, address, slot)
    al.storageKeys[address] = toHashSet([slot])

func snapshot*(al: LedgerAccessList): int =
  al.journal.len

func selfDestruct*(al: var LedgerAccessList, address: Address) =
  if address notin al.selfDestruct:
    al.addJournal(AddSelfDestruct, address)
  al.selfDestruct.incl address

func selfDestructLen*(al: LedgerAccessList): int =
  al.selfDestruct.len

func rollback*(al: var LedgerAccessList, index: int, noSelfDestruct: static[bool] = false) =
  doAssert index >= 0 and index <= al.journal.len
  while al.journal.len > index:
    let entry = al.journal.pop()
    case entry.kind
    of AddAddress:
      al.addresses.excl entry.address
    of AddSelfDestruct:
      when noSelfDestruct:
        doAssert noSelfDestruct == false
      al.selfDestruct.excl entry.address
    of NewSlotSet:
      al.storageKeys.del entry.address
    of AddSlot:
      al.storageKeys.withValue(entry.address, val):
        val[].excl entry.slot

func clear*(al: var LedgerAccessList) {.inline.} =
  al.addresses.clear()
  al.storageKeys.clear()
  al.selfDestruct.clear()
  al.journal.reset()

# ------------------------------------------------------------------------------
# Public functions for eth_createAccessList
# ------------------------------------------------------------------------------

func getAccessList*(al: LedgerAccessList): AccessList =
  ## The access list sorted by address, and the storage keys of each address
  ## sorted by value.
  for address, slots in al.storageKeys:
    result.add transactions.AccessPair(
      address    : address,
      storageKeys: slots.toStorageKeys,
    )
  for address in al.addresses:
    if address notin al.storageKeys:
      result.add transactions.AccessPair(
        address: address,
      )
  result.sort(proc(x, y: AccessPair): int = cmp(x.address.data, y.address.data))

func equal*(al: LedgerAccessList, other: LedgerAccessList): bool =
  # Only compare addresses and storageKeys
  # selfDestruct is ignored
  if al.addresses.len != other.addresses.len:
    return false

  if al.storageKeys.len != other.storageKeys.len:
    return false

  for address in al.addresses:
    if address notin other.addresses:
      return false

  for address, otherSlots in other.storageKeys:
    al.storageKeys.withValue(address, thisSlots):
      if otherSlots.len != thisSlots.len:
        return false

      for slot in otherSlots:
        if slot notin thisSlots:
          return false
    do:
      return false

  true
