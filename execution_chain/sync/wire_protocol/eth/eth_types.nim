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
  std/[tables, times],
  pkg/[chronos, chronos/ratelimit, eth/common/eth_types_rlp, minilru],
  ../../../core/[chain, tx_pool, pooled_txs],
  ../../../networking/p2p_types

export minilru, ratelimit, eth_types_rlp

type
  # https://github.com/ethereum/devp2p/blob/b0c213de97978053a0f62c3ea4d23c0a3d8784bc/caps/eth.md#status-0x00
  Status69Packet* = object
    version*: uint64
    networkId*: NetworkId
    genesisHash*: Hash32
    forkId*: ForkId
    earliest*: uint64 # earliest available full block
    latest*: uint64 # latest available full block
    latestHash*: Hash32 # hash of latest available full block

  BlockHeadersPacket* = object
    headers*: seq[Header]

  BlockBodiesPacket* = object
    bodies*: seq[BlockBody]

  PooledTransactionsPacket* = object
    transactions*: seq[PooledTransaction]

  ReceiptsPacket* = object
    receipts*: seq[seq[Receipt]]

  NewBlockHashesPacket* = object
    hashes*: seq[NewBlockHashesAnnounce]

  NewBlockPacket* = object
    blk*: EthBlock
    totalDifficulty*: DifficultyInt

  TransactionsPacket* = ref object
    transactions*: seq[Transaction]

  NewPooledTransactionHashesPacket* = ref object
    txTypes*: seq[byte]
    txSizes*: seq[uint64]
    txHashes*: seq[Hash32]

  NewBlockHashesAnnounce* = object
    hash*: Hash32
    number*: base.BlockNumber

  Eth69State* = object
    genesisHash*: Hash32
    forkId*: ForkId
    earliest*: uint64
    latest*: uint64
    latestHash*: Hash32

  EthPeerState* = ref object of RootRef
    initialized*: bool

  Eth69PeerState* = ref object of EthPeerState
    earliest*: uint64
    latest*: uint64
    latestHash*: Hash32

  BlockHeadersRequest* = object
    startBlock*: BlockHashOrNumber
    maxResults*, skip*: uint
    reverse*: bool

  BlockBodiesRequest* = object
    blockHashes*: seq[Hash32]

  PooledTransactionsRequest* = object
    txHashes*: seq[Hash32]

  ReceiptsRequest* = object
    blockHashes*: seq[Hash32]

  StoredReceiptsPacket* = object
    receipts*: seq[seq[StoredReceipt]]

  StoredReceipts70Request* = object
    firstBlockReceiptIndex*: uint64
    blockHashes*: seq[Hash32]

  StoredReceipts70Packet* = object
    lastBlockIncomplete*: bool
    receipts*: seq[seq[StoredReceipt]]

  BlockRangeUpdatePacket* = object
    earliest*: uint64
    latest*: uint64
    latestHash*: Hash32

  BlockAccessListsRequest* = object
    blockHashes*: seq[Hash32]

  # A raw RLP-encoded block access list for a single block. Used instead of
  # BlockAccessList to allow encoding unavailable entries as the RLP empty
  # string (0x80) rather than the empty list (0xC0). Available entries are
  # stored as their RLP-encoded bytes and unavailable entries are @[0x80'u8].
  RawBlockAccessList* = distinct seq[byte]

  BlockAccessListsPacket* = object
    accessLists*: seq[RawBlockAccessList]

  SeenObject* = ref object
    firstSeen*: Time
      ## Not refreshed when seen again, so an entry expires at a fixed time.
    peers*: seq[NodeId]
      ## Announcers of this hash, at most `MAX_SEEN_PEERS`, so a linear scan
      ## beats hashing. It is deliberately not a `HashSet`: there is one of
      ## these per tracked hash, and an `initHashSet[NodeId]()` allocates 128
      ## slots of 40 bytes to hold a single 32-byte id - 5KiB per announced
      ## transaction.

  PeerFetchRef* = ref object
    ## Pooled transactions fetch of one peer, one request at a time.
    pending*: NewPooledTransactionHashesPacket
      ## Announced hashes not requested yet
    loop*: Future[void].Raising([CancelledError])

  PeerGossipQuota* = object
    ## Rate limits of the tx gossip a peer sends.
    txs*: TokenBucket
      ## Transactions pushed in Transactions messages
    hashes*: TokenBucket
      ## Hashes announced in NewPooledTransactionHashes messages
    importTime*: TokenBucket
      ## Microseconds of addTx for the transactions it pushed or served

  EthWireRef* = ref object of RootRef
    chain* : ForkedChainRef
    txPool*: TxPoolRef
    node*  : EthereumNode
    quota* : TokenBucket
    seenTransactions*: LruCache[Hash32, SeenObject]
      ## By wire hash (`computeWireHash`): the payload hash of a frame
      ## transaction, the transaction hash of any other.
      ## Entries are only read with `peek`, so the first one to be evicted is
      ## the oldest.
    tickerHeartbeat*: Future[void].Raising([CancelledError])
    gossipEnabled*: bool
    cleanupTimer*: Future[void].Raising([CancelledError])
    brUpdateTimer*: Future[void].Raising([CancelledError])
    pendingTxGossip*: AsyncQueue[Hash32]
      ## Transaction hashes of pooled transactions to gossip
    txGossipHeartbeat*: Future[void].Raising([CancelledError])
    pendingAnnounced*: Table[NodeId, int]
      ## Announced hashes per peer waiting for or in a pooled transactions fetch
    peerFetches*: Table[NodeId, PeerFetchRef]
      ## Running pooled transactions fetches per peer
    newPeerAnnounces*: Table[NodeId, Future[void].Raising([CancelledError])]
      ## Running announcements of our pooled transactions to new peers
    rejectedTxs*: LruCache[Hash32, Moment]
      ## Recently rejected received transactions by wire hash, and when
    peerQuotas*: LruCache[NodeId, PeerGossipQuota]
      ## Rate limits of the transactions and announced hashes peers send
    importBudget*: TokenBucket
      ## Microseconds of addTx for transactions received from peers

proc append*(w: var RlpBufWriter, x: RawBlockAccessList) =
  w.appendRawBytes(distinctBase(x))

proc read*(rlp: var Rlp, T: type RawBlockAccessList): T {.raises: [RlpError].} =
  let rawBytes = @(rlp.rawData)
  rlp.skipElem()
  RawBlockAccessList(rawBytes)

template isRlpObject*(_: type[BlockHeadersRequest]): bool =
  true
