# Nimbus
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or
# distributed except according to those terms.

{.used.}

import
  stew/byteutils,
  unittest2,
  ../../execution_chain/db/core_db/memory_only,
  ../../execution_chain/common/common,
  ../../execution_chain/stateless/[witness_generation, witness_verification, stateless_execution]

suite "Stateless: Witness Verification":
  setup:
    let
      memDB = newCoreDbRef DefaultDbMemory
      ledger = LedgerRef.init(memDB.baseTxFrame(), false, collectWitness = true)
      code = hexToSeqByte("0x0f572e5295c57f15886f9b263e2f6d2d6c7b5ec6")
      addr1 = address"0x0f572e5295c57f15886f9b263e2f6d2d6c7b5ec6"
      addr2 = address"0x0f572e5295c57f15886f9b263e2f6d2d6c7b5ec7"
      slot1 = 1.u256
      slot2 = 2.u256
      slot3 = 3.u256

    ledger.setBalance(addr1, 10.u256)
    ledger.setCode(addr1, code)
    ledger.setBalance(addr2, 20.u256)
    ledger.setStorage(addr1, slot1, 100.u256)
    ledger.setStorage(addr1, slot2, 200.u256)
    ledger.setStorage(addr1, slot3, 300.u256)
    ledger.persist(clearEmptyAccounts = false, clearWitness = true)

    let
      stateRoot = ledger.getStateRoot()
      header1 = Header(number: 1)
      header2 = Header(number: 2, parentHash: header1.computeBlockHash())
      header3 = Header(number: 3, parentHash: header2.computeBlockHash(), stateRoot: stateRoot)
      header4 = Header(number: 4, parentHash: header3.computeBlockHash())

    ledger.txFrame.persistHeader(header1.computeBlockHash(), header1).expect("success")
    ledger.txFrame.persistHeader(header2.computeBlockHash(), header2).expect("success")
    ledger.txFrame.persistHeader(header3.computeBlockHash(), header3).expect("success")

  teardown:
    ledger.dispose()

  test "Build and verify execution witness":
    discard ledger.getBalance(addr1)
    discard ledger.getCode(addr1)
    discard ledger.getStorage(addr1, slot1)
    discard ledger.getStorage(addr1, slot2)
    discard ledger.getStorage(addr1, slot3)
    discard ledger.getStorage(addr1, 4.u256) # doesn't exist in the state
    discard ledger.getBalance(addr2)
    discard ledger.getStorage(addr2, 1.u256) # doesn't exist in the state
    discard ledger.getBalance(address"0x0f572e5295c57f15886f9b263e2f6d2d6c7b5ec8") # doesn't exist in the state

    let witnessKeys = ledger.getWitnessKeys()
    check witnessKeys.len() == 8

    var witness = Witness.build(witnessKeys, @[], ledger)
    witness.addHeaderHash(header1.computeBlockHash())
    witness.addHeaderHash(header2.computeBlockHash())
    witness.addHeaderHash(header3.computeBlockHash())
    check witness.validateKeys(witnessKeys).isOk()

    let
      executionWitness = ExecutionWitnessWithKeys.build(witness, ledger)
      headersRes = executionWitness.toExecutionWitness().verifyHeaders(header4)

    check:
      headersRes.isOk()
      headersRes[].headers.len() == 3
      headersRes[].headers[0] == header1
      headersRes[].headers[1] == header2
      headersRes[].headers[2] == header3
      headersRes[].hashes == @[
        header1.computeBlockHash(), header2.computeBlockHash(), header3.computeBlockHash()
      ]
    check executionWitness.verifyState(stateRoot).isOk()
