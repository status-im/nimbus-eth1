# Nimbus
# Copyright (c) 2018-2027 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  std/[sequtils, algorithm, strutils],
  json_rpc/errors,
  ./rpc_types,
  ./params,
  ../db/ledger,
  ../constants, stint,
  ../utils/utils,
  ../transaction,
  ../transaction/call_evm_rpc,
  ../core/[eip4844, eip7691, eip7702, eip8141, pooled_txs],
  ../core/chain/forked_chain,
  ../evm/types,
  ../evm/state,
  ../evm/precompiles,
  ../evm/tracer/access_list_tracer,
  ../evm/evm_errors,
  ../common/common,
  eth/common/transaction_utils,
  web3/[eth_api_types, transactions_conv]

func median(prices: var openArray[GasInt]): GasInt =
  if prices.len == 0:
    return 0.GasInt

  sort(prices)
  let middle = prices.len div 2
  if prices.len mod 2 == 0:
    let
      a = prices[middle].uint64
      b = prices[middle - 1].uint64
    return (a div 2 + b div 2 + ((a mod 2 + b mod 2) div 2)).GasInt

  prices[middle]

func invalidParams*(msg: string): ref RpcResponseError =
  (ref RpcResponseError)(
    code: -32602,
    msg: msg,
  )

func insufficientFunds*(msg: string): ref RpcResponseError =
  ## The code of `eth_simulateV1` for this error, also used by the trace methods
  (ref RpcResponseError)(
    code: -38014,
    msg: msg,
  )

func prunedHistory*(): ref RpcResponseError =
  (ref RpcResponseError)(
    code: 4444,
    msg: "Pruned history unavailable",
  )

proc receiptsOrPruned*(
    chain: ForkedChainRef, header: Header
): seq[StoredReceipt] {.raises: [RpcResponseError, ValueError].} =
  ## The receipts of the block, or the pruned history error when they are not
  ## stored. `header` must come from `chain`.
  let receipts = chain.receiptsByBlockHash(header.computeBlockHash).valueOr:
    raise newException(ValueError, error)

  # Receipts that are not stored read back as an empty list.
  if receipts.len == 0 and header.receiptsRoot != EMPTY_ROOT_HASH:
    raise prunedHistory()

  receipts

proc txFrameOrPruned*(
    chain: ForkedChainRef, number: base.BlockNumber, blockHash: Hash32
): CoreDbTxRef {.raises: [RpcResponseError].} =
  ## The state after the block, or the pruned history error when it is below the
  ## base and not kept. `ForkedChainRef.txFrame` returns the state of the base
  ## for such a block.
  if number < chain.baseNumber:
    raise prunedHistory()

  chain.txFrame(blockHash)

func resourceNotFound*(): ref RpcResponseError =
  (ref RpcResponseError)(
    code: -32001,
    msg: "Resource not found",
  )

proc calculateMedianGasPrice*(chain: ForkedChainRef): Result[GasInt, string] =
  const minGasPrice = 30_000_000_000.GasInt
  let blk = ?chain.latestBlock
  var prices = blk.transactions.mapIt(it.gasPrice.clampToGasInt)

  # TODO: This should properly incorporate the base fee in the block data,
  # and recommend a gas fee that likely gets the block to confirm.
  # This also has to work on Genesis where no prior transaction data exists.
  # For compatibility with `ethpandaops/ethereum-package`, set this to a
  # sane minimum for compatibility to unblock testing.
  # Note: When this is fixed, update `tests/graphql/queries.toml` and
  # re-enable the "query.gasPrice" test case (remove `skip = true`).
  ok(max(median(prices), minGasPrice))

proc calculateMedianMaxPriorityFeePerGas*(chain: ForkedChainRef): Result[GasInt, string] =
  let blk = ?chain.latestBlock
  var prices = blk.transactions
    .mapIt(it.effectiveGasTip(blk.header.baseFeePerGas).clampToGasInt)
    .filterIt(it > 0.GasInt)

  ok(median(prices))

proc unsignedTx*(tx: TransactionArgs,
                 chain: ForkedChainRef,
                 defaultNonce: AccountNonce,
                 chainId: ChainId): Result[Transaction, string] =
  if tx.frames.isSome:
    # Frame transactions carry their sender explicitly and are not signed
    # with the traditional mechanism (see `signTransaction`).
    return err("frame transactions are not supported by this method")

  ? tx.checkChainId(chainId)
  ? tx.checkTypedTx()

  var res = to(tx, Transaction)

  res.chainId = chainId

  if tx.nonce.isNone:
    res.nonce = defaultNonce

  if tx.gas.isNone:
    res.gasLimit = 90000.GasInt

  # Legacy and access-list transactions encode `gasPrice`; fall back to the
  # median of recent block gas prices when the caller did not provide one.
  if tx.gasPrice.isNone and res.txType < TxEip1559:
    res.gasPrice = (?calculateMedianGasPrice(chain)).u256

  ok(res)

proc populateTransactionObject*(tx: Transaction,
                                optionalHash: Opt[Hash32] = Opt.none(Hash32),
                                optionalNumber: Opt[uint64] = Opt.none(uint64),
                                optionalTimestamp: Opt[EthTime] = Opt.none(EthTime),
                                txIndex: Opt[uint64] = Opt.none(uint64),
                                baseFeePerGas: Opt[UInt256] = Opt.none(UInt256)): TransactionObject =
  result = TransactionObject()
  result.`type` = Opt.some Quantity(tx.txType)
  result.blockHash = optionalHash
  result.blockNumber = w3Qty(optionalNumber)
  result.blockTimestamp = w3Qty(optionalTimestamp)

  if (let sender = tx.recoverSenderCached(); sender.isOk):
    result.`from` = sender[]
  result.gas = Quantity(tx.gasLimit)
  let baseFee = baseFeePerGas.get(0.u256)
  result.gasPrice =
    if tx.txType < TxEip1559:
      tx.gasPrice
    elif baseFeePerGas.isNone or tx.maxFeePerGas < baseFee:
      # Pending transactions, and transactions of rejected blocks.
      tx.maxFeePerGas
    else:
      tx.effectiveGasPrice(baseFee.truncate(GasInt))
  result.hash = computeTxHash(tx)
  result.input = tx.payload
  result.nonce = Quantity(tx.nonce)
  result.to = tx.to
  if txIndex.isSome:
    result.transactionIndex = Opt.some(Quantity(txIndex.get))
  result.value = tx.value
  result.v = Quantity(tx.V)
  result.r = tx.R
  result.s = tx.S

  if tx.txType >= TxEip2930:
    result.chainId = Opt.some(tx.chainId)
    result.accessList = Opt.some(tx.accessList)
    result.yParity = Opt.some(Quantity(tx.V))
  elif tx.isEip155 and not tx.chainId.isZero:
    # A legacy transaction carries a chain id only in an EIP-155 signature.
    result.chainId = Opt.some(tx.chainId)

  if tx.txType >= TxEip1559:
    result.maxFeePerGas = Opt.some tx.maxFeePerGas
    result.maxPriorityFeePerGas = Opt.some tx.maxPriorityFeePerGas

  if tx.txType == TxEip4844:
    result.maxFeePerBlobGas = Opt.some(tx.maxFeePerBlobGas)
    result.blobVersionedHashes = Opt.some(tx.versionedHashes)

  if tx.txType == TxEip7702:
    result.authorizationList = Opt.some(tx.authorizationList)

  if tx.txType == TxEip8141:
    result.frames = Opt.some(tx.frames.mapIt(it.w3Frame))
    result.nonceKeys = Opt.some(tx.nonceKeys)
    result.maxFee = Opt.some(tx.maxFeePerGas)
    if tx.versionedHashes.len > 0:
      result.blobVersionedHashes = Opt.some(tx.versionedHashes)

proc populateBlockObject*(blockHash: Hash32,
                          blk: Block,
                          totalDifficulty: Opt[UInt256],
                          fullTx: bool,
                          withUncles: bool = false): BlockObject =
  template header: auto = blk.header

  result = BlockObject()
  result.number = Quantity(header.number)
  result.hash = blockHash
  result.parentHash = header.parentHash
  result.nonce = Opt.some(header.nonce)
  result.sha3Uncles = header.ommersHash
  result.logsBloom = header.logsBloom
  result.transactionsRoot = header.txRoot
  result.stateRoot = header.stateRoot
  result.receiptsRoot = header.receiptsRoot
  result.miner = header.coinbase
  result.difficulty = header.difficulty
  result.extraData = HistoricExtraData(@(header.extraData.data()))
  result.mixHash = Hash32 header.mixHash

  result.size = Quantity(RlpBuf.len(blk))

  result.gasLimit  = Quantity(header.gasLimit)
  result.gasUsed   = Quantity(header.gasUsed)
  result.timestamp = Quantity(header.timestamp)
  result.baseFeePerGas = header.baseFeePerGas
  result.totalDifficulty = totalDifficulty

  if not withUncles:
    result.uncles = blk.uncles.mapIt(it.computeBlockHash)

  if fullTx:
    for i, tx in blk.transactions:
      let txObj = populateTransactionObject(tx,
        Opt.some(blockHash),
        Opt.some(header.number),
        Opt.some(header.timestamp),
        Opt.some(i.uint64),
        baseFeePerGas = header.baseFeePerGas)
      result.transactions.add txOrHash(txObj)
  else:
    for i, tx in blk.transactions:
      let txHash = computeTxHash(tx)
      result.transactions.add txOrHash(txHash)

  result.withdrawalsRoot = header.withdrawalsRoot
  result.withdrawals = blk.withdrawals
  result.parentBeaconBlockRoot = header.parentBeaconBlockRoot
  result.blobGasUsed = w3Qty(header.blobGasUsed)
  result.excessBlobGas = w3Qty(header.excessBlobGas)
  result.requestsHash = header.requestsHash
  result.blockAccessListHash = header.blockAccessListHash
  result.slotNumber = header.slotNumber

func populateBlockHeader*(header: Header, blockHash: Hash32): BlockHeader =
  BlockHeader(
    number: w3Qty(header.number),
    hash: blockHash,
    parentHash: header.parentHash,
    sha3Uncles: header.ommersHash,
    logsBloom: header.logsBloom,
    transactionsRoot: header.transactionsRoot,
    stateRoot: header.stateRoot,
    receiptsRoot: header.receiptsRoot,
    miner: header.coinbase,
    difficulty: header.difficulty,
    extraData: HistoricExtraData(@(header.extraData.data)),
    gasLimit: w3Qty(header.gasLimit),
    gasUsed: w3Qty(header.gasUsed),
    timestamp: w3Qty(header.timestamp),
    nonce: header.nonce,
    mixHash: Hash32(header.mixHash.data),
    baseFeePerGas: header.baseFeePerGas,
    withdrawalsRoot: header.withdrawalsRoot,
    blobGasUsed: w3Qty(header.blobGasUsed),
    excessBlobGas: w3Qty(header.excessBlobGas),
    parentBeaconBlockRoot: header.parentBeaconBlockRoot,
    requestsHash: header.requestsHash,
    blockAccessListHash: header.blockAccessListHash,
    slotNumber: header.slotNumber,
  )

func txStatus(rec: StoredReceipt): bool =
  ## EIP-8141: a frame transaction's receipt has no status of its own, its
  ## status is 1 only if every frame has status 1.
  if rec.receiptType != Eip8141Receipt:
    return rec.status
  for frame in rec.frameReceipts:
    if frame.status != FRAME_STATUS_SUCCESS:
      return false
  true

func frameGasPrice(tx: Transaction, fork: HardFork, baseFee, blobBaseFee: UInt256): UInt256 =
  ## EIP-8141 `GASPRICE`: the base fee plus the fee budget's priority fee,
  ## spread over the transaction's worst-case gas `max_gas`.
  let intrinsic = tx.intrinsicGas(fork, tx.sender)
  var
    frameGas = 0.GasInt
    frameStateGas = 0.GasInt
  for frame in tx.frames:
    frameGas += frame.gasLimit + frame.stateGasLimit
    frameStateGas += frame.stateGasLimit
  let
    maxGas = max(intrinsic.execution + frameGas,
                 intrinsic.floorDataGas + frameStateGas).u256
    requiredMaxFee = maxGas * baseFee +
      getTotalBlobGas(tx.versionedHashes.len).u256 * blobBaseFee
    maxPriorityFee = mulCapped(
      tx.maxPriorityFeePerGas, maxGas, tx.maxFeePerGas - requiredMaxFee)
  baseFee + maxPriorityFee div maxGas

proc populateReceipt*(rec: StoredReceipt, gasUsed: GasInt, tx: Transaction,
                      txIndex, firstLogIndex: uint64, header: Header,
                      com: CommonRef): ReceiptObject =
  ## `firstLogIndex` is the number of logs in the receipts before `rec`
  let sender = tx.recoverSenderCached()
  var res = ReceiptObject()
  res.transactionHash = computeTxHash(tx)
  res.transactionIndex = Quantity(txIndex)
  res.blockHash = header.computeBlockHash
  res.blockNumber = Quantity(header.number)
  if sender.isSome():
    res.`from` = sender.get()
  if tx.to.isSome:
    res.to = Opt.some(tx.destination)
  res.cumulativeGasUsed = Quantity(rec.cumulativeGasUsed)
  res.gasUsed = Quantity(gasUsed)
  res.`type` = Opt.some Quantity(rec.receiptType)

  if tx.contractCreation and sender.isSome:
    res.contractAddress = Opt.some(tx.creationAddress(sender[]))

  var logIndex = firstLogIndex
  for log in rec.txLogs:
    # TODO: Work everywhere with either `Hash32` as topic or `array[32, byte]`
    var topics: seq[Bytes32]
    for topic in log.topics:
      topics.add (topic)

    let logObject = FilterLog(
      removed: false,
      logIndex: Opt.some(Quantity(logIndex)),
      # Note: the next 4 fields cause a lot of duplication of data, but the spec
      # is what it is. Not sure if other clients actually add this.
      transactionIndex: Opt.some(res.transactionIndex),
      transactionHash: Opt.some(res.transactionHash),
      blockHash: Opt.some(res.blockHash),
      blockNumber: Opt.some(res.blockNumber),
      blockTimestamp: Opt.some(Quantity(header.timestamp)),
      # The actual fields
      address: log.address,
      data: log.data,
      topics: topics
    )
    res.logs.add(logObject)
    inc logIndex

  res.logsBloom = FixedBytes[256] rec.txLogsBloom

  # post-transaction stateroot (pre Byzantium).
  if rec.isHash:
    res.root = Opt.some(rec.hash)
  else:
    # 1 = success, 0 = failure.
    res.status = Opt.some(Quantity(rec.txStatus.uint64))

  let baseFeePerGas = header.baseFeePerGas.get(0.u256)
  template blobBaseFee(): UInt256 =
    getBlobBaseFee(header.excessBlobGas.get(0'u64), com, com.toHardFork(header))

  res.effectiveGasPrice =
    if tx.txType == TxEip8141:
      frameGasPrice(tx, com.toHardFork(header), baseFeePerGas, blobBaseFee)
    else:
      effectiveGasPrice(tx, baseFeePerGas.truncate(GasInt))

  if tx.isBlobCarrying:
    res.blobGasUsed = Opt.some(Quantity(tx.versionedHashes.len.uint64 * GAS_PER_BLOB.uint64))
    res.blobGasPrice = Opt.some(blobBaseFee)

  if rec.receiptType == Eip8141Receipt:
    # The receipt's logs are its frames' logs in frame order, so each frame
    # takes the next slice of them.
    var
      frameReceipts = newSeqOfCap[FrameReceiptObject](rec.frameReceipts.len)
      firstLog = 0
    for frame in rec.frameReceipts:
      frameReceipts.add FrameReceiptObject(
        status: Quantity(frame.status.uint64),
        gasUsed: Quantity(frame.gasUsed + frame.stateGasUsed),
        executionGasUsed: Quantity(frame.gasUsed),
        stateGasUsed: Quantity(frame.stateGasUsed),
        logs: res.logs[firstLog ..< firstLog + frame.logs.len])
      firstLog += frame.logs.len
    res.payer = Opt.some(rec.payer)
    res.frameReceipts = Opt.some(frameReceipts)

  return res

func validAuthorities(args: TransactionArgs, chainId: ChainId): seq[Address] =
  ## The EIP-7702 authorities that are warm when the call starts, so an access
  ## list entry for them only costs gas.
  for auth in args.authorizationList.get(@[]):
    let authority = auth.validAuthority(chainId).valueOr:
      continue
    result.add authority

proc createAccessList*(header: Header,
                       com: CommonRef,
                       txFrame: CoreDbTxRef,
                       args: TransactionArgs,
                       gasCap: GasInt): Result[AccessListResult, string] =
  ## The access list of the call. A call that fails still has one, next to the
  ## `error` it failed with.
  ? args.checkChainId(com.chainId)

  var args = args

  let
    vmState = callVMState(args, header, com, txFrame)
    fork    = com.toEVMFork(forkDeterminationInfo(header.number, header.timestamp))
    sender  = args.sender
    # TODO: nonce should be retrieved from txPool
    nonce   = vmState.ledger.getNonce(sender)
    to      = if args.to.isSome: args.to.get
              else: generateAddress(sender, nonce)
    precompiles = activePrecompilesList(fork)
    authorities = validAuthorities(args, com.chainId)

  defer:
    vmState.dispose()

  ? args.checkCallValue(vmState)

  var
    prevTracer = AccessListTracer.new(
      args.accessList.get(@[]),
      sender,
      to,
      precompiles,
      authorities)

  defer:
    prevTracer.dispose()

  while true:
    # Retrieve the current access list to expand
    var accessList = prevTracer.accessList()

    # Set the accesslist to the last accessList
    # generated by prevTracer
    args.accessList = Opt.some(accessList)

    # Apply the transaction with the access list tracer
    let
      txFrame = txFrame.txFrameBegin()
      tracer  = AccessListTracer.new(accessList, sender, to, precompiles, authorities)
      vmState = callVMState(args, header, com, txFrame, tracer)
      callRes = rpcCallEvm(args, header, vmState, gasCap)

    vmState.dispose()
    txFrame.dispose()

    let sameList = tracer.equal(prevTracer)
    prevTracer.dispose()
    prevTracer = tracer

    let res = callRes.valueOr:
      return err(error)

    if sameList:
      return ok(AccessListResult(
        accessList: move accessList,
        error: if res.isError: Opt.some(res.error) else: Opt.none(string),
        gasUsed: Quantity res.gasUsed,
      ))

proc populateConfigObject*(com: CommonRef, fork: HardFork): ConfigObject =
  const
    cancunSystemContracts = [
      SystemContractPair(
        address: BEACON_ROOTS_ADDRESS,
        name: "BEACON_ROOTS_ADDRESS"
      )
    ]
    amsterdamSystemContracts = [
      SystemContractPair(
        address: BUILDER_DEPOSIT_CONTRACT_ADDRESS,
        name: "BUILDER_DEPOSIT_CONTRACT_ADDRESS"
      ),
      SystemContractPair(
        address: BUILDER_EXIT_CONTRACT_ADDRESS,
        name: "BUILDER_EXIT_CONTRACT_ADDRESS"
      )
    ]
    bogotaSystemContracts = [
      SystemContractPair(
        address: BUILDER_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS,
        name: "BUILDER_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS"
      ),
      SystemContractPair(
        address: VALIDATOR_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS,
        name: "VALIDATOR_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS"
      )
    ]

  let
    pragueSystemContracts = [
      SystemContractPair(
        address: CONSOLIDATION_REQUEST_PREDEPLOY_ADDRESS,
        name: "CONSOLIDATION_REQUEST_PREDEPLOY_ADDRESS"
      ),
      SystemContractPair(
        address: com.depositContractAddress(),
        name: "DEPOSIT_CONTRACT_ADDRESS"
      ),
      SystemContractPair(
        address: HISTORY_STORAGE_ADDRESS,
        name: "HISTORY_STORAGE_ADDRESS"
      ),
      SystemContractPair(
        address: WITHDRAWAL_REQUEST_PREDEPLOY_ADDRESS,
        name: "WITHDRAWAL_REQUEST_PREDEPLOY_ADDRESS"
      )
    ]

  var configObject = ConfigObject()

  configObject.activationTime = Number com.activationTime(fork).get(EthTime(0))
  configObject.chainId = com.chainId
  configObject.forkId = com.forkId(
    com.activationTime(fork).get(EthTime(0))
  ).hash
  configObject.blobSchedule.max = Number com.getMaxBlobsPerBlock(fork)
  configObject.blobSchedule.target = Number com.getTargetBlobsPerBlock(fork)
  configObject.blobSchedule.baseFeeUpdateFraction = Number com.getBlobBaseFeeUpdateFraction(fork)

  # Precompiles
  let
    evmFork = ToEVMFork[fork]
    lastPrecompile = getMaxPrecompile(evmFork)

  for i in Precompiles.low..lastPrecompile:
    configObject.precompiles.add PrecompilePair(
      address: precompileAddrs[i],
      name: precompileNames[i],
    )

  # System Contracts
  if fork >= Cancun:
    configObject.systemContracts = @(cancunSystemContracts)

  if fork >= Prague:
    configObject.systemContracts.add pragueSystemContracts

  if fork >= Amsterdam:
    configObject.systemContracts.add amsterdamSystemContracts

  if fork >= Bogota:
    configObject.systemContracts.add bogotaSystemContracts

  return configObject

proc getEthConfigObject*(com: CommonRef,
                         chain: ForkedChainRef,
                         fork: HardFork,
                         nextFork: Opt[HardFork],
                         lastFork: Opt[HardFork]): EthConfigObject =
  ## Returns the EthConfigObject for the given chain.
  ## This is used to return the `eth_config` object in the JSON-RPC API.
  var res = EthConfigObject()
  res.current = com.populateConfigObject(fork)

  if nextFork.isSome:
    res.next = Opt.some(com.populateConfigObject(nextFork.get))
  else:
    res.next = Opt.none(ConfigObject)

  if lastFork.isSome:
    res.last = Opt.some(com.populateConfigObject(lastFork.get))
  else:
    res.last = Opt.none(ConfigObject)

  return res

proc getTotalDifficulty*(chain: ForkedChainRef, blockHash: Hash32, header: Header): Opt[UInt256] =
  # Note:
  # The database data model stores (the same) total difficulty for each new PoS block. Thus need to
  # check here if PoS block or not.
  if chain.com.proofOfStake(header, chain.baseTxFrame()):
    Opt.none(UInt256)
  else:
    # Note: It's ok to use baseTxFrame for TD as this is for historical blocks
    chain.baseTxFrame().getScore(blockHash)

proc headerFromTag*(chain: ForkedChainRef, blockTag: BlockTag): Result[Header, string] =
  case blockTag.kind
  of bidAlias:
    let tag = blockTag.alias.toLowerAscii
    case tag
    of "latest", "pending":
      # No pending block is assembled outside of payload building, so resolve
      # "pending" to the head like erigon does instead of rejecting it.
      ok(chain.headHeader)
    of "finalized":
      ok(chain.finalizedHeader)
    of "safe":
      ok(chain.safeHeader)
    of "earliest":
      chain.headerByNumber(base.BlockNumber(0))
    else:
      err("Unsupported block tag " & tag)
  of bidNumber:
    let blockNum = base.BlockNumber blockTag.number
    chain.headerByNumber(blockNum)
  of bidHash:
    chain.headerByHash(blockTag.hash)

proc blockFromTag*(chain: ForkedChainRef, blockTag: BlockTag, noHash: bool = false): Result[Block, string] =
  case blockTag.kind
  of bidAlias:
    let tag = blockTag.alias.toLowerAscii
    case tag
    of "latest", "pending":
      chain.headBlock
    of "finalized":
      chain.finalizedBlock
    of "safe":
      chain.safeBlock
    # wait till pruner pr is merged for tail semantics to be available, which is the appropriate way to resolve this tag
    of "earliest":
      chain.blockByNumber(base.BlockNumber(0))
    else:
      err("Unsupported block tag " & tag)
  of bidNumber:
    let blockNum = base.BlockNumber blockTag.number
    chain.blockByNumber(blockNum)
  of bidHash:
    if noHash:
      return err("query by hash not supported for this function")
    chain.blockByHash(blockTag.hash)

func blockTag*(hash: Hash32): BlockTag =
  BlockTag(kind: bidHash, hash: hash)

proc blockOrPruned*(
    chain: ForkedChainRef, blockTag: BlockTag, noHash: bool = false
): Result[Block, string] {.raises: [RpcResponseError].} =
  ## The block, an error when it is unknown, or the pruned history error when
  ## its header is known but its transactions are not stored.
  let blk = chain.blockFromTag(blockTag, noHash).valueOr:
    if noHash and blockTag.kind == bidHash:
      return err(error)
    # Without a header the block is unknown, not pruned
    chain.headerFromTag(blockTag).isOkOr:
      return err(error)
    raise prunedHistory()

  ok(blk)

proc completeBlockOrPruned*(
    chain: ForkedChainRef, blockTag: BlockTag, noHash: bool = false
): Result[Block, string] {.raises: [RpcResponseError].} =
  ## Like `blockOrPruned`, for callers that also return the uncles or the
  ## withdrawals. These read back as empty lists when they are not stored.
  let blk = ?chain.blockOrPruned(blockTag, noHash)

  if (blk.uncles.len == 0 and blk.header.ommersHash != EMPTY_UNCLE_HASH) or
      (blk.withdrawals.get(@[]).len == 0 and
      blk.header.withdrawalsRoot.get(EMPTY_ROOT_HASH) != EMPTY_ROOT_HASH):
    raise prunedHistory()

  ok(blk)
