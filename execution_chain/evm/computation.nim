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
  std/sequtils,
  ".."/[db/ledger, constants],
  ./[code_stream, memory, stack, state],
  ./[types],
  ./interpreter/[gas_meter, gas_costs, op_codes, utils/utils_numeric],
  ./evm_errors,
  ./code_bytes,
  ./eip7708,
  ../core/[eip8037],
  ../common/[evmforks],
  ../utils/[utils, mergeutils],
  ../common/common,
  eth/common/eth_types_rlp

export
  common, balTrackerEnabled,
  emitTransferLog,
  addLogEntry

# ------------------------------------------------------------------------------
# Public functions
# ------------------------------------------------------------------------------

template getCoinbase*(c: Computation): Address =
  c.vmState.coinbase

template getTimestamp*(c: Computation): uint64 =
  c.vmState.blockCtx.timestamp.uint64

template getBlockNumber*(c: Computation): uint64 =
  c.vmState.blockNumber

template getDifficulty*(c: Computation): DifficultyInt =
  c.vmState.difficultyOrPrevRandao

template getGasLimit*(c: Computation): GasInt =
  c.vmState.blockCtx.gasLimit

template getBaseFee*(c: Computation): GasInt =
  c.vmState.blockCtx.baseFeePerGas

template getSlotNum*(c: Computation): UInt256 =
  c.vmState.blockCtx.slotNumber.u256

template getChainId*(c: Computation): UInt256 =
  c.vmState.com.chainId

template getOrigin*(c: Computation): Address =
  c.vmState.txCtx.origin

template getGasPrice*(c: Computation): UInt256 =
  c.vmState.txCtx.effectiveGasPrice

template getVersionedHash*(c: Computation, index: int): VersionedHash =
  c.vmState.txCtx.tx.versionedHashes[index]

template getVersionedHashesLen*(c: Computation): int =
  if c.vmState.txCtx.tx.isNil:
    0
  else:
    c.vmState.txCtx.tx.versionedHashes.len

template getBlobBaseFee*(c: Computation): UInt256 =
  c.vmState.txCtx.blobBaseFee

proc getBlockHash*(c: Computation, number: BlockNumber): Hash32 =
  let
    blockNumber = c.vmState.blockNumber
    ancestorDepth = blockNumber - number - 1
  if ancestorDepth >= constants.MAX_PREV_HEADER_DEPTH:
    return default(Hash32)
  if number >= blockNumber:
    return default(Hash32)
  c.vmState.getAncestorHash(number)

template accountExistsOrAlive*(c: Computation, address: Address): bool =
  if c.balTrackerEnabled:
    c.vmState.balTracker.trackAddressAccess(address)

  if c.fork >= FkSpurious:
    not c.vmState.readOnlyLedger.isAccountEmpty(address)
  else:
    c.vmState.readOnlyLedger.accountExists(address)

template getStorage*(c: Computation, slot: UInt256): UInt256 =
  if c.balTrackerEnabled:
    c.vmState.balTracker.trackStorageRead(c.msg.currentTarget, slot)
  c.vmState.readOnlyLedger.getStorage(c.msg.currentTarget, slot)

template getBalance*(c: Computation, address: Address): UInt256 =
  if c.balTrackerEnabled:
    c.vmState.balTracker.trackAddressAccess(address)
  c.vmState.readOnlyLedger.getBalance(address)

template getCodeSize*(c: Computation, address: Address): uint =
  if c.balTrackerEnabled:
    c.vmState.balTracker.trackAddressAccess(address)
  uint(c.vmState.readOnlyLedger.getCodeSize(address))

template getCodeHash*(c: Computation, address: Address): Hash32 =
  if c.balTrackerEnabled:
    c.vmState.balTracker.trackAddressAccess(address)

  let db = c.vmState.readOnlyLedger
  db.getCodeHash(address)

template selfDestruct*(c: Computation, address: Address) =
  c.execSelfDestruct(address)

template getCode*(c: Computation, address: Address): lent CodeBytes =
  if c.balTrackerEnabled:
    c.vmState.balTracker.trackAddressAccess(address)
  c.vmState.readOnlyLedger.getCode(address)

template setTransientStorage*(c: Computation, slot, val: UInt256) =
  c.vmState.transientStorage.setStorage(
    c.msg.currentTarget, c.transientAddressHash, slot, val, c.transientSnapshot)

template getTransientStorage*(c: Computation, slot: UInt256): UInt256 =
  c.vmState.transientStorage.getStorage(
    c.msg.currentTarget, c.transientAddressHash, slot)

template setVouchStorage*(c: Computation, key, val: UInt256) =
  # Keyed like the transient storage of the same account, so both can share
  # the cached hash of its address.
  c.vmState.vouchStorage.setStorage(
    c.msg.currentTarget, c.transientAddressHash, key, val, c.vouchSnapshot)

func chargeStateGas*(c: Computation, amount: GasInt, reason: string): EvmResultVoid =
  if c.vmState.frameEnabled:
    c.vmState.chargeFrameStateGas(amount, reason)
  else:
    c.gasMeter.chargeStateGas(amount, reason)

func creditStateGasRefund*(c: Computation, amount: GasInt, slot = Opt.none(UInt256)) =
  func getOwner(vmState: BaseVMState, slot: Opt[UInt256]): int =
    if slot.isSome:
      let key = AccountSlot(address: c.msg.currentTarget, slot: slot.value)
      var val: int = 0
      doAssert vmState.frameCtx.snapshot.ocOwners.pop(key, val)
      val
    else:
      vmState.frameCtx.snapshot.currentFrameIndex

  if c.vmState.frameEnabled:
    let owner = c.vmState.getOwner(slot)
    c.vmState.creditFrameStateGasRefund(owner, amount)
  else:
    c.gasMeter.creditStateGasRefund(amount)

func setCode*(c: Computation, code: sink CodeBytes = CodeBytes()) =
  # If we call setCode when c.stack already set to something,
  # it means c.code has been set before.
  # If we set it once again, they will become orphaned,
  # and memory leak occurs.
  doAssert(c.stack.isNil, "c.stack and c.memory should be nil when calling setCode")
  if not code.isNil:
    c.code = CodeStream.init(code)
    c.memory = EvmMemory.init()
    c.stack = EvmStack.init()

func isPureContext*(c: Computation): bool =
  if not c.vmState.frameEnabled:
    return false
  let frame = c.vmState.getFrame(c.vmState.getCurrentFrameIndex)
  frame.mode == PROOF_MODE

func newComputation*(vmState: BaseVMState,
                     keepStack: bool,
                     message: Message,
                     code: sink CodeBytes = CodeBytes()): Computation =
  new result
  result.vmState = vmState
  result.msg = message
  result.gasMeter.init(message.gas, message.stateGasReservoir)
  result.keepStack = keepStack
  result.balTrackerEnabled = vmState.balTrackerEnabled
  result.setCode(code)

func newComputation*(vmState: BaseVMState,
                     keepStack: bool,
                     message: Message,
                     gasMeter: GasMeter,
                     code: sink CodeBytes = CodeBytes()): Computation =
  new result
  result.vmState = vmState
  result.msg = message
  result.gasMeter = gasMeter
  result.keepStack = keepStack
  result.balTrackerEnabled = vmState.balTrackerEnabled
  result.setCode(code)

template gasCosts*(c: Computation): untyped =
  c.vmState.gasCosts

template fork*(c: Computation): untyped =
  c.vmState.fork

template isSuccess*(c: Computation): bool =
  c.error.isNil

template isError*(c: Computation): bool =
  not c.isSuccess

func shouldBurnGas*(c: Computation): bool =
  c.isError and c.error.burnsGas

proc beginSavePoint*(c: Computation) =
  if c.vmState.frameEnabled:
    c.frameSnapshot = c.vmState.copyFrameContext()
  if c.balTrackerEnabled:
    c.vmState.balTracker.beginCallFrame()
  c.savePoint = c.vmState.ledger.beginSavePoint()
  c.transientSnapshot = c.vmState.transientStorage.snapshot()
  c.vouchSnapshot = c.vmState.vouchStorage.snapshot()

proc commit*(c: Computation) =
  if c.balTrackerEnabled:
    c.vmState.balTracker.commitCallFrame()
  c.vmState.ledger.commit(c.savePoint)
  c.savePoint = nil
  c.frameSnapshot = nil

proc dispose*(c: Computation) =
  if c.frameSnapshot != nil:
    c.vmState.restoreFrameContext(c.frameSnapshot)
    c.frameSnapshot = nil

  if c.savePoint != nil:
    c.vmState.ledger.dispose(c.savePoint)
    c.savePoint = nil

  if c.stack != nil:
    if c.keepStack:
      c.finalStack = toSeq(c.stack.items())
      c.finalMemory = @(c.memory.bytes)

    c.stack.dispose()
    c.stack = nil

  c.memory.dispose()
  c.code.dispose()
  c.msg.clearData()

  assert c.transientAddressHash.isHashOf(c.msg.currentTarget)
  if c.msg.depth == 0:
    c.vmState.transientStorage.dispose()

proc rollback*(c: Computation) =
  if c.balTrackerEnabled:
    c.vmState.balTracker.rollbackCallFrame()
  c.vmState.ledger.rollback(c.savePoint)
  c.vmState.transientStorage.revert(c.transientSnapshot)
  c.vmState.vouchStorage.revert(c.vouchSnapshot)
  c.savePoint = nil
  c.vmState.restoreFrameContext(c.frameSnapshot)
  c.frameSnapshot = nil

func setError*(c: Computation, msg: sink string, burnsGas = false) =
  c.error = Error(status: StatusCode.Failure, info: move(msg), burnsGas: burnsGas)

func setError*(c: Computation, code: StatusCode, burnsGas = false) =
  c.error = Error(status: code, info: $code, burnsGas: burnsGas)

func setError*(
    c: Computation, code: StatusCode, msg: sink string, burnsGas = false) =
  c.error = Error(status: code, info: move(msg), burnsGas: burnsGas)

func errorOpt*(c: Computation): Opt[string] =
  if c.isSuccess:
    return Opt.none(string)
  if c.error.status == StatusCode.Revert:
    return Opt.none(string)
  Opt.some(c.error.info)

proc incrementNonce*(c: Computation): bool =
  c.vmState.mutateLedger:
    let nonce = ledger.getNonce(c.msg.sender)
    if nonce + 1 < nonce:
      let sender = c.msg.sender.toHex
      c.setError(
        "Nonce overflow when sender=" & sender & " wants to create contract", false
      )
      return false
    if c.balTrackerEnabled:
      c.vmState.balTracker.trackNonceChange(c.msg.sender, nonce + 1)
    ledger.setNonce(c.msg.sender, nonce + 1)

  true

proc accountDeployable*(c: Computation): bool =
  # We add this to the access list _before_ taking a snapshot.
  # Even if the creation fails, the access-list change should not be rolled
  # back EIP2929
  if c.fork >= FkBerlin:
    c.vmState.ledger.accessList(c.msg.currentTarget)

  if c.balTrackerEnabled:
    c.vmState.balTracker.trackAddressAccess(c.msg.currentTarget)

  if c.vmState.readOnlyLedger().contractCollision(c.msg.currentTarget):
    let blurb = c.msg.currentTarget.toHex
    c.setError("Address collision when creating contract address=" & blurb, true)
    return false

  true

proc writeContract*(c: Computation) =
  # In each check below, they are guarded by `len > 0`.  This includes writing
  # out the code, because the account already has zero-length code to handle
  # nested calls (this is specified).  May as well simplify other branches.
  var depositsIndicator = false
  if c.fork >= FkBogota:
    let indicator = c.vmState.ledger.getPendingDelegation(c.msg.currentTarget)
    if indicator.isSome:
      # EIP-7851: "When the initcode of an account completes successfully and
      # a delegation indicator is pending for that account, the creation does
      # not deposit the returned data. If the returned data is empty, the
      # creation deposits the pending indicator as the code of that account
      # and clears it. Otherwise the creation fails with an exceptional halt,
      # as when the returned code is invalid"
      if c.output.len != 0:
        c.setError(StatusCode.ContractValidationFailure, true)
        return
      c.vmState.ledger.clearPendingDelegation(c.msg.currentTarget)
      c.output = indicator.value
      depositsIndicator = true

  let (len, fork) = (c.output.len, c.fork)
  if len == 0:
    return

  # EIP-3541 constraint (https://eips.ethereum.org/EIPS/eip-3541).
  # "The deposited code is not rejected for starting with `0xef`."
  if fork >= FkLondon and c.output[0] == 0xEF.byte and not depositsIndicator:
    c.setError(StatusCode.ContractValidationFailure, true)
    return

  # Charge gas and write the code even if the code address is self-destructed.
  # Non-empty code in a newly created, self-destructed account is possible if
  # the init code calls `DELEGATECALL` or `CALLCODE` to other code which uses
  # `SELFDESTRUCT`.  This shows on Mainnet blocks 6001128..6001204, where the
  # gas difference matters.  The new code can be called later in the
  # transaction too, before self-destruction wipes the account at the end.

  block writeContractCode:
    if fork >= FkAmsterdam:
      # The order here is:
      # 1. Check code size
      # 2. Charge execution gas
      # #. Charge state gas
      # https://github.com/ethereum/execution-specs/commit/0c7d32c13bbd3fc91ea44ff56a32ca766d59f1d5
      if len > EIP7954_MAX_CODE_SIZE:
        # EIP-7954 constraint (https://eips.ethereum.org/EIPS/eip-7954).
        break writeContractCode

      let
        codeDepositStateGas = len.GasInt * COST_PER_STATE_BYTE
        codeHashGas = (6 * wordCount(len)).GasInt

      c.gasMeter.consumeGas(codeHashGas, reason = "Code hash gas").isOkOr:
        break writeContractCode

      c.chargeStateGas(codeDepositStateGas, reason = "Deposit state gas").isOkOr:
        break writeContractCode
    else:
      let
        gasParams = GasParamsCr(memLength: len)
        codeCost = c.gasCosts[Create].cr_handler(true, gasParams)

      c.gasMeter.consumeGas(codeCost, reason = "Write new contract code").isOkOr:
        break writeContractCode

      if fork >= FkSpurious and len > EIP170_MAX_CODE_SIZE:
        # EIP-170 constraint (https://eips.ethereum.org/EIPS/eip-3541).
        c.setError(StatusCode.OutOfGas, true)
        return

    c.vmState.mutateLedger:
      if c.balTrackerEnabled:
        c.vmState.balTracker.trackCodeChange(c.msg.currentTarget, c.output)
      ledger.setCode(c.msg.currentTarget, c.output)
    return

  # Before EIP-2, when out of gas for code storage, the account ends up with
  # zero-length code and no error.  No gas is charged.  Code cited in EIP-2:
  # https://github.com/ethereum/pyethereum/blob/d117c8f3fd93/ethereum/processblock.py#L304
  # https://github.com/ethereum/go-ethereum/blob/401354976bb4/core/vm/instructions.go#L586
  # The account already has zero-length code to handle nested calls.
  if fork >= FkHomestead:
    # EIP-2 (https://eips.ethereum.org/EIPS/eip-2).
    c.setError(StatusCode.OutOfGas, true)

template chainTo*(cpt: Computation,
                  toChild: typeof(cpt.child),
                  after: untyped) =

  cpt.child = toChild
  cpt.continuation = proc(cc: Computation): EvmResultVoid {.gcsafe, raises: [].} =
    cc.continuation = nil
    let # we inject these variables so the `after` block can use it without having to capture
      c {.inject.} = cc
      child {.inject} = cc.child
    after

proc execSelfDestruct*(c: Computation, beneficiary: Address) =
  c.vmState.mutateLedger:
    let localBalance = c.getBalance(c.msg.currentTarget)
    var newContract = false

    # Register the account to be deleted
    if c.fork >= FkCancun:
      # Zeroing contract balance except beneficiary is the same address
      if c.balTrackerEnabled:
        c.vmState.balTracker.trackSubBalanceChange(c.msg.currentTarget, localBalance)
      ledger.subBalance(c.msg.currentTarget, localBalance)

      # Transfer to beneficiary
      if c.balTrackerEnabled:
        c.vmState.balTracker.trackAddBalanceChange(beneficiary, localBalance)
      ledger.addBalance(beneficiary, localBalance, c.fork.checkEmptyAccount())

      newContract = if c.fork >= FkBogota:
                      # EIP-4758: `SENDALL` only moves the balance.
                      false
                    elif c.fork >= FkAmsterdam:
                      ledger.selfDestruct8246(c.msg.currentTarget)
                    else:
                      ledger.selfDestruct6780(c.msg.currentTarget)
      if c.balTrackerEnabled and newContract:
        c.vmState.balTracker.trackInTransactionSelfDestruct(c.msg.currentTarget)

      if c.fork >= FkAmsterdam:
        c.emitSelfDestructLog(beneficiary, localBalance, newContract)
    else:
      # Transfer to beneficiary
      ledger.addBalance(beneficiary, localBalance, c.fork.checkEmptyAccount())
      ledger.selfDestruct(c.msg.currentTarget)

func merge*(c, child: Computation) =
  c.logEntries.mergeAndReset(child.logEntries)
  c.gasMeter.refundGas(child.gasMeter.refundCounter)

# some refundCounter operations still relying
# on negative number
func getGasRefund*(c: Computation): GasInt =
  # EIP-2183 guarantee that sum of all child gasRefund
  # should never go below zero
  doAssert(c.msg.depth == 0 and c.gasMeter.refundCounter >= 0)
  var refundCounter = c.vmState.refundCounter
  if c.isSuccess:
    refundCounter += c.gasMeter.refundCounter

  GasInt refundCounter

func addRefund*(c: Computation, amount: int64) =
  c.vmState.refundCounter += amount

# Using `proc` as `selfDestructLen()` might be `proc` in logging mode
proc refundSelfDestruct*(c: Computation) =
  let cost = gasFees[c.fork][RefundSelfDestruct]
  let num  = c.vmState.ledger.selfDestructLen
  c.gasMeter.refundGas(cost * num)

func frameStateGasUsed*(c: Computation): int64 =
  c.gasMeter.frameStateGasUsed(c.msg.stateGasReservoir)

func refillFrameStateGas*(c: Computation) =
  c.gasMeter.refillFrameStateGas(c.msg.stateGasReservoir)

func tracingEnabled*(c: Computation): bool =
  c.vmState.tracingEnabled

func traceOpCodeStarted*(c: Computation, op: Op): int =
  c.vmState.captureOpStart(
    c,
    c.code.pc - 1,
    op,
    c.gasMeter.executionGasLeft,
    c.msg.depth + 1)

func traceOpCodeEnded*(c: Computation, op: Op, opIndex: int) =
  c.vmState.captureOpEnd(
    c,
    c.code.pc - 1,
    op,
    c.gasMeter.executionGasLeft,
    c.gasMeter.refundCounter,
    c.returnData,
    c.msg.depth + 1,
    opIndex)

func traceError*(c: Computation) =
  c.vmState.captureFault(
    c,
    c.code.pc - 1,
    c.instr,
    c.gasMeter.executionGasLeft,
    c.gasMeter.refundCounter,
    c.returnData,
    c.msg.depth + 1,
    c.errorOpt)

func prepareTracer*(c: Computation) =
  c.vmState.capturePrepare(c, c.msg.depth)

template opcodeGasCost*(
    c: Computation, op: Op, gasCost: static GasInt, tracingEnabled: static bool,
    reason: static string): EvmResultVoid =
  # Special case of the opcodeGasCost function used for fixed-gas opcodes - since
  # the parameters are known at compile time, we inline and specialize it
  when tracingEnabled:
    c.vmState.captureGasCost(
      c,
      op,
      gasCost,
      c.gasMeter.executionGasLeft,
      c.msg.depth + 1)
  c.gasMeter.consumeGas(gasCost, reason)

template opcodeGasCost*(
    c: Computation, op: Op, gasCost: GasInt, reason: static string): EvmResultVoid =
  let cost = gasCost
  if c.vmState.tracingEnabled:
    c.vmState.captureGasCost(
      c,
      op,
      cost,
      c.gasMeter.executionGasLeft,
      c.msg.depth + 1)
  c.gasMeter.consumeGas(cost, reason)

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
