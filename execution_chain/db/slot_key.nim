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
  eth/keccak/rapidhash

type
  SlotKey* = object
    address*: ptr Address
    slot*: ptr UInt256
    addressHash*: uint64

template indexHash*(key: Address): uint64 =
  cast[uint64](hash(key))

template indexHash*(key: SlotKey): uint64 =
  rapidhashNano(cast[ptr array[32, byte]](key.slot)[], key.addressHash)

template init*(T: type SlotKey, a: Address, s: UInt256, h: uint64): SlotKey =
  SlotKey(address: unsafeAddr a, slot: unsafeAddr s, addressHash: h)

template init*(T: type SlotKey, a: Address, s: UInt256): SlotKey =
  SlotKey.init(a, s, indexHash(a))

func `==`*(a, b: SlotKey): bool {.inline.} =
  a.slot[] == b.slot[] and a.address[] == b.address[]
