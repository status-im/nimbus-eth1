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
  stew/assign2,
  eth/common/transactions,
  eth/common/receipts,
  eth/common/accounts,
  ../evm/state,
  ../evm/evm_errors,
  ../evm/interpreter/gas_meter,
  ../evm/interpreter/gas_costs,
  ../evm/precompiles,
  ../evm/computation,
  ../evm/interpreter_dispatch,
  ../evm/protocol_verifiers,
  ../core/eip8141,
   ./call_types

from ../core/eip4844 import getBlobBaseFee, getTotalBlobGas
from ../core/eip7702 import parseDelegationAddress, addressToDisabledDelegation
from ../core/eip8037 import CREATE_ACCOUNT_STATE_GAS, AUTH_BASE_STATE_GAS

proc provesSecp256k1Signature(vmState: BaseVMState, address: Address): bool =
  # The 66-byte claim `0x2020 || leftpad32(address) || compute_sig_hash(tx)`
  # under `SECP256K1_VERIFIER`.
  provesClaim(
    vmState.getTransaction()[],
    vmState.signatureHash,
    SECP256K1_VERIFIER_ADDRESS.to(Bytes32),
    encodeClaim(address.to(Bytes32).data, vmState.signatureHash.signatureHash32.data)
  )

proc provesDefaultCodeSignature(vmState: BaseVMState,
                                frame: TransactionFrame,
                                resolvedTarget: Address): bool =
  if frame.data.len != 0:
    return false
  provesSecp256k1Signature(vmState, resolvedTarget)

proc executeDefaultVerifyCode(vmState: BaseVMState,
                              frame: TransactionFrame,
                              resolvedTarget: Address): EvmResult[uint] =
  let
    allowedScope = frame.flags.uint and APPROVE_SCOPE_MASK

  # The frame is not allowed to approve anything.
  if allowedScope == 0:
    return ok(FRAME_STATUS_FAILURE)

  if not vmState.provesDefaultCodeSignature(frame, resolvedTarget):
    return ok(FRAME_STATUS_FAILURE)

  let approved = ? vmState.attemptApproval(frame, allowedScope, resolvedTarget)
  if not approved:
    return ok(FRAME_STATUS_FAILURE)

  ok(FRAME_STATUS_SUCCESS)

func gasAccountCheck(ledger: LedgerRef; address: Address): GasInt =
  if not ledger.inAccessList(address):
    ledger.accessList(address)
    COLD_ACCOUNT_ACCESS_8038
  else:
    WARM_ACCESS

proc resolveDelegatedCodeAddress(vmState: BaseVMState,
                                 msg: Message,
                                 gasMeter: var GasMeter): EvmResult[CodeBytesRef] =
  # Avoid accessing ledger if it's a precompile address
  if isPrecompile(vmState.fork, msg.codeAddress):
    if vmState.balTrackerEnabled:
      vmState.balTracker.trackAddressAccess(msg.codeAddress)
    msg.flags.incl MsgFlags.Precompile
    return ok(CodeBytesRef(nil))

  if vmState.balTrackerEnabled:
    vmState.balTracker.trackAddressAccess(msg.codeAddress)

  let
    ledger = vmState.ledger
    code = ledger.getCode(msg.codeAddress)

  if msg.codeAddress in PROTOCOL_VERIFIERS:
    return ok(code)

  let
    delegateTo = parseDelegationAddress(code, vmState.fork).valueOr:
      return ok(code)
    accessGas = ledger.gasAccountCheck(delegateTo)

  ? gasMeter.consumeGas(accessGas, "resolveDelegatedCodeAddress")
  msg.flags.incl MsgFlags.Delegated
  msg.delegateTo = delegateTo

  if vmState.balTrackerEnabled:
    vmState.balTracker.trackAddressAccess(delegateTo)
  ok(vmState.readOnlyLedger.getCode(delegateTo))

proc createEVMFromFrame(vmState: BaseVMState,
                        frame: TransactionFrame,
                        gasMeter: var GasMeter,
                        resolvedTarget: Address): EvmResult[Computation] =
  let
    ledger = vmState.ledger

  if frame.value.isZero.not and ledger.isAccountEmpty(resolvedTarget):
    ? vmState.chargeFrameStateGas(CREATE_ACCOUNT_STATE_GAS, "create EVM from frame")

  let
    isStaticFrame = frame.mode == VERIFY_MODE
    msg = Message(
      kind:              CallKind.Call,
      gas:               0,
      stateGasReservoir: 0,
      currentTarget:     resolvedTarget,
      codeAddress:       resolvedTarget,
      delegateTo:        resolvedTarget,
      sender:            vmState.txCtx.origin,
      value:             frame.value,
      flags:             if isStaticFrame: {MsgFlags.Static}
                         else: {}
    )

  msg.borrowData(frame.data)
  let
    code = ? resolveDelegatedCodeAddress(vmState, msg, gasMeter)
    evm = newComputation(vmState, false, msg, gasMeter, code)

  vmState.captureStart(evm, vmState.txCtx.origin, resolvedTarget,
                       false, frame.data,
                       frame.gasLimit, frame.value)
  ok(evm)

const
  SET_DELEGATE_DATA_LENGTH = 24
  SET_DELEGATE_SELECTOR = [0xca.byte, 0x5e, 0xb5, 0xe1]

proc executeDefaultSetDelegateCode(
     vmState: BaseVMState,
     frame: TransactionFrame,
     gasMeter: var GasMeter): EvmResult[uint] =
  ## The set-delegate operation of the default code: `frame.data` is
  ## `SET_DELEGATE_SELECTOR || delegate`.
  if frame.data.len != SET_DELEGATE_DATA_LENGTH:
    return ok(FRAME_STATUS_FAILURE)

  let
    delegateAddress = Address.copyFrom(frame.data, 4)
    tx = vmState.getTransaction()

  if delegateAddress == zeroAddress:
    return ok(FRAME_STATUS_FAILURE)

  if not vmState.provesSecp256k1Signature(tx.sender):
    return ok(FRAME_STATUS_FAILURE)

  if vmState.ledger.isAccountEmpty(tx.sender):
    ? vmState.chargeFrameStateGas(CREATE_ACCOUNT_STATE_GAS,
        "executeDefaultSetDelegateCode new account")

  ? gasMeter.consumeGas(SETSELFDELEGATE_WRITE_GAS, "executeDefaultSetDelegateCode")
  ? vmState.chargeFrameStateGas(AUTH_BASE_STATE_GAS,
      "executeDefaultSetDelegateCode auth base")

  # Written when the frame ends
  vmState.ledger.setPendingDelegation(tx.sender,
    addressToDisabledDelegation(delegateAddress))

  ok(FRAME_STATUS_SUCCESS)

proc executeFrame(vmState: BaseVMState,
                  frame: TransactionFrame): int64 =
  let
    tx = vmState.getTransaction()
    resolvedTarget = resolveFrameTarget(tx[], frame)

  # Checkpoint at frame entry, before any charge: a failing frame's
  # state gas restores to here, and any edits it made to earlier
  # receipts are undone with it.

  let
    entrySnapshot = vmState.copyFrameContext()
    stateBudget = frame.stateGasLimit
    executionBudget = frame.gasLimit
    ledger = vmState.ledger

  var
    gasMeter = GasMeter.init(executionBudget)

  # Warm up the frame's access sets
  ledger.accessList(vmState.coinbase)

  # Adds the correct subset of precompiles.
  for c in activePrecompiles(vmState.fork):
    ledger.accessList(c)

  # Charge the resolved target's access
  let
    accessGas = ledger.gasAccountCheck(resolvedTarget)

  gasMeter.consumeGas(accessGas, "executeFrame").isOkOr:
    vmState.frameOutcomeFailure(executionBudget)
    return

  if vmState.balTrackerEnabled:
    vmState.balTracker.trackAddressAccess(resolvedTarget)
  let targetCodeHash = ledger.getCodeHash2(resolvedTarget)

  if frame.mode == VERIFY_MODE and
     resolvedTarget notin PROTOCOL_VERIFIERS and
     not isPrecompile(vmState.fork, resolvedTarget) and
     targetCodeHash == EMPTY_CODE_HASH:

    let
      status = executeDefaultVerifyCode(vmState, frame, resolvedTarget).valueOr:
        vmState.restoreFrameContext(entrySnapshot)
        vmState.frameOutcomeFailure(executionBudget)
        return

    vmState.frameOutcome(status,
      executionBudget - gasMeter.executionGasLeft,
      stateBudget - vmState.frameStateGasLeft,
    )
    return

  if frame.value.isZero.not:
    if vmState.balTrackerEnabled:
      vmState.balTracker.trackAddressAccess(vmState.txCtx.origin)
    let
      callerBalance = ledger.getBalance(vmState.txCtx.origin)
    if callerBalance < frame.value:
      vmState.frameOutcomeFailure(executionBudget - gasMeter.executionGasLeft)
      return

  func hasSetDelegateSelector(data: openArray[byte]): bool =
    data.len >= SET_DELEGATE_SELECTOR.len and
      data.toOpenArray(0, SET_DELEGATE_SELECTOR.len - 1) == SET_DELEGATE_SELECTOR

  if frame.mode == SENDER_MODE and
      resolvedTarget == tx.sender and
      targetCodeHash == EMPTY_CODE_HASH and
      hasSetDelegateSelector(frame.data):
    var
      accessListSnapshot = ledger.copyAccessList()
    let
      status = executeDefaultSetDelegateCode(vmState, frame, gasMeter).valueOr:
        vmState.restoreFrameContext(entrySnapshot)
        vmState.frameOutcomeFailure(executionBudget)
        ledger.restoreAccessList(accessListSnapshot)
        return

    if status == FRAME_STATUS_SUCCESS:
      vmState.commitPendingDelegations()
    else:
      ledger.restoreAccessList(accessListSnapshot)

    vmState.frameOutcome(status,
      executionBudget - gasMeter.executionGasLeft,
      stateBudget - vmState.frameStateGasLeft,
    )
    return

  let
    evm = createEVMFromFrame(vmState, frame, gasMeter, resolvedTarget).valueOr:
      vmState.restoreFrameContext(entrySnapshot)
      vmState.frameOutcomeFailure(executionBudget)
      return

  # Frame Transaction only execute `call`, not `create`
  execCallOrCreate(evm)

  if evm.isError:
    # The frame failed: `process_call` rolled its state gas back
    # to the call, and this restore extends the rollback over the
    # frame-entry charge.
    vmState.restoreFrameContext(entrySnapshot)
    if frame.mode == VERIFY_MODE:
      vmState.frameCtx.error = move(evm.error.info)

  if evm.shouldBurnGas:
    evm.gasMeter.burnGas()

  let
    executionGasUsed = executionBudget - evm.gasMeter.executionGasLeft
    stateGasUsed = stateBudget - vmState.frameStateGasLeft

  evm.vmState.captureEnd(evm, evm.output, executionGasUsed, evm.errorOpt)

  if evm.isSuccess:
    vmState.commitPendingDelegations()
    vmState.frameOutcomeSuccess(executionGasUsed, stateGasUsed, evm.logEntries)
    let refundCounter = evm.gasMeter.refundCounter
    evm.dispose()
    refundCounter
  else:
    vmState.frameOutcomeFailure(executionGasUsed, stateGasUsed)
    evm.dispose()
    0

proc verifyClaim(vmState: BaseVMState, frame: TransactionFrame): bool =
  ## Evaluate a proof frame's verifier, returning whether its claim holds.
  ##
  ## The input is the claim, as `resolve_claim` returns it with both length
  ## bytes, followed by the proof. A protocol verifier is evaluated
  ## natively: if the frame's gas does not cover the verifier's cost, the
  ## claim fails without verification, and otherwise it holds if the
  ## verifier accepts the input. A protocol verifier does not enter the
  ## block access list. Any other verifier is called in the pure context;
  ## its claim holds if the call succeeds, whatever it returns.
  ##
  ## The frame has its own access sets, holding only the precompiles and
  ## the protocol verifiers, so a contract verifier is always charged cold
  ## and nothing stays warm for later frames. A verifier that is a
  ## precompile, has no code, or has a delegation indicator, fails.
  let
    tx = vmState.getTransaction()
    verifier = resolveFrameTarget(tx[], frame)
    ledger = vmState.ledger

  var
    gasMeter = GasMeter.init(frame.gasLimit)
    # TODO: Optimize without copying?
    accessListSnapshot = ledger.copyAccessList()

  defer:
    ledger.restoreAccessList(accessListSnapshot)

  for c in activePrecompiles(vmState.fork):
    ledger.accessList(c)

  for c in PROTOCOL_VERIFIERS:
    ledger.accessList(c)

  # The proof frame's own access sets hold only the active precompiles and the
  # protocol verifiers, whatever else the transaction has warmed.
  let accessGas: GasInt =
    if verifier in PROTOCOL_VERIFIERS or isPrecompile(vmState.fork, verifier):
      WARM_ACCESS
    else:
      ledger.accessList(verifier)
      COLD_ACCOUNT_ACCESS_8038

  gasMeter.consumeGas(accessGas, "verifyClaim 1").isOkOr:
    return false

  let
    claim = resolveClaim(frame.data, vmState.signatureHash)
    protocolVerifier = getProtocolVerifier(verifier)
  var input = newSeqUninit[byte](frame.data.len)
  assign(input.toOpenArray(0, claim.len - 1), claim)
  assign(input.toOpenArray(claim.len, input.high),
    frame.data.toOpenArray(claim.len, frame.data.high))

  if protocolVerifier.isSome:
    gasMeter.consumeGas(protocolVerifier[].gasCost, "verifyClaim 2").isOkOr:
      return false
    return protocolVerifier[].verify(input)

  if isPrecompile(vmState.fork, verifier):
    return false

  if vmState.balTrackerEnabled:
    vmState.balTracker.trackAddressAccess(verifier)

  let
    code = ledger.getCode(verifier)

  if code.len == 0:
    return false

  if code.isDelegation(vmState.fork):
    return false

  let
    msg = Message(
      kind:              CallKind.Call,
      gas:               0,
      stateGasReservoir: 0,
      currentTarget:     verifier,
      codeAddress:       verifier,
      delegateTo:        verifier,
      sender:            FRAME_ENTRY_POINT,
      value:             0.u256,
      flags:             {MsgFlags.Static}
    )

  msg.borrowData(input)
  let
    evm = newComputation(vmState, false, msg, gasMeter, code)

  execCallOrCreate(evm)
  evm.dispose()
  evm.isSuccess

type
  AtomicBatch = object
    firstFrameIndex: int
    stateSnapshot  : LedgerSpRef
    frameSnapshot  : FrameSnapshotRef
    refundCounter  : int64

  TransactionOutput = object
    gasLeft     : GasInt
    stateGasLeft: GasInt
    stateGasUsed: GasInt

template unrollBatch(vmState: BaseVMState, batch: var AtomicBatch) =
  let
    snapshot = vmState.frameCtx.snapshot

  if vmState.balTrackerEnabled:
    vmState.balTracker.rollbackCallFrame()
  vmState.ledger.rollback(batch.stateSnapshot)
  vmState.restoreFrameContext(batch.frameSnapshot)
  vmState.refundCounter = batch.refundCounter

  # Logs emptied and state gas zeroed.
  # Frame consumed gas remains charged.
  for i in 0..<batch.firstFrameIndex:
    snapshot.receipts[i] = move vmState.frameCtx.snapshot.receipts[i]

  for i in batch.firstFrameIndex..<snapshot.receipts.len:
    snapshot.receipts[i].stateGasUsed = 0
    snapshot.receipts[i].logs.setLen(0)

  vmState.frameCtx.snapshot.receipts = move(snapshot.receipts)

  batch.stateSnapshot = nil
  batch.frameSnapshot = nil

proc unrollAtomicBatch(vmState: BaseVMState, batch: var AtomicBatch) =
  # Static validity bans approval scopes on batch frames, so the
  # unroll can never move the approval context.
  doAssert vmState.payer == batch.frameSnapshot.payer
  doAssert vmState.senderApproved == batch.frameSnapshot.senderApproved
  unrollBatch(vmState, batch)

proc commitAtomicBatch(vmState: BaseVMState, batch: var AtomicBatch) =
  if vmState.balTrackerEnabled:
    vmState.balTracker.commitCallFrame()
  vmState.ledger.commit(batch.stateSnapshot)
  batch.stateSnapshot = nil
  batch.frameSnapshot = nil

proc rollbackOnError(vmState: BaseVMState, batch: var AtomicBatch) =
  if vmState.balTrackerEnabled:
    vmState.balTracker.rollbackCallFrame()
  vmState.ledger.rollback(batch.stateSnapshot)
  batch.stateSnapshot = nil
  batch.frameSnapshot = nil

proc processFrames(vmState: BaseVMState): Result[TransactionOutput, string] =
  let
    tx = vmState.getTransaction()
    ledger = vmState.ledger

  vmState.txLogs.setLen(0)
  ledger.accessList(tx.sender)

  var
    openBatch = Opt.none(AtomicBatch)
    skipBatch = false
    loopError: string

  template breakLoopErr(msg: string) =
    loopError = msg
    break

  for index, frame in tx.frames:
    vmState.frameCtx.snapshot.currentFrameIndex = index
    let
      hasBatchFlag = (frame.flags and ATOMIC_BATCH_FLAG) != 0

    if hasBatchFlag and openBatch.isNone:
      if vmState.balTrackerEnabled:
        vmState.balTracker.beginCallFrame()
      openBatch = Opt.some(AtomicBatch(
        firstFrameIndex: index,
        stateSnapshot  : ledger.beginSavePoint(),
        frameSnapshot  : vmState.copyFrameContext(),
        refundCounter  : vmState.refundCounter,
      ))

    if skipBatch:
      # A frame of a failed atomic batch never executes; its
      # zero-usage receipt makes its allotted gas — in both
      # dimensions — count as unused.
      vmState.frameOutcomeSkipped()
      if not hasBatchFlag:
        openBatch = Opt.none(AtomicBatch)
        skipBatch = false
      continue

    if frame.mode == SENDER_MODE and not vmState.senderApproved:
      breakLoopErr("SENDER frame before execution approval")

    # The ORIGIN opcode returns the frame's caller at every call depth.
    if frame.mode == SENDER_MODE:
      vmState.txCtx.origin = tx.sender
    else:
      vmState.txCtx.origin = FRAME_ENTRY_POINT

    # Seed the frame's state gas pool from its declared budget.
    vmState.frameCtx.snapshot.stateGasLeft = frame.stateGasLimit

    if frame.mode == PROOF_MODE:
      if not vmState.verifyClaim(frame):
        breakLoopErr("proof frame claim does not hold")
      # A proof frame is charged its full execution budget, so its
      # usage does not depend on the proof.
      vmState.frameOutcome(FRAME_STATUS_SUCCESS, frame.gasLimit, 0)
      continue

    var
      # TODO: Optimize without copying?
      accessListSnapshot = ledger.copyAccessList()
      selfDestructSnapshot = ledger.copySelfDestruct()

    let
      refundCounter = executeFrame(vmState, frame)
      receipt = vmState.latestFrameReceipt()

    if receipt.status == FRAME_STATUS_FAILURE:
      ledger.restoreAccessList(accessListSnapshot)
      ledger.restoreSelfDestruct(selfDestructSnapshot)
      if frame.mode == VERIFY_MODE:
        breakLoopErr("VERIFY frame failed: " & vmState.frameCtx.error)

    vmState.refundCounter += refundCounter

    let
      terminatesBatch = openBatch.isSome and not hasBatchFlag

    if receipt.status == FRAME_STATUS_FAILURE and openBatch.isSome:
      vmState.unrollAtomicBatch(openBatch.value)
      if terminatesBatch:
        openBatch = Opt.none(AtomicBatch)
      else:
        skipBatch = true
    elif terminatesBatch:
      vmState.commitAtomicBatch(openBatch.value)
      openBatch = Opt.none(AtomicBatch)

  if loopError.len > 0:
    if openBatch.isSome:
      vmState.rollbackOnError(openBatch.value)
    return err(move loopError)

  if vmState.payer.isNone:
    return err("no frame approved gas payment")

  for receipt in vmState.frameCtx.snapshot.receipts:
    vmState.txLogs.add receipt.logs

  # Settle both dimensions from the final receipts; every frame has
  # exactly one.
  var
    unusedExecutionGas = 0.GasInt
    unusedStateGas = 0.GasInt
    stateGasUsed = 0.GasInt

  for i in 0..<tx.frames.len:
    let
      frame = tx.frames[i].addr
      receipt = vmState.frameCtx.snapshot.receipts[i].addr

    unusedExecutionGas += frame.gasLimit - receipt.gasUsed
    unusedStateGas += frame.stateGasLimit - receipt.stateGasUsed
    stateGasUsed += receipt.stateGasUsed

  ok(TransactionOutput(
    gasLeft     : unusedExecutionGas,
    stateGasLeft: unusedStateGas,
    stateGasUsed: stateGasUsed,
  ))

type
  GasSettlement* = object
    gasUsed*         : GasInt
    executionGasUsed*: GasInt
    stateGasUsed*    : GasInt

func settleFrameTransactionGas(
        standardGasLimit: GasInt,
        calldataFloor: GasInt,
        txUnusedGas: GasInt,
        refundCounter: GasInt,
        txStateGas: GasInt): GasSettlement =
  let
    gasUsedBeforeRefund = standardGasLimit - txUnusedGas
    appliedRefund = min(refundCounter, gasUsedBeforeRefund div 5)
    gasUsedAfterRefund = gasUsedBeforeRefund - appliedRefund
    payerExecutionGasUsed = GasInt(
      max(
        int64(gasUsedAfterRefund) - int64(txStateGas),
        int64(calldataFloor)
      )
    )
    blockExecutionGasUsed = max(
      gasUsedBeforeRefund - txStateGas,
      calldataFloor
    )

  GasSettlement(
    gasUsed         : payerExecutionGasUsed + txStateGas,
    executionGasUsed: blockExecutionGasUsed,
    stateGasUsed    : txStateGas,
  )

func calculateFrameTransactionFees(vmState: BaseVMState,
                                   tx: Transaction,
                                   maxGas: UInt256,
                                   blobGasPrice: UInt256): Result[UInt256, string] =
  let
    baseFeePerGas = vmState.blockCtx.baseFeePerGas.u256
    blobFee = getTotalBlobGas(tx.versionedHashes.len).u256 * blobGasPrice
    requiredMaxFee = maxGas * baseFeePerGas + blobFee

  if tx.maxFeePerGas < requiredMaxFee:
    return err("max fee " & $tx.maxFeePerGas & " below the required " & $requiredMaxFee)

  let
    budgetLeft = tx.maxFeePerGas - requiredMaxFee
    maxPriorityFee = mulCapped(tx.maxPriorityFeePerGas, maxGas, budgetLeft)

  vmState.frameCtx.maxCost = requiredMaxFee + maxPriorityFee

  if maxGas.isZero:
    # prevent divide by zero defect
    return err("zero maxGas")
  ok(baseFeePerGas + maxPriorityFee div maxGas)

proc prepareFrameProcessing(params: CallParams): Result[void, string] =
  let
    vmState = params.vmState
    tx = params.tx
    fork = vmState.hardFork
    blobGasPrice = getBlobBaseFee(vmState.blockCtx.excessBlobGas, vmState.com, fork)

  # reset global gasRefunded counter each time
  # EVM called for a new transaction
  vmState.refundCounter = 0

  vmState.enableFrame()

  var
    totalFrameGas = 0.GasInt
    totalFrameStateGas = 0.GasInt

  for frame in tx.frames:
    totalFrameStateGas += frame.stateGasLimit
    totalFrameGas += frame.gasLimit

  # totalFrameGas, standardGasLimit, and maxGas will not wrap.
  # They have been checked prior in validateTxEip8141
  totalFrameGas += totalFrameStateGas
  vmState.frameCtx.standardGasLimit = params.intrinsic.execution + totalFrameGas

  let
    maxGas = max(
      vmState.frameCtx.standardGasLimit,
      params.intrinsic.floorDataGas + totalFrameStateGas
    )
    effectiveGasPrice = ? calculateFrameTransactionFees(
      vmState, params.tx[], maxGas.u256, blobGasPrice)

  vmState.txCtx = TxContext(
    origin            : params.sender,
    effectiveGasPrice : effectiveGasPrice,
    blobBaseFee       : blobGasPrice,
    tx                : params.tx,
  )

  vmState.frameCtx.signatureHash = computeFrameSignatureHash40(params.tx[])
  ok()

proc processFrameTransaction*(params: CallParams): Result[GasSettlement, string] =
  ? prepareFrameProcessing(params)

  let
    vmState = params.vmState
    txOutput = ? processFrames(vmState)
    # `processFrames` invalidates the transaction unless a frame
    # approved payment.
    payer = vmState.payer()

  doAssert payer.isSome

  let
    txUnusedGas = txOutput.gasLeft + txOutput.stateGasLeft
    settlement = settleFrameTransactionGas(
      vmState.frameCtx.standardGasLimit,
      params.intrinsic.floorDataGas,
      txUnusedGas,
      vmState.refundCounter.GasInt,
      txOutput.stateGasUsed
    )

  ok(settlement)
