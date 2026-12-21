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
  stew/byteutils,
  eth/common/[keys, transaction_utils],
  macro_assembler,
  ../execution_chain/[constants, transaction],
  ../execution_chain/common/common,
  ../execution_chain/evm/[state, types, protocol_verifiers],
  ../execution_chain/evm/interpreter/gas_meter,
  ../execution_chain/db/ledger,
  ../execution_chain/core/[eip7702, eip8037],
  ../execution_chain/transaction/call_evm,
  ../execution_chain/transaction/frame_processing {.all.}

const
  wallet = address"0x00000000000000000000000000000000000a0002"
  delegate = address"0x00000000000000000000000000000000000a0003"
  authority = address"0x00000000000000000000000000000000000a0001"
  SetSelfDelegateOp = 0xa7'u8

let
  key = PrivateKey.fromHex(
    "7a28b5ba57c53603b0b07b56bba752f7784bf506fa95edc395f5cf6c7514fe9d")[]
  sender = key.toPublicKey().toCanonicalAddress()

func push20(address: Address): seq[byte] =
  @[0x73'u8] & @(address.data)

proc callAuthority(vmState: BaseVMState): CallResult =
  # A call from `sender` to `authority`, a top-level frame
  let tx = signTransaction(Transaction(
    txType: TxEip1559, chainId: vmState.com.chainId, nonce: 0,
    gasLimit: 90_000, maxFeePerGas: 10.u256, maxPriorityFeePerGas: 1.u256,
    to: Opt.some(authority)), key)
  txCallEvm(tx, sender, vmState, IntrinsicGas(), CallResult)

proc setup(authorityCode: openArray[byte], walletCode: seq[byte]): BaseVMState =
  let vmState = initVMEnv("Bogota")
  vmState.mutateLedger:
    ledger.setBalance(sender, 1_000_000_000_000_000_000.u256)
    ledger.setCode(authority, @authorityCode)
    ledger.setCode(wallet, walletCode)
  vmState

suite "EIP-7851 SETSELFDELEGATE":
  # PUSH20 delegate, SETSELFDELEGATE, then PUSH1 1 PUSH1 0 SSTORE, which only
  # runs if the call frame continues
  let selfDelegate =
    push20(delegate) & @[SetSelfDelegateOp, 0x60, 0x01, 0x60, 0x00, 0x55, 0x00]

  test "records the indicator, ends the call frame, and writes it at the end":
    let vmState = setup(addressToDelegation(wallet), selfDelegate)
    defer: vmState.dispose()
    let res = vmState.callAuthority()
    check not res.isError
    check vmState.ledger.getCode(authority).bytes() ==
      @(addressToDisabledDelegation(delegate))
    check vmState.ledger.getStorage(authority, 0.u256) == 0.u256

  test "recording the indicator the account already holds costs no write gas":
    let
      changing = setup(addressToDelegation(wallet), selfDelegate)
      unchanged = setup(addressToDisabledDelegation(delegate), selfDelegate)
    defer:
      changing.dispose()
      unchanged.dispose()
    # The account delegates to `delegate` in the second case, so give it the
    # same code as `wallet`.
    unchanged.mutateLedger:
      ledger.setCode(delegate, selfDelegate)
    let
      changed = changing.callAuthority()
      same = unchanged.callAuthority()
    check not changed.isError
    check not same.isError
    check changed.gasUsed - same.gasUsed == 9_000

  test "a zero delegate halts":
    let vmState = setup(addressToDelegation(wallet),
      push20(zeroAddress) & @[SetSelfDelegateOp])
    defer: vmState.dispose()
    check vmState.callAuthority().isError
    check vmState.ledger.getCode(authority).bytes() == @(addressToDelegation(wallet))

  test "an account without a delegation indicator halts":
    let vmState = setup(selfDelegate, @[])
    defer: vmState.dispose()
    check vmState.callAuthority().isError
    check vmState.ledger.getCode(authority).bytes() == selfDelegate

proc create(vmState: BaseVMState, initcode: seq[byte]): CallResult =
  # A contract-creation transaction from `sender`, a top-level frame
  let tx = signTransaction(Transaction(
    txType: TxEip1559, chainId: vmState.com.chainId, nonce: 0,
    gasLimit: 1_000_000, maxFeePerGas: 10.u256, maxPriorityFeePerGas: 1.u256,
    payload: initcode), key)
  txCallEvm(tx, sender, vmState, IntrinsicGas(), CallResult)

suite "EIP-7851 SETSELFDELEGATE in initcode":
  let
    selfDelegate = push20(delegate) & @[SetSelfDelegateOp]
    # 4 x PUSH1 0, PUSH20 wallet, GAS, DELEGATECALL, POP
    delegateCallWallet =
      @[0x60'u8, 0, 0x60, 0, 0x60, 0, 0x60, 0] & push20(wallet) & @[0x5a'u8, 0xf4, 0x50]
    indicator = @(addressToDisabledDelegation(delegate))

  test "the creation deposits the indicator as the account's code":
    let vmState = setup(@[], @[])
    defer: vmState.dispose()
    let res = vmState.create(selfDelegate)
    check not res.isError
    check vmState.ledger.getCode(res.contractAddress).bytes() == indicator
    check vmState.ledger.getPendingDelegation(res.contractAddress).isNone

  test "the indicator is charged as a code deposit, without the write gas":
    let
      withIndicator = setup(@[], @[])
      without = setup(@[], @[])
    defer:
      withIndicator.dispose()
      without.dispose()
    let
      deposited = withIndicator.create(selfDelegate)
      # PUSH20 delegate, POP, STOP
      empty = without.create(push20(delegate) & @[0x50'u8, 0x00])
    check not deposited.isError
    check not empty.isError
    # SETSELFDELEGATE against POP, then the code hash and the state of 23 bytes
    check deposited.gasUsed - empty.gasUsed ==
      GasInt((100 - 2) + 6 + 23 * COST_PER_STATE_BYTE)

  test "code that the initcode runs with DELEGATECALL can record it":
    let vmState = setup(@[], selfDelegate)
    defer: vmState.dispose()
    let res = vmState.create(delegateCallWallet & @[0x00'u8])
    check not res.isError
    check vmState.ledger.getCode(res.contractAddress).bytes() == indicator

  test "returned data fails the creation":
    let vmState = setup(@[], selfDelegate)
    defer: vmState.dispose()
    # PUSH1 1, PUSH1 0, RETURN: one byte of return data
    let res = vmState.create(delegateCallWallet & @[0x60'u8, 1, 0x60, 0, 0xf3])
    check res.isError
    check vmState.ledger.getCode(res.contractAddress).len == 0
    check vmState.ledger.getPendingDelegation(res.contractAddress).isNone

suite "EIP-8141 set-delegate operation":
  let
    selector = @[0xca'u8, 0x5e, 0xb5, 0xe1]

  proc run(data: seq[byte], claim = true, msgLength = 32'u8): (uint, GasInt, BaseVMState) =
    # The proof frame claims a secp256k1 signature of `sender` over the
    # signature hash (a zero `msg` resolves to it); claims are checked
    # before frames run, so the proof itself is not verified here.
    var tx = Transaction(
      txType: TxEip8141,
      sender: sender,
      frames: @[TransactionFrame(mode: SENDER_MODE, target: Opt.some(sender), data: data)])
    if claim:
      tx.frames.insert(TransactionFrame(
        mode: PROOF_MODE,
        target: Opt.some(SECP256K1_VERIFIER_ADDRESS),
        data: @[32'u8, msgLength] & @(sender.to(Bytes32).data) &
          newSeq[byte](msgLength.int + 65)), 0)
    let vmState = initVMEnv("Bogota")
    vmState.mutateLedger:
      ledger.setBalance(sender, 1.u256)
    vmState.txCtx.tx = addr tx
    vmState.enableFrame()
    vmState.frameCtx.signatureHash[0 .. 31] = keccak256("signature hash".toBytes).data
    vmState.frameCtx.snapshot.stateGasLeft = 1_000_000
    var gasMeter = GasMeter.init(100_000)
    let status = executeDefaultSetDelegateCode(vmState, tx.frames[^1], gasMeter)
      .expect("no exceptional halt")
    vmState.txCtx.tx = nil
    (status, 100_000 - gasMeter.executionGasLeft, vmState)

  test "selector || delegate records the ECDSA-disabled delegation":
    let (status, gasUsed, vmState) = run(selector & @(delegate.data))
    defer: vmState.dispose()
    check status == FRAME_STATUS_SUCCESS
    check gasUsed == 9_000
    check vmState.ledger.getPendingDelegation(sender) ==
      Opt.some(@(addressToDisabledDelegation(delegate)))

  test "data of another length reverts":
    for data in [selector & @(delegate.data) & @[0'u8],
                 selector & newSeq[byte](12) & @(delegate.data)]:
      let (status, _, vmState) = run(data)
      defer: vmState.dispose()
      check status == FRAME_STATUS_FAILURE
      check vmState.ledger.getPendingDelegation(sender).isNone

  test "a zero delegate reverts":
    let (status, _, vmState) = run(selector & @(zeroAddress.data))
    defer: vmState.dispose()
    check status == FRAME_STATUS_FAILURE

  test "without a secp256k1 claim of the sender it reverts":
    let (status, _, vmState) = run(selector & @(delegate.data), claim = false)
    defer: vmState.dispose()
    check status == FRAME_STATUS_FAILURE
    check vmState.ledger.getPendingDelegation(sender).isNone

  test "a claim over the 40-byte signature hash does not count":
    let (status, _, vmState) = run(selector & @(delegate.data), msgLength = 40)
    defer: vmState.dispose()
    check status == FRAME_STATUS_FAILURE
    check vmState.ledger.getPendingDelegation(sender).isNone
