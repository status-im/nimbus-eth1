# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except according to those terms.

{.used.}

import
  unittest2,
  eth/common/[addresses, transactions],
  ../execution_chain/db/core_db/memory_only,
  ../execution_chain/db/ledger,
  ../execution_chain/common/common,
  ../execution_chain/evm/[state, types],
  ../execution_chain/core/keyed_nonces,
  ../tools/common/helpers

const
  nonceManager = address"8250968c12e01a19d6f667b9b2f3b3a4d0e51cb7"
  sender = address"0000000000000000000000000000000000001000"

proc newVmState(): BaseVMState =
  let
    conf = getChainConfig("Cancun").expect("ok")
    com = CommonRef.new(newCoreDbRef DefaultDbMemory, config = conf)
  BaseVMState.new(
    Header(number: 1'u64, stateRoot: EMPTY_ROOT_HASH), Header(), com, com.db.baseTxFrame()
  )

suite "EIP-8250 keyed nonces":
  # Key 1 at sequence 0 reads as unused, so only the manager's code can reject it.
  let tx = Transaction(txType: TxEip8141, sender: sender, nonce: 0, nonceKeys: @[1.u256])

  test "the canonical nonce manager accepts a fresh key":
    let vmState = newVmState()
    defer:
      vmState.dispose()
    vmState.ledger.setNonce(nonceManager, 1)
    vmState.ledger.setCode(nonceManager, @[0x60'u8, 0x00, 0x60, 0x00, 0xfd])
    check checkNonceSet(vmState, tx).isOk

  # Each case breaks the activation requirement in one way:
  #
  #     absent          : no account at the manager address
  #     without code    : an account with a balance but no code
  #     with other code : an account whose code is not the canonical code
  for name in ["absent", "without code", "with other code"]:
    test "a keyed transaction is invalid with the nonce manager " & name:
      let vmState = newVmState()
      defer:
        vmState.dispose()
      if name == "without code":
        vmState.ledger.addBalance(nonceManager, 1.u256, checkEmptyAccount = false)
      elif name == "with other code":
        vmState.ledger.setNonce(nonceManager, 1)
        vmState.ledger.setCode(nonceManager, @[0x00'u8])
      check checkNonceSet(vmState, tx) == Result[void, string].err("nonce manager missing")
