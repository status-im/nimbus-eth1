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
  ../evm/[state, types, precompiles, protocol_verifiers, evm_errors]

proc checkEcdsaDisabledDelegate*(vmState: BaseVMState, delegateAddress: Address): EvmResultVoid =
  if vmState.balTrackerEnabled:
    vmState.balTracker.trackAddressAccess(delegateAddress)

  let code = vmState.ledger.getCode(delegateAddress)
  if delegateAddress == zeroAddress or
     isPrecompile(vmState.fork, delegateAddress) or
     delegateAddress in PROTOCOL_VERIFIERS or
     code.len == 0 or
     code.isDelegation(vmState.fork) or
     vmState.ledger.newlyCreated(zeroAddress):
    return err(evmErr(SelfDelegateToInvalidDelegate))
  ok()
