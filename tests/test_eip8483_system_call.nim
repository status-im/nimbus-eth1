# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

import
  unittest2,
  results,
  macro_assembler,
  ../execution_chain/constants,
  ../execution_chain/evm/state,
  ../execution_chain/db/ledger,
  ../execution_chain/core/executor/process_transaction

suite "EIP-8483 system calls":
  test "a block is invalid without code at the validator PQ registration contract":
    let vmState = initVMEnv("Bogota")
    defer: vmState.dispose()
    check vmState.processValidatorPQRegistrationRequests().isErr

  test "a block is invalid without code at the builder PQ registration contract":
    let vmState = initVMEnv("Bogota")
    defer: vmState.dispose()
    check vmState.processBuilderPQRegistrationRequests().isErr

  test "a contract with code is called":
    let vmState = initVMEnv("Bogota")
    defer: vmState.dispose()
    vmState.mutateLedger:
      ledger.setCode(VALIDATOR_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS, @[0x00'u8]) # STOP
      ledger.setCode(BUILDER_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS, @[0x00'u8])
    check vmState.processValidatorPQRegistrationRequests().isOk
    check vmState.processBuilderPQRegistrationRequests().isOk
