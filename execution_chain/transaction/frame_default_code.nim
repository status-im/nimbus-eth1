# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms

## The protocol default code of EIP-8141: what a frame other than a proof frame
## runs at an account without code, or at a keyed account.
##
## A keyed account delegates to `DEFAULT_ACCOUNT` with its ECDSA key disabled
## (EIP-7851). The default code authenticates it with the key in its storage,
## and any other account with the secp256k1 key that its address derives from.

{.push raises: [].}

import
  stew/assign2,
  eth/common/transactions,
  ../constants,
  ../core/eip8141,
  ../db/ledger,
  ../evm/[computation, evm_errors, precompiles, protocol_verifiers, stack, state, types],
  ../evm/interpreter/[gas_costs, gas_meter, op_codes, op_handlers]

from ../core/eip7702 import addressToDisabledDelegation
from ../core/eip8037 import CREATE_ACCOUNT_STATE_GAS, AUTH_BASE_STATE_GAS

const
  # The first byte of a `SENDER` frame's data selects its operation.
  SET_DELEGATE_SELECTOR = 0x00'u8
  SET_KEY_SELECTOR      = 0x01'u8
  VOUCH_SELECTOR        = 0x02'u8

  SET_DELEGATE_DATA_LENGTH = 1 + 20      # selector || delegate
  SET_KEY_HEADER_LENGTH    = 1 + 20      # selector || verifier, before the key
  VOUCH_DATA_LENGTH        = 1 + 32 + 32 # selector || key || value

  KEY_HEADER_LENGTH = 20 + 1 # verifier || k, before the key in storage

type
  AccountKey = object
    verifier: Address
    key: seq[byte]

  DefaultCodeOperation* = proc(c: Computation, frame: TransactionFrame): EvmResult[bool]
      {.nimcall, gcsafe, raises: [].}
    ## An operation of the default code, run on the computation of its frame.
    ## The frame reverts if it returns false, and halts if it returns an error.

proc isKeyedAccount(ledger: LedgerRef, address: Address): bool =
  ledger.getCode(address).bytes() == addressToDisabledDelegation(DEFAULT_ACCOUNT)

proc runsDefaultCode*(vmState: BaseVMState, target: Address): bool =
  ## Whether a frame other than a proof frame runs the default code at `target`.
  let codeHash = vmState.ledger.getCodeHash2(target)
  if target in PROTOCOL_VERIFIERS or isPrecompile(vmState.fork, target):
    return false
  codeHash == EMPTY_CODE_HASH or vmState.ledger.isKeyedAccount(target)

# ------------------------------------------------------------------------------
# The key of an account
# ------------------------------------------------------------------------------

proc setHalt(c: Computation, error: EvmErrorObj) =
  c.setError("Default code error: " & $error.code, true)

proc executeStorageOp(c: Computation, op: Op): EvmResultVoid =
  ## Execute `SLOAD` or `SSTORE` on the operands on the stack, as if the account
  ## had code that does.
  c.code.pc += 1
  c.instr = op
  if c.tracingEnabled:
    c.opIndex = c.traceOpCodeStarted(op)
  vmOpHandlers[c.fork][op].run(c).isOkOr:
    if c.tracingEnabled:
      # The tracer takes the error from the computation.
      c.setHalt(error)
      c.traceError()
    return err(error)
  if c.tracingEnabled:
    c.traceOpCodeEnded(op, c.opIndex)
  ok()

proc readKeyWord(c: Computation, index: int): EvmResult[array[32, byte]] =
  ? c.stack.push(KEY_SLOT + index.u256)
  ? c.executeStorageOp(Sload)
  let word = ? c.stack.popInt()
  ok(word.toBytesBE())

proc writeKeyWord(c: Computation, index: int, word: openArray[byte]): EvmResultVoid =
  ? c.stack.push(UInt256.fromBytesBE(word))
  ? c.stack.push(KEY_SLOT + index.u256)
  c.executeStorageOp(Sstore)

proc accountKey(c: Computation): EvmResult[Opt[AccountKey]] =
  ## The key that authenticates the frame's target. A keyed account stores
  ## `verifier || k || key` from `KEY_SLOT` on, padded with zeros to whole
  ## words. Without a valid key length it has no key.
  let account = c.msg.currentTarget
  if not c.vmState.ledger.isKeyedAccount(account):
    return ok(Opt.some(AccountKey(
      verifier: SECP256K1_VERIFIER_ADDRESS, key: @(account.to(Bytes32).data))))

  var stored: array[3 * 32, byte]
  assign(stored.toOpenArray(0, 31), ? c.readKeyWord(0))
  assign(stored.toOpenArray(32, 63), ? c.readKeyWord(1))
  let keyLength = stored[KEY_HEADER_LENGTH - 1].int
  if keyLength notin MIN_CLAIM_FIELD_LENGTH .. MAX_CLAIM_FIELD_LENGTH:
    return ok(Opt.none(AccountKey))

  # Only a key that needs the third word pays for reading it.
  if KEY_HEADER_LENGTH + keyLength > 2 * 32:
    assign(stored.toOpenArray(64, 95), ? c.readKeyWord(2))
  ok(Opt.some(AccountKey(
    verifier: Address.copyFrom(stored, 0),
    key: stored[KEY_HEADER_LENGTH ..< KEY_HEADER_LENGTH + keyLength])))

proc provesKey(vmState: BaseVMState, verifier: Address, key: openArray[byte]): bool =
  ## Whether a proof frame proves, under `verifier`, the claim of `key` over the
  ## signature hash of 32 or of 40 bytes. The verifier decides which it accepts.
  let tx = vmState.getTransaction()
  for msgLength in [32, 40]:
    let claim = encodeClaim(key, vmState.signatureHash.data.toOpenArray(0, msgLength - 1))
    if provesClaim(tx[], vmState.signatureHash, verifier.to(Bytes32), claim):
      return true
  false

proc provesAccountKey(c: Computation): EvmResult[bool] =
  let accountKey = (? c.accountKey()).valueOr:
    return ok(false)
  ok(c.vmState.provesKey(accountKey.verifier, accountKey.key))

# ------------------------------------------------------------------------------
# Operations
# ------------------------------------------------------------------------------

proc verifyOperation(c: Computation, frame: TransactionFrame): EvmResult[bool] =
  ## Approve the scope that the flags of a `VERIFY` frame allow.
  let scope = frame.flags.uint and APPROVE_SCOPE_MASK
  if scope == 0 or frame.data.len != 0:
    return ok(false)
  if not ? c.provesAccountKey():
    return ok(false)
  c.vmState.attemptApproval(frame, scope, c.msg.currentTarget)

proc writeIndicator(c: Computation, delegate: Address): EvmResultVoid =
  ## Give the account the ECDSA-disabled delegation indicator of `delegate`, for
  ## the write gas of `SETSELFDELEGATE`, and state gas for what the state does
  ## not hold yet: the account, or an indicator in its place.
  let
    ledger = c.vmState.ledger
    account = c.msg.currentTarget

  if ledger.isAccountEmpty(account):
    ? c.chargeStateGas(CREATE_ACCOUNT_STATE_GAS, "default code new account")
  ? c.gasMeter.consumeGas(SETSELFDELEGATE_WRITE_GAS, "default code indicator")
  if not ledger.isKeyedAccount(account):
    ? c.chargeStateGas(AUTH_BASE_STATE_GAS, "default code auth base")

  let indicator = @(addressToDisabledDelegation(delegate))
  if c.balTrackerEnabled:
    c.vmState.balTracker.trackCodeChange(account, indicator)
  ledger.setCode(account, indicator)
  ok()

proc setDelegateOperation(c: Computation, frame: TransactionFrame): EvmResult[bool] =
  ## Delegate the sender to the address in the data, with its ECDSA key disabled.
  if frame.data.len != SET_DELEGATE_DATA_LENGTH:
    return ok(false)
  let delegate = Address.copyFrom(frame.data, 1)
  # Only the set-key operation makes an account a keyed account.
  if delegate == zeroAddress or delegate == DEFAULT_ACCOUNT:
    return ok(false)
  if not ? c.provesAccountKey():
    return ok(false)

  ? c.writeIndicator(delegate)
  ok(true)

proc setKeyOperation(c: Computation, frame: TransactionFrame): EvmResult[bool] =
  ## Set the sender's key to the one in the data, which the transaction must also
  ## prove, and make the sender a keyed account if it is not one yet.
  let keyLength = frame.data.len - SET_KEY_HEADER_LENGTH
  if keyLength notin MIN_CLAIM_FIELD_LENGTH .. MAX_CLAIM_FIELD_LENGTH:
    return ok(false)
  if not ? c.provesAccountKey():
    return ok(false)

  let verifier = Address.copyFrom(frame.data, 1)
  if not c.vmState.provesKey(
      verifier, frame.data.toOpenArray(SET_KEY_HEADER_LENGTH, frame.data.high)):
    return ok(false)

  if not c.vmState.ledger.isKeyedAccount(c.msg.currentTarget):
    ? c.writeIndicator(DEFAULT_ACCOUNT)

  # A word that the new key does not use keeps what the previous key left there.
  var stored: array[3 * 32, byte]
  assign(stored.toOpenArray(0, 19), verifier.data)
  stored[KEY_HEADER_LENGTH - 1] = keyLength.byte
  assign(stored.toOpenArray(KEY_HEADER_LENGTH, KEY_HEADER_LENGTH + keyLength - 1),
    frame.data.toOpenArray(SET_KEY_HEADER_LENGTH, frame.data.high))
  for i in 0 ..< (KEY_HEADER_LENGTH + keyLength + 31) div 32:
    ? c.writeKeyWord(i, stored.toOpenArray(i * 32, i * 32 + 31))
  ok(true)

proc vouchOperation(c: Computation, frame: TransactionFrame): EvmResult[bool] =
  ## Write the sender's vouch storage as `VOUCH` does (EIP-8565).
  if frame.data.len != VOUCH_DATA_LENGTH:
    return ok(false)
  if not ? c.provesAccountKey():
    return ok(false)

  ? c.gasMeter.consumeGas(c.gasCosts[Vouch].cost, "default code vouch")
  c.setVouchStorage(
    UInt256.fromBytesBE(frame.data.toOpenArray(1, 32)),
    UInt256.fromBytesBE(frame.data.toOpenArray(33, 64)))
  ok(true)

func defaultCodeOperation*(
    tx: Transaction, frame: TransactionFrame, target: Address): DefaultCodeOperation =
  ## The operation of a frame that runs the default code at `target`, or nil: it
  ## then executes no code, and succeeds like a call to an account without code.
  if frame.mode == VERIFY_MODE:
    return verifyOperation
  if frame.mode != SENDER_MODE or target != tx.sender or frame.data.len == 0:
    return nil
  case frame.data[0]
  of SET_DELEGATE_SELECTOR: setDelegateOperation
  of SET_KEY_SELECTOR: setKeyOperation
  of VOUCH_SELECTOR: vouchOperation
  else: nil

proc execDefaultCode*(
    c: Computation, operation: DefaultCodeOperation, frame: TransactionFrame) =
  ## Run `operation` in place of the code of the frame's top-level call. What it
  ## changed is rolled back if it fails, as for a call.
  if c.tracingEnabled:
    c.prepareTracer()
  c.beginSavePoint()
  let succeeded = operation(c, frame).valueOr:
    c.setHalt(error)
    false
  if succeeded:
    c.commit()
  else:
    if c.isSuccess:
      c.setError(StatusCode.Revert, "Default code reverted", false)
    c.rollback()
