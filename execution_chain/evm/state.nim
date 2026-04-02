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
  std/[options, sets, strformat],
  stew/assign2,
  ../db/ledger,
  ../common/common,
  ../block_access_list/bal_tracker,
  ./interpreter/[op_codes, gas_costs],
  ./types,
  ./evm_errors

func forkDeterminationInfoForVMState(vmState: BaseVMState): ForkDeterminationInfo =
  forkDeterminationInfo(vmState.parent.number + 1, vmState.blockCtx.timestamp)

func determineFork*(vmState: BaseVMState): HardFork =
  vmState.com.toHardFork(vmState.forkDeterminationInfoForVMState)

proc init(
      self:         BaseVMState;
      ledger:       LedgerRef,
      parent:       Header;
      blockCtx:     BlockContext;
      com:          CommonRef;
      tracer:       TracerRef,
      tracker:      BlockAccessListTrackerRef,
      flags:        set[VMFlag] = {}) =
  ## Initialisation helper
  # Take care to (re)set all fields since the VMState might be recycled
  self.com = com
  self.ledger = ledger
  assign(self.parent, parent)
  assign(self.blockCtx, blockCtx)
  const txCtx = default(TxContext)
  assign(self.txCtx, txCtx)
  self.flags = flags
  self.hardFork = self.determineFork
  self.fork = ToEVMFork[self.hardFork]
  self.tracer = tracer
  self.receipts.setLen(0)
  self.receiptBlooms.setLen(0)
  self.cumulativeGasUsed = 0
  self.blockExecutionGasUsed = 0
  self.blockStateGasUsed = 0
  self.gasCosts = self.fork.forkToSchedule
  self.blobGasUsed = 0'u64
  self.depositReqs.setLen(0)
  self.refundCounter = 0
  self.balTracker = tracker

func blockCtx*(header: Header): BlockContext =
  BlockContext(
    timestamp    : header.timestamp,
    gasLimit     : header.gasLimit,
    baseFeePerGas: header.baseFeePerGas.get(0.u256).truncate(GasInt),
    prevRandao   : header.prevRandao,
    difficulty   : header.difficulty,
    coinbase     : header.coinbase,
    excessBlobGas: header.excessBlobGas.get(0'u64),
    parentHash   : header.parentHash,
    slotNumber   : header.slotNumber.get(0'u64),
  )

# --------------

proc `$`*(vmState: BaseVMState): string =
  if vmState.isNil:
    result = "nil"
  else:
    result = &"VMState:"&
             &"\n  blockNumber: {vmState.parent.number + 1}"

proc new*(
      T:        type BaseVMState;
      parent:   Header;     ## parent header, account sync position
      blockCtx: BlockContext;
      com:      CommonRef;       ## block chain config
      txFrame:  CoreDbTxRef;
      tracer:   TracerRef = nil,
      storeSlotHash = false,
      enableBalTracker = false): T =
  ## Create a new `BaseVMState` descriptor from a parent block header. This
  ## function internally constructs a new account state cache rooted at
  ## `parent.stateRoot`
  ##
  ## This `new()` constructor and its variants (see below) provide a save
  ## `BaseVMState` environment where the account state cache is synchronised
  ## with the `parent` block header.
  let
    ledger = LedgerRef.init(txFrame, storeSlotHash, com.statelessProvider)
    tracker =
      if enableBalTracker:
        BlockAccessListTrackerRef.init(ledger.ReadOnlyLedger)
      else:
        nil

  new result
  result.init(
    ledger = ledger,
    parent   = parent,
    blockCtx = blockCtx,
    com      = com,
    tracer   = tracer,
    tracker  = tracker
  )

proc dispose*(vmState: BaseVMState) =
  vmState.transientStorage.dispose()
  if not vmState.balTracker.isNil():
    vmState.balTracker.dispose()
    vmState.balTracker = nil

proc reinit*(self:     BaseVMState;     ## Object descriptor
             parent:   Header;     ## parent header, account sync pos.
             blockCtx: BlockContext;
             ): bool =
  ## Re-initialise state descriptor. The `LedgerRef` database is
  ## re-initilaise only if its `getStateRoot()` doe not point to `parent.stateRoot`,
  ## already. Accumulated state data are reset. When linear, we assume that
  ## the state recently processed the parent block.
  ##
  ## This function returns `true` unless the `LedgerRef` database could be
  ## queries about its `getStateRoot()`, i.e. `isTopLevelClean` evaluated `true`. If
  ## this function returns `false`, the function argument `self` is left
  ## untouched.
  if not self.ledger.isTopLevelClean:
    return false

  if not self.balTracker.isNil():
    self.balTracker.dispose()
    self.balTracker = BlockAccessListTrackerRef.init(self.ledger.ReadOnlyLedger)

  let
    tracer = self.tracer
    tracker = self.balTracker
    com    = self.com
    ledger     = self.ledger
  self.init(
    ledger       = ledger,
    parent   = parent,
    blockCtx = blockCtx,
    com      = com,
    tracer   = tracer,
    tracker  = tracker)
  true

proc reinit*(self:   BaseVMState; ## Object descriptor
             parent: Header; ## parent header, account sync pos.
             header: Header; ## header with tx environment data fields
             ): bool =
  ## Variant of `reinit()`. The `parent` argument is used to sync the accounts
  ## cache and the `header` is used as a container to pass the `timestamp`,
  ## `gasLimit`, and `fee` values.
  ##
  ## It requires the `header` argument properly initalised so that for PoA
  ## networks, the miner address is retrievable via `ecRecover()`.
  self.reinit(
    parent   = parent,
    blockCtx = blockCtx(header),
    )

proc reinit*(self:    BaseVMState; ## Object descriptor
             parent:  Header;      ## parent header, account sync pos.
             header:  Header;      ## header with tx environment data fields
             txFrame: CoreDbTxRef; ## frame accumulating the new block's changes
             enableBalTracker: bool;
             ): bool =
  ## Variant of `reinit()` which also moves the ledger over to a new `txFrame`
  ## and rebuilds the BAL tracker from explicit per-block flags.
  if not self.ledger.isTopLevelClean:
    return false

  self.ledger.reinit(txFrame)

  if not self.balTracker.isNil():
    self.balTracker.dispose()
    self.balTracker = nil

  let tracker =
    if enableBalTracker:
      BlockAccessListTrackerRef.init(self.ledger.ReadOnlyLedger)
    else:
      nil
  self.init(
    ledger   = self.ledger,
    parent   = parent,
    blockCtx = blockCtx(header),
    com      = self.com,
    tracer   = self.tracer,
    tracker  = tracker)
  true

proc init*(
      self:   BaseVMState;     ## Object descriptor
      parent: Header;     ## parent header, account sync position
      header: Header;     ## header with tx environment data fields
      com:    CommonRef;       ## block chain config
      txFrame: CoreDbTxRef;
      tracer: TracerRef = nil,
      storeSlotHash = false,
      enableBalTracker = false,
      stateless = false,
      collectWitness = com.statelessProvider) =

  ## Variant of `new()` constructor above for in-place initalisation. The
  ## `parent` argument is used to sync the accounts cache and the `header`
  ## is used as a container to pass the `timestamp`, `gasLimit`, and `fee`
  ## values.
  ##
  ## It requires the `header` argument properly initalised so that for PoA
  ## networks, the miner address is retrievable via `ecRecover()`.
  ## `collectWitness` defaults to the global `--stateless-provider` setting but
  ## can be forced on to build a witness for a single block on demand.
  let
    ledger = LedgerRef.init(
      txFrame, storeSlotHash, collectWitness, stateless)
    tracker =
      if enableBalTracker:
        BlockAccessListTrackerRef.init(ledger.ReadOnlyLedger)
      else:
        nil

  self.init(
    ledger       = ledger,
    parent   = parent,
    blockCtx = blockCtx(header),
    com      = com,
    tracer   = tracer,
    tracker  = tracker)

proc new*(
      T: type BaseVMState;
      parent: Header;     ## parent header, account sync position
      header: Header;     ## header with tx environment data fields
      com: CommonRef;       ## block chain config
      txFrame: CoreDbTxRef;
      tracer: TracerRef = nil,
      storeSlotHash = false,
      enableBalTracker = false): T =
  ## This is a variant of the `new()` constructor above where the `parent`
  ## argument is used to sync the accounts cache and the `header` is used
  ## as a container to pass the `timestamp`, `gasLimit`, and `fee` values.
  ##
  ## It requires the `header` argument properly initalised so that for PoA
  ## networks, the miner address is retrievable via `ecRecover()`.
  new result
  result.init(
    parent = parent,
    header = header,
    com    = com,
    txFrame = txFrame,
    tracer = tracer,
    storeSlotHash = storeSlotHash,
    enableBalTracker = enableBalTracker)

func coinbase*(vmState: BaseVMState): Address =
  vmState.blockCtx.coinbase

func blockNumber*(vmState: BaseVMState): BlockNumber =
  # it should return current block number
  # and not head.number
  vmState.parent.number + 1

proc proofOfStake*(vmState: BaseVMState): bool =
  vmState.fork >= FkShanghai or
    vmState.com.proofOfStake(Header(
      number: vmState.blockNumber,
      parentHash: vmState.blockCtx.parentHash,
      difficulty: vmState.blockCtx.difficulty,
    ), vmState.ledger.txFrame)

proc difficultyOrPrevRandao*(vmState: BaseVMState): UInt256 =
  if vmState.proofOfStake():
    # EIP-4399/EIP-3675
    UInt256.fromBytesBE(vmState.blockCtx.prevRandao.data)
  else:
    vmState.blockCtx.difficulty

method getAncestorHash*(
    vmState: BaseVMState, blockNumber: BlockNumber): Hash32 {.gcsafe, base.} =
  vmState.ledger.getBlockHash(blockNumber)

proc readOnlyLedger*(vmState: BaseVMState): ReadOnlyLedger {.inline.} =
  ReadOnlyLedger(vmState.ledger)

func collectWitness*(vmState: BaseVMState): bool =
  vmState.ledger.collectWitness

func stateless*(vmState: BaseVMState): bool =
  vmState.ledger.stateless

template mutateLedger*(vmState: BaseVMState, body: untyped): untyped =
  block:
    let ledger {.inject.} = vmState.ledger
    body

proc status*(vmState: BaseVMState): bool =
  ExecutionOK in vmState.flags

proc `status=`*(vmState: BaseVMState, status: bool) =
 if status: vmState.flags.incl ExecutionOK
 else: vmState.flags.excl ExecutionOK

func tracingEnabled*(vmState: BaseVMState): bool =
  vmState.tracer.isNil.not

template balTrackerEnabled*(vmState: BaseVMState): bool =
  vmState.balTracker.isNil.not

template blockAccessList*(vmState: BaseVMState): Opt[BlockAccessListRef] =
  if vmState.balTrackerEnabled:
    vmState.balTracker.getBlockAccessList()
  else:
    Opt.none(BlockAccessListRef)

template enableFrame*(vmState: BaseVMState) =
  vmState.frameCtx.snapshot = FrameSnapshotRef()

template disableFrame*(vmState: BaseVMState) =
  vmState.frameCtx.snapshot = nil

template frameEnabled*(vmState: BaseVMState): bool =
  vmState.frameCtx.snapshot.isNil.not

func clone(snapshot: FrameSnapshotRef): FrameSnapshotRef =
  FrameSnapshotRef(
    currentFrameIndex: snapshot.currentFrameIndex,
    receipts         : snapshot.receipts,
    payer            : snapshot.payer,
    senderApproved   : snapshot.senderApproved,
    stateGasLeft     : snapshot.stateGasLeft,
    ocOwners         : snapshot.ocOwners,
  )

func copyFrameContext*(vmState: BaseVMState): FrameSnapshotRef =
  if vmState.frameEnabled:
    vmState.frameCtx.snapshot.clone()
  else:
    nil

func restoreFrameContext*(vmState: BaseVMState, snapshot: FrameSnapshotRef) =
  vmState.frameCtx.snapshot = snapshot

template getSignaturesLen*(vmState: BaseVMState): int =
  if vmState.txCtx.tx.isNil:
    0
  else:
    vmState.txCtx.tx.signatures.len

template getSignature*(vmState: BaseVMState, index: int): ptr FrameSignature =
  vmState.txCtx.tx.signatures[index].addr

template getFramesLen*(vmState: BaseVMState): int =
  if vmState.txCtx.tx.isNil:
    0
  else:
    vmState.txCtx.tx.frames.len

template getFrame*(vmState: BaseVMState, index: int): ptr TransactionFrame =
  vmState.txCtx.tx.frames[index].addr

template getResolvedSigner*(vmState: BaseVMState, sigIndex: int): Address =
  vmState.frameCtx.resolvedSigners[sigIndex]

template getFrameStatus*(vmState: BaseVMState, frameIndex: int): uint8 =
  vmState.frameCtx.snapshot.receipts[frameIndex].status

template getFrameGasUsed*(vmState: BaseVMState, frameIndex: int): GasInt =
  vmState.frameCtx.snapshot.receipts[frameIndex].gasUsed

template getFrameStateGasUsed*(vmState: BaseVMState, frameIndex: int): GasInt =
  vmState.frameCtx.snapshot.receipts[frameIndex].stateGasUsed

template getCurrentFrameIndex*(vmState: BaseVMState): int =
  vmState.frameCtx.snapshot.currentFrameIndex

template getMaxCost*(vmState: BaseVMState): UInt256 =
  vmState.frameCtx.maxCost

template getLegacyNonce*(vmState: BaseVMState): uint64 =
  vmState.frameCtx.legacyNonce

template getTransaction*(vmState: BaseVMState): ptr Transaction =
  vmState.txCtx.tx

template senderApproved*(vmState: BaseVMState): bool =
  vmState.frameCtx.snapshot.senderApproved

template senderApproved*(vmState: BaseVMState, val: bool) =
  vmState.frameCtx.snapshot.senderApproved = val

template payer*(vmState: BaseVMState): Opt[common.Address] =
  vmState.frameCtx.snapshot.payer

template payer*(vmState: BaseVMState, address: common.Address) =
  vmState.frameCtx.snapshot.payer = Opt.some(address)

func latestFrameReceipt*(vmState: BaseVMState): lent FrameReceipt =
  vmState.frameCtx.snapshot.receipts[^1]

func chargeFrameStateGas*(vmState: BaseVMState, amount: GasInt, reason: string): EvmResultVoid =
  if vmState.frameCtx.snapshot.stateGasLeft < amount:
    return err(gasErr(OutOfGas))
  vmState.frameCtx.snapshot.stateGasLeft -= amount
  ok()

func creditFrameStateGasRefund*(vmState: BaseVMState, owner: int, amount: GasInt) =
  if owner == vmState.frameCtx.snapshot.currentFrameIndex:
    vmState.frameCtx.snapshot.stateGasLeft += amount
    # A refund only ever undoes a charge, so the pool never
    # exceeds the frame's declared budget.
    let
      frame = vmState.getFrame(owner)
    doAssert vmState.frameCtx.snapshot.stateGasLeft <= frame.stateGasLimit
  else:
    let
      receipt = vmState.frameCtx.snapshot.receipts[owner].addr
    receipt.stateGasUsed -= amount

template frameStateGasLeft*(vmState: BaseVMState): GasInt =
  vmState.frameCtx.snapshot.stateGasLeft

const
  FRAME_STATUS_FAILURE* = 0
  FRAME_STATUS_SUCCESS* = 1
  FRAME_STATUS_SKIPPED* = 2

func frameOutcomeFailure*(vmState: BaseVMState, executionGas: GasInt) =
  vmState.frameCtx.snapshot.receipts.add FrameReceipt(
    status: FRAME_STATUS_FAILURE,
    gasUsed: executionGas,
  )

func frameOutcome*(vmState: BaseVMState, status: bool, executionGas: GasInt, stateGas: GasInt) =
  vmState.frameCtx.snapshot.receipts.add FrameReceipt(
    status: if status: FRAME_STATUS_SUCCESS
            else: FRAME_STATUS_FAILURE,
    gasUsed: executionGas,
    stateGasUsed: stateGas,
  )

func frameOutcomeSuccess*(vmState: BaseVMState, executionGas: GasInt, stateGas: GasInt, logs: sink seq[Log]) =
  vmState.frameCtx.snapshot.receipts.add FrameReceipt(
    status: FRAME_STATUS_SUCCESS,
    gasUsed: executionGas,
    stateGasUsed: stateGas,
    logs: move(logs),
  )

func frameOutcomeFailure*(vmState: BaseVMState, executionGas: GasInt, stateGas: GasInt) =
  vmState.frameCtx.snapshot.receipts.add FrameReceipt(
    status: FRAME_STATUS_FAILURE,
    gasUsed: executionGas,
    stateGasUsed: stateGas,
  )

func frameOutcomeSkipped*(vmState: BaseVMState) =
  vmState.frameCtx.snapshot.receipts.add FrameReceipt(status: FRAME_STATUS_SKIPPED)

func transactionDiff*(vmState: BaseVMState, snapshot: FrameSnapshotRef): TransactionDiffRef =
  if vmState.frameCtx.txDiff.isNil.not:
    return vmState.frameCtx.txDiff
  vmState.frameCtx.txDiff = transactionDiff(vmState.readOnlyLedger, snapshot)
  vmState.frameCtx.txDiff

template frameReceipts*(vmState: BaseVMState): seq[FrameReceipt] =
  vmState.frameCtx.snapshot.receipts

proc captureTxStart*(vmState: BaseVMState, gasLimit: GasInt) =
  if vmState.tracingEnabled:
    vmState.tracer.captureTxStart(gasLimit)

proc captureTxEnd*(vmState: BaseVMState, restGas: GasInt) =
  if vmState.tracingEnabled:
    vmState.tracer.captureTxEnd(restGas)

proc captureStart*(vmState: BaseVMState, comp: Computation,
                   sender: Address, to: Address,
                   create: bool, input: openArray[byte],
                   gasLimit: GasInt, value: UInt256) =
  if vmState.tracingEnabled:
    vmState.tracer.captureStart(comp, sender, to, create, input, gasLimit, value)

proc captureEnd*(vmState: BaseVMState, comp: Computation, output: openArray[byte],
                 gasUsed: GasInt, error: Opt[string]) =
  if vmState.tracingEnabled:
    vmState.tracer.captureEnd(comp, output, gasUsed, error)

proc captureEnter*(vmState: BaseVMState, comp: Computation, op: Op,
                   sender: Address, to: Address,
                   input: openArray[byte], gasLimit: GasInt,
                   value: UInt256) =
  if vmState.tracingEnabled:
    vmState.tracer.captureEnter(comp, op, sender, to, input, gasLimit, value)

proc captureExit*(vmState: BaseVMState, comp: Computation, output: openArray[byte],
                  gasUsed: GasInt, error: Opt[string]) =
  if vmState.tracingEnabled:
    vmState.tracer.captureExit(comp, output, gasUsed, error)

proc captureOpStart*(vmState: BaseVMState, comp: Computation, pc: int,
                   op: Op, gas: GasInt,
                   depth: int): int =
  if vmState.tracingEnabled:
    let fixed = vmState.gasCosts[op].kind == GckFixed
    result = vmState.tracer.captureOpStart(comp, fixed, pc, op, gas, depth)

proc captureGasCost*(vmState: BaseVMState,
                    comp: Computation,
                    op: Op, gasCost: GasInt, executionGasLeft: GasInt,
                    depth: int) =
  if vmState.tracingEnabled:
    let fixed = vmState.gasCosts[op].kind == GckFixed
    vmState.tracer.captureGasCost(comp, fixed, op, gasCost, executionGasLeft, depth)

proc captureOpEnd*(vmState: BaseVMState, comp: Computation, pc: int,
                   op: Op, gas: GasInt, refund: int64,
                   rData: openArray[byte],
                   depth: int, opIndex: int) =
  if vmState.tracingEnabled:
    let fixed = vmState.gasCosts[op].kind == GckFixed
    vmState.tracer.captureOpEnd(comp, fixed, pc, op, gas, refund, rData, depth, opIndex)

proc captureFault*(vmState: BaseVMState, comp: Computation, pc: int,
                   op: Op, gas: GasInt, refund: int64,
                   rData: openArray[byte],
                   depth: int, error: Opt[string]) =
  if vmState.tracingEnabled:
    let fixed = vmState.gasCosts[op].kind == GckFixed
    vmState.tracer.captureFault(comp, fixed, pc, op, gas, refund, rData, depth, error)

proc capturePrepare*(vmState: BaseVMState, comp: Computation, depth: int) =
  if vmState.tracingEnabled:
    vmState.tracer.capturePrepare(comp, depth)
