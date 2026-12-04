# Nimbus
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.push raises: [].}

import
  stint,
  eth/common/addresses,
  eth/keccak/rapidhash,
  ../concurrency/shared_types

type
  SlotKey = object
    address: ptr Address
    slot: ptr UInt256
    addressHash: uint64

  Slot = object
    address: Address
    bucket: int32
    undo: int32
    slot: UInt256
    value: UInt256
    addressHash: uint64

  Undo = object
    slot: int32
    prevUndo: int32
    prevValue: UInt256

  TransientSnapshot* = object
    slots: int32
    undos: int32

  TransientStorage* = object
    slots: PosTable[SlotKey, Slot]
    undos: SharedSeq[Undo]
    last: int32

#######################################################################
# Private helpers
#######################################################################

template hashOf(a: Address): uint64 =
  cast[uint64](hash(a))

template cached(a: Address, h: var uint64): uint64 =
  if h == 0:
    h = hashOf(a)
  h

template slotKey(a: Address, s: UInt256, h: uint64): SlotKey =
  SlotKey(address: unsafeAddr a, slot: unsafeAddr s, addressHash: h)

template indexKey(entry: Slot): SlotKey =
  slotKey(entry.address, entry.slot, entry.addressHash)

func `==`(a, b: SlotKey): bool {.inline.} =
  a.slot[] == b.slot[] and a.address[] == b.address[]

template indexHash(key: SlotKey): uint64 =
  rapidhashNano(cast[ptr array[32, byte]](key.slot)[], key.addressHash)

func init(T: type Slot, key: SlotKey, bucket: int32): T =
  result = Slot(bucket: bucket, undo: -1, addressHash: key.addressHash)
  result.address = key.address[]
  result.slot = key.slot[]

#######################################################################
# Public functions
#######################################################################

template isHashOf*(addressHash: uint64, address: Address): bool =
  addressHash == 0 or addressHash == hashOf(address)

template snapshot*(ts: TransientStorage): TransientSnapshot =
  TransientSnapshot(slots: ts.slots.len, undos: int32(ts.undos.len))

func getStorage*(ts: var TransientStorage, address: Address,
                 addressHash: var uint64, slot: UInt256): UInt256 =
  if ts.last > 0:
    let entry = addr ts.slots[ts.last - 1]
    if entry.slot == slot and entry.address == address:
      return entry.value
  if ts.slots.len == 0:
    return
  let pos = ts.slots.find(slotKey(address, slot, cached(address, addressHash)))
  if pos >= 0:
    ts.last = pos + 1
    return ts.slots[pos].value

proc setStorage*(ts: var TransientStorage, address: Address, addressHash: var uint64,
                 slot, value: UInt256, snapshot: TransientSnapshot) =
  let (pos, added) =
    ts.slots.getOrAdd(slotKey(address, slot, cached(address, addressHash)))
  if added and value.isZero:
    ts.slots.truncate(pos)
    return
  let entry = addr ts.slots[pos]
  if pos < snapshot.slots and entry.undo < snapshot.undos and entry.value != value:
    ts.undos.add Undo(slot: pos, prevUndo: entry.undo, prevValue: entry.value)
    entry.undo = int32(ts.undos.len - 1)
  entry.value = value
  ts.last = pos + 1

proc revert*(ts: var TransientStorage, snapshot: TransientSnapshot) =
  for i in countdown(ts.undos.len - 1, int(snapshot.undos)):
    let entry = addr ts.slots[ts.undos[i].slot]
    entry.value = ts.undos[i].prevValue
    entry.undo = ts.undos[i].prevUndo
  ts.undos.setLen(snapshot.undos)
  ts.slots.truncate(snapshot.slots)
  if ts.last > snapshot.slots:
    ts.last = 0

proc dispose*(ts: var TransientStorage) =
  ts.slots.dispose()
  ts.undos.dispose()
  ts.last = 0
