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
  eth/common/[base, hashes]

export base, hashes

type
  DBKeyKind* = enum
    # Careful - changing the assigned ordinals will break existing databases
    genericHash = 0
    blockNumberToHash = 1
    blockHashToScore = 2
    transactionHashToBlock = 3
    canonicalHeadHash = 4
    slotHashToSlot = 5
    contractHash = 6 # Deprecated - code without its jumpdest bitmap, kept for existing databases
    dataDirId = 7 # Deprecated - keep to avoid reuse which might breaking existing databases
    fcuNumAndHash = 8
    fcState = 9
    beaconHeader = 10
    wdKey = 11
    witness = 12
    blockAccessList = 13
    tail = 14
    prunerState = 15
    txFrame = 16
    balTail = 17
    firstBlockHash = 18
    blockDataRefs = 19
    contractCode = 20
    beaconHash = 21

  DbKey* = object
    # The first byte stores the key type. The rest are key-specific values
    data*: array[33, byte]
    dataEndPos*: uint8 # the last populated position in the data

  HashIndexKey* = array[34, byte]

func genericHashKey*(h: Hash32): DbKey {.inline.} =
  result.data[0] = byte ord(genericHash)
  result.data[1 .. 32] = h.data
  result.dataEndPos = uint8 32

func blockHashToScoreKey*(h: Hash32): DbKey {.inline.} =
  result.data[0] = byte ord(blockHashToScore)
  result.data[1 .. 32] = h.data
  result.dataEndPos = uint8 32

func transactionHashToBlockKey*(h: Hash32): DbKey {.inline.} =
  result.data[0] = byte ord(transactionHashToBlock)
  result.data[1 .. 32] = h.data
  result.dataEndPos = uint8 32

func blockNumberToHashKey*(u: BlockNumber): DbKey {.inline.} =
  result.data[0] = byte ord(blockNumberToHash)
  doAssert sizeof(u) <= 32
  copyMem(addr result.data[1], unsafeAddr u, sizeof(u))
  result.dataEndPos = uint8 sizeof(u)

template isBlockNumberToHashKey*(key: openArray[byte]): bool =
  key.len == sizeof(BlockNumber) + 1 and key[0] == byte(ord(blockNumberToHash))

template blockNumberFromHashKey*(key: openArray[byte]): BlockNumber =
  var res {.noinit.}: BlockNumber
  copyMem(addr res, unsafeAddr key[1], sizeof(BlockNumber))
  res

func canonicalHeadHashKey*(): DbKey {.inline.} =
  result.data[0] = byte ord(canonicalHeadHash)
  result.dataEndPos = 1

func tailIdKey*(): DbKey {.inline.} =
  result.data[0] = byte ord(tail)
  result.dataEndPos = 1

func prunerStateKey*(): DbKey {.inline.} =
  result.data[0] = byte ord(prunerState)
  result.dataEndPos = 1

func balTailKey*(): DbKey {.inline.} =
  result.data[0] = byte ord(balTail)
  result.dataEndPos = 1

func txFrameKey*(h: Hash32): DbKey {.inline.} =
  result.data[0] = byte ord(txFrame)
  result.data[1 .. 32] = h.data
  result.dataEndPos = 32

func blockDataRefsKey*(h: Hash32): DbKey {.inline.} =
  result.data[0] = byte ord(blockDataRefs)
  result.data[1 .. 32] = h.data
  result.dataEndPos = 32

func slotHashToSlotKey*(h: Hash32): DbKey {.inline.} =
  result.data[0] = byte ord(slotHashToSlot)
  result.data[1 .. 32] = h.data()
  result.dataEndPos = uint8 32

func legacyContractHashKey*(h: Hash32): DbKey {.inline.} =
  result.data[0] = byte ord(contractHash)
  result.data[1 .. 32] = h.data
  result.dataEndPos = uint8 32

func contractCodeKey*(h: Hash32): DbKey {.inline.} =
  result.data[0] = byte ord(contractCode)
  result.data[1 .. 32] = h.data
  result.dataEndPos = uint8 32

template uint64KeyImpl(keyEnum) =
  result.data[0] = byte ord(keyEnum)
  doAssert sizeof(u) <= 32
  when nimvm:
    for i in 0..<sizeof(u):
      result.data[i+1] = byte((u shr (i * 8)) and 0xff)
  else:
    copyMem(addr result.data[1], unsafeAddr u, sizeof(u))
  result.dataEndPos = uint8 sizeof(u)

func fcuKey*(u: uint64): DbKey {.inline.} =
  uint64KeyImpl(fcuNumAndHash)

func hashIndexKey*(hash: Hash32, index: uint16): HashIndexKey =
  result[0..31] = hash.data
  result[32] = byte(index and 0xFF)
  result[33] = byte((index shr 8) and 0xFF)

func beaconHeaderKey*(u: BlockNumber): DbKey =
  uint64KeyImpl(beaconHeader)

func fcStateKey*(u: uint64): DbKey {.inline.} =
  uint64KeyImpl(fcState)

func withdrawalsKey*(h: Hash32): DbKey {.inline.} =
  result.data[0] = byte ord(wdKey)
  result.data[1 .. 32] = h.data
  result.dataEndPos = uint8 32

func blockHashToWitnessKey*(h: Hash32): DbKey {.inline.} =
  result.data[0] = byte ord(witness)
  result.data[1 .. 32] = h.data
  result.dataEndPos = uint8 32

func blockHashToBlockAccessListKey*(h: Hash32): DbKey {.inline.} =
  result.data[0] = byte ord(blockAccessList)
  result.data[1 .. 32] = h.data
  result.dataEndPos = uint8 32

func firstBlockHashKey*(): DbKey {.inline.} =
  result.data[0] = byte ord(firstBlockHash)
  result.dataEndPos = 1

func beaconHashKey*(h: Hash32): DbKey =
  result.data[0] = byte ord(beaconHash)
  result.data[1 .. 32] = h.data
  result.dataEndPos = uint8 32

template toOpenArray*(k: DbKey): openArray[byte] =
  k.data.toOpenArray(0, int(k.dataEndPos))

func `==`*(a, b: DbKey): bool {.inline.} =
  a.toOpenArray == b.toOpenArray
