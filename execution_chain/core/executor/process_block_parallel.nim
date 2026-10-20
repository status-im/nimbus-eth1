# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.push raises: [], gcsafe.}

import
  std/atomics,
  ../../common/common,
  ../../db/ledger,
  ../../db/core_db,
  ../../transaction,
  ../../evm/state,
  ../../evm/types,
  ../../evm/precompiles,
  ../../evm/interpreter/gas_costs,
  ../../block_access_list/[bal_builder, bal_overlay, bal_tracker],
  ../../concurrency/shared_types,
  ../eip6110,
  ../eip7691,
  ./process_transaction,
  ./executor_helpers,
  eth/common/transaction_utils,
  eth/common/receipts_rlp,
  taskpools,
  results,
  stew/assign2

from ../../transaction/call_types import intrinsicGas, IntrinsicGas

const
  optimisticPrefetchMinTxs {.intdefine.} = 5
  balPrefetchChunkSize {.intdefine.} = 16
static:
  doAssert optimisticPrefetchMinTxs > 0
  doAssert balPrefetchChunkSize > 0

type
  OptimisticPrefetchCtx* = object
    com: CommonRef
    txFrame: CoreDbTxRef
    parent: Header
    blockCtx: BlockContext
    cancelled: Atomic[bool]
    currentIndex: Atomic[int]

  OptimisticTxEntry* = object
    tx: ptr Transaction
    txIndex: int
    sender: Address
    senderReady: Atomic[bool]

  BalPrefetchChunk = tuple[accIdx, slotStart, slotEnd: int, warm: bool] # slotEnd is exclusive

  BalPrefetchCtx* = object
    txFrame: CoreDbTxRef
    fork: EVMFork
    balPtr: ptr BlockAccessList
    chunks: seq[BalPrefetchChunk]
    warmForStateRoot: bool
    nextIndex: Atomic[int]
    cancelled: Atomic[bool]

  BalParallelTxCtx = object
    com: CommonRef
    txFrame: CoreDbTxRef
    parent: Header
    blockCtx: BlockContext
    balPtr: ptr BlockAccessList
    codesPtr: ptr CodeLookup
    sharedBuilder: ptr BlockAccessListBuilder
    blooms: ptr UncheckedArray[Bloom]
    cancelled: Atomic[bool]

  BalParallelTxEntry = object
    tx: ptr Transaction
    txIndex: int
    intrinsic: IntrinsicGas
    gasUsed: GasInt
    blockExecutionGasUsed: GasInt
    blockStateGasUsed: GasInt
    blobGasUsed: uint64
    status: bool
    payer: Opt[Address]
    frameReceipts: SharedBytes
    logs: SharedBytes
    error: SharedString
    preempted: bool

template isStale(ctx: ptr OptimisticPrefetchCtx, txIndex: int): bool =
  ctx[].cancelled.load(moAcquire) or ctx[].currentIndex.load(moAcquire) >= txIndex

proc recoverAndPrefetchTask*(
    ctx: ptr OptimisticPrefetchCtx, e: ptr OptimisticTxEntry
): bool {.nimcall.} =
  if not ctx.isNil() and ctx.isStale(e[].txIndex):
    return true

  # Recover the sender from the signature. `default(Address)` signals sig
  # check failure.
  let sender = e[].tx[].recoverSenderCached().valueOr(default(Address))
  e[].sender = sender
  e[].senderReady.store(true, moRelease)

  # When ctx is non-nil, optimistic state prefetch is enabled
  if ctx.isNil() or sender == default(Address) or ctx.isStale(e[].txIndex):
    return true

  # Create the ledger without triggering a ref count increment on the txFrame
  # which is owned by the main/parent thread.
  let ledger = LedgerRef()
  ledger.borrowTxFrame(ctx[].txFrame)
  discard ledger.beginSavePoint()

  # Create the vmState without triggering a ref count increment on the common object
  # which is owned by the main/parent thread.
  let vmState = BaseVMState()
  vmState.borrowCom(ctx[].com)
  defer:
    vmState.dispose()
  vmState.ledger = ledger
  assign(vmState.parent, ctx[].parent)
  assign(vmState.blockCtx, ctx[].blockCtx)
  const txCtx = default(TxContext)
  assign(vmState.txCtx, txCtx)
  vmState.hardFork = vmState.determineFork
  vmState.fork = ToEVMFork[vmState.hardFork]
  vmState.gasCosts = vmState.fork.forkToSchedule
  vmState.tracer = nil
  vmState.receipts.setLen(0)
  vmState.receiptBlooms.setLen(0)
  vmState.cumulativeGasUsed = 0
  vmState.blockExecutionGasUsed = 0
  vmState.blockStateGasUsed = 0
  vmState.blobGasUsed = 0'u64
  vmState.depositReqs.setLen(0)
  vmState.refundCounter = 0
  vmState.balTracker = nil

  # Execute the transaction discarding the results in order to fill the in memory caches.
  vmState.prefetchTransaction(e[].tx[], sender)

  true

template withSenderParallel*(
    vmState: BaseVMState,
    txs: openArray[Transaction],
    bal: Opt[BlockAccessListRef],
    body: untyped,
) =
  # Execute transactions offloading the signature checking to the task pool
  var
    entries = newSeq[OptimisticTxEntry](txs.len)
    futs = newSeq[Flowvar[bool]](txs.len)
    ctx: OptimisticPrefetchCtx
    ctxPtr: ptr OptimisticPrefetchCtx = nil

  # Skip optimistic state prefetch when block access list prefetch is running
  # to avoid prefetching the same state twice.
  if txs.len >= optimisticPrefetchMinTxs and
      vmState.com.optimisticStatePrefetchEnabled() and
      not vmState.com.balStatePrefetchEnabled(vmState.blockCtx.timestamp, bal):
    ctx.parent = vmState.parent
    ctx.blockCtx = vmState.blockCtx
    ctx.com = vmState.com
    # Run the prefetch on the parent frame because the current frame will
    # be writen to during block execution and this way we avoid having to
    # use locking on the frame data structures.
    ctx.txFrame = vmState.ledger.txFrame.parent()
    ctx.cancelled.store(false, moRelease)
    ctx.currentIndex.store(0, moRelease)
    ctxPtr = ctx.addr

  # Spawn one task per transaction that recovers the sender and, when ctxPtr
  # is non-nil, also performs an optimistic state prefetch. Spawning here
  # allows the task to start early, while we still haven't processed subsequent txs.
  for i, e in entries.mpairs():
    e.tx = txs[i].addr
    e.txIndex = i
    let entryPtr = e.addr
    futs[i] = vmState.com.taskpool.spawn recoverAndPrefetchTask(ctxPtr, entryPtr)

  try:
    for txIndex {.inject.}, e in entries.mpairs():
      template tx(): untyped =
        txs[txIndex]

      if not ctxPtr.isNil():
        ctxPtr[].currentIndex.store(txIndex, moRelease)

      let sender {.inject.} =
        if e.senderReady.load(moAcquire):
          e.sender
        else:
          tx.recoverSenderCached().valueOr(default(Address))

      body
  finally:
    if not ctxPtr.isNil():
      # Cancel any in-flight prefetch tasks so that they bail out quickly.
      ctxPtr[].cancelled.store(true, moRelease)
    # Wait for all tasks to complete before returning so that no task
    # outlives the local data it references.
    for f in futs.mitems():
      discard sync(f)

template slotCount(accChanges: AccountChanges, warm = false): int =
  if warm:
    accChanges.storageChanges.len
  else:
    accChanges.storageReads.len + accChanges.storageChanges.len

template isWritten(accChanges: AccountChanges): bool =
  accChanges.storageChanges.len > 0 or accChanges.balanceChanges.len > 0 or
    accChanges.nonceChanges.len > 0 or accChanges.codeChanges.len > 0

func addBalPrefetchChunks(
    chunks: var seq[BalPrefetchChunk], bal: BlockAccessList, warm: bool) =
  ## Split each account's storage slots into chunks so that the slots of large
  ## contracts are fetched by many workers in parallel. The first chunk of each
  ## account also fetches the account and the remaining chunks follow in
  ## round-robin order across accounts.
  let first = chunks.len
  for accIdx in 0 ..< bal.len:
    if not warm or bal[accIdx].isWritten():
      chunks.add (accIdx, 0, min(balPrefetchChunkSize, bal[accIdx].slotCount(warm)), warm)

  var c = first
  while c < chunks.len:
    let
      (accIdx, _, prevEnd, _) = chunks[c]
      numSlots = bal[accIdx].slotCount(warm)
    if prevEnd < numSlots:
      chunks.add (accIdx, prevEnd, min(prevEnd + balPrefetchChunkSize, numSlots), warm)
    inc c

func buildBalPrefetchChunks(
    bal: BlockAccessList, warmWrites: bool, chunks: var seq[BalPrefetchChunk]) =
  chunks = newSeqOfCap[BalPrefetchChunk](if warmWrites: 2 * bal.len else: bal.len)
  chunks.addBalPrefetchChunks(bal, warm = false)
  if warmWrites:
    chunks.addBalPrefetchChunks(bal, warm = true)

proc balPrefetchWorker*(ctx: ptr BalPrefetchCtx): bool {.nimcall.} =
  template isCancelled(): bool =
    ctx[].cancelled.load(moRelaxed)

  let len = ctx[].chunks.len
  while true:
    if isCancelled():
      break

    let i = ctx[].nextIndex.fetchAdd(1, moRelaxed)
    if i >= len:
      break

    let
      (accIdx, slotStart, slotEnd, warm) = ctx[].chunks[i]
      accChanges = addr ctx[].balPtr[][accIdx]

    # Precompile contracts don't exist in the state trie and don't get loaded
    # when called so we don't prefetch them. The BAL can contain precompile addresses
    # but in most cases the state trie account is not actually fetched.
    if accChanges[].slotCount == 0 and not accChanges[].isWritten() and
        isPrecompile(ctx[].fork, accChanges[].address):
      continue

    let accPath = accChanges[].address.computeAccPath

    if warm:
      if slotStart == 0:
        ctx[].txFrame.warmAccountPath(accPath, ctx[].warmForStateRoot)
      if slotStart < slotEnd and not isCancelled():
        let stoID = ctx[].txFrame.warmStorageID(accPath).valueOr:
          continue
        for k in slotStart ..< slotEnd:
          if isCancelled():
            break
          ctx[].txFrame.warmSlotPath(
            stoID, computeSlotKey(accChanges[].storageChanges[k].slot),
            ctx[].warmForStateRoot)
      continue

    if slotStart == 0:
      discard ctx[].txFrame.fetchAccount(accPath)

    let numReads = accChanges[].storageReads.len
    for k in slotStart ..< slotEnd:
      if isCancelled():
        break
      let slot =
        if k < numReads:
          accChanges[].storageReads[k]
        else:
          accChanges[].storageChanges[k - numReads].slot
      discard ctx[].txFrame.fetchSlot(accPath, computeSlotKey(slot))

  true

template withBalPrefetchParallel*(
    vmState: BaseVMState, bal: Opt[BlockAccessListRef], warmForStateRoot: bool,
    body: untyped
) =
  let balRef = bal.get()

  var ctx: BalPrefetchCtx
  ctx.balPtr = balRef[].addr
  # Read through the parent frame because the current frame is written to
  # during block execution; this avoids locking on the frame data structures.
  ctx.txFrame = vmState.ledger.txFrame.parent()
  ctx.fork = vmState.fork
  buildBalPrefetchChunks(balRef[], vmState.com.balStatePrefetchWarmWrites, ctx.chunks)
  ctx.warmForStateRoot = warmForStateRoot
  ctx.nextIndex.store(0, moRelease)
  ctx.cancelled.store(false, moRelease)

  let
    ctxPtr = ctx.addr
    pool = vmState.com.balPrefetchPool
    numWorkers = min(pool.numWorkers, ctx.chunks.len)

  var futs = newSeq[Flowvar[bool]](numWorkers)
  for i in 0 ..< numWorkers:
    futs[i] = pool.taskpool.spawn balPrefetchWorker(ctxPtr)

  try:
    body
  finally:
    # Signal completion so workers stop claiming new items, then collect all
    # so that no worker outlives the data it references.
    ctxPtr[].cancelled.store(true, moRelease)
    for f in futs.mitems():
      discard sync(f)

func packedLogsSize(logs: openArray[Log]): int =
  var size = sizeof(uint32)
  for log in logs:
    size +=
      sizeof(Address) + sizeof(uint32) + log.topics.len * sizeof(Topic) + sizeof(uint32) +
      log.data.len
  size

proc packLogs(logs: openArray[Log], packed: var openArray[byte]): int =
  var
    pos = 0

  template put(src: pointer, n: int) =
    copyMem(addr packed[pos], src, n)
    pos += n

  template putLen(v: int) =
    var x = uint32(v)
    put(addr x, sizeof(uint32))

  putLen(logs.len)
  for log in logs:
    put(unsafeAddr log.address, sizeof(Address))
    putLen(log.topics.len)
    if log.topics.len > 0:
      put(unsafeAddr log.topics[0], log.topics.len * sizeof(Topic))
    putLen(log.data.len)
    if log.data.len > 0:
      put(unsafeAddr log.data[0], log.data.len)
  pos

proc packLogs(logs: openArray[Log]): SharedBytes =
  var
    size = packedLogsSize(logs)
    packed = SharedBytes.init(size, zeroed = false)

  doAssert packLogs(logs, packed.data(asOpenArray = true)) == size
  packed

proc unpackLogs(buf: openArray[byte], output: var seq[Log]): int =
  var pos = 0

  template get(dst: pointer, n: int) =
    copyMem(dst, unsafeAddr buf[pos], n)
    pos += n

  template getLen(): int =
    var x: uint32
    get(addr x, sizeof(uint32))
    int(x)

  var logs = newSeq[Log](getLen())
  for log in logs.mitems:
    get(addr log.address, sizeof(Address))
    let topicsLen = getLen()
    if topicsLen > 0:
      log.topics = newSeqUninit[Topic](topicsLen)
      get(addr log.topics[0], topicsLen * sizeof(Topic))
    let dataLen = getLen()
    if dataLen > 0:
      log.data = newSeqUninit[byte](dataLen)
      get(addr log.data[0], dataLen)

  output = move(logs)
  pos

proc packFrameReceipts(receipts: openArray[FrameReceipt]): SharedBytes =
  var size = sizeof(uint32)
  for rec in receipts:
    size +=
      sizeof(uint8) +
      sizeof(GasInt) +
      sizeof(GasInt) +
      packedLogsSize(rec.logs)

  var
    packed = SharedBytes.init(size, zeroed = false)
    pos = 0

  template put(src: pointer, n: int) =
    copyMem(addr packed[pos], src, n)
    pos += n

  template putLen(v: int) =
    var x = uint32(v)
    put(addr x, sizeof(uint32))

  putLen(receipts.len)
  for rec in receipts:
    put(addr rec.status, sizeof(uint8))
    put(addr rec.gasUsed, sizeof(GasInt))
    put(addr rec.stateGasUsed, sizeof(GasInt))
    pos += packLogs(rec.logs, packed.toOpenArray(pos))

  packed

proc unpackFrameReceipts(buf: openArray[byte]): seq[FrameReceipt] =
  var pos = 0

  template get(dst: pointer, n: int) =
    copyMem(dst, unsafeAddr buf[pos], n)
    pos += n

  template getLen(): int =
    var x: uint32
    get(addr x, sizeof(uint32))
    int(x)

  var recs = newSeq[FrameReceipt](getLen())
  for rec in recs.mitems:
    get(addr rec.status, sizeof(uint8))
    get(addr rec.gasUsed, sizeof(GasInt))
    get(addr rec.stateGasUsed, sizeof(GasInt))
    pos += unpackLogs(buf.toOpenArray(pos, buf.len-1), rec.logs)

  move(recs)

proc processTxTask(
    ctx: ptr BalParallelTxCtx, e: ptr BalParallelTxEntry
): bool {.nimcall.} =
  if ctx[].cancelled.load(moAcquire):
    # Another task has already failed and cancelled the block.
    e[].preempted = true
    return false

  let sender = e[].tx[].recoverSenderCached().valueOr:
    e[].error = SharedString.init("could not recover sender")
    ctx[].cancelled.store(true, moRelease)
    return false

  # Create the ledger without triggering a ref count increment on the txFrame
  # which is owned by the main/parent thread.
  let ledger = LedgerRef()
  ledger.borrowTxFrame(ctx[].txFrame)
  ledger.balOverlay =
    Opt.some(BlockAccessListOverlay.init(ctx[].balPtr, ctx[].codesPtr, e[].txIndex + 1))
  discard ledger.beginSavePoint()

  # Create the vmState without triggering a ref count increment on the common object
  # which is owned by the main/parent thread.
  let vmState = BaseVMState()
  vmState.borrowCom(ctx[].com)
  defer:
    vmState.dispose()
  vmState.ledger = ledger
  assign(vmState.parent, ctx[].parent)
  assign(vmState.blockCtx, ctx[].blockCtx)
  const txCtx = default(TxContext)
  assign(vmState.txCtx, txCtx)
  vmState.hardFork = vmState.determineFork
  vmState.fork = ToEVMFork[vmState.hardFork]
  vmState.gasCosts = vmState.fork.forkToSchedule
  vmState.tracer = nil
  vmState.receipts.setLen(0)
  vmState.receiptBlooms.setLen(0)
  vmState.cumulativeGasUsed = 0
  vmState.blockExecutionGasUsed = 0
  vmState.blockStateGasUsed = 0
  vmState.blobGasUsed = 0'u64
  vmState.depositReqs.setLen(0)
  vmState.refundCounter = 0
  if not ctx[].sharedBuilder.isNil():
    vmState.balTracker =
      BlockAccessListTrackerRef.init(ledger.ReadOnlyLedger, ctx[].sharedBuilder)
    vmState.balTracker.setBlockAccessIndex(e[].txIndex + 1)

  let intrinsic = e[].tx[].intrinsicGas(vmState.hardFork, sender)
  let txResult = vmState.processTransaction(e[].tx[], sender,
                   intrinsic = Opt.some(intrinsic), persist = false).valueOr:
    e[].error = SharedString.init(error)
    ctx[].cancelled.store(true, moRelease)
    return false

  e[].intrinsic = intrinsic
  e[].gasUsed = txResult.gasUsed
  e[].blockExecutionGasUsed = vmState.blockExecutionGasUsed
  e[].blockStateGasUsed = vmState.blockStateGasUsed
  e[].blobGasUsed = vmState.blobGasUsed
  e[].status = vmState.status
  if vmState.frameEnabled():
    e[].payer = vmState.payer()
    e[].frameReceipts = packFrameReceipts(vmState.frameReceipts)
  if not ctx[].blooms.isNil():
    calcLogsBloom(vmState.txLogs, ctx[].blooms[e[].txIndex])
  if vmState.txLogs.len > 0:
    e[].logs = packLogs(vmState.txLogs)

  true

proc processTransactionsParallel*(
    vmState: BaseVMState,
    transactions: seq[Transaction],
    balRef: BlockAccessListRef,
    skipReceipts: bool,
    collectDeposits: bool,
): Result[void, string] =
  doAssert vmState.fork >= FkAmsterdam
  doAssert not vmState.com.statelessProvider

  let n = transactions.len()

  # Build the code lookup table for code adopted from BAL.
  # Code in the pre state no need to go into this table.
  let codeLookup = CodeLookup.init(balRef[])

  var
    ctx: BalParallelTxCtx
    entries = newSeq[BalParallelTxEntry](n)
    futs = newSeq[Flowvar[bool]](n)

  ctx.com = vmState.com
  ctx.txFrame = vmState.ledger.txFrame
  ctx.parent = vmState.parent
  ctx.blockCtx = vmState.blockCtx
  ctx.balPtr = balRef[].addr
  ctx.codesPtr = codeLookup.addr
  ctx.sharedBuilder = if vmState.balTrackerEnabled: vmState.balTracker.builder else: nil
  if not skipReceipts and n > 0:
    doAssert vmState.receiptBlooms.len == n
    ctx.blooms = cast[ptr UncheckedArray[Bloom]](vmState.receiptBlooms[0].addr)

  for i in 0 ..< n:
    entries[i].tx = transactions[i].addr
    entries[i].txIndex = i
    futs[i] = vmState.com.taskpool.spawn processTxTask(ctx.addr, entries[i].addr)

  # Number of tasks already synced. On an early return the remaining tasks must
  # still be synced before their entry/ctx data goes out of scope, otherwise a
  # still running task would reference freed memory and leak its Flowvar.
  var synced = 0
  defer:
    while synced < n:
      discard sync(futs[synced])
      inc synced
    for i in 0 ..< n:
      entries[i].logs.dispose()
      entries[i].error.dispose()
      entries[i].frameReceipts.dispose()

  vmState.ledger.applyBlockAccessList(balRef[], codeLookup, n)

  let depositContractAddress = vmState.com.depositContractAddress

  # Process each result as soon as its task completes so the main thread makes
  # progress while the remaining tasks keep running in the background.
  for i in 0 ..< n:
    let ok = sync(futs[i])
    inc synced
    if not ok:
      # find the task that caused the failure
      var failIdx = i
      while entries[failIdx].preempted and failIdx + 1 < n:
        inc failIdx
        discard sync(futs[failIdx])
        inc synced
      return err(
        "Error processing tx with index " & $failIdx & ":" &
          entries[failIdx].error.toString()
      )

    block:
      template fail(msg: string) =
        ctx.cancelled.store(true, moRelease)
        return err("Error processing tx with index " & $i & ":" & msg)

      checkBlockGasCapacity(vmState, transactions[i], entries[i].intrinsic, fail)

    vmState.cumulativeGasUsed += entries[i].gasUsed
    vmState.blockExecutionGasUsed += entries[i].blockExecutionGasUsed
    vmState.blockStateGasUsed += entries[i].blockStateGasUsed
    vmState.blobGasUsed += entries[i].blobGasUsed
    vmState.status = entries[i].status

    # Enforce the block gas limit on the running total so that an invalid
    # over-limit block is rejected as early as possible, cancelling the
    # remaining tasks instead of executing every transaction.
    if vmState.blockCtx.gasLimit <
        max(vmState.blockExecutionGasUsed, vmState.blockStateGasUsed):
      ctx.cancelled.store(true, moRelease)
      return err(
        "Error processing tx with index " & $i & ": block gas limit reached (2D). " &
          "gasLimit=" & $vmState.blockCtx.gasLimit & ", executionGas=" &
          $vmState.blockExecutionGasUsed & ", stateGas=" & $vmState.blockStateGasUsed
      )

    if entries[i].frameReceipts.len > 0:
      # only need payer and receipts to create EIP-8141 receipts
      vmState.frameCtx.snapshot = FrameSnapshotRef(
        payer: entries[i].payer,
        receipts: unpackFrameReceipts(entries[i].frameReceipts.data(asOpenArray = true)),
      )
    else:
      vmState.frameCtx.snapshot = nil

    if entries[i].logs.len > 0:
      doAssert(unpackLogs(entries[i].logs.data(asOpenArray = true), vmState.txLogs) == entries[i].logs.len)
    else:
      vmState.txLogs.setLen(0)
    if collectDeposits:
      ?parseDepositLogs(vmState.depositReqs, vmState.txLogs, depositContractAddress)

    if not skipReceipts:
      vmState.receipts[i] =
        vmState.makeReceipt(transactions[i].txType)

  ok()
