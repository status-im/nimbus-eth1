# Nimbus - Various ways of calling the EVM
#
# Copyright (c) 2018-2027 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except according to those terms.

{.push raises: [].}

import
  chronicles,
  eth/common/eth_types_rlp,
  ../evm/[types, state, internals],
  ../db/ledger,
  ../transaction,
  ../evm/evm_errors,
  ../rpc/params,
  ./call_common,
  ./call_evm,
  web3/eth_api_types,
  ../common/common,
  ../core/eip8141

export call_common

proc callVMState*(
    args: TransactionArgs,
    header: Header,
    com: CommonRef,
    txFrame: CoreDbTxRef,
    tracer: TracerRef = nil,
): BaseVMState =
  ## State after `header` with the block environment of `header`. Only the
  ## parent block number is consumed, so no parent header lookup is needed.
  # At genesis the parent number wraps to high(BlockNumber), so the block
  # number (parent number + 1) is 0, as for any other block.
  let vmState = BaseVMState.new(
    Header(number: header.number - 1), header, com, txFrame, tracer)

  # A call without fees runs with a zero base fee, like geth with NoBaseFee.
  if args.gasPrice.get(0.u256).isZero and
      args.maxFeePerGas.get(0.u256).isZero and
      args.maxPriorityFeePerGas.get(0.u256).isZero:
    vmState.blockCtx.baseFeePerGas = 0

  vmState

func checkGasLimit(tx: Transaction, intrinsic: IntrinsicGas): Result[void, string] =
  if tx.gasLimit < intrinsic.minGasLimit:
    return err("insufficient gas for intrinsic cost or calldata floor: have " &
      $tx.gasLimit & ", want " & $intrinsic.minGasLimit)
  ok()

proc checkCallValue*(args: TransactionArgs, vmState: BaseVMState): Result[void, string] =
  ## Refuses a call that sends more than the sender has, also when it has no
  ## fees. The `rpcCallEvm` and `rpcEstimateGas` that take a `vmState` don't do
  ## this: `AsyncEvm` first runs a call before it has fetched the accounts, and
  ## it never fetches the zero address, the sender when `from` is omitted.
  let value = args.value.get(0.u256)
  if value.isZero:
    return ok()

  let balance = vmState.readOnlyLedger.getBalance(args.sender)
  if value > balance:
    return err("insufficient funds for transfer: have " & $balance &
      ", want " & $value)
  ok()

func callIntrinsicGas(
    tx: Transaction, fork: HardFork, sender: Address): Result[IntrinsicGas, string] =
  if tx.txType == TxEip8141:
    validateTxEip8141(tx, fork, sender)
  else:
    ok(tx.intrinsicGas(fork, sender))

proc rpcCallEvm*(
    args: TransactionArgs,
    header: Header,
    com: CommonRef,
    parentFrame: CoreDbTxRef,
    globalGasCap: GasInt,
): Result[CallResult, string] =
  ? args.checkChainId(com.chainId)

  let txFrame = parentFrame.txFrameBegin()
  defer:
    txFrame.dispose() # always dispose state changes

  let vmState = callVMState(args, header, com, txFrame)
  defer:
    vmState.dispose()

  ? args.checkCallValue(vmState)

  let
    tx = ? toTransaction(vmState, args, globalGasCap)
    intrinsic = ? tx.callIntrinsicGas(vmState.hardFork, args.sender)
  ? tx.checkGasLimit(intrinsic)
  let params = tx.callParams(args.sender, vmState, intrinsic)

  ok(runComputation(params, CallResult))

proc rpcCallEvm*(
    args: TransactionArgs, header: Header, vmState: BaseVMState, globalGasCap: GasInt
): Result[CallResult, string] =
  let
    tx = ? toTransaction(vmState, args, globalGasCap)
    intrinsic = ? tx.callIntrinsicGas(vmState.hardFork, args.sender)
  ? tx.checkGasLimit(intrinsic)
  let params = tx.callParams(args.sender, vmState, intrinsic)
  ok(runComputation(params, CallResult))

proc rpcEstimateGas*(
    args: TransactionArgs, header: Header, vmState: BaseVMState, gasCap: GasInt
): Result[GasInt, OutputResult] =
  # Binary search the gas requirement, as it may be higher than the amount used
  let
    fork = vmState.fork
    tx = toTransaction(vmState, args, gasCap).valueOr:
      return err(OutputResult(error: error))
    intrinsic = tx.callIntrinsicGas(vmState.hardFork, args.sender).valueOr:
      return err(OutputResult(error: error))
    params = tx.callParams(args.sender, vmState, intrinsic)
    txBaseCost = if fork >= FkAmsterdam: TX_BASE_COST_2780.GasInt
                 else: TX_BASE_COST.GasInt

  var
    lo: GasInt = txBaseCost - 1
    hi: GasInt = GasInt args.gas.get(0.Quantity)

  # Determine the highest gas limit can be used during the estimation.
  if hi < txBaseCost:
    # block's gasLimit act as the gas ceiling
    hi = header.gasLimit

  let feeCap = params.effectiveGasPrice

  # Recap the highest gas limit with account's available balance.
  if not feeCap.isZero:
    if args.source.isNone:
      return err(OutputResult(error: "source is none, expect some"))

    let balance = vmState.readOnlyLedger.getBalance(args.source.get)
    var available = balance
    if args.value.isSome:
      let value = args.value.get
      if value >= available:
        return err(OutputResult(error: "available balance not enough: " &
          $available & ", expect: " & $value))
      available -= value

    let allowance = available div feeCap
    # If the allowance is larger than maximum GasInt, skip checking
    if allowance < high(GasInt).u256 and hi > allowance.truncate(GasInt):
      let transfer = args.value.get(0.u256)
      warn "Gas estimation capped by limited funds",
        original = hi,
        balance,
        sent = transfer,
        feePerGas = feeCap,
        fundable = allowance
      hi = allowance.truncate(GasInt)

  # Recap the highest gas allowance with specified gasCap.
  if gasCap != 0 and hi > gasCap:
    warn "Caller gas above allowance, capping", requested = hi, cap = gasCap
    hi = gasCap

  # EIP-7825: from Osaka a transaction gas limit above TX_MAX_GAS_LIMIT is
  # invalid, so never estimate above it. Amsterdam (EIP-8037) lifts this cap.
  if fork >= FkOsaka and fork < FkAmsterdam and hi > TX_MAX_GAS_LIMIT:
    hi = TX_MAX_GAS_LIMIT

  let
    minGasLimit = intrinsic.minGasLimit

  # Create a helper to check if a gas allowance results in an executable transaction
  proc executable(gasLimit: GasInt): Result[CallResult, OutputResult] =
    if minGasLimit > gasLimit:
      # Special case, raise gas limit
      return err(OutputResult(error: "min gas limit exceeds gas limit: " &
        $minGasLimit & ", gasLimit: " & $gasLimit))

    params.tx.gasLimit = gasLimit
    # TODO: bail out on consensus error similar to validateTransaction
    # Each trial must run against pristine state; a successful run (e.g. a
    # CREATE2 deploy) otherwise commits into the shared ledger and leaks into
    # later trials (address collision -> revert), breaking the search. This
    # mirrors the savepoint/rollback used in async_evm.nim.
    let savePoint = vmState.ledger.beginSavePoint()
    let res = runComputation(params, CallResult)
    vmState.ledger.rollback(savePoint)
    if res.error.len > 0:
      err(OutputResult(error: res.error, status: res.status, output: res.output))
    else:
      ok(res)

  # Short circuit estimation check: plain value transfer (no data, to has no code)
  if not params.isCreate and tx.payload.len == 0 and
      vmState.readOnlyLedger.getCodeSize(tx.destination) == 0:
    if executable(txBaseCost).isOk:
      return ok(txBaseCost)

  # Execute at highest gas limit first; if it fails, return immediately (no binary search)
  let highResult = executable(hi).valueOr:
    return err(error)

  if highResult.gasUsed > 0:
    lo = max(lo, highResult.gasUsed - 1)

  # Optimistic try: (usedGas + CallStipend) * 64/63
  let callStipend = GasInt gasFees[fork][GasCallStipend]
  let optimisticGasLimit = (highResult.gasUsed + callStipend) * 64 div 63
  if optimisticGasLimit < hi:
    if executable(optimisticGasLimit).isErr:
      lo = optimisticGasLimit
    else:
      hi = optimisticGasLimit

  # Execute the binary search and hone in on an executable gas limit
  while lo + 1 < hi:
    let mid = lo + (hi - lo) div 2
    if executable(mid).isErr:
      lo = mid
    else:
      hi = mid

  ok(hi)

proc rpcEstimateGas*(
    args: TransactionArgs,
    header: Header,
    com: CommonRef,
    parentFrame: CoreDbTxRef,
    gasCap: GasInt,
): Result[GasInt, OutputResult] =
  args.checkChainId(com.chainId).isOkOr:
    return err(OutputResult(error: error))

  # Binary search the gas requirement, as it may be higher than the amount used
  let txFrame = parentFrame.txFrameBegin()
  defer:
    txFrame.dispose() # always dispose state changes

  let vmState = callVMState(args, header, com, txFrame)
  defer:
    vmState.dispose()

  args.checkCallValue(vmState).isOkOr:
    return err(OutputResult(error: error))

  rpcEstimateGas(args, header, vmState, gasCap)
