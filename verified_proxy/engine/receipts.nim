# nimbus_verified_proxy
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed and distributed under either of
#   * MIT license (license terms in the root directory or at https://opensource.org/licenses/MIT).
#   * Apache v2 license (license terms in the root directory or at https://www.apache.org/licenses/LICENSE-2.0).
# at your option. This file may not be copied, modified, or distributed except according to those terms.

{.push raises: [], gcsafe.}

import
  std/sequtils,
  results,
  chronicles,
  eth/common/eth_types_rlp,
  eth/trie/[ordered_trie, trie_defs],
  json_rpc/[rpcserver, rpcclient],
  web3/[eth_api_types, eth_api],
  ../../execution_chain/beacon/web3_eth_conv,
  ../../execution_chain/rpc/filters,
  ../../execution_chain/utils/utils,
  ./types,
  ./blocks

logScope:
  topics = "vp_engine"

template toLog(lg: LogObject): Log =
  Log(address: lg.address, topics: lg.topics, data: lg.data)

func toLogs(logs: openArray[LogObject]): seq[Log] =
  logs.mapIt(it.toLog)

func toReceipt(rec: ReceiptObject): Receipt =
  let isHash = not rec.status.isSome()

  let status = rec.status.isSome() and rec.status.get() == 1.Quantity
  return Receipt(
    hash: rec.transactionHash,
    isHash: isHash,
    status: status,
    cumulativeGasUsed: rec.cumulativeGasUsed.GasInt,
    logs: toLogs(rec.logs),
    logsBloom: rec.logsBloom,
    receiptType: rec.`type`.get(0.Web3Quantity).ReceiptType,
  )

func toReceipts(recs: openArray[ReceiptObject]): seq[Receipt] =
  recs.mapIt(it.toReceipt)

proc getReceipts(
    engine: RpcVerificationEngine, header: Header, blockTag: types.BlockTag
): Future[EngineResult[seq[ReceiptObject]]] {.async: (raises: [CancelledError]).} =
  let
    (backend, backendIdx) = ?(engine.executionBackendFor(GetBlockReceipts))
    rxs = ?((await backend.eth_getBlockReceipts(blockTag)).tagBackend(backendIdx))

  if rxs.isSome():
    if calcReceiptsRoot(toReceipts(rxs.get())) != header.receiptsRoot:
      return err(
        (
          VerificationError,
          "downloaded receipts do not evaluate to the receipts root of the block",
          backendIdx,
        )
      )
  else:
    return err((BackendFetchError, "error downloading the receipts", backendIdx))

  return ok(rxs.get())

proc getReceipts*(
    engine: RpcVerificationEngine, blockTag: types.BlockTag
): Future[EngineResult[seq[ReceiptObject]]] {.async: (raises: [CancelledError]).} =
  let
    header = ?(await engine.getVerifiedHeader(blockTag))
    # all other tags are automatically resolved while getting the header
    numberTag = types.BlockTag(
      kind: BlockIdentifierKind.bidNumber, number: Quantity(header.number)
    )

  await engine.getReceipts(header, numberTag)

proc getReceipts*(
    engine: RpcVerificationEngine, blockHash: Hash32
): Future[EngineResult[seq[ReceiptObject]]] {.async: (raises: [CancelledError]).} =
  let
    header =
      ?(await engine.getVerifiedHeader(types.BlockTag(kind: bidHash, hash: blockHash)))
    numberTag = types.BlockTag(
      kind: BlockIdentifierKind.bidNumber, number: Quantity(header.number)
    )

  await engine.getReceipts(header, numberTag)

proc resolveFilterTags*(
    engine: RpcVerificationEngine, filter: FilterOptions
): Future[EngineResult[FilterOptions]] {.async: (raises: [CancelledError]).} =
  if filter.blockHash.isSome():
    return ok(filter)
  let
    fromBlock = filter.fromBlock.get(types.BlockTag(kind: bidAlias, alias: "latest"))
    toBlock = filter.toBlock.get(types.BlockTag(kind: bidAlias, alias: "latest"))

  if fromBlock.kind == bidHash or toBlock.kind == bidHash:
    # untagged(-1) so the relevant backend can be tagged
    return err(
      (
        InvalidDataError, "a log filter range cannot be bounded by a block hash",
        UNTAGGED,
      )
    )

  let
    # both ends of the range resolve against the same anchors
    anchors = ?engine.snapshotAnchors()
    fromHeader = ?(await engine.getVerifiedHeader(fromBlock, Opt.some(anchors)))
    toHeader = ?(await engine.getVerifiedHeader(toBlock, Opt.some(anchors)))
    fromBlockNumberTag =
      types.BlockTag(kind: bidNumber, number: Quantity(fromHeader.number))
    toBlockNumberTag =
      types.BlockTag(kind: bidNumber, number: Quantity(toHeader.number))

  return ok(
    FilterOptions(
      fromBlock: Opt.some(fromBlockNumberTag),
      toBlock: Opt.some(toBlockNumberTag),
      address: filter.address,
      topics: filter.topics,
      blockHash: filter.blockHash,
    )
  )

proc verifyLogs*(
    engine: RpcVerificationEngine, filter: FilterOptions, logObjs: seq[LogObject]
): Future[EngineResult[void]] {.async: (raises: [CancelledError]).} =
  # store block hashes contains the logs so that we can batch receipt requests
  var
    prevBlockHash: Hash32
    rxs: seq[ReceiptObject]

  for lg in logObjs:
    # none only for pending logs before block is built
    if lg.blockHash.isSome() and lg.transactionIndex.isSome() and lg.logIndex.isSome():
      # exploit sequentiality of logs 
      if prevBlockHash != lg.blockHash.get():
        # TODO: a cache will solve downloading the same block receipts for multiple logs
        rxs = ?(await engine.getReceipts(lg.blockHash.get()))
        prevBlockHash = lg.blockHash.get()
      let
        txIdx = distinctBase(lg.transactionIndex.get())
        logIdx =
          distinctBase(lg.logIndex.get()) -
          distinctBase(rxs[txIdx].logs[0].logIndex.get())
        rxLog = rxs[txIdx].logs[logIdx]

      var inFilterRange: bool
      if filter.blockHash.isSome():
        inFilterRange = lg.blockHash.get() == filter.blockHash.get()
      else:
        let number = lg.blockNumber.valueOr:
          return
            err((VerificationError, "a returned log has no block number", UNTAGGED))

        inFilterRange =
          number >= filter.fromBlock.get().number and
          number <= filter.toBlock.get().number

      if rxLog.address != lg.address or rxLog.data != lg.data or
          rxLog.topics != lg.topics or not inFilterRange or
          (not match(toLog(lg), filter.address, filter.topics)):
        # untagged(-1) so that the relevant backend can be tagged
        return err((VerificationError, "one of the returned logs is invalid", UNTAGGED))

  ok()

proc getLogs*(
    engine: RpcVerificationEngine, filter: FilterOptions
): Future[EngineResult[seq[LogObject]]] {.async: (raises: [CancelledError]).} =
  let
    resolvedFilter = ?(await engine.resolveFilterTags(filter))
    (backend, backendIdx) = ?(engine.executionBackendFor(GetLogs))
    logObjs = ?((await backend.eth_getLogs(resolvedFilter)).tagBackend(backendIdx))

  ?((await engine.verifyLogs(resolvedFilter, logObjs)).tagBackend(backendIdx))

  return ok(logObjs)
