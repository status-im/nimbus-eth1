# Nimbus
# Copyright (c) 2024-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  chronicles,
  std/[sequtils, strutils],
  stint,
  web3/[conversions, eth_api_types],
  eth/common/[base, transaction_utils],
  stew/byteutils,
  ../common/common,
  json_rpc/rpcserver,
  ../db/storage_types,
  ../core/chain/forked_chain,
  ../core/tx_pool,
  ../beacon/web3_eth_conv,
  ../transaction,
  ../transaction/call_evm_rpc,
  ../evm/evm_errors,
  ../core/eip4844,
  ../core/gaslimit,
  ../core/pooled_txs_rlp,
  ../utils/utils,
  ./oracle,
  ./rpc_types,
  ./rpc_utils,
  ./filters

logScope:
  topics = "rpc"

type ServerAPIRef* = ref object
  txPool: TxPoolRef
  oracle: Oracle
  gasCap: GasInt

const defaultTag = blockId("latest")

template com(api: ServerAPIRef): CommonRef =
  api.txPool.com

template chain(api: ServerAPIRef): ForkedChainRef =
  api.txPool.chain

func newServerAPI*(txPool: TxPoolRef, gasCap = DEFAULT_RPC_GAS_CAP): ServerAPIRef =
  ServerAPIRef(
    txPool: txPool,
    oracle: Oracle.new(txPool.chain),
    gasCap: gasCap,
  )

proc getTotalDifficulty*(api: ServerAPIRef, blockHash: Hash32, header: Header): Opt[UInt256] =
  api.txPool.chain.getTotalDifficulty(blockHash, header)

const emptyDbAccount = CoreDbAccount(
  nonce: EMPTY_ACCOUNT.nonce, balance: EMPTY_ACCOUNT.balance, codeHash: EMPTY_CODE_HASH
)

proc getProof*(
    txFrame: CoreDbTxRef, address: Address, slots: seq[UInt256]
): ProofResponse {.raises: [ValueError].} =
  var
    accPath = address.computeAccPath
    accountProof = txFrame.proof(accPath).valueOr:
      raise newException(ValueError, "Failed to get account proof: " & $error)
    accExists = accountProof[1]
    storage = slots.mapIt(StorageProof(key: it))

  if accExists:
    var
      acc = txFrame.fetchAccount(accPath).valueOr(emptyDbAccount)
      storageRoot = txFrame.fetchStorageRoot(accPath).valueOr(emptyRoot)
      slotKeys = slots.mapIt(computeSlotKey(it))
      slotProofs = txFrame.slotProofs(accPath, slotKeys).valueOr:
        raise newException(ValueError, "Failed to get slot proof: " & $error)

    for i, item in storage.mpairs():
      item.value = txFrame.fetchSlot(accPath, slotKeys[i]).valueOr(0.u256)
      item.proof = seq[RlpEncodedBytes](move(slotProofs[i]))

    ProofResponse(
      address: address,
      accountProof: seq[RlpEncodedBytes](move(accountProof[0])),
      balance: acc.balance,
      nonce: w3Qty(acc.nonce),
      codeHash: acc.codeHash,
      storageHash: storageRoot,
      storageProof: storage,
    )
  else:
    ProofResponse(
      address: address,
      accountProof: seq[RlpEncodedBytes](move(accountProof[0])),
      storageProof: storage,
    )

func parseStorageKey(
    key: string
): tuple[slot: UInt256, echoKey: string] {.raises: [RpcResponseError].} =
  ## An eth_getProof key echoes as 32 bytes when it has 63 or 64 hex digits,
  ## and as a minimal quantity otherwise.
  if key.len < 2 or key[0] != '0' or key[1] notin {'x', 'X'}:
    raise invalidParams("invalid hex in storage key: \"" & key & "\"")
  let digits = key.len - 2
  if digits > 64:
    raise invalidParams(
      "storage key too long (want at most 32 bytes): \"" & key & "\"")
  for i in 2 ..< key.len:
    if key[i] notin HexDigits:
      raise invalidParams("invalid hex in storage key: \"" & key & "\"")

  # `parse` skips the 0x prefix and reads a bare 0x as zero
  let slot =
    try:
      parse(key, UInt256, 16)
    except ValueError as exc:
      raiseAssert "validated hex digits: " & exc.msg
  if digits >= 63:
    (slot, slot.to(Bytes32).to0xHex)
  else:
    (slot, "0x" & slot.toHex)

proc headerFromTag(api: ServerAPIRef, blockTag: BlockTag): Result[Header, string] =
  api.chain.headerFromTag(blockTag)

proc frameFromHeader(api: ServerAPIRef, header: Header): Opt[CoreDbTxRef] =
  ## The state at `header`, none when it is below the base and not kept.
  if header.number < api.chain.baseNumber:
    return Opt.none(CoreDbTxRef)

  # TODO maybe use a new frame derived from txFrame, to protect against abuse?
  Opt.some(api.chain.txFrame(header))

proc frameFromTag(api: ServerAPIRef, blockTag: BlockTag): Result[CoreDbTxRef, string] =
  # TODO avoid loading full header if hash is given

  let
    header = ?api.headerFromTag(blockTag)
    txFrame = api.frameFromHeader(header).valueOr:
      return err("Historical data not available")

  ok txFrame

proc blockFromTag(api: ServerAPIRef, blockTag: BlockTag, noHash: bool = false): Result[Block, string] =
  api.chain.blockFromTag(blockTag, noHash)

proc getLogsForBlock*(
    chain: ForkedChainRef, header: Header, opts: FilterOptions
): Opt[seq[FilterLog]] =
  ## The logs of the block matching `opts`, none when the data to tell is missing.
  if not headerBloomFilter(header, opts.address, opts.topics):
    return Opt.some(newSeq[FilterLog](0))

  let
    blkHash = header.computeBlockHash
    receipts = chain.receiptsByBlockHash(blkHash).valueOr:
      return Opt.none(seq[FilterLog])

  # Receipts that are not stored read back as an empty list. The bloom tells
  # whether that hides logs: equal receipts share one database entry, so a
  # recent block without logs can lose its receipts to the pruner as well.
  if receipts.len == 0 and header.logsBloom != default(Bloom):
    return Opt.none(seq[FilterLog])

  var
    resLogs = newSeq[FilterLog]()
    logIndex = 0'u64
    cachedHashes: Opt[seq[Hash32]]
    cacheResolved = false

  for i, receipt in receipts:
    var
      txHash = default(Hash32)
      txHashReady = false

    for log in receipt.txLogs:
      if log.match(opts.address, opts.topics):
        if not txHashReady:
          # Resolve the transaction hash lazily: only matching logs need it, and
          # all logs in the same receipt share the same transaction hash.
          if not cacheResolved:
            cachedHashes = chain.memoryTxHashesForBlock(blkHash)
            cacheResolved = true

          txHash =
            if cachedHashes.isSome and i < cachedHashes.get.len:
              cachedHashes.get[i]
            else:
              let tx = chain.txByBlockHashAndIndex(blkHash, i.uint64).valueOr:
                return Opt.none(seq[FilterLog])
              tx.computeTxHash
          txHashReady = true

        resLogs.add(FilterLog(
          removed: false,
          logIndex: Opt.some(Quantity(logIndex)),
          transactionIndex: Opt.some(Quantity(i)),
          transactionHash: Opt.some(txHash),
          blockHash: Opt.some(blkHash),
          blockNumber: Opt.some(Quantity(header.number)),
          blockTimestamp: Opt.some(Quantity(header.timestamp)),
          address: log.address,
          data: log.data,
          topics: log.topics,
        ))
      inc logIndex

  return Opt.some(resLogs)

proc getLogsForRange*(
    chain: ForkedChainRef,
    start: base.BlockNumber,
    finish: base.BlockNumber,
    opts: FilterOptions,
): Opt[seq[FilterLog]] =
  ## The matching logs up to the head, none when any block of the range is
  ## missing data: a partial list would look complete to the caller.
  let last = min(finish, chain.headNumber)
  var
    logs = newSeq[FilterLog]()
    blockNum = start

  while blockNum <= last:
    let
      header = chain.headerByNumber(blockNum).valueOr:
        return Opt.none(seq[FilterLog])
      filtered = ?chain.getLogsForBlock(header, opts)
    logs.add(filtered)
    blockNum = blockNum + 1
  Opt.some(logs)

template sign(privateKey: PrivateKey, message: string): seq[byte] =
  # message length encoded as ASCII representation of decimal
  let msgData = "\x19Ethereum Signed Message:\n" & $message.len & message
  var signature = @(sign(privateKey, msgData.toBytes()).toRaw())
  # ecrecover expects V as 27 or 28, not as the recovery id 0 or 1
  signature[^1] += 27
  signature

func newGenericException(msg: sink string): ref RpcResponseError =
  new(RpcResponseError, SERVER_ERROR, msg)

func newCallError(res: CallResult | OutputResult): ref RpcResponseError =
  ## A revert is error code 3 with the revert data, "0x" when there is none.
  if res.status != StatusCode.Revert:
    return newGenericException(res.error)

  (ref RpcResponseError)(
    code: 3,
    msg: res.error,
    data: EthJson.encode(res.output.to0xHex()).JsonString,
  )

proc setupServerAPI*(api: ServerAPIRef, server: RpcServer, am: ref AccountsManager) =
  server.rpc(EthJson):
    proc eth_getBalance(data: Address, blockTag: Opt[BlockTag]): UInt256 {.raises: [ValueError].} =
      ## Returns the balance of the account of given address.
      let
        txFrame = api.frameFromTag(blockTag.get(defaultTag)).valueOr:
          raise newException(ValueError, error)
        address = data
        acc = txFrame.fetchAccount(address.computeAccPath).valueOr(emptyDbAccount)
      acc.balance

    proc eth_getStorageAt(
      data: Address, slot: UInt256, blockTag: Opt[BlockTag]
    ): FixedBytes[32] {.raises: [ValueError].} =
      ## Returns the value from a storage position at a given address.
      let
        txFrame = api.frameFromTag(blockTag.get(defaultTag)).valueOr:
          raise newException(ValueError, error)
        address = data
        accPath = address.computeAccPath
        slotKey = computeSlotKey(slot)
        value = txFrame.fetchSlot(accPath, slotKey).valueOr(0.u256)
      value.to(Bytes32)

    proc eth_getTransactionCount(
      data: Address, blockTag: Opt[BlockTag]
    ): Quantity {.raises: [ValueError].} =
      ## Returns the number of transactions ak.s. nonce sent from an address.
      ## With the "pending" tag the sender's gap-free pooled transactions are
      ## counted as well.
      let blockTag = blockTag.get(defaultTag)
      if blockTag.kind == bidAlias and blockTag.alias.toLowerAscii == "pending":
        return Quantity(api.txPool.getPendingNonce(data))

      let
        txFrame = api.frameFromTag(blockTag).valueOr:
          raise newException(ValueError, error)
        address = data
        accPath = address.computeAccPath
        acc = txFrame.fetchAccount(accPath).valueOr(emptyDbAccount)
        nonce = acc.nonce
      Quantity(nonce)

    proc eth_blockNumber(): Quantity =
      ## Returns integer of the current block number the client is on.
      Quantity(api.chain.latestNumber)

    proc eth_chainId(): UInt256 =
      return api.com.chainId

    proc eth_getCode(data: Address, blockTag: Opt[BlockTag]): seq[byte] {.raises: [ValueError].} =
      ## Returns code at a given address.
      ##
      ## data: address
      ## blockTag: integer block number, or the string "latest", "earliest" or "pending", see the default block parameter.
      ## Returns the code from the given address.
      let
        txFrame = api.frameFromTag(blockTag.get(defaultTag)).valueOr:
          raise newException(ValueError, error)
        address = data
        accPath = address.computeAccPath
        acc = txFrame.fetchAccount(accPath).valueOr(emptyDbAccount)

      txFrame.getCodeByHash(acc.codeHash).valueOr(@[])

    proc eth_getBlockByHash(
      data: Hash32, fullTransactions: bool
    ): BlockObject {.raises: [RpcResponseError].} =
      ## Returns information about a block by hash.
      ##
      ## data: Hash of a block.
      ## fullTransactions: If true it returns the full transaction objects, if false only the hashes of the transactions.
      ## Returns BlockObject or nil when no block was found.
      let blockHash = data

      let blk = api.chain.completeBlockOrPruned(blockTag(blockHash)).valueOr:
        return nil

      return populateBlockObject(
        blockHash, blk, api.getTotalDifficulty(blockHash, blk.header), fullTransactions
      )

    proc eth_getBlockByNumber(
      blockTag: BlockTag, fullTransactions: bool
    ): BlockObject {.raises: [RpcResponseError].} =
      ## Returns information about a block by block number.
      ##
      ## blockTag: integer of a block number, or the string "earliest", "latest" or "pending", as in the default block parameter.
      ## fullTransactions: If true it returns the full transaction objects, if false only the hashes of the transactions.
      ## Returns BlockObject or nil when no block was found.
      let blk = api.chain.completeBlockOrPruned(blockTag, noHash = true).valueOr:
        return nil

      let blockHash = blk.header.computeBlockHash
      return populateBlockObject(
        blockHash, blk, api.getTotalDifficulty(blockHash, blk.header), fullTransactions
      )

    proc eth_getHeaderByHash(data: Hash32): BlockHeader =
      ## Returns information about a block header by hash.
      ##
      ## data: Hash of a block.
      ## Returns the execution header of the given block. Header fields introduced
      ## by a fork MUST be omitted for headers that predate that fork. The result
      ## is `null` if the block is unknown.
      let blockHash = data

      let header = api.chain.headerByHash(blockHash).valueOr:
        return nil

      return populateBlockHeader(header, blockHash)

    proc eth_getHeaderByNumber(blockTag: BlockTag): BlockHeader =
      ## Returns information about a block header by number.
      ##
      ## data: Hash of a block.
      ## Returns the execution header of the given block. Header fields introduced
      ## by a fork MUST be omitted for headers that predate that fork. The result
      ## is `null` if the block is unknown or if the `pending` tag is requested.
      if blockTag.kind == bidAlias and blockTag.alias.toLowerAscii == "pending":
        return nil

      let header = api.chain.headerFromTag(blockTag).valueOr:
        return nil

      return populateBlockHeader(header, header.computeBlockHash())

    proc eth_syncing(): SyncingStatus =
      ## Returns SyncObject or false when not syncing.
      let (start, current, target) = api.com.beaconSyncerProgress()
      if start == 0 and current == 0 and target == 0:
        return SyncingStatus(syncing: false)
      else:
        let sync = SyncObject(
          startingBlock: Quantity(start),
          currentBlock: Quantity(current),
          highestBlock: Quantity(target),
        )
        return SyncingStatus(syncing: true, syncObject: sync)

    proc eth_getLogs(filterOptions: FilterOptions): seq[FilterLog] {.raises: [RpcResponseError, ValueError].} =
      ## filterOptions: settings for this filter.
      ## Returns a list of all logs matching a given filter object.
      ## TODO: Current implementation is pretty naive and not efficient
      ## as it requires to fetch all transactions and all receipts from database.
      ## Other clients (Geth):
      ## - Store logs related data in receipts.
      ## - Have separate indexes for Logs in given block
      ## Both of those changes require improvements to the way how we keep our data
      ## in Nimbus.
      if filterOptions.blockHash.isSome():
        if filterOptions.fromBlock.isSome() or filterOptions.toBlock.isSome():
          raise invalidParams(
            "invalid argument 0: cannot specify both BlockHash and FromBlock/ToBlock, choose one or the other")
        let
          hash = filterOptions.blockHash.expect("blockHash")
          header = api.chain.headerByHash(hash).valueOr:
            raise newException(ValueError, "Block not found")
          logs = getLogsForBlock(api.chain, header, filterOptions).valueOr:
            raise prunedHistory()
        return logs
      else:
        # TODO: do something smarter with tags. It would be the best if
        # tag would be an enum (Earliest, Latest, Pending, Number), and all operations
        # would operate on this enum instead of raw strings. This change would need
        # to be done on every endpoint to be consistent.
        let headNumber = api.chain.headNumber
        for tag in [filterOptions.fromBlock, filterOptions.toBlock]:
          if tag.isSome() and tag.get().kind == bidNumber and
              base.BlockNumber(tag.get().number) > headNumber:
            raise invalidParams("block range extends beyond current head block")

        let
          blockFrom = api.headerFromTag(filterOptions.fromBlock.get(defaultTag)).valueOr:
            raise newException(ValueError, "Block not found")
          blockTo = api.headerFromTag(filterOptions.toBlock.get(defaultTag)).valueOr:
            raise newException(ValueError, "Block not found")

        if blockFrom.number > blockTo.number:
          raise invalidParams("invalid block range params")

        return api.chain.getLogsForRange(blockFrom.number, blockTo.number, filterOptions).valueOr:
          raise prunedHistory()

    proc eth_sendRawTransaction(txBytes: seq[byte]): Hash32 {.raises: [ValueError, RlpError].} =
      ## Creates new message call transaction or a contract creation for signed transactions.
      ##
      ## data: the signed transaction data.
      ## Returns the transaction hash, or the zero hash if the transaction is not yet available.
      ## Note: Use eth_getTransactionReceipt to get the contract address, after the transaction was mined, when you created a contract.
      let
        pooledTx = decodePooledTx(txBytes)
        txHash = computeTxHash(pooledTx.tx)

      api.txPool.addTx(pooledTx).isOkOr:
        raise newException(ValueError, $error)

      txHash

    proc eth_call(args: TransactionArgs, blockTag: Opt[BlockTag]): seq[byte] {.raises: [RpcResponseError].} =
      ## Executes a new message call immediately without creating a transaction on the block chain.
      ##
      ## call: the transaction call object.
      ## quantityTag:  integer block number, or the string "latest", "earliest" or "pending", see the default block parameter.
      ## Returns the return value of executed contract.
      let
        header = api.headerFromTag(blockTag.get(defaultTag)).valueOr:
          raise newGenericException("Block not found")
        txFrame = api.frameFromHeader(header).valueOr:
          raise newGenericException("Historical data not available")
        res = rpcCallEvm(args, header, api.com, txFrame, api.gasCap).valueOr:
          raise newGenericException("rpcCallEvm error: " & error)
      if res.isError:
        raise newCallError(res)
      res.output

    proc eth_getTransactionReceipt(
      data: Hash32
    ): ReceiptObject {.raises: [RpcResponseError, ValueError].} =
      ## Returns the receipt of a transaction by transaction hash.
      ##
      ## data: Hash of a transaction.
      ## Returns ReceiptObject or nil when no receipt was found.
      let
        txHash = data
        (blockHash, txid) = api.chain.txDetailsByTxHash(txHash).valueOr:
          return nil
        header = api.chain.headerByHash(blockHash).valueOr:
          return nil
        receipts = api.chain.receiptsOrPruned(header)

      if txid >= receipts.len.uint64:
        return nil

      let tx = api.chain.txByBlockHashAndIndex(blockHash, txid).valueOr:
        raise prunedHistory()

      var firstLogIndex = 0'u64
      for i in 0'u64 ..< txid:
        firstLogIndex += receipts[i].txLogsLen.uint64

      let prevGasUsed = if txid == 0: 0'u64 else: receipts[txid - 1].cumulativeGasUsed
      return populateReceipt(receipts[txid], receipts[txid].cumulativeGasUsed - prevGasUsed,
                            tx, txid, firstLogIndex, header, api.com)

    proc eth_estimateGas(
        args: TransactionArgs, blockTag: Opt[BlockTag]
    ): Quantity {.raises: [RpcResponseError].} =
      ## Generates and returns an estimate of how much gas is necessary to allow the transaction to complete.
      ## The transaction will not be added to the blockchain. Note that the estimate may be significantly more than
      ## the amount of gas actually used by the transaction, for a variety of reasons including EVM mechanics and node performance.
      ##
      ## args: the transaction call object.
      ## blockTag: integer block number, block hash, or the string "latest", "earliest" or "pending", see the default block parameter.
      ## Returns the amount of gas used.
      let
        header = api.headerFromTag(blockTag.get(defaultTag)).valueOr:
          raise newGenericException("Block not found")
        txFrame = api.frameFromHeader(header).valueOr:
          raise newGenericException("Historical data not available")
        gasUsed = rpcEstimateGas(args, header, api.com, txFrame, api.gasCap).valueOr:
          raise newCallError(error)
      Quantity(gasUsed)

    proc eth_gasPrice(): Quantity {.raises: [ValueError].} =
      ## Returns an integer of the current gas price in wei.
      let gasPrice = calculateMedianGasPrice(api.chain).valueOr:
        raise newException(ValueError, error)
      w3Qty(gasPrice.uint64)

    proc eth_accounts(): seq[Address] =
      ## Returns a list of addresses owned by client.
      result = newSeqOfCap[Address](am[].numAccounts)
      for k in am[].addresses:
        result.add k

    proc eth_getBlockTransactionCountByHash(
      data: Hash32
    ): Opt[Quantity] {.raises: [RpcResponseError].} =
      ## Returns the number of transactions in a block from a block matching the given block hash.
      ##
      ## data: hash of a block
      ## Returns integer of the number of transactions in this block, or null when no block was found.
      let blk = api.chain.blockOrPruned(blockTag(data)).valueOr:
        return Opt.none(Quantity)

      Opt.some(Quantity(blk.transactions.len))

    proc eth_getBlockTransactionCountByNumber(
      blockTag: BlockTag
    ): Opt[Quantity] {.raises: [RpcResponseError].} =
      ## Returns the number of transactions in a block from a block matching the given block number.
      ##
      ## blockTag: integer of a block number, or the string "latest", "earliest" or "pending", see the default block parameter.
      ## Returns integer of the number of transactions in this block, or null when no block was found.
      let blk = api.chain.blockOrPruned(blockTag, noHash = true).valueOr:
        return Opt.none(Quantity)

      Opt.some(Quantity(blk.transactions.len))

    proc eth_getUncleCountByBlockHash(data: Hash32): Quantity {.raises: [ValueError].} =
      ## Returns the number of uncles in a block from a block matching the given block hash.
      ##
      ## data: hash of a block.
      ## Returns integer of the number of uncles in this block.
      let blk = api.chain.blockByHash(data).valueOr:
        raise newException(ValueError, "Block not found")

      Quantity(blk.uncles.len)

    proc eth_getUncleCountByBlockNumber(blockTag: BlockTag): Quantity {.raises: [ValueError].} =
      ## Returns the number of uncles in a block from a block matching the given block number.
      ##
      ## blockTag: integer of a block number, or the string "latest", see the default block parameter.
      ## Returns integer of the number of uncles in this block.
      let blk = api.blockFromTag(blockTag, noHash = true).valueOr:
        raise newException(ValueError, "Block not found: " & error)

      Quantity(blk.uncles.len)

    proc eth_sign(data: Address, message: seq[byte]): seq[byte] {.raises: [ValueError].} =
      ## The sign method calculates an Ethereum specific signature with: sign(keccak256("\x19Ethereum Signed Message:\n" + len(message) + message))).
      ## By adding a prefix to the message makes the calculated signature recognisable as an Ethereum specific signature.
      ## This prevents misuse where a malicious DApp can sign arbitrary data (e.g. transaction) and use the signature to impersonate the victim.
      ## Note the address to sign with must be unlocked.
      ##
      ## data: address.
      ## message: message to sign.
      ## Returns signature.
      let
        address = data
        acc = am[].getAccount(address).tryGet()

      if not acc.unlocked:
        raise newException(ValueError, "Account locked, please unlock it first")
      sign(acc.privateKey, cast[string](message))

    proc eth_signTransaction(data: TransactionArgs): RpcSignTransactionResult {.raises: [ValueError].} =
      ## Signs a transaction that can be submitted to the network at a later time using with
      ## eth_sendRawTransaction
      ##
      ## Returns the encoded transaction in `raw` and its fields in `tx`.
      let
        address = data.`from`.valueOr:
          raise newException(ValueError, "Missing from address")
        acc = am[].getAccount(address).tryGet()

      if not acc.unlocked:
        raise newException(ValueError, "Account locked, please unlock it first")

      let
        nonce = api.txPool.getPendingNonce(address)
        tx = unsignedTx(data, api.chain, nonce, api.com.chainId).valueOr:
          raise newException(ValueError, error)
        eip155 = api.com.isEIP155(api.chain.latestNumber)
        signedTx = signTransaction(tx, acc.privateKey, eip155)
      RpcSignTransactionResult(
        raw: RlpBuf.encode(signedTx), tx: populateTransactionObject(signedTx))

    proc eth_sendTransaction(data: TransactionArgs): Hash32 {.raises: [ValueError].} =
      ## Creates new message call transaction or a contract creation, if the data field contains code.
      ##
      ## obj: the transaction object.
      ## Returns the transaction hash, or the zero hash if the transaction is not yet available.
      ## Note: Use eth_getTransactionReceipt to get the contract address, after the transaction was mined, when you created a contract.
      let
        address = data.`from`.valueOr:
          raise newException(ValueError, "Missing from address")
        acc = am[].getAccount(address).tryGet()

      if not acc.unlocked:
        raise newException(ValueError, "Account locked, please unlock it first")

      let
        nonce = api.txPool.getPendingNonce(address)
        tx = unsignedTx(data, api.chain, nonce, api.com.chainId).valueOr:
          raise newException(ValueError, error)
        eip155 = api.com.isEIP155(api.chain.latestNumber)
        signedTx = signTransaction(tx, acc.privateKey, eip155)
        blobsBundle =
          if signedTx.txType == TxEip4844:
            if data.blobs.isNone or data.commitments.isNone or data.proofs.isNone:
              raise newException(ValueError, "EIP-4844 transaction needs blobs")
            if data.blobs.get.len != signedTx.versionedHashes.len:
              raise newException(ValueError, "Incorrect number of blobs")
            if data.commitments.get.len != signedTx.versionedHashes.len:
              raise newException(ValueError, "Incorrect number of commitments")
            # One proof per blob before Osaka, the cell proofs of EIP-7594 from Osaka on.
            let wrapperVersion =
              if data.proofs.get.len == signedTx.versionedHashes.len:
                WrapperVersionEIP4844
              elif data.proofs.get.len == signedTx.versionedHashes.len * CELLS_PER_EXT_BLOB:
                WrapperVersionEIP7594
              else:
                raise newException(ValueError, "Incorrect number of proofs")
            BlobsBundle(
              wrapperVersion: wrapperVersion,
              blobs: data.blobs.get,
              commitments: data.commitments.get,
              proofs: data.proofs.get,
            )
          else:
            if data.blobs.isSome or data.commitments.isSome or data.proofs.isSome:
              raise newException(ValueError, "Blobs require EIP-4844 transaction")
            nil
        pooledTx = PooledTransaction(tx: signedTx, blobsBundle: blobsBundle)

      api.txPool.addTx(pooledTx).isOkOr:
        raise newException(ValueError, $error)

      let txHash = computeTxHash(signedTx)

      txHash

    proc eth_getTransactionByHash(data: Hash32): TransactionObject =
      ## Returns the information about a transaction requested by transaction hash.
      ##
      ## data: hash of a transaction.
      ## Returns requested transaction information.
      let
        txHash = data
        (blockHash, txId) = api.chain.txDetailsByTxHash(txHash).valueOr:
          # Not in a block of the canonical chain
          let item = api.txPool.getItem(txHash).valueOr:
            return nil
          return populateTransactionObject(item.tx)
        blk = api.chain.blockByHash(blockHash).valueOr:
          return nil

      if blk.transactions.len <= int(txId):
        return nil

      return populateTransactionObject(
        blk.transactions[txId],
        Opt.some(blockHash),
        Opt.some(blk.header.number),
        Opt.some(blk.header.timestamp),
        Opt.some(txId),
        blk.header.baseFeePerGas,
      )

    proc eth_getTransactionByBlockHashAndIndex(
      data: Hash32, quantity: Quantity
    ): TransactionObject {.raises: [RpcResponseError].} =
      ## Returns information about a transaction by block hash and transaction index position.
      ##
      ## data: hash of a block.
      ## quantity: integer of the transaction index position.
      ## Returns  requested transaction information.
      let index = uint64(quantity)
      let blk = api.chain.blockOrPruned(blockTag(data)).valueOr:
        return nil

      if index >= uint64(blk.transactions.len):
        return nil

      populateTransactionObject(
        blk.transactions[index],
        Opt.some(data),
        Opt.some(blk.header.number),
        Opt.some(blk.header.timestamp),
        Opt.some(index),
        blk.header.baseFeePerGas,
      )

    proc eth_getTransactionByBlockNumberAndIndex(
      quantityTag: BlockTag, quantity: Quantity
    ): TransactionObject {.raises: [RpcResponseError].} =
      ## Returns information about a transaction by block number and transaction index position.
      ##
      ## quantityTag: a block number, or the string "earliest", "latest" or "pending", as in the default block parameter.
      ## quantity: the transaction index position.
      let index = uint64(quantity)
      let blk = api.chain.blockOrPruned(quantityTag, noHash = true).valueOr:
        return nil

      if index >= uint64(blk.transactions.len):
        return nil

      populateTransactionObject(
        blk.transactions[index],
        Opt.some(blk.header.computeBlockHash),
        Opt.some(blk.header.number),
        Opt.some(blk.header.timestamp),
        Opt.some(index),
        blk.header.baseFeePerGas,
      )

    proc eth_getProof(
      data: Address, slots: seq[string], quantityTag: Opt[BlockTag]
    ): RpcProofResponse {.raises: [RpcResponseError, ValueError].} =
      ## Returns information about an account and storage slots (if the account is a contract
      ## and the slots are requested) along with account and storage proofs which prove the
      ## existence of the values in the state.
      ## See spec here: https://eips.ethereum.org/EIPS/eip-1186
      ##
      ## data: address of the account.
      ## slots: storage keys as hex strings of at most 64 digits, returned with storage proofs.
      ## quantityTag: integer block number, or the string "latest", "earliest" or "pending", see the default block parameter.
      ## Returns: the proof response containing the account, account proof and storage proof
      var
        keys = newSeqOfCap[UInt256](slots.len)
        echoKeys = newSeqOfCap[string](slots.len)
      for slot in slots:
        let (key, echoKey) = parseStorageKey(slot)
        keys.add key
        echoKeys.add echoKey

      let
        header = api.headerFromTag(quantityTag.get(defaultTag)).valueOr:
          raise newException(ValueError, error)
        txFrame = api.chain.txFrameOrPruned(header.number, header.computeBlockHash)

      var
        proof = getProof(txFrame, data, keys)
        storageProof = newSeqOfCap[RpcStorageProof](proof.storageProof.len)
      for i, item in proof.storageProof.mpairs:
        storageProof.add RpcStorageProof(
          key: move(echoKeys[i]), value: item.value, proof: move(item.proof))
      RpcProofResponse(
        address: proof.address,
        accountProof: move(proof.accountProof),
        balance: proof.balance,
        codeHash: proof.codeHash,
        nonce: proof.nonce,
        storageHash: proof.storageHash,
        storageProof: storageProof,
      )

    proc eth_getBlockReceipts(
      quantityTag: BlockTag
    ): Opt[seq[ReceiptObject]] {.raises: [RpcResponseError, ValueError].} =
      ## Returns the receipts of a block.
      if quantityTag.kind == bidHash and quantityTag.requireCanonical:
        raise newException(ValueError,
          "requireCanonical is a pre-merge concept and is not supported")

      let
        blk = api.chain.blockOrPruned(quantityTag).valueOr:
          return Opt.none(seq[ReceiptObject])
        receipts = api.chain.receiptsOrPruned(blk.header)

      if blk.transactions.len == 0:
        return Opt.some(newSeq[ReceiptObject]())

      var
        prevGasUsed = GasInt(0)
        recs: seq[ReceiptObject]
        index = 0'u64
        logIndex = 0'u64

      try:
        for receipt in receipts:
          let gasUsed = receipt.cumulativeGasUsed - prevGasUsed
          prevGasUsed = receipt.cumulativeGasUsed
          recs.add populateReceipt(receipt, gasUsed, blk.transactions[index], index,
                                   logIndex, blk.header, api.com)
          inc index
          logIndex += receipt.txLogsLen.uint64
        return Opt.some(recs)
      except CatchableError:
        return Opt.none(seq[ReceiptObject])

    proc eth_createAccessList(
      args: TransactionArgs, quantityTag: Opt[BlockTag]
    ): AccessListResult {.raises: [RpcResponseError].} =
      ## Generates an access list for a transaction.
      let
        header = api.headerFromTag(quantityTag.get(defaultTag)).valueOr:
          raise newGenericException("Block not found")
        txFrame = api.frameFromHeader(header).valueOr:
          raise newGenericException("Historical data not available")
      result = createAccessList(header, api.com, txFrame, args, api.gasCap).valueOr:
        raise newGenericException(error)

    proc eth_baseFee(): UInt256 {.raises: [ValueError].} =
      ## Returns the base fee per gas of the next block in wei.
      let header = api.headerFromTag(blockId("latest")).valueOr:
        raise newException(ValueError, "Block not found")
      if not api.com.isLondonOrLater(header.number + 1, header.timestamp):
        raise newException(ValueError, "base fee not available before London")
      api.com.calcEip1599BaseFee(header)

    proc eth_blobBaseFee(): Quantity {.raises: [ValueError].} =
      ## Returns the base fee per blob gas in wei.
      let
        parent = api.headerFromTag(blockId("latest")).valueOr:
          raise newException(ValueError, "Block not found")
        fork = api.com.toHardFork(parent)
        excessBlobGas = api.com.calcExcessBlobGas(parent, fork)
        blobBaseFee = getBlobBaseFee(excessBlobGas, api.com, fork)
      if blobBaseFee > high(uint64).u256:
        raise newException(ValueError, "blobBaseFee is bigger than uint64.max")
      return w3Qty blobBaseFee.truncate(uint64)

    proc eth_getUncleByBlockHashAndIndex(
      data: Hash32, quantity: Quantity
    ): BlockObject {.raises: [RpcResponseError].} =
      ## Returns information about a uncle of a block by hash and uncle index position.
      ##
      ## data: hash of block.
      ## quantity: the uncle's index position.
      ## Returns BlockObject or nil when no block was found.
      let index = uint64(quantity)
      let blk = api.chain.completeBlockOrPruned(blockTag(data)).valueOr:
        return nil

      if index < 0 or index >= blk.uncles.len.uint64:
        return nil

      let
        # A block stores only the headers of its uncles
        uncle = Block(header: blk.uncles[index])
        uncleHash = uncle.header.computeBlockHash

      return populateBlockObject(
        uncleHash, uncle, api.getTotalDifficulty(uncleHash, uncle.header), false, true
      )

    proc eth_getUncleByBlockNumberAndIndex(
      quantityTag: BlockTag, quantity: Quantity
    ): BlockObject {.raises: [RpcResponseError].} =
      # Returns information about a uncle of a block by number and uncle index position.
      ##
      ## quantityTag: a block number, or the string "earliest", "latest" or "pending", as in the default block parameter.
      ## quantity: the uncle's index position.
      ## Returns BlockObject or nil when no block was found.
      let index = uint64(quantity)
      let blk = api.chain.completeBlockOrPruned(quantityTag).valueOr:
        return nil

      if index < 0 or index >= blk.uncles.len.uint64:
        return nil

      let
        # A block stores only the headers of its uncles
        uncle = Block(header: blk.uncles[index])
        uncleHash = uncle.header.computeBlockHash

      return populateBlockObject(
        uncleHash, uncle, api.getTotalDifficulty(uncleHash, uncle.header), false, true
      )

    proc eth_config(): EthConfigObject =
      ## Returns the current, next and last configuration
      ## Doesn't work pre-shangai
      ## https://eips.ethereum.org/EIPS/eip-7910
      let currentFork = api.com.toHardFork(api.chain.latestHeader.forkDeterminationInfo)

      if currentFork < Shanghai:
        return nil

      let
        nextFork = api.com.nextFork(currentFork)
        lastFork = api.com.lastFork(currentFork)

      return api.com.getEthConfigObject(api.chain, currentFork, nextFork, lastFork)

    proc eth_getBlockAccessList(
      quantityTag: BlockTag
    ): Opt[BlockAccessList] {.raises: [RpcResponseError].} =
      ## Returns the block access list by block number, tag or block hash.
      ## The result is null for an unknown block or the `pending` tag.

      if quantityTag.kind == bidAlias and quantityTag.alias.toLowerAscii == "pending":
        return Opt.none(BlockAccessList)

      let header = api.chain.headerFromTag(quantityTag).valueOr:
        return Opt.none(BlockAccessList)

      if not api.com.isAmsterdamOrLater(header.timestamp):
        raise resourceNotFound()

      let bal = api.chain.getBlockAccessList(header.computeBlockHash()).valueOr:
        if header.number <= api.chain.resolvedFinNumber:
          # This block is finalized so if the bal is missing it means it was pruned.
          raise prunedHistory()
        else:
          raise resourceNotFound()

      Opt.some(bal)

    proc eth_feeHistory(
      blockCount: Quantity, newestBlock: BlockTag, rewardPercentiles: Opt[seq[float64]]
    ): FeeHistoryResult {.raises: [RpcResponseError, ValueError].} =
      api.oracle.feeHistory(blockCount.uint64, newestBlock, rewardPercentiles.get(@[])).valueOr:
        raise newException(ValueError, error)

    proc eth_maxPriorityFeePerGas(): Quantity {.raises: [ValueError].} =
      let maxPriorityFee = calculateMedianMaxPriorityFeePerGas(api.chain).valueOr:
        raise newException(ValueError, error)
      w3Qty(maxPriorityFee.uint64)

    proc eth_getStorageValues(request: StorageValuesRequest, blockTag: Opt[BlockTag]): StorageValuesResponse {.raises: [RpcResponseError, ValueError].} =
      if request.list.allIt(it.data.len == 0):
        raise invalidParams("empty request")
      let
        txFrame = api.frameFromTag(blockTag.get(defaultTag)).valueOr:
          raise newException(ValueError, error)

      var res: StorageObject
      for req in request.list:
        let accPath = req.address.computeAccPath
        res.address = req.address
        res.data.setLen(req.data.len)
        for i, slot in req.data:
          let
            slotKey = computeSlotKey(slot)
            value = txFrame.fetchSlot(accPath, slotKey).valueOr(0.u256)
          res.data[i] = value.to(Bytes32)
        result.list.add(move(res))
