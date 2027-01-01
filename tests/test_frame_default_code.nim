# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.used.}

import
  std/[json, sequtils, streams, strutils],
  unittest2,
  stew/byteutils,
  eth/common/[keys, receipts],
  ./macro_assembler,
  ./transaction/frame_proofs,
  ../execution_chain/[constants, transaction],
  ../execution_chain/common/common,
  ../execution_chain/core/[eip7702, eip8037],
  ../execution_chain/core/executor/process_transaction,
  ../execution_chain/db/ledger,
  ../execution_chain/evm/[protocol_verifiers, state, types],
  ../execution_chain/evm/tracer/json_tracer

const
  delegate = address"0x00000000000000000000000000000000000a0003"
  recoverer = address"0x00000000000000000000000000000000000a0004"
  # Calls ecRecover with the call data and stores the result in slot 0
  recovererCode = evmByteCode:
    CallDataSize
    Push0
    Push0
    CallDataCopy
    Push1 "0x20" # return size
    Push1 "0xa0" # return offset
    CallDataSize # argument size
    Push0        # argument offset
    Push1 "0x01"
    Gas
    StaticCall
    Pop
    Push1 "0xa0"
    Mload
    Push0
    Sstore

let
  key = PrivateKey.fromHex(
    "7a28b5ba57c53603b0b07b56bba752f7784bf506fa95edc395f5cf6c7514fe9d")[]
  newKey = PrivateKey.fromHex(
    "45a915e4d060149eb4365960e6a7a45f334393093061116b197e3240065ff2d8")[]
  account = key.toPublicKey().toCanonicalAddress()

func keyOf(key: PrivateKey): seq[byte] =
  ## The key of a secp256k1 claim: the address, left-padded
  @(key.toPublicKey().toCanonicalAddress().to(Bytes32).data)

proc senderFrame(data: seq[byte], target = account, flags = 0'u8): TransactionFrame =
  TransactionFrame(mode: SENDER_MODE, flags: flags, target: Opt.some(target),
    gasLimit: 100_000, stateGasLimit: 1_000_000, data: data)

proc setKeyFrame(key: PrivateKey): TransactionFrame =
  senderFrame(@[1'u8] & @(SECP256K1_VERIFIER_ADDRESS.data) & keyOf(key))

proc init(): BaseVMState =
  result = initVMEnv("Bogota2")
  result.blockCtx.gasLimit = 30_000_000
  result.mutateLedger:
    ledger.setBalance(account, 1_000_000_000_000_000_000.u256)
    ledger.setCode(recoverer, recovererCode)

proc run(vmState: BaseVMState, keys: openArray[PrivateKey],
         frames: varargs[TransactionFrame]): seq[FrameReceipt] =
  ## Execute a transaction that proves `keys`, and in which the default code
  ## approves `account` before `frames` run. Returns the receipts of `frames`,
  ## none if the transaction is invalid.
  let
    verify = TransactionFrame(
      mode: VERIFY_MODE, flags: APPROVE_SCOPE_MASK, target: Opt.some(account),
      gasLimit: 20_000)
    tx = Transaction(
      txType: TxEip8141,
      chainId: vmState.com.chainId,
      nonce: vmState.ledger.getNonce(account),
      sender: account,
      maxFeePerGas: 1_000_000_000.u256,
      frames: @[verify] & @frames).withSecp256k1Proofs(keys)
  if vmState.processTransaction(tx, account).isOk:
    result = vmState.frameReceipts[keys.len + 1 .. ^1]

func succeeded(receipts: seq[FrameReceipt]): bool =
  receipts.len > 0 and receipts.allIt(it.status == FRAME_STATUS_SUCCESS)

suite "EIP-8141 default code":
  setup:
    let vmState = init()
    template ledger: LedgerRef = vmState.ledger
    template code: seq[byte] = ledger.getCode(account).bytes()

  teardown:
    vmState.dispose()

  test "set-delegate records the ECDSA-disabled delegation":
    let receipts = vmState.run([key], senderFrame(@[0'u8] & @(delegate.data)))
    check:
      receipts.succeeded
      code == @(addressToDisabledDelegation(delegate))
      # A warm access and the write of the indicator, whose state is new
      receipts[0].gasUsed == GasInt(100 + 9_000)
      receipts[0].stateGasUsed == AUTH_BASE_STATE_GAS.GasInt

  test "set-delegate reverts for data of another length and for a reserved delegate":
    for data in [
        @[0'u8] & @(delegate.data) & @[0'u8],
        @[0'u8] & delegate.data[0 ..< 19],
        @[0'u8] & @(zeroAddress.data),
        @[0'u8] & @(DEFAULT_ACCOUNT.data)]:
      checkpoint data.toHex
      let receipts = vmState.run([key], senderFrame(data))
      check:
        receipts.len == 1
        receipts[0].status == FRAME_STATUS_FAILURE
        receipts[0].gasUsed == 100
        code.len == 0

  test "data with another first byte executes no code":
    let receipts = vmState.run([key],
      senderFrame(@[]), senderFrame(@[3'u8]), senderFrame(@[0xca'u8, 0x5e, 0xb5, 0xe1]))
    check:
      receipts.succeeded
      code.len == 0

  test "set-key makes the account one that only the new key controls":
    check vmState.run([key, newKey], setKeyFrame(newKey)).succeeded
    let stored = @(SECP256K1_VERIFIER_ADDRESS.data) & @[32'u8] & keyOf(newKey) & newSeq[byte](11)
    check:
      code == @(addressToDisabledDelegation(DEFAULT_ACCOUNT))
      ledger.getStorage(account, KEY_SLOT) == UInt256.fromBytesBE(stored[0 ..< 32])
      ledger.getStorage(account, KEY_SLOT + 1) == UInt256.fromBytesBE(stored[32 ..< 64])
      ledger.getStorage(account, KEY_SLOT + 2) == 0.u256

      # The key that the address derives from is of no use anymore.
      vmState.run([key], senderFrame(@[])).len == 0
      vmState.run([newKey], senderFrame(@[])).succeeded

      # The new key can hand the account over, in turn.
      vmState.run([newKey, key], setKeyFrame(key)).succeeded
      vmState.run([newKey], senderFrame(@[])).len == 0
      vmState.run([key], senderFrame(@[0'u8] & @(delegate.data))).succeeded
      code == @(addressToDisabledDelegation(delegate))

  test "set-key reverts unless the transaction proves the new key":
    let receipts = vmState.run([key], setKeyFrame(newKey))
    check:
      receipts.len == 1
      receipts[0].status == FRAME_STATUS_FAILURE
      code.len == 0

  test "a stored key of invalid length controls nothing":
    check vmState.run([key, newKey], setKeyFrame(newKey)).succeeded
    let first = ledger.getStorage(account, KEY_SLOT)
    # The length is byte 20 of the first word.
    for length in [31, 65]:
      ledger.setStorage(account, KEY_SLOT,
        first - (32.u256 shl 88) + (length.u256 shl 88))
      check vmState.run([newKey], senderFrame(@[])).len == 0
    ledger.setStorage(account, KEY_SLOT, first)
    check vmState.run([newKey], senderFrame(@[])).succeeded

  test "the storage accesses of the default code are traced":
    let stream = newStringStream()
    vmState.tracer = newJsonTracer(stream, {}, pretty = false)
    check vmState.run([key, newKey], setKeyFrame(newKey)).succeeded

    # Not enough gas to read the key
    var starved = setKeyFrame(key)
    starved.gasLimit = 101
    check vmState.run([newKey, key], starved).len == 1

    let steps = stream.data.splitLines().filterIt("opName" in it).mapIt(it.parseJson())
    check:
      # The `VERIFY` frame of the second transaction reads the new key.
      steps.mapIt(it["opName"].getStr()) == @["SSTORE", "SSTORE", "SLOAD", "SLOAD", "SLOAD"]
      steps.mapIt("error" in it) == @[false, false, false, false, true]
      steps[1]["storage"].len == 2

  test "ecRecover returns a keyed account's address once it vouches":
    let
      msg = keccak256("message".toBytes)
      sig = key.sign(SkMessage(msg.data)).toRaw()
      input = @(msg.data) & newSeq[byte](31) & @[27 + sig[64]] & sig[0 ..< 64]
      recover = senderFrame(input, recoverer)
      vouch = senderFrame(@[2'u8] & @(keccak256(input).data) & @(1.u256.toBytesBE()))
      retract = senderFrame(@[2'u8] & @(keccak256(input).data) & newSeq[byte](32))

    template recovers(keys: openArray[PrivateKey], frames: varargs[TransactionFrame]): bool =
      check vmState.run(keys, frames).len == frames.len
      ledger.getStorage(recoverer, 0.u256) == UInt256.fromBytesBE(account.data)

    check:
      recovers([key], recover) # An account without code needs no vouch.
      recovers([key, newKey], setKeyFrame(newKey), recover) == false
      recovers([newKey], vouch, recover) # The vouch outlasts its frame,
      recovers([newKey], recover) == false # but not its transaction.
      recovers([newKey], vouch, retract, recover) == false

    # A frame of an atomic batch vouches only if the whole batch succeeds.
    var batched = vouch
    batched.flags = ATOMIC_BATCH_FLAG
    let failing = senderFrame(@[2'u8])
    check:
      recovers([newKey], batched, failing, recover) == false
      recovers([newKey], batched, senderFrame(@[]), recover)
