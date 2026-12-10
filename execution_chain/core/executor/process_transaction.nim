# Nimbus
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.push raises: [].}

import
  std/strformat,
  results,
  ../../common/common,
  ../../db/ledger,
  ../../transaction/call_evm,
  ../../transaction/system_call,
  ../../transaction/call_types,
  ../../transaction,
  ../../evm/state,
  ../../evm/types,
  ../../constants,
  ../eip4844,
  ../eip7691,
  ../validate


export results, call_types

# ------------------------------------------------------------------------------
# Private functions
# ------------------------------------------------------------------------------
func isError(res: TxResult): bool =
  res.gasUsed == 0 and
    res.blockExecutionGasUsed == 0 and
    res.blockStateGasUsed == 0

func blobGasFee(vmState: BaseVMState): UInt256 =
  getTotalBlobGas(vmState.txCtx.tx.versionedHashes.len).u256 *
    vmState.txCtx.blobBaseFee

proc disburseFrameGasFees(vmState: BaseVMState, tx: Transaction, gasUsed: UInt256): UInt256 =
  # `process_frames` invalidates the transaction unless a frame
  # approved payment.
  let
    payer = vmState.payer()
  doAssert payer.isSome

  let
    blobGasFee = vmState.blobGasFee()
    baseFeePaid = gasUsed * vmState.blockCtx.baseFeePerGas.u256 + blobGasFee
    priorityFeePaid = min(tx.maxPriorityFeePerGas * gasUsed,
                        vmState.frameCtx.maxCost - baseFeePaid)
    payerRefund = vmState.getMaxCost() - baseFeePaid - priorityFeePaid

  if vmState.balTrackerEnabled:
    vmState.balTracker.trackAddBalanceChange(payer.value, payerRefund)
    vmState.ledger.addBalance(payer.value, payerRefund, checkEmptyAccount = false)
    vmState.balTracker.trackAddBalanceChange(vmState.coinbase(), priorityFeePaid)
    vmState.ledger.addBalance(vmState.coinbase(), priorityFeePaid, checkEmptyAccount = false)
  else:
    vmState.ledger.addBalance(payer.value, payerRefund, checkEmptyAccount = false)
    vmState.ledger.addBalance(vmState.coinbase(), priorityFeePaid, checkEmptyAccount = false)

  priorityFeePaid

proc disburseGasFees(vmState: BaseVMState, tx: Transaction, gasUsed: UInt256): UInt256 =
  let
    baseFee = vmState.blockCtx.baseFeePerGas
    priorityFee = min(tx.maxPriorityFeePerGasNorm(), tx.maxFeePerGasNorm() - baseFee.u256)
    txFee = gasUsed * priorityFee

  if vmState.balTrackerEnabled:
    vmState.balTracker.trackAddBalanceChange(vmState.coinbase(), txFee)

  vmState.ledger.addBalance(vmState.coinbase(), txFee, vmState.fork.checkEmptyAccount())
  txFee

proc processGasUsed(
    vmState: BaseVMState;
    tx: Transaction;
    callResult: var TxResult;
      ): Result[void, string] =
  # Make sure that the tx does not exceed the maximum cumulative limit as
  # set in the vmState.blockCtx. Again, the EIP-1559 reference does not mention
  # an early stop. It would rather detect differing values for the  block
  # header `gasUsed` and the `vmState.cumulativeGasUsed` at a later stage.
  if tx.txType == TxEip8141 and callResult.isError:
    return err("invalid frame tx: " & vmState.frameCtx.error)

  let gasUsed = callResult.gasUsed

  # EIP-8037: block validity is max(blockExecutionGas, blockStateGas) <= gasLimit
  if vmState.fork >= FkAmsterdam:
    let limit2d = max(
      vmState.blockExecutionGasUsed + callResult.blockExecutionGasUsed,
      vmState.blockStateGasUsed + callResult.blockStateGasUsed)
    if vmState.blockCtx.gasLimit < limit2d:
      return err(&"invalid tx: block gas limit reached (2D). gasLimit={vmState.blockCtx.gasLimit}, executionGas={vmState.blockExecutionGasUsed}+{callResult.blockExecutionGasUsed}, stateGas={vmState.blockStateGasUsed}+{callResult.blockStateGasUsed}")
  else:
    let limit = vmState.cumulativeGasUsed + gasUsed
    if vmState.blockCtx.gasLimit < limit:
      return err(&"invalid tx: block gasLimit reached. gasLimit={vmState.blockCtx.gasLimit}, gasUsed={vmState.cumulativeGasUsed}, addition={gasUsed}")

  # Accept transaction and collect mining fee.
  if tx.txType == TxEip8141:
    callResult.txFee = vmState.disburseFrameGasFees(tx, gasUsed.u256)
  else:
    callResult.txFee = vmState.disburseGasFees(tx, gasUsed.u256)

  vmState.cumulativeGasUsed += gasUsed
  vmState.blockExecutionGasUsed += callResult.blockExecutionGasUsed
  vmState.blockStateGasUsed += callResult.blockStateGasUsed
  vmState.blobGasUsed += tx.getTotalBlobGas

  ok()

func gasReservation(tx: Transaction, intrinsic: IntrinsicGas): (GasInt, GasInt) =
  if tx.txType != TxEip8141:
    let
      stateReservation = tx.gasLimit
      executionReservation = min(TX_MAX_GAS_LIMIT.GasInt, stateReservation)
    (executionReservation, stateReservation)
  else:
    # The frames' total gas budget in each dimension. The execution
    # total becomes the grant the frames draw from; frame transactions
    # declare their state gas budgets explicitly per frame, so the
    # reservoir model of the regular flow does not apply and the
    # reservoir is empty.
    var
      executionGasGrant = 0.GasInt
      stateReservation = 0.GasInt

    for frame in tx.frames:
      executionGasGrant += frame.gasLimit
      stateReservation += frame.stateGasLimit

    # Explicit budgets make the block reservations exact per
    # dimension; the execution reservation carries the calldata floor,
    # which binds the execution dimension.
    let
      executionReservation = max(
        intrinsic.execution + executionGasGrant,
        intrinsic.floorDataGas
      )
    (executionReservation, stateReservation)

template checkBlockGasCapacity*(
    vmState: BaseVMState;
    tx: Transaction;
    intrinsic: IntrinsicGas;
    fail: untyped) =

  if vmState.fork >= FkAmsterdam:
    let
      executionGasAvailable = vmState.blockCtx.gasLimit - vmState.blockExecutionGasUsed
      stateGasAvailable = vmState.blockCtx.gasLimit - vmState.blockStateGasUsed
      (executionReservation, stateReservation) = gasReservation(tx, intrinsic)

    if executionReservation > executionGasAvailable:
      fail("execution gas used exceeds limit, want: " & $executionReservation & ", available: " & $executionGasAvailable)

    if stateReservation > stateGasAvailable:
      fail("state gas used exceeds limit, want: " & $stateReservation & ", available: " & $stateGasAvailable)
  else:
    let
      txGasLimit = tx.gasLimit
      gasAvailable = vmState.blockCtx.gasLimit - vmState.cumulativeGasUsed
    if txGasLimit > gasAvailable:
      fail("gas used exceeds limit, want: " & $txGasLimit & ", available: " & $gasAvailable)

  # blobGasUsed will be added to vmState.blobGasUsed if the tx is ok.
  let
    blobGasUsed = tx.getTotalBlobGas
    maxBlobGasPerBlock = getMaxBlobGasPerBlock(vmState.com, vmState.hardFork)
  if vmState.blobGasUsed + blobGasUsed > maxBlobGasPerBlock:
    fail("blobGasUsed " & $blobGasUsed &
      " exceeds maximum allowance " & $maxBlobGasPerBlock)

template validateForInclusion(
    vmState: BaseVMState;
    tx: Transaction;
    sender: Address;
    skipNonceCheck: bool;
    buildError: static bool;
    intrinsic: IntrinsicGas) =

  template fail(msg: untyped): untyped =
    when buildError:
      return err(msg)
    else:
      return

  checkBlockGasCapacity(vmState, tx, intrinsic, fail)

  validateTxBasic(vmState.com, tx, intrinsic, vmState.hardFork).isOkOr:
    fail(error)
  vmState.validateTransaction(tx, sender, skipNonceCheck).isOkOr:
    fail(error)

# ------------------------------------------------------------------------------
# Public functions
# ------------------------------------------------------------------------------

proc processTransaction*(
    vmState: BaseVMState; ## Parent accounts environment for transaction
    tx:      Transaction; ## Transaction to validate
    sender:  Address;     ## tx.recoverSender
    intrinsic = Opt.none(IntrinsicGas); ## Precalculated intrinsic or use internal intrinsic
    persist = true;
      ): Result[TxResult, string] =
  ## Modelled after `https://eips.ethereum.org/EIPS/eip-1559#specification`_
  ## which provides a backward compatible framework for EIP1559.

  let
    intrinsic = if intrinsic.isNone:
                  tx.intrinsicGas(vmState.hardFork, sender)
                else:
                  intrinsic.value

  validateForInclusion(vmState, tx, sender, false, true, intrinsic)

  # Execute the transaction.
  vmState.captureTxStart(tx.gasLimit)

  if vmState.balTrackerEnabled:
    vmState.balTracker.beginCallFrame()
  let savePoint = vmState.ledger.beginSavePoint()

  var txResult = tx.txCallEvm(sender, vmState, intrinsic)
  vmState.captureTxEnd(tx.gasLimit - txResult.gasUsed)

  let
    tmp = processGasUsed(
      vmState, tx, txResult)
    res = if tmp.isErr:
      if vmState.balTrackerEnabled:
        vmState.balTracker.rollbackCallFrame()
      vmState.ledger.rollback(savePoint)

      err(tmp.error)
    else:
      if vmState.balTrackerEnabled:
        vmState.balTracker.commitCallFrame()
      vmState.ledger.commit(savePoint)

      ok(txResult)

  if persist:
    vmState.ledger.persist(
      vmState.fork.clearEmptyAccounts(), hold = vmState.fork >= FkByzantium
    )

  # Checked after persist so a BLOCKHASH miss, a missing-code lookup (both set
  # during the EVM run) and a partial witness persist failure are all caught here.
  vmState.ledger.abortOnFatalError()

  res

proc prefetchTransaction*(
    vmState: BaseVMState; ## Throwaway accounts environment for prefetching
    tx:      Transaction; ## Transaction to speculatively execute
    sender:  Address;     ## Pre-recovered sender
      ) =
  let
    intrinsic = tx.intrinsicGas(vmState.hardFork, sender)
  validateForInclusion(vmState, tx, sender, true, false, intrinsic)

  let savePoint = vmState.ledger.beginSavePoint()
  tx.txCallEvm(sender, vmState, intrinsic, void)
  vmState.ledger.rollback(savePoint)

proc processBeaconBlockRoot*(vmState: BaseVMState, beaconRoot: Hash32) =
  ## processBeaconBlockRoot applies the EIP-4788 system call to the
  ## beacon block root contract. This method is exported to be used in tests.
  ## If EIP-4788 is enabled, we need to invoke the beaconroot storage
  ## contract with the new root.
  let
    call = SysCallParams(
      vmState  : vmState,
      sender   : SYSTEM_ADDRESS,
      gasLimit : 30_000_000.GasInt,
      to       : BEACON_ROOTS_ADDRESS,
      input    : @(beaconRoot.data),
    )

  # EIP-4788: fail silently
  call.systemCall(void)

proc processParentBlockHash*(vmState: BaseVMState, prevHash: Hash32) =
  ## processParentBlockHash stores the parent block hash in the
  ## history storage contract as per EIP-2935.
  let
    call = SysCallParams(
      vmState  : vmState,
      sender   : SYSTEM_ADDRESS,
      gasLimit : 30_000_000.GasInt,
      to       : HISTORY_STORAGE_ADDRESS,
      input    : @(prevHash.data),
    )

  # EIP-2923: fail silently
  call.systemCall(void)

proc processDequeueWithdrawalRequests*(vmState: BaseVMState): Result[seq[byte], string] =
  ## processDequeueWithdrawalRequests applies the EIP-7002 system call
  ## to the withdrawal requests contract.
  let
    call = SysCallParams(
      vmState  : vmState,
      sender   : SYSTEM_ADDRESS,
      gasLimit : 30_000_000.GasInt,
      to       : WITHDRAWAL_REQUEST_PREDEPLOY_ADDRESS,
    )

  var res = call.systemCall(OutputResult)
  if res.error.len > 0:
    return err("processDequeueWithdrawalRequests: " & res.error)
  ok(move(res.output))

proc processDequeueConsolidationRequests*(vmState: BaseVMState): Result[seq[byte], string] =
  ## processDequeueConsolidationRequests applies the EIP-7251 system call
  ## to the consolidation requests contract.
  let
    call = SysCallParams(
      vmState  : vmState,
      sender   : SYSTEM_ADDRESS,
      gasLimit : 30_000_000.GasInt,
      to       : CONSOLIDATION_REQUEST_PREDEPLOY_ADDRESS,
    )

  var res = call.systemCall(OutputResult)
  if res.error.len > 0:
    return err("processDequeueConsolidationRequests: " & res.error)
  ok(move(res.output))

proc processBuilderDepositRequests*(vmState: BaseVMState): Result[seq[byte], string] =
  ## processBuilderDepositRequests applies the EIP-8282 system call
  ## to the builder deposit requests contract.
  let
    call = SysCallParams(
      vmState  : vmState,
      sender   : SYSTEM_ADDRESS,
      gasLimit : 30_000_000.GasInt,
      to       : BUILDER_DEPOSIT_CONTRACT_ADDRESS,
    )

  var res = call.systemCall(OutputResult)
  if res.error.len > 0:
    return err("processBuilderDepositRequests: " & res.error)
  ok(move(res.output))

proc processBuilderExitRequests*(vmState: BaseVMState): Result[seq[byte], string] =
  ## processBuilderExitRequests applies the EIP-8282 system call
  ## to the builder exit requests contract.
  let
    call = SysCallParams(
      vmState  : vmState,
      sender   : SYSTEM_ADDRESS,
      gasLimit : 30_000_000.GasInt,
      to       : BUILDER_EXIT_CONTRACT_ADDRESS,
    )

  var res = call.systemCall(OutputResult)
  if res.error.len > 0:
    return err("processBuilderExitRequests: " & res.error)
  ok(move(res.output))

proc processValidatorPQRegistrationRequests*(vmState: BaseVMState): Result[seq[byte], string] =
  ## processValidatorPQRegistrationRequests applies the EIP-8483 system call
  ## to the validator PQ registration requests contract.
  let
    call = SysCallParams(
      vmState  : vmState,
      sender   : SYSTEM_ADDRESS,
      gasLimit : 30_000_000.GasInt,
      to       : VALIDATOR_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS,
    )

  var res = call.systemCall(OutputResult)
  if res.error.len > 0:
    return err("processValidatorPQRegistrationRequests: " & res.error)
  ok(move(res.output))

proc processBuilderPQRegistrationRequests*(vmState: BaseVMState): Result[seq[byte], string] =
  ## processBuilderPQRegistrationRequests applies the EIP-8483 system call
  ## to the builder PQ registration requests contract.
  let
    call = SysCallParams(
      vmState  : vmState,
      sender   : SYSTEM_ADDRESS,
      gasLimit : 30_000_000.GasInt,
      to       : BUILDER_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS,
    )

  var res = call.systemCall(OutputResult)
  if res.error.len > 0:
    return err("processBuilderPQRegistrationRequests: " & res.error)
  ok(move(res.output))

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
