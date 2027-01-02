# Nimbus
# Copyright (c) 2018-2027 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

{.push raises: [].}

import
  pkg/[chronicles, chronos],
  ../../../core/[chain, tx_pool, pooled_txs_rlp],
  ../../../networking/p2p,
  ./[eth_broadcast, eth_types]

logScope:
  topics = "eth-wire"

const
  MAX_RECEIPTS_SERVE  = 1024
  MAX_HEADERS_SERVE   = 1024
  MAX_BODIES_SERVE    = 256
  # https://github.com/ethereum/devp2p/blob/master/caps/eth.md#getpooledtransactions-0x09
  MAX_TXS_SERVE*      = 256
  MAX_BALS_SERVE      = 256

# ------------------------------------------------------------------------------
# Public constructor/destructor
# ------------------------------------------------------------------------------

proc new*(_: type EthWireRef,
          txPool: TxPoolRef,
          node: EthereumNode): EthWireRef =
  let wire = EthWireRef(
    chain : txPool.chain,
    txPool: txPool,
    node  : node,
    quota : setupTokenBucket(),
    rejectedTxs: LruCache[Hash32, Moment].init(MAX_REJECTED_TXS),
    seenTransactions: LruCache[Hash32, SeenObject].init(MAX_SEEN_TRANSACTIONS),
    peerQuotas: LruCache[NodeId, PeerGossipQuota].init(MAX_PEER_QUOTAS),
    importBudget: setupImportBudget(),
    pendingTxGossip: newAsyncQueue[Hash32](maxsize = PENDING_TX_GOSSIP_MAX),
  )
  wire.tickerHeartbeat = tickerLoop(wire)
  wire.txGossipHeartbeat = txGossipLoop(wire)
  wire.gossipEnabled = not syncerRunning(wire)
  txPool.onAddedTx = proc(item: TxItemRef) {.gcsafe, raises: [].} =
    wire.queueTransactionGossip(item.id)
  wire

# ------------------------------------------------------------------------------
# Public functions: eth wire protocol handlers
# ------------------------------------------------------------------------------

proc getStatus69*(ctx: EthWireRef): Eth69State =
  let
    com = ctx.chain.com
    bestBlock = ctx.chain.latestHeader
    forkId = com.forkId(bestBlock.number, bestBlock.timestamp)

  Eth69State(
    genesisHash: com.genesisHash,
    forkId: forkId,
    earliest: 0,
    latest: bestBlock.number,
    latestHash: ctx.chain.latestHash,
  )

proc getStoredReceipts*(ctx: EthWireRef,
                  hashes: openArray[Hash32]):
                    seq[seq[StoredReceipt]] =
  var
    list: seq[seq[StoredReceipt]]
    totalBytes = 0

  for blockHash in hashes:
    var receiptList = ctx.chain.receiptsByBlockHash(blockHash).valueOr:
      # Served by position: a skipped block would shift the following ones
      break

    totalBytes += RlpBuf.len(receiptList)
    list.add(move(receiptList))

    if list.len >= MAX_RECEIPTS_SERVE or
       totalBytes > SOFT_RESPONSE_LIMIT:
      break

  move(list)

proc getStoredReceipts70*(ctx: EthWireRef, req: StoredReceipts70Request):
                    StoredReceipts70Packet =
  ## eth/70+ GetReceipts: `firstBlockReceiptIndex` is the index of the first
  ## receipt to serve from the FIRST requested block - the continuation
  ## cursor for a receipt list that did not fit into an earlier response.
  ## Receipt lists are cut per receipt at the soft response limit; a cut
  ## mid-block sets `lastBlockIncomplete` so the requester can resume from
  ## the number of receipts it has received for that block.
  var
    list: seq[seq[StoredReceipt]]
    totalBytes = 0

  for i, blockHash in req.blockHashes:
    if list.len >= MAX_RECEIPTS_SERVE or totalBytes > SOFT_RESPONSE_LIMIT:
      break

    let receiptList = ctx.chain.receiptsByBlockHash(blockHash).valueOr:
      # Unknown block: stop serving. Skipping would misalign the positional
      # correspondence between requested hashes and served receipt lists
      # that the requester relies on to resume.
      break

    let firstIndex =
      if i == 0: min(req.firstBlockReceiptIndex, uint64(receiptList.len))
      else: 0'u64

    var
      served: seq[StoredReceipt]
      truncated = false
    for j in firstIndex ..< uint64(receiptList.len):
      let size = RlpBuf.len(receiptList[j.int])
      if totalBytes + size > SOFT_RESPONSE_LIMIT:
        truncated = true
        break
      served.add receiptList[j.int]
      totalBytes += size

    if truncated:
      # If not even one receipt fits, leave the block out entirely: the
      # response so far ends on a complete block list and the requester
      # retries this block from where it left off.
      if served.len > 0:
        list.add move(served)
        result.lastBlockIncomplete = true
      break

    # May be an empty list when the continuation cursor already covers the
    # whole first block; the requester counts on the positional entry.
    list.add move(served)

  result.receipts = move(list)

proc getPooledTransactions*(ctx: EthWireRef,
                     hashes: openArray[Hash32]):
                       seq[PooledTransaction] =

  let txPool = ctx.txPool
  var
    list: seq[PooledTransaction]
    totalBytes = 0

  for i, txHash in hashes:
    # Unknown hashes are skipped, so the served count does not limit them
    if i >= MAX_TXS_SERVE:
      break

    # Peers request a frame transaction by its payload hash (EIP-8141).
    let item = txPool.getItemByWireHash(txHash).valueOr:
      trace "handlers.getPooledTxs: tx not found", txHash
      continue

    totalBytes += RlpBuf.len(item.pooledTx)
    list.add item.pooledTx

    if list.len >= MAX_TXS_SERVE or
       totalBytes > SOFT_RESPONSE_LIMIT:
      break

  move(list)

proc getBlockBodies*(ctx: EthWireRef,
                     hashes: openArray[Hash32]):
                        seq[BlockBody] =
  var
    list: seq[BlockBody]
    totalBytes = 0

  template body(blk: Block): BlockBody =
    BlockBody(
      transactions: blk.transactions,
      uncles: blk.uncles,
      withdrawals: blk.withdrawals
    )

  for blockHash in hashes:
    let blk = ctx.chain.blockByHash(blockHash).valueOr:
      trace "handlers.getBlockBodies: blockBody not found", blockHash
      # Served by position: a skipped block would shift the following ones
      break

    # EIP-4444 limit
    if ctx.chain.isHistoryExpiryActive:
      if blk.header.number > ctx.chain.portal.limit:
        trace "handlers.getBlockBodies: blockBody older than expiry limit", blockHash
        break

    totalBytes += RlpBuf.len(blk.body)
    list.add blk.body

    if list.len >= MAX_BODIES_SERVE or
       totalBytes > SOFT_RESPONSE_LIMIT:
      break

  move(list)

proc getBlockHeaders*(ctx: EthWireRef,
                      req: BlockHeadersRequest):
                        seq[Header] =
  if req.maxResults == 0:
    # return empty list too if maxResult == 0
    return

  let
    chain = ctx.chain

  var
    list = newSeqOfCap[Header](min(req.maxResults, MAX_HEADERS_SERVE))
    header = chain.blockHeader(req.startBlock).valueOr:
      return move(list)
    totalBytes = 0

  # EIP-4444 limit
  if chain.isHistoryExpiryActive:
    if req.reverse:
      if header.number > chain.portal.limit:
        return move(list)
    else:
      if header.number + req.maxResults > chain.portal.limit:
        return move(list)

  totalBytes += RlpBuf.len(header)
  list.add header

  while uint64(list.len) < req.maxResults:
    if not req.reverse:
      header = chain.headerByNumber(header.number + 1 + req.skip).valueOr:
        break
    else:
      header = chain.headerByNumber(header.number - 1 - req.skip).valueOr:
        break

    totalBytes += RlpBuf.len(header)
    list.add header

    if list.len >= MAX_HEADERS_SERVE or
       totalBytes > SOFT_RESPONSE_LIMIT:
      break

  move(list)

proc getBlockAccessLists*(
    chain: ForkedChainRef;
    blockHashes: openArray[Hash32];
    softLimit: int;
      ): BlockAccessListsPacket =
  ## Shared by `eth/71` and `snap/2`, which specify the same response
  let nHashes = min(blockHashes.len, MAX_BALS_SERVE)
  if nHashes == 0:
    return BlockAccessListsPacket()

  var balValues = newSeq[Opt[seq[byte]]](nHashes)
  chain.latestTxFrame.getBlockAccessLists(
      blockHashes.toOpenArray(0, nHashes - 1), balValues).isOkOr:
    trace "handlers.getBlockAccessLists: get block access lists failed", error = ($error)

  var
    totalBytes = 0
    i = 0
    res = BlockAccessListsPacket(
      accessLists: newSeqOfCap[RawBlockAccessList](balValues.len())
    )

  while totalBytes <= softLimit and i <= balValues.high:
    if balValues[i].isSome():
      let bal = balValues[i].get()
      res.accessLists.add RawBlockAccessList(bal)
      assert bal.len() > 0 # The empty list is encoded as 0xC0 (a single byte)
      totalBytes += bal.len()
    else:
      res.accessLists.add RawBlockAccessList(@[0x80'u8])
      inc totalBytes # 0x80 is a single byte

    inc i

  res

proc getBlockAccessLists*(
    ctx: EthWireRef, req: BlockAccessListsRequest): BlockAccessListsPacket =
  ctx.chain.getBlockAccessLists(req.blockHashes, SOFT_RESPONSE_LIMIT)

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
