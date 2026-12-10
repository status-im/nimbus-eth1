# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms

{.push raises: [].}

import
  std/[tables],
  stint,
  eth/common/[addresses, base, hashes]

from eth/common/receipts import FrameReceipt

export FrameReceipt

type
  AccountSlot* = object
    address*: Address
    slot*   : UInt256

  FrameSnapshotRef* = ref object
    currentFrameIndex*: int
    receipts*         : seq[FrameReceipt]
    payer*            : Opt[Address]
    senderApproved*   : bool
    stateGasLeft*     : GasInt
    ocOwners*         : Table[AccountSlot, int]

  FrameContext* = object
    signatureHash*   : Hash32
    standardGasLimit*: GasInt
    maxCost*         : UInt256
    snapshot*        : FrameSnapshotRef
    error*           : string

const
  SET_DELEGATE_SELECTOR* = address"0x00000000000000000000000000000000ca5eb5e1"
  SET_DELEGATE_DATA_LENGTH* = 36

func hash*(v: AccountSlot): Hash {.inline.} =
  var h: Hash = 0
  h = h !& hash(v.address)
  h = h !& hash(v.slot)
  result = !$h
