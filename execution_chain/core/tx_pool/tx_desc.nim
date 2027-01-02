# Nimbus
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.push raises: [], gcsafe.}

import
  chronicles,
  metrics,
  std/[times, tables, sets, typetraits],
  eth/eip1559,
  eth/common/transaction_utils,
  stew/[sorted_set, bitseqs],
  web3/engine_api_types,
  ../../common/common,
  ../../evm/state,
  ../../evm/types,
  ../../db/ledger,
  ../../constants,
  ../../transaction,
  ../../transaction/call_types,
  ../chain/forked_chain,
  ../pow/header,
  ../eip4844,
  ../eip7594,
  ../eip7702,
  ../validate,
  ../pooled_txs,
  ../tx_hash,
  ./tx_tabs,
  ./tx_item

from ../eip8141 import exceedsVerifyGas, hasPublicMempoolShape, protocolProofsHold

logScope:
  topics = "txpool"

declareGauge   nec_txpool_transactions,   "Transactions currently in the pool"
declareGauge   nec_txpool_senders,        "Distinct senders with pooled transactions"
declareCounter nec_txpool_added,          "Transactions accepted into the pool"
declareCounter nec_txpool_removed,        "Transactions removed from the pool"
declareCounter nec_txpool_rejected,       "Transactions rejected on add",
  labels = ["reason"]

type
  PosPayloadAttr* = object
    feeRecipient: Address
    timestamp   : EthTime
    prevRandao  : Bytes32
    withdrawals : seq[Withdrawal] ## EIP-4895
    beaconRoot  : Hash32 ## EIP-4788
    slotNumber  : uint64 ## EIP-7843
    targetGasLimit: Opt[uint64]

  TxAddedObserver = proc(item: TxItemRef) {.gcsafe, raises: [].}

  TxPoolRef* = ref object
    vmState  : BaseVMState
    chain    : ForkedChainRef
    senderTab: TxSenderTab
    idTab    : TxIdTab
    wireTab  : TxWireTab
    rmHash   : Hash32
    pos      : PosPayloadAttr
    blobTab  : BlobLookupTab
    oldestTxTime: Time
      ## When the oldest tx was added, or earlier: no tx expires before
      ## `TX_ITEM_LIFETIME` after it. Lets a full pool skip the expiry pass.
    onAddedTx*: TxAddedObserver

const
  MAX_POOL_SIZE = 10000
  MAX_TXS_PER_ACCOUNT* = 2048
  MAX_BLOB_TXS_PER_ACCOUNT* = 16
  TX_ITEM_LIFETIME* = initDuration(minutes = 10)
  # Without the blob sidecar, also for blob txs
  TX_MAX_SIZE = 128 * 1024

# ------------------------------------------------------------------------------
# Private functions
# ------------------------------------------------------------------------------

func getBaseFee(com: CommonRef; parent: Header): GasInt =
  ## Calculates the `baseFee` of the head assuming this is the parent of a
  ## new block header to generate.
  ## Post Merge rule
  calcEip1599BaseFee(
    parent.gasLimit,
    parent.gasUsed,
    parent.baseFeePerGas.get(0.u256)).truncate(GasInt)

func getGasLimit(com: CommonRef; parent: Header, targetGasLimit: Opt[uint64]): GasInt =
  ## Post Merge rule
  let desiredLimit = targetGasLimit.get(com.gasLimit)
  calcGasLimit1559(parent.gasLimit, desiredLimit = desiredLimit)

proc setupVMState(com: CommonRef;
                  parent: Header,
                  parentHash: Hash32,
                  pos: PosPayloadAttr,
                  parentFrame: CoreDbTxRef): BaseVMState =

  let
    fork = com.toHardFork(pos.timestamp)
    gasLimit = getGasLimit(com, parent, pos.targetGasLimit)

  result = BaseVMState.new(
    parent   = parent,
    blockCtx = BlockContext(
      timestamp    : pos.timestamp,
      gasLimit     : gasLimit,
      baseFeePerGas: getBaseFee(com, parent),
      prevRandao   : pos.prevRandao,
      difficulty   : UInt256.zero(),
      coinbase     : pos.feeRecipient,
      excessBlobGas: com.calcExcessBlobGas(parent, fork),
      parentHash   : parentHash,
      slotNumber   : pos.slotNumber,
    ),
    txFrame = parentFrame.txFrameBegin(),
    com     = com,
    enableBalTracker = com.isAmsterdamOrLater(pos.timestamp))

template append(tab: var TxSenderTab, sn: TxSenderNonceRef) =
  tab[item.sender] = sn

func getCurrentFromSenderTab(xp: TxPoolRef; item: TxItemRef): Opt[TxItemRef] =
  let sn = xp.senderTab.getOrDefault(item.sender)
  if sn.isNil:
    return Opt.none(TxItemRef)
  let current = sn.list.eq(item.nonce).valueOr:
    return Opt.none(TxItemRef)
  Opt.some(current.data)

func removeFromSenderTab(xp: TxPoolRef; item: TxItemRef) =
  let sn = xp.senderTab.getOrDefault(item.sender)
  if sn.isNil:
    return
  discard sn.list.delete(item.nonce)
  if sn.list.len == 0:
    xp.senderTab.del(item.sender)

func alreadyKnown(xp: TxPoolRef, id: Hash32): bool =
  xp.idTab.getOrDefault(id).isNil.not

func checkSenderTab(xp: TxPoolRef; item: TxItemRef): Result[void, TxError] =
  ## The checks of `insertToSenderTab`, without changing the pool
  let sn = xp.senderTab.getOrDefault(item.sender)
  if sn.isNil:
    return ok()
  let current = xp.getCurrentFromSenderTab(item).valueOr:
    if sn.len >= MAX_TXS_PER_ACCOUNT:
      return err(txErrorSenderMaxTxs)
    return ok()
  current.validateTxGasBump(item)

func insertToSenderTab(xp: TxPoolRef; item: TxItemRef): Result[void, TxError] =
  ## Add transaction `item` to the list. The function has no effect if the
  ## transaction exists, already.
  var sn = xp.senderTab.getOrDefault(item.sender)
  if sn.isNil:
    # First insertion
    sn = TxSenderNonceRef.init()
    sn.insertOrReplace(item)
    xp.senderTab.append(sn)
    return ok()

  let current = xp.getCurrentFromSenderTab(item).valueOr:
    if sn.len >= MAX_TXS_PER_ACCOUNT:
      return err(txErrorSenderMaxTxs)

    # no equal sender/nonce,
    # insert into txpool
    sn.insertOrReplace(item)
    return ok()

  ?current.validateTxGasBump(item)

  # Replace current item,
  # insertion to idTab will be handled by addTx.
  # Drop `current`, not `item`: a leftover blobTab entry pins the replaced
  # item's blobs (128KiB each) forever - no other table can reach it.
  xp.idTab.del(current.id)
  xp.wireTab.removeLookup(current)
  xp.blobTab.removeLookup(current)
  sn.insertOrReplace(item)
  ok()

func baseFee*(xp: TxPoolRef): GasInt =
  ## Getter, baseFee for the next bock header. This value is auto-generated
  ## when a new insertion point is set via `head=`.
  xp.vmState.blockCtx.baseFeePerGas

func excessBlobGas(xp: TxPoolRef): GasInt =
  xp.vmState.blockCtx.excessBlobGas

proc followLatest(xp: TxPoolRef) {.raises: [], gcsafe.}

proc getNonce*(xp: TxPoolRef; account: Address): AccountNonce =
  xp.followLatest()
  xp.vmState.ledger.getNonce(account)

proc getPendingNonce*(xp: TxPoolRef; account: Address): AccountNonce =
  ## Next nonce `account` can use once its pooled transactions are mined: the
  ## head-state nonce advanced over the gap-free run of pooled transactions.
  ## This is what `eth_getTransactionCount(account, "pending")` returns on
  ## other clients.
  var nonce = xp.getNonce(account)
  let sn = xp.senderTab.getOrDefault(account)
  if sn.isNil:
    return nonce
  while sn.list.eq(nonce).isOk:
    inc nonce
  nonce

proc checkBlobSender(xp: TxPoolRef; item: TxItemRef): Result[void, TxError] =
  ## Cancelling propagated blob txs wastes the bandwidth of every node they
  ## reached: keep them without nonce gaps and limited per sender
  if item.nonce > xp.getPendingNonce(item.sender):
    return err(txErrorNonceGap)

  let sn = xp.senderTab.getOrDefault(item.sender)
  if sn.isNil:
    return ok()

  # Txs below the account nonce are mined, they are only not removed yet
  var
    blobTxs = 0
    rc = sn.list.ge(xp.getNonce(item.sender))
  while rc.isOk:
    let pooled = rc.value.data
    # A tx replaced by `item` does not count
    if pooled.tx.txType == TxEip4844 and pooled.nonce != item.nonce:
      inc blobTxs
    rc = sn.list.gt(pooled.nonce)

  if blobTxs >= MAX_BLOB_TXS_PER_ACCOUNT:
    return err(txErrorSenderMaxTxs)
  ok()

proc classifyValid(xp: TxPoolRef; tx: Transaction): bool =
  if tx.txType == TxEip4844:
    let
      excessBlobGas = xp.excessBlobGas
      blobGasPrice = getBlobBaseFee(excessBlobGas, xp.vmState.com, xp.vmState.hardFork)
    if tx.maxFeePerBlobGas < blobGasPrice:
      debug "Invalid transaction: maxFeePerBlobGas lower than blobGasPrice",
        maxFeePerBlobGas = tx.maxFeePerBlobGas,
        blobGasPrice = blobGasPrice
      return false

  if tx.txType >= TxEip1559:
    # Ensure that the user was willing to at least pay the base fee
    # And to at least pay the current data gasprice
    if tx.maxFeePerGas < xp.baseFee.u256:
      debug "Invalid transaction: maxFeePerGas lower than baseFee",
        maxFeePerGas = tx.maxFeePerGas,
        baseFee = xp.baseFee
      return false

    # No tip checking as tip is optional after EIP-1559
    if tx.maxFeePerGas.isZero:
      debug "Invalid transaction: EIP-1559 transaction with maxFeePerGas lower than 1"
      return false

  true

proc validateBlobTransactionWrapper(tx: PooledTransaction, fork: EVMFork):
                                     Result[void, string] =
  if tx.blobsBundle.isNil:
    return err("tx wrapper is none")

  case tx.blobsBundle.wrapperVersion
  of WrapperVersionEIP4844:
    if fork >= FkOsaka:
      return err("Blobsbundle version 0 expect fork before Osaka")
    validateBlobTransactionWrapper4844(tx)
  of WrapperVersionEIP7594:
    # Allow this kind of Blob when Prague still active.
    # Because after transitioned to Osaka or later,
    # it can be included in the next fork
    if fork < FkPrague:
      return err("Blobsbundle version 1 expect Prague or later")
    validateBlobTransactionWrapper7594(tx)

# ------------------------------------------------------------------------------
# Public functions, constructor
# ------------------------------------------------------------------------------

proc init*(xp: TxPoolRef; chain: ForkedChainRef) =
  ## Constructor, returns new tx-pool descriptor.
  xp.pos.timestamp = chain.latestHeader.timestamp
  xp.vmState = setupVMState(chain.com,
    chain.latestHeader, chain.latestHash,
    xp.pos, chain.txFrame(chain.latestHash))
  xp.chain = chain
  xp.rmHash = chain.latestHash

proc dispose*(xp: TxPoolRef) =
  if not xp.vmState.isNil():
    xp.vmState.ledger.txFrame.dispose()
    xp.vmState.dispose()
    xp.vmState = nil

  xp.chain = nil
  xp.senderTab.clear()
  xp.idTab.clear()
  xp.wireTab.clear()
  xp.blobTab.clear()

# ------------------------------------------------------------------------------
# Public functions, getters
# ------------------------------------------------------------------------------

func vmState*(xp: TxPoolRef): BaseVMState =
  xp.vmState

func nextFork*(xp: TxPoolRef): EVMFork =
  xp.vmState.fork

func hardFork*(xp: TxPoolRef): HardFork =
  xp.vmState.hardFork

template chain*(xp: TxPoolRef): ForkedChainRef =
  xp.chain

template com*(xp: TxPoolRef): CommonRef =
  xp.chain.com

func len*(xp: TxPoolRef): int =
  xp.idTab.len

# ------------------------------------------------------------------------------
# Public functions, but private to TxPool, not exported to user
# ------------------------------------------------------------------------------

func rmHash*(xp: TxPoolRef): Hash32 =
  xp.rmHash

func `rmHash=`*(xp: TxPoolRef, val: Hash32) =
  xp.rmHash = val

proc updateVmState*(xp: TxPoolRef, parentHeader: Header, parentHash: Hash32) =
  ## Reset transaction environment, e.g. before packing a new block on
  ## top of the given parent block.
  if not xp.vmState.isNil():
    xp.vmState.ledger.txFrame.dispose()
    xp.vmState.dispose()
  xp.vmState = setupVMState(xp.chain.com,
    parentHeader, parentHash,
    xp.pos, xp.chain.txFrame(parentHash))

proc updateVmState*(xp: TxPoolRef) =
  ## Reset transaction environment on top of the latest block.
  xp.updateVmState(xp.chain.latestHeader, xp.chain.latestHash)

proc followLatest(xp: TxPoolRef) =
  if xp.chain.latestHash != xp.vmState.blockCtx.parentHash:
    xp.pos.timestamp = max(xp.pos.timestamp, xp.chain.latestHeader.timestamp)
    xp.updateVmState()
  else:
    # An evicted snapshot is loaded back into the same frame, which the pool's
    # frame still sits on
    discard xp.chain.txFrame(xp.chain.latestHash)

# ------------------------------------------------------------------------------
# Public functions
# ------------------------------------------------------------------------------
func contains*(xp: TxPoolRef, id: Hash32): bool =
  xp.idTab.hasKey(id)

func getItem*(xp: TxPoolRef, id: Hash32): Result[TxItemRef, TxError] =
  let item = xp.idTab.getOrDefault(id)
  if item.isNil:
    return err(txErrorItemNotFound)
  ok(item)

func getItemByWireHash*(
    xp: TxPoolRef, wireHash: Hash32): Result[TxItemRef, TxError] =
  ## The transaction that peers identify by `wireHash` (see
  ## `computeWireHash`): its transaction hash, or for a frame transaction
  ## its payload hash. A frame transaction is not found by its transaction
  ## hash, which it shares with the variants that carry other proofs.
  let item = xp.idTab.getOrDefault(wireHash)
  if not item.isNil and item.tx.txType != TxEip8141:
    return ok(item)
  let frameItem = xp.wireTab.getOrDefault(wireHash)
  if frameItem.isNil:
    return err(txErrorItemNotFound)
  ok(frameItem)

func containsWireHash*(xp: TxPoolRef, wireHash: Hash32): bool =
  xp.getItemByWireHash(wireHash).isOk

proc updatePoolSizeMetrics*(xp: TxPoolRef) =
  ## Refresh the live pool-size gauges from the current pool state.
  nec_txpool_transactions.set(xp.idTab.len.int64)
  nec_txpool_senders.set(xp.senderTab.len.int64)

proc removeTx*(xp: TxPoolRef, id: Hash32) =
  let item = xp.getItem(id).valueOr:
    return
  xp.removeFromSenderTab(item)
  xp.idTab.del(id)
  xp.wireTab.removeLookup(item)
  xp.blobTab.removeLookup(item)

  nec_txpool_removed.inc()
  xp.updatePoolSizeMetrics()

proc removeExpiredTxs*(xp: TxPoolRef, lifeTime: Duration = TX_ITEM_LIFETIME) =
  var expired = newSeqOfCap[Hash32](xp.idTab.len div 4)
  let now = utcNow()
  var oldest = now

  for txHash, item in xp.idTab:
    if now - item.time > lifeTime:
      expired.add txHash
    elif item.time < oldest:
      oldest = item.time

  for txHash in expired:
    xp.removeTx(txHash)

  # Txs added later are newer, removed ones only make the oldest newer
  xp.oldestTxTime = oldest

proc removeEcdsaDisabledTxs*(xp: TxPoolRef) =
  ## Evict parked ECDSA transactions from senders whose code has transitioned
  ## to an EIP-7851 ECDSA-disabled delegation (0xef0101 || delegate).
  ## EIP-8141 frame transactions do not rely on ECDSA sender authentication
  ## and are preserved; senders with only TxEip8141 txs are skipped without
  ## reading their account code.
  if xp.chain.latestHash != xp.vmState.blockCtx.parentHash:
    xp.followLatest()

  if xp.hardFork < Bogota or xp.idTab.len == 0:
    return

  var ecdsaSenders: HashSet[Address]
  for _, item in xp.idTab:
    if item.tx.txType != TxEip8141:
      ecdsaSenders.incl(item.sender)

  if ecdsaSenders.len == 0:
    return

  var disabledSenders: HashSet[Address]
  for sender in ecdsaSenders:
    if isEcdsaDisabledDelegation(xp.vmState.ledger.getCode(sender)):
      disabledSenders.incl(sender)

  if disabledSenders.len == 0:
    return

  var toRemove: seq[Hash32]
  for txHash, item in xp.idTab:
    if item.sender in disabledSenders and item.tx.txType != TxEip8141:
      toRemove.add txHash

  for txHash in toRemove:
    xp.removeTx(txHash)

proc addTxImpl(xp: TxPoolRef, ptx: PooledTransaction): Result[void, TxError] =
  if xp.chain.latestHash != xp.vmState.blockCtx.parentHash:
    # The chain head moved without a block-building cycle (payload import,
    # fork choice, or syncer progress): re-anchor the validation state on
    # the new head, or txs keep being judged against stale nonces, balances
    # and base fee. The context timestamp only moves forward so that an
    # in-flight build cycle's slot timestamp (always beyond the head's) is
    # preserved.
    xp.followLatest()
  elif xp.pos.timestamp != xp.vmState.blockCtx.timestamp:
    xp.updateVmState()

  let
    (validChainId, derivedChainId) = ptx.tx.validateChainId(xp.chain.com.chainId)

  if not validChainId:
    debug "Transaction chain id mismatch",
      txChainId = derivedChainId,
      chainId = xp.chain.com.chainId
    return err(txErrorChainIdMismatch)

  let
    (size, hashes) = getEncodedLengthAndTxHashes(ptx.tx)
    id = hashes.txHash
  if size > TX_MAX_SIZE:
    return err(txErrorOversized)

  # EIP-8141: a frame transaction is dropped if the pool holds one with the
  # same transaction hash, such as a variant that carries other proofs.
  if xp.alreadyKnown(id):
    debug "Transaction already known", txHash = id
    return err(txErrorAlreadyKnown)

  # Cheap rejections first: they need neither the sender nor any state
  if not xp.classifyValid(ptx.tx):
    return err(txErrorTxInvalid)

  # The expiry pass walks the whole pool: only when a tx can have expired
  if xp.idTab.len >= MAX_POOL_SIZE and
      utcNow() - xp.oldestTxTime > TX_ITEM_LIFETIME:
    xp.removeExpiredTxs()

  if xp.idTab.len >= MAX_POOL_SIZE:
    debug "Transaction rejected: txpool is full"
    return err(txErrorPoolIsFull)

  if ptx.tx.txType == TxEip8141:
    if not ptx.tx.hasPublicMempoolShape():
      debug "Transaction rejected: Frames not admitted by the public mempool",
        txHash = id
      return err(txErrorFramesNotAdmitted)
    if ptx.tx.exceedsVerifyGas():
      debug "Transaction rejected: Validation prefix exceeds MAX_VERIFY_GAS",
        txHash = id
      return err(txErrorVerifyGasExceeded)

  let
    sender = ptx.tx.recoverSenderCached().valueOr:
      return err(txErrorInvalidSignature)

  validateTxBasic(
    xp.com,
    ptx.tx,
    sender,
    xp.hardFork,
    validateFork = true).isOkOr:
    debug "Invalid transaction: Basic validation failed",
      txHash = id,
      error = error
    return err(txErrorBasicValidation)

  if ptx.tx.txType != TxEip8141 and xp.hardFork >= Bogota and
      isEcdsaDisabledDelegation(xp.vmState.ledger.getCode(sender)):
    debug "Invalid transaction: sender has ECDSA-disabled delegation",
      txHash = id,
      sender = sender
    return err(txErrorTxInvalid)

  let
    nonce = xp.getNonce(sender)
  if ptx.tx.nonce < nonce:
    debug "Transaction rejected: Nonce too small",
      txNonce = ptx.tx.nonce,
      nonce = nonce,
      sender = sender
    return err(txErrorNonceTooSmall)

  # A max gas fee of 2^256 or more cannot be covered by any balance
  let cost = ptx.tx.gasCost().valueOr:
    debug "Invalid transaction: max gas fee exceeds 256 bits",
      txHash = id
    return err(txErrorTxInvalid)

  # The balance must cover the max gas fee and then the value
  let balance = xp.vmState.ledger.getBalance(sender)
  if balance < cost or balance - cost < ptx.tx.value:
    debug "Invalid transaction: sender cannot pay for it",
      txHash = id, sender, balance
    return err(txErrorTxInvalid)

  let item = TxItemRef.new(ptx, hashes, sender, size.uint64)
  ?xp.checkSenderTab(item)
  if ptx.tx.txType == TxEip4844:
    ?xp.checkBlobSender(item)

  # The proofs of a frame transaction are not part of its transaction hash: one
  # with a proof that fails must not take the place of the valid one.
  if ptx.tx.txType == TxEip8141 and not ptx.tx.protocolProofsHold():
    debug "Invalid transaction: Proof frame claim does not hold",
      txHash = id, payloadHash = hashes.wireHash
    return err(txErrorInvalidProof)

  # Last: the KZG checks of a sidecar cost far more than all other checks
  if ptx.tx.isBlobCarrying:
    ptx.validateBlobTransactionWrapper(xp.nextFork).isOkOr:
      debug "Invalid transaction: Blob transaction wrapper validation failed",
        tx = ptx.tx,
        error = error
      return err(txErrorInvalidBlob)
  elif ptx.blobsBundle != nil:
    debug "Invalid transaction: Blob sidecar on a transaction without blobs",
      tx = ptx.tx
    return err(txErrorInvalidBlob)

  ?xp.insertToSenderTab(item)
  xp.idTab[item.id] = item
  xp.wireTab.addLookup(item)
  xp.blobTab.addLookup(item)

  if not xp.onAddedTx.isNil:
    xp.onAddedTx(item)

  debug "Transaction added to txpool",
    txHash = id,
    sender = sender,
    txType = ptx.tx.txType,
    recipient = ptx.tx.getRecipient(sender),
    nonce = ptx.tx.nonce,
    gasLimit = ptx.tx.gasLimit,
    gasPrice = ptx.tx.gasPrice,
    value = ptx.tx.value,
    numBlobs = if ptx.blobsBundle.isNil: 0
               else: ptx.blobsBundle.blobs.len,
    wrapperVersion = if ptx.blobsBundle.isNil: "none"
                     else: $ptx.blobsBundle.wrapperVersion

  ok()

proc addTx*(xp: TxPoolRef, ptx: PooledTransaction): Result[void, TxError] =
  result = xp.addTxImpl(ptx)
  if result.isErr:
    nec_txpool_rejected.inc(labelValues = [$result.error])
  else:
    nec_txpool_added.inc()
    xp.updatePoolSizeMetrics()

proc addTx*(xp: TxPoolRef, tx: Transaction): Result[void, TxError] =
  xp.addTx(PooledTransaction(tx: tx))

iterator byPriceAndNonce*(xp: TxPoolRef): TxItemRef =
  for item in byPriceAndNonce(xp.senderTab, xp.idTab, xp.wireTab,
      xp.blobTab, xp.vmState.ledger, xp.baseFee, xp.nextFork):
    yield item

iterator allItems*(xp: TxPoolRef): TxItemRef =
  for _, item in xp.idTab:
    yield item

func senderCount*(xp: TxPoolRef): int =
  xp.senderTab.len

func getBlobAndProofV1*(xp: TxPoolRef, v: VersionedHash): Opt[BlobAndProofV1] =
  xp.blobTab.withValue(v, val):
    let np = val.item.pooledTx.blobsBundle
    if np.wrapperVersion == WrapperVersionEIP4844:
      return Opt.some(BlobAndProofV1(
        blob: np.blobs[val.blobIndex],
        proof: np.proofs[val.blobIndex]))

  Opt.none(BlobAndProofV1)

func getBlobAndProofV2*(xp: TxPoolRef, v: VersionedHash): Opt[BlobAndProofV2] =
  type KzgProof = engine_api_types.KzgProof
  func getProofs(list: openArray[KzgProof], index: int): array[CELLS_PER_EXT_BLOB, KzgProof] =
    let
      startIndex = index * CELLS_PER_EXT_BLOB
      endIndex   = startIndex + CELLS_PER_EXT_BLOB
    doAssert(list.len >= endIndex)

    for i in 0..<CELLS_PER_EXT_BLOB:
      result[i] = list[startIndex + i]

  xp.blobTab.withValue(v, val):
    let np = val.item.pooledTx.blobsBundle
    if np.wrapperVersion == WrapperVersionEIP7594:
      return Opt.some(BlobAndProofV2(
        blob: np.blobs[val.blobIndex],
        proofs: getProofs(np.proofs, val.blobIndex)))

  Opt.none(BlobAndProofV2)

proc getBlobCellAndProofV1*(xp: TxPoolRef, v: VersionedHash, indicesBitarray: BitArray[128]): Opt[BlobCellsAndProofsV1] =
  type
    KzgProof = engine_api_types.KzgProof
    KzgCells = eip4844.KzgCells

  func getNumIndices(indices: BitArray[128]): int =
    for i in 0..<indices.len:
      if indices[i]:
        inc result

  func getCellsAndProofs(indices: BitArray[128],
                         cells: KzgCells,
                         list: openArray[KzgProof],
                         index: int,
                         output: var BlobCellsAndProofsV1) =
    let
      startIndex = index * CELLS_PER_EXT_BLOB
      endIndex   = startIndex + CELLS_PER_EXT_BLOB
      numIndices = indices.getNumIndices

    doAssert(list.len >= endIndex)

    output.blob_cells = newSeqOfCap[Opt[seq[byte]]](numIndices)
    output.proofs = newSeqOfCap[Opt[KzgProof]](numIndices)
    for i in 0..<indices.len:
      if indices[i]:
        output.blob_cells.add(Opt.some(@(cells[i].bytes)))
        output.proofs.add(Opt.some(list[startIndex + i]))

  xp.blobTab.withValue(v, val):
    let
      np = val.item.pooledTx.blobsBundle
      blob = cast[ptr eip4844.KzgBlob](np.blobs[val.blobIndex].addr)
      cells = computeCells(blob[]).valueOr:
        return Opt.none(BlobCellsAndProofsV1)
    if np.wrapperVersion == WrapperVersionEIP7594:
      var res = Opt.some(BlobCellsAndProofsV1())
      indicesBitarray.getCellsAndProofs(
        cells, np.proofs,
        val.blobIndex,
        res.value
      )
      return res

  Opt.none(BlobCellsAndProofsV1)

# ------------------------------------------------------------------------------
# PoS payload attributes getters
# ------------------------------------------------------------------------------

func posAttrs*(xp: TxPoolRef): PosPayloadAttr =
  xp.pos

func feeRecipient*(xp: TxPoolRef): Address =
  xp.pos.feeRecipient

func timestamp*(xp: TxPoolRef): EthTime =
  xp.pos.timestamp

func prevRandao*(xp: TxPoolRef): Bytes32 =
  xp.pos.prevRandao

func withdrawals*(xp: TxPoolRef): seq[Withdrawal] =
  xp.pos.withdrawals

func parentBeaconBlockRoot*(xp: TxPoolRef): Hash32 =
  xp.pos.beaconRoot

func slotNumber*(xp: TxPoolRef): uint64 =
  xp.pos.slotNumber

# ------------------------------------------------------------------------------
# PoS payload attributes setters
# ------------------------------------------------------------------------------

func `posAttrs=`*(xp: TxPoolRef, val: PosPayloadAttr) =
  xp.pos = val

func `feeRecipient=`*(xp: TxPoolRef, val: Address) =
  xp.pos.feeRecipient = val

func `timestamp=`*(xp: TxPoolRef, val: EthTime) =
  xp.pos.timestamp = val

func `prevRandao=`*(xp: TxPoolRef, val: Bytes32) =
  xp.pos.prevRandao = val

func `withdrawals=`*(xp: TxPoolRef, val: sink seq[Withdrawal]) =
  xp.pos.withdrawals = system.move(val)

func `parentBeaconBlockRoot=`*(xp: TxPoolRef, val: Hash32) =
  xp.pos.beaconRoot = val

func `slotNumber=`*(xp: TxPoolRef, val: uint64) =
  xp.pos.slotNumber = val

func `targetGasLimit=`*(xp: TxPoolRef, val: Opt[uint64]) =
  xp.pos.targetGasLimit = val
