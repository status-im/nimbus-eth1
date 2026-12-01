# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  ../db/ledger,
  ../common/common,
  ../evm/[state, types],
  ../block_access_list/bal_tracker

proc bumpZeroNonceStorageAccounts*(vmState: BaseVMState) =
  let
    ledger = vmState.ledger
  if vmState.balTrackerEnabled:
    let
      balTracker = vmState.balTracker
    doAssert balTracker.currentBlockAccessIndex == 0
    for account in vmState.com.zeroNonceStorageAccounts:
      balTracker.trackNonceChange(account, 1)
      ledger.setNonce(account, 1)
  else:
    for account in vmState.com.zeroNonceStorageAccounts:
      ledger.setNonce(account, 1)
