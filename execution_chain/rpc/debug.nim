# Nimbus
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  std/[json, times],
  json_rpc/rpcserver,
  web3/[eth_api_types, conversions],
  ./rpc_utils,
  ./rpc_types,
  #../tracer,
  #../evm/types,
  ../common/common,
  ../beacon/web3_eth_conv,
  ../core/tx_pool,
  ../core/chain/forked_chain,
  ../stateless/[witness_types, witness_generation],
  ../transaction

type
  BadBlock = object
    `block`: BlockObject
    generatedBlockAccessList: Opt[BlockAccessList]
    hash: Hash32
    rlp: seq[byte]

  TestBlockSummary = object
    txCount: int
    blobCount: int

BadBlock.useDefaultSerializationIn EthJson

TestBlockSummary.useDefaultSerializationIn EthJson

ExecutionWitnessWithKeys.useDefaultSerializationIn EthJson

EthJson.automaticSerialization(int, true)

#type
#   TraceOptions = object
#     disableStorage: Opt[bool]
#     disableMemory: Opt[bool]
#     disableStack: Opt[bool]
#     disableState: Opt[bool]
#     disableStateDiff: Opt[bool]

# TraceOptions.useDefaultSerializationIn EthJson

# proc isTrue(x: Opt[bool]): bool =
#   result = x.isSome and x.get() == true

# proc traceOptionsToFlags(options: Opt[TraceOptions]): set[TracerFlags] =
#   if options.isSome:
#     let opts = options.get
#     if opts.disableStorage.isTrue: result.incl TracerFlags.DisableStorage
#     if opts.disableMemory.isTrue : result.incl TracerFlags.DisableMemory
#     if opts.disableStack.isTrue  : result.incl TracerFlags.DisableStack
#     if opts.disableState.isTrue  : result.incl TracerFlags.DisableState
#     if opts.disableStateDiff.isTrue: result.incl TracerFlags.DisableStateDiff

proc setupDebugRpc*(com: CommonRef, txPool: TxPoolRef, server: RpcServer) =
  let
    # chainDB = com.db
    chain = txPool.chain

  server.rpc(EthJson):
    # proc debug_traceTransaction(data: Hash32, options: Opt[TraceOptions]): JsonNode =
    #   ## The traceTransaction debugging method will attempt to run the transaction in the exact
    #   ## same manner as it was executed on the network. It will replay any transaction that may
    #   ## have been executed prior to this one before it will finally attempt to execute the
    #   ## transaction that corresponds to the given hash.
    #   ##
    #   ## In addition to the hash of the transaction you may give it a secondary optional argument,
    #   ## which specifies the options for this specific call. The possible options are:
    #   ##
    #   ## * disableStorage: BOOL. Setting this to true will disable storage capture (default = false).
    #   ## * disableMemory: BOOL. Setting this to true will disable memory capture (default = false).
    #   ## * disableStack: BOOL. Setting this to true will disable stack capture (default = false).
    #   ## * disableState: BOOL. Setting this to true will disable state trie capture (default = false).
    #   let
    #     txHash = data
    #     txDetails = chainDB.getTransactionKey(txHash)
    #     header = chainDB.getBlockHeader(txDetails.blockNumber)
    #     transactions = chainDB.getTransactions(header.txRoot)
    #     flags = traceOptionsToFlags(options)

    #   traceTransaction(com, header, transactions, txDetails.index, flags)

    # proc debug_dumpBlockStateByNumber(quantityTag: BlockTag): JsonNode =
    #   ## Retrieves the state that corresponds to the block number and returns
    #   ## a list of accounts (including storage and code).
    #   ##
    #   ## quantityTag: integer of a block number, or the string "earliest",
    #   ## "latest" or "pending", as in the default block parameter.
    #   var
    #     header = chainDB.headerFromTag(quantityTag)
    #     blockHash = chainDB.getBlockHash(header.number)
    #     body = chainDB.getBlockBody(blockHash)

    #   dumpBlockState(com, EthBlock.init(move(header), move(body)))

    # proc debug_dumpBlockStateByHash(data: Hash32): JsonNode =
    #   ## Retrieves the state that corresponds to the block number and returns
    #   ## a list of accounts (including storage and code).
    #   ##
    #   ## data: Hash of a block.
    #   var
    #     h = data
    #     blk = chainDB.getEthBlock(h)

    #   dumpBlockState(com, blk)

    # proc debug_traceBlockByNumber(quantityTag: BlockTag, options: Opt[TraceOptions]): JsonNode =
    #   ## The traceBlock method will return a full stack trace of all invoked opcodes of all transaction
    #   ## that were included included in this block.
    #   ##
    #   ## quantityTag: integer of a block number, or the string "earliest",
    #   ## "latest" or "pending", as in the default block parameter.
    #   ## options: see debug_traceTransaction
    #   var
    #     header = chainDB.headerFromTag(quantityTag)
    #     blockHash = chainDB.getBlockHash(header.number)
    #     body = chainDB.getBlockBody(blockHash)
    #     flags = traceOptionsToFlags(options)

    #   traceBlock(com, EthBlock.init(move(header), move(body)), flags)

    # proc debug_traceBlockByHash(data: Hash32, options: Opt[TraceOptions]): JsonNode =
    #   ## The traceBlock method will return a full stack trace of all invoked opcodes of all transaction
    #   ## that were included included in this block.
    #   ##
    #   ## data: Hash of a block.
    #   ## options: see debug_traceTransaction
    #   var
    #     h = data
    #     header = chainDB.getBlockHeader(h)
    #     blockHash = chainDB.getBlockHash(header.number)
    #     body = chainDB.getBlockBody(blockHash)
    #     flags = traceOptionsToFlags(options)

    #   traceBlock(com, EthBlock.init(move(header), move(body)), flags)

    proc debug_setHead(quantityTag: BlockTag): bool {.async: (raises: [CancelledError, RpcResponseError]).} =
      ## Sets the current head of the local chain by block number, hash or tag.
      ## Blocks above the new head are discarded, but only blocks still held
      ## in memory (above the persisted base) can become the new head.
      ## Note, this is a destructive action and may severely damage your chain.
      ## Use with extreme caution.

      let
        header = chain.headerFromTag(quantityTag).valueOr:
          raise invalidParams(error)
        headHash = header.computeBlockHash()

      chain.setHead(headHash).isOkOr:
        raise invalidParams(error)

      true

    # https://ethereum.github.io/execution-apis/api/methods/debug_getBadBlocks
    proc debug_getBadBlocks(): seq[BadBlock] =
      ## Returns a list of the most recently processed bad blocks.
      var badBlocks: seq[BadBlock]

      let blks = chain.getBadBlocks()
      for b in blks:
        let
          (blk, bal) = b
          blkHash = blk.header.computeBlockHash()

        badBlocks.add BadBlock(
          `block`: populateBlockObject(
            blkHash, blk, chain.getTotalDifficulty(blkHash, blk.header), fullTx = true),
          generatedBlockAccessList: bal.map(proc (bal: auto): auto = bal[]),
          hash: blkHash,
          rlp: RlpBuf.encode(blk))

      badBlocks

    # https://ethereum.github.io/execution-apis/api/methods/debug_getRawBlock
    proc debug_getRawBlock(blockTag: BlockTag): seq[byte] {.raises: [RpcResponseError].} =
      ## Returns an RLP-encoded block.
      let
        header = chain.headerFromTag(blockTag).valueOr:
          raise invalidParams(error)
        blk = chain.blockFromTag(blockTag).valueOr:
          raise prunedHistory()

      # Uncles and withdrawals that are not stored read back as empty lists.
      if (blk.uncles.len == 0 and header.ommersHash != EMPTY_UNCLE_HASH) or
          (blk.withdrawals.get(@[]).len == 0 and
          header.withdrawalsRoot.get(EMPTY_ROOT_HASH) != EMPTY_ROOT_HASH):
        raise prunedHistory()

      RlpBuf.encode(blk)

    # https://ethereum.github.io/execution-apis/api/methods/debug_getRawHeader
    proc debug_getRawHeader(blockTag: BlockTag): seq[byte] {.raises: [RpcResponseError, RlpError].} =
      ## Returns an RLP-encoded header.
      let header = chain.headerFromTag(blockTag).valueOr:
        raise invalidParams(error)
      RlpBuf.encode(header, seq[byte])

    # https://ethereum.github.io/execution-apis/api/methods/debug_getRawReceipts
    proc debug_getRawReceipts(blockTag: BlockTag): seq[seq[byte]] {.raises: [RpcResponseError, ValueError].} =
      ## Returns an array of EIP-2718 binary-encoded receipts.
      let header = chain.headerFromTag(blockTag).valueOr:
        raise invalidParams(error)
      var res: seq[seq[byte]]
      for receipt in chain.receiptsOrPruned(header):
        res.add RlpBuf.encode(receipt.to(Receipt))

      res

    # https://ethereum.github.io/execution-apis/api/methods/debug_getRawTransaction
    # we take a string input instead of a hex as in that manner we can preverse the raw json input
    # which later allows us to check for the existence of 0x,which the spec expects in a valid input
    proc debug_getRawTransaction(txHashHex: string): seq[byte] {.raises: [RpcResponseError, ValueError, RlpError].} =
      ## Returns an EIP-2718 binary-encoded transaction.
      # TODO: remove manual validation when upstream parsing decoding reports strict
      # hex input failures .
      if not txHashHex.startsWith("0x"):
        raise invalidParams("invalid argument 0: hex string without 0x prefix")

      let txHash =
        try:
          Hash32.fromHex(txHashHex)
        except ValueError as exc:
          raise invalidParams("invalid argument 0: " & exc.msg)

      let res = txPool.getItem(txHash)
      if res.isOk:
        return RlpBuf.encode(res.get().tx)

      let
        (blockHash, txId) = chain.txDetailsByTxHash(txHash).valueOr:
          raise newException(ValueError, "Transaction not found")
        blk = chain.blockByHash(blockHash).valueOr:
          raise newException(ValueError, "Block not found")

      if blk.transactions.len <= int(txId):
        raise newException(ValueError, "Transaction not found")

      RlpBuf.encode(blk.transactions[txId])

    proc debug_getRawBlockAccessList(quantityTag: BlockTag): seq[byte] {.raises: [RpcResponseError].} =
      ## Returns an RLP-encoded block access list by block number, tag or block hash.
      let header = chain.headerFromTag(quantityTag).valueOr:
        raise resourceNotFound()

      if not com.isAmsterdamOrLater(header.timestamp):
        raise resourceNotFound()

      let bal = chain.getBlockAccessList(header.computeBlockHash()).valueOr:
        if header.number <= chain.resolvedFinNumber:
          raise prunedHistory()
        else:
          raise resourceNotFound()

      RlpBuf.encode(bal)

    # Execution Witness endpoints - not specified in the Execution API

    proc debug_executionWitness(quantityTag: BlockTag): ExecutionWitnessWithKeys {.raises: [ValueError].} =
      ## Returns an execution witness for the given block number.
      let header = chain.headerFromTag(quantityTag).valueOr:
        raise newException(ValueError, "Header not found")

      chain.getExecutionWitness(header.computeBlockHash()).valueOr:
        raise newException(ValueError, error)

    proc debug_executionWitnessByBlockHash(blockHash: Hash32): ExecutionWitnessWithKeys {.raises: [ValueError].} =
      ## Returns an execution witness for the given block hash.
      chain.getExecutionWitness(blockHash).valueOr:
        raise newException(ValueError, error)

    # Custom debug endpoints - not specified in the Execution API

    proc debug_txPoolDump(): JsonNode {.raises: [KeyError].} =
      ## Returns a dump of the transaction pool state including per-sender
      ## transaction details sorted by effective tip.
      let
        poolBaseFee = txPool.baseFee
        now = getTime().utc.toTime

      var senders = newJObject()

      for item in txPool.allItems:
        let
          senderHex = $item.sender
          tip = item.tx.effectiveGasTip(Opt.some(poolBaseFee.u256))
          age = now - item.time
          accountNonce = txPool.getNonce(item.sender)

        var txNode = newJObject()
        txNode["hash"] = newJString($item.id)
        txNode["nonce"] = %item.nonce
        txNode["accountNonce"] = %accountNonce
        txNode["type"] = newJString($item.tx.txType)
        txNode["gasLimit"] = %item.tx.gasLimit
        txNode["maxFeePerGas"] = newJString($item.tx.maxFeePerGasNorm)
        txNode["maxPriorityFeePerGas"] = newJString($item.tx.maxPriorityFeePerGasNorm)
        txNode["effectiveTip"] = newJString($tip)
        txNode["value"] = newJString($item.tx.value)
        txNode["age"] = newJString($age)

        let wv = item.wrapperVersion
        if wv.isSome:
          txNode["wrapperVersion"] = newJString($wv.get)
          txNode["numBlobs"] = newJInt(item.tx.versionedHashes.len.int64)
          txNode["maxFeePerBlobGas"] = newJString($item.tx.maxFeePerBlobGas)

        if not senders.hasKey(senderHex):
          senders[senderHex] = newJArray()
        senders[senderHex].add(txNode)

      var res = newJObject()
      res["totalTxs"] = newJInt(txPool.len.int64)
      res["senderCount"] = newJInt(txPool.senderCount.int64)
      res["baseFee"] = %poolBaseFee
      res["senders"] = senders
      res

    proc debug_buildTestBlock(): TestBlockSummary {.raises: [ValueError].} =
      ## Assembles a block from the current transaction pool using the
      ## production block-building path (TxPoolRef.assembleBlock).
      ## Returns the number of transactions and blobs that were packed.
      let latestHeadHash = chain.latest.hash
      let bundle = txPool.assembleBlock(parentHash = latestHeadHash).valueOr:
        raise newException(ValueError, error)
      let blobCount =
        if bundle.blobsBundle.isNil: 0
        else: bundle.blobsBundle.blobs.len
      TestBlockSummary(
        txCount: bundle.blk.transactions.len,
        blobCount: blobCount,
      )
