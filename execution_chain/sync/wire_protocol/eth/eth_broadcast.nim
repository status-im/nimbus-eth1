# nimbus-execution-client
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

## Tx gossip: receiving, fetching and relaying transactions.
##
## - Each peer's work stays with that peer. Received transactions are
##   imported in the handler of the sending peer, and announced ones are
##   fetched per peer, one request at a time. A peer that sends faster than
##   the node keeps up only delays its own messages; no shared queue fills
##   up and drops traffic of other peers.
## - Most transactions arrive from many peers, and many are rejected by the
##   pool. Ones in the pool or rejected recently are skipped before any
##   import or fetch.
## - Per-peer rate limits bound what one peer can make the node do. A peer
##   over its limit is delayed, not disconnected.
## - `addTx` is the costly step of importing a transaction and runs on the
##   event loop. Its cost differs by orders of magnitude between
##   transactions, so its measured time, for accepted and rejected
##   transactions alike, is charged twice: to the peer that sent the
##   transaction, which keeps one peer to a small share, and to a budget
##   shared by all peers: on average at most a quarter of the loop, with a
##   burst that absorbs single slow calls.
##   Decoding and filtering a message are not charged; the message caps and
##   the per-peer rate limits bound them.
## - Item counts of messages are checked before decoding and every tx gossip
##   table is bounded, so their memory does not grow with what peers send.
## - The seen table records which peers have a transaction, so it is not sent
##   back to them. Entries expire a fixed time after first seen.
##
## The limits were sized with mainnet metrics so that honest traffic stays
## well below them.

import
  std/[tables, sets, times, random, math, sequtils],
  pkg/[chronos, chronicles, metrics, results],
  pkg/chronos/ratelimit,
  pkg/eth/common/[hashes, times],
  ../../../core/chain/forked_chain,
  ../../../core/pooled_txs_rlp,
  ../../../core/tx_pool,
  ../../../networking/p2p,
  ./[eth_requester, eth_types]

logScope:
  topics = "tx-broadcast"

const
  countBuckets = [1.0, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096]

declareHistogram nec_txgossip_txs_per_message,
  "Transactions per received Transactions (0x02) or PooledTransactions " &
  "(0x0a) message",
  labels = ["message"], buckets = countBuckets
declareHistogram nec_txgossip_hashes_per_announcement,
  "Hashes per received NewPooledTransactionHashes (0x08) message",
  buckets = countBuckets
declareGauge nec_txgossip_pending_announced_hashes,
  "Announced hashes waiting for or in a pooled transactions fetch"
declareGauge nec_txgossip_seen_transactions,
  "Entries in the seen transactions table"
declareCounter nec_txgossip_dropped,
  "Tx gossip items dropped", labels = ["reason"]
declareHistogram nec_txgossip_add_tx_seconds,
  "Time spent in txPool.addTx for transactions received from peers",
  labels = ["result"],
  buckets = [0.00001, 0.00005, 0.0001, 0.0005, 0.001, 0.005, 0.01, 0.05, 0.1,
             0.5, 1.0]
declareCounter nec_txgossip_quota_waits,
  "Waits for a tx gossip rate limit or quota", labels = ["operation"]
declareCounter nec_txgossip_quota_wait_seconds,
  "Time spent waiting for a tx gossip rate limit or quota",
  labels = ["operation"]
declareCounter nec_txgossip_add_tx_rejected,
  "Transactions received from peers that txPool.addTx rejected",
  labels = ["error"]
declareCounter nec_txgossip_known_txs_skipped,
  "Received or announced transactions skipped as already in the pool or " &
  "recently rejected", labels = ["reason"]
declareHistogram nec_txgossip_fetch_seconds,
  "Time a pooled transactions fetch of the announcements of a peer ran",
  buckets = [0.001, 0.01, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0]
declareHistogram nec_txgossip_seen_peers_at_broadcast,
  "Peers recorded as having a transaction when it is broadcast. Peers " &
  "missing from a full list may get the transaction back",
  buckets = [1.0, 2.0, 4.0, 8.0, 16.0, 32.0]

const
  maxOperationQuota = 1000000
  fullReplenishTime = chronos.seconds(5)
  POOLED_STORAGE_TIME_LIMIT = initDuration(minutes = 20)
  cleanupTicker = chronos.minutes(5)
  # https://github.com/ethereum/devp2p/blob/b0c213de97978053a0f62c3ea4d23c0a3d8784bc/caps/eth.md#blockrangeupdate-0x11
  blockRangeUpdateTicker = chronos.minutes(2)
  SOFT_RESPONSE_LIMIT* = 2 * 1024 * 1024
  # https://github.com/ethereum/devp2p/blob/master/caps/eth.md#newpooledtransactionhashes-0x08
  MAX_TX_HASH_ANNOUNCE* = 4096
  MAX_TXS_BROADCAST* = 4096
    ## Transactions (0x02) messages with more transactions are rejected. The
    ## spec sets no limit, this client sends at most `maxTxsPerFlush`.
  MAX_POOLED_TXS_REQUEST* = 256
    ## Hashes per GetPooledTransactions request, so also the most
    ## transactions a PooledTransactions response may hold.
  PENDING_TX_GOSSIP_MAX* = 2048
  txGossipDebounce = chronos.milliseconds(250)
  maxTxsPerFlush* = 256
  MAX_PENDING_ANNOUNCED_PER_PEER* = 4096
    ## Announced hashes of one peer that may wait for or be in a fetch.
    ## Further announced hashes are ignored until the pending ones resolve.
  MAX_REJECTED_TXS* = 65536
    ## Recently rejected transactions that are remembered.
  REJECTED_TX_TTL = chronos.minutes(5)
    ## How long a rejected transaction is not imported or fetched again.
  MAX_SEEN_TRANSACTIONS* = 131072
    ## Entries of `seenTransactions`, the oldest are evicted beyond.
  MAX_SEEN_PEERS* = 32
    ## Peers recorded per `seenTransactions` entry.
  PEER_TXS_BURST = 4096
    ## Transactions a peer may push at once, a full Transactions message.
  PEER_TXS_FILL = chronos.milliseconds(40960)
    ## Time to refill `PEER_TXS_BURST`, so 100 transactions per second.
  PEER_HASHES_BURST = 8192
    ## Hashes a peer may announce at once, two full announcements.
  PEER_HASHES_FILL = chronos.milliseconds(8192)
    ## Time to refill `PEER_HASHES_BURST`, so 1000 hashes per second.
  MAX_PEER_QUOTAS* = 1024
    ## Peers whose rate limits are kept.
  IMPORT_TIME_BURST_US = 2_000_000
    ## Microseconds of addTx for transactions received from peers at once.
  IMPORT_TIME_FILL = chronos.seconds(8)
    ## Time to refill `IMPORT_TIME_BURST_US`, so 250 ms per second.
  PEER_IMPORT_TIME_BURST_US = 1_500_000
    ## Microseconds of addTx for transactions of one peer at once.
  PEER_IMPORT_TIME_FILL = chronos.seconds(100)
    ## Time to refill `PEER_IMPORT_TIME_BURST_US`, so 15 ms per second.

func toSeconds(d: chronos.Duration): float64 =
  d.nanoseconds.float64 / 1_000_000_000.0

template awaitBucket(
    bucketParam: TokenBucket, costParam: int, operationParam: string
) =
  let
    bucket = bucketParam
    cost = costParam
    operation = operationParam
  if not bucket.tryConsume(cost):
    debug "Awaiting tx gossip rate limit", cost, operation
    nec_txgossip_quota_waits.inc(labelValues = [operation])
    let start = Moment.now()
    await bucket.consume(cost)
    nec_txgossip_quota_wait_seconds.inc(
      (Moment.now() - start).toSeconds(), labelValues = [operation])

template awaitQuota(wire: EthWireRef, cost: float, protocolId: string) =
  awaitBucket(wire.quota, int(cost), protocolId)

func allowedOpsPerSecondCost(n: int): float =
  const replenishRate = (maxOperationQuota / fullReplenishTime.nanoseconds.float)
  (replenishRate * 1000000000'f / n.float)

const
  hashLookupCost = allowedOpsPerSecondCost(200_000)
  blockRangeUpdateCost = allowedOpsPerSecondCost(20)
  txGossipCost = allowedOpsPerSecondCost(200)

iterator peers69OrLater(wire: EthWireRef, random: bool = false): Peer =
  var peers = newSeqOfCap[Peer](wire.node.numPeers)
  for peer in wire.node.peers(eth71):
    if peer.isNil:
      continue
    peers.add peer
  for peer in wire.node.peers(eth70):
    if peer.isNil:
      continue
    peers.add peer
  for peer in wire.node.peers(eth69):
    if peer.isNil:
      continue
    peers.add peer
  if random:
    shuffle(peers)
  for peer in peers:
    if peer.connectionState != ConnectionState.Connected:
      continue
    yield peer

func addSeenPeer(peers: var seq[NodeId], peerId: NodeId) =
  ## Register `peerId` as an announcer, keeping the list duplicate free.
  if peers.len < MAX_SEEN_PEERS and peerId notin peers:
    peers.add peerId

func delSeenPeer(peers: var seq[NodeId], peerId: NodeId) =
  let i = peers.find(peerId)
  if 0 <= i:
    peers.del(i) # order is irrelevant here, so the O(1) swap-remove is fine

proc markSeen(wire: EthWireRef, txHash: Hash32, peerId: NodeId) =
  let seen = wire.seenTransactions.peek(txHash)
  if seen.isSome():
    seen[].peers.addSeenPeer(peerId)
  else:
    wire.seenTransactions.put(txHash,
      SeenObject(firstSeen: getTime(), peers: @[peerId]))

proc updateSeenMetric(wire: EthWireRef) =
  nec_txgossip_seen_transactions.set(wire.seenTransactions.len.int64)

proc updatePendingAnnounced(wire: EthWireRef, peerId: NodeId, delta: int) =
  let
    old = wire.pendingAnnounced.getOrDefault(peerId)
    n = max(old + delta, 0)
  if n == 0:
    wire.pendingAnnounced.del(peerId)
  else:
    wire.pendingAnnounced[peerId] = n
  nec_txgossip_pending_announced_hashes.inc(int64(n - old))

proc timedAddTx(
    wire: EthWireRef, tx: Transaction | PooledTransaction
): (Result[void, TxError], int) =
  ## Also returns the time spent in microseconds, at least 1.
  let
    start = Moment.now()
    res = wire.txPool.addTx(tx)
    elapsed = Moment.now() - start
  nec_txgossip_add_tx_seconds.observe(elapsed.toSeconds(),
    labelValues = [if res.isOk: "accepted" else: "rejected"])
  if res.isErr:
    nec_txgossip_add_tx_rejected.inc(labelValues = [$res.error])
  (res, max(1, int(elapsed.nanoseconds div 1000)))

proc peerQuota(wire: EthWireRef, peerId: NodeId): PeerGossipQuota =
  wire.peerQuotas.get(peerId).valueOr:
    let quota = PeerGossipQuota(
      txs: TokenBucket.new(PEER_TXS_BURST, PEER_TXS_FILL),
      hashes: TokenBucket.new(PEER_HASHES_BURST, PEER_HASHES_FILL),
      importTime: TokenBucket.new(PEER_IMPORT_TIME_BURST_US, PEER_IMPORT_TIME_FILL))
    wire.peerQuotas.put(peerId, quota)
    quota

proc rememberRejected(wire: EthWireRef, txHash: Hash32, error: TxError) =
  ## Already known transactions are in the pool, an invalid blob may come
  ## from a peer sending a wrong sidecar for a valid transaction, and a blob
  ## transaction may arrive before the one filling its nonce gap.
  case error
  of txErrorInvalidBlob, txErrorNonceGap:
    return
  of txErrorAlreadyKnown:
    # EIP-8141: unless it is a frame transaction of which the pool holds a
    # variant that carries other proofs. Peers identify the two by different
    # hashes, so this one would be fetched and dropped time and again.
    if wire.txPool.containsWireHash(txHash):
      return
  else:
    discard
  wire.rejectedTxs.put(txHash, Moment.now())

proc recentlyRejected(wire: EthWireRef, txHash: Hash32): bool =
  let rejectedAt = wire.rejectedTxs.peek(txHash).valueOr:
    return false
  if Moment.now() - rejectedAt > REJECTED_TX_TTL:
    wire.rejectedTxs.del(txHash)
    return false
  true

proc syncerRunning*(wire: EthWireRef): bool =
  # Disable transactions gossip and processing when
  # the syncer is still busy
  const
    thresholdTime = 3 * 15

  let
    nowTime = EthTime.now()
    headerTime = wire.chain.latestHeader.timestamp

  let running = (nowTime - headerTime) > thresholdTime
  if running != not wire.gossipEnabled:
    wire.gossipEnabled = not running
    notice "Transaction broadcast state changed", enabled = wire.gossipEnabled

  running

proc handleTransactionsBroadcast*(wire: EthWireRef,
                                  packet: TransactionsPacket,
                                  peer: Peer) {.async: (raises: [CancelledError]).} =
  ## Imports the transactions in the handler of the sending peer, so a peer
  ## sending faster than they are imported waits for its own messages.
  nec_txgossip_txs_per_message.observe(
    packet.transactions.len.int64, labelValues = ["transactions"])

  # Delays this peer's next message when it sends faster than its rate.
  awaitBucket(wire.peerQuota(peer.id).txs, packet.transactions.len,
    "peer transactions")

  if packet.transactions.len == 0:
    return

  trace "Received new transactions",
    number = packet.transactions.len

  # Most transactions arrive from several peers. Skip the ones the pool has
  # already or that were rejected recently. Record the sender so the
  # transaction is not sent back to it.
  let peerId = peer.id
  var
    fresh: seq[(int, Hash32)]
      ## Index into `packet.transactions` and hash of each transaction to
      ## import. Indices rather than copies of the transactions.
    inPool, rejected = 0
  for txIndex, tx in packet.transactions:
    if tx.isBlobCarrying:
      # Disallow blob transaction broadcast
      debug "Protocol Breach: Peer broadcast blob transaction",
        remote=peer.remote, clientId=peer.clientId
      await peer.disconnect(BreachOfProtocol, notifyRemote = true)
      return
    # EIP-8141: a frame transaction is tracked by its payload hash, as its
    # transaction hash is shared by variants that carry other proofs.
    let txHash = computeWireHash(tx)
    if wire.txPool.containsWireHash(txHash):
      inc inPool
      wire.markSeen(txHash, peerId)
    elif wire.recentlyRejected(txHash):
      inc rejected
    else:
      fresh.add (txIndex, txHash)

  if inPool > 0:
    nec_txgossip_known_txs_skipped.inc(inPool, labelValues = ["in_pool"])
  if rejected > 0:
    nec_txgossip_known_txs_skipped.inc(rejected, labelValues = ["rejected"])
  if fresh.len == 0:
    return

  for (txIndex, txHash) in fresh:
    # Mark the sender before addTx: the pool's onAddedTx callback fires
    # synchronously inside addTx and the sender must already be excluded
    # from the rebroadcast.
    wire.markSeen(txHash, peerId)

    let (res, usec) = wire.timedAddTx(packet.transactions[txIndex])
    awaitBucket(wire.peerQuota(peerId).importTime, usec,
      "peer import time pushed")
    awaitBucket(wire.importBudget, usec, "import time")
    res.isOkOr:
      wire.rememberRejected(txHash, error)
      await sleepAsync(ZeroDuration)
      continue

    await sleepAsync(ZeroDuration)

  wire.updateSeenMetric()

func supportsEth(peer: Peer): bool =
  peer.supports(eth71) or peer.supports(eth70) or peer.supports(eth69)

proc peerById(wire: EthWireRef, id: NodeId): Peer =
  ## Resolve an announcing peer to a live handle. Peers still completing
  ## the rlpx handshake are acceptable fetch targets; only the dying
  ## states are excluded.
  ## The node may have reconnected without `eth`, such a connection
  ## cannot serve the fetch.
  # TODO: the `supportsEth` check works around the announcer ids in
  # `seenTransactions`, which are node ids, not connections, and are not
  # removed on disconnect. Tracking announcements per connection, removed
  # on disconnect, would make every candidate a live `eth` connection and
  # also allow bounding the announcements per peer and in total.
  for p in wire.node.peers():
    if not p.isNil and p.id == id and p.connectionState notin
        {ConnectionState.Disconnecting, ConnectionState.Disconnected} and
        p.supportsEth:
      return p
  nil

proc fetchPooledTxs(wire: EthWireRef, peer: Peer,
                    packet: NewPooledTransactionHashesPacket,
                    strictMeta = true)
    {.async: (raises: [CancelledError]).}

proc refetchFromAlternate*(wire: EthWireRef, failedId: NodeId,
                           packet: NewPooledTransactionHashesPacket)
    {.async: (raises: [CancelledError]).} =
  ## A fetch did not deliver these announced txs (dead peer, request error
  ## or protocol breach). Hand the not-yet-pooled hashes to another peer
  ## that announced them in the meantime; hashes with no alternate
  ## announcer are forgotten so a later announcement can retrigger a fetch.
  var
    retryTypes: seq[byte]
    retrySizes: seq[uint64]
    retryHashes: seq[Hash32]
    candidates: HashSet[NodeId]
  for i in 0 ..< packet.txHashes.len:
    let h = packet.txHashes[i]
    if wire.txPool.containsWireHash(h):
      continue
    let seen = wire.seenTransactions.peek(h)
    if seen.isSome():
      seen[].peers.delSeenPeer(failedId)
      for id in seen[].peers:
        candidates.incl(id)
    retryTypes.add packet.txTypes[i]
    retrySizes.add packet.txSizes[i]
    retryHashes.add h

  if retryHashes.len == 0:
    return

  var alt: Peer = nil
  if candidates.len > 0:
    # An alternate announcer can still be mid-handshake and not yet
    # registered in the peer pool: poll briefly before giving up.
    for attempt in 0 ..< 20:
      for id in candidates:
        alt = wire.peerById(id)
        if not alt.isNil:
          break
      if not alt.isNil:
        break
      await sleepAsync(chronos.milliseconds(50))

  if alt.isNil:
    # Release the dedupe slots so a later announcement can retry.
    for h in retryHashes:
      wire.seenTransactions.del(h)
    return

  # The metadata carried here originates from the peer whose fetch just
  # failed (it may well be the lie that caused the failure), so the
  # alternate's response cannot be held to it: fetch without strict
  # size/type validation. Hash correspondence and blob/KZG validation
  # still apply.
  await wire.fetchPooledTxs(alt, NewPooledTransactionHashesPacket(
    txTypes: retryTypes,
    txSizes: retrySizes,
    txHashes: retryHashes,
  ), strictMeta = false)

proc fetchPooledTxs(wire: EthWireRef, peer: Peer,
                    packet: NewPooledTransactionHashesPacket,
                    strictMeta = true)
    {.async: (raises: [CancelledError]).} =
  ## Request the announced txs via GetPooledTransactions, validate them
  ## against the announcement and add them to the pool. `strictMeta`
  ## controls whether the announced type/size must match the delivered
  ## transactions; a refetch after a failed fetch only carries the failed
  ## peer's (untrustworthy) metadata and is validated leniently.
  # A peer can announce hashes right after the Status exchange, while rlpx
  # is still completing the remaining handshakes: `Connected` is only set
  # after all of them, so only bail out on states that cannot recover.
  if peer.connectionState in
      {ConnectionState.Disconnecting, ConnectionState.Disconnected}:
    await wire.refetchFromAlternate(peer.id, packet)
    return

  type
    SizeType = object
      size: uint64
      txType: byte

  let
    numTx = packet.txHashes.len

  var
    i = 0
    map: Table[Hash32, SizeType]

  while i < numTx:
    var
      msg: PooledTransactionsRequest
      res: Opt[PooledTransactionsPacket]
      sumSize = 0'u64

    while i < numTx and msg.txHashes.len < MAX_POOLED_TXS_REQUEST:
      let size = packet.txSizes[i]
      if sumSize + size > SOFT_RESPONSE_LIMIT.uint64:
        if msg.txHashes.len == 0:
          # A single announced tx alone exceeds the response limit (an
          # oversized or lying announcement). Request it on its own rather
          # than breaking with an empty msg, which would leave `i`
          # un-advanced and spin this loop forever without ever awaiting.
          let txHash = packet.txHashes[i]
          if not wire.txPool.containsWireHash(txHash):
            msg.txHashes.add txHash
            sumSize += size
            map[txHash] = SizeType(
              size: size,
              txType: packet.txTypes[i],
            )
          awaitQuota(wire, hashLookupCost, "check transaction exists in pool")
          inc i
        break

      let txHash = packet.txHashes[i]
      if not wire.txPool.containsWireHash(txHash):
        msg.txHashes.add txHash
        sumSize += size
        map[txHash] = SizeType(
          size: size,
          txType: packet.txTypes[i],
        )

      awaitQuota(wire, hashLookupCost, "check transaction exists in pool")
      inc i

    if msg.txHashes.len == 0:
      continue

    if peer.connectionState in
        {ConnectionState.Disconnecting, ConnectionState.Disconnected}:
      await wire.refetchFromAlternate(peer.id, packet)
      return

    try:
      res = await peer.getPooledTransactions(msg)
    except EthP2PError as exc:
      debug "Request pooled transactions failed",
        msg=exc.msg
      await wire.refetchFromAlternate(peer.id, packet)
      return

    if res.isNone:
      debug "Request pooled transactions get nothing"
      for h in msg.txHashes:
        wire.seenTransactions.del(h)
      continue

    let
      ptx = res.get()

    nec_txgossip_txs_per_message.observe(
      ptx.transactions.len.int64, labelValues = ["pooled_transactions"])

    for tx in ptx.transactions:
      # If we receive any blob transactions missing sidecars, or with
      # sidecars that don't correspond to the versioned hashes reported
      # in the header, disconnect from the sending peer.
      let
        size = getEncodedLength(tx)  # PooledTransacion: Transaction + blobsBundle size
        hash = computeWireHash(tx.tx) # Only inner tx hash
      map.withValue(hash, val) do:
        if strictMeta and tx.tx.txType.byte != val.txType:
          debug "Protocol Breach: Received transaction with type differ from announced",
            remote=peer.remote, clientId=peer.clientId
          await peer.disconnect(BreachOfProtocol, notifyRemote = true)
          await wire.refetchFromAlternate(peer.id, packet)
          return

        # geth and Nethermind — two of the major clients — announce blob-tx
        # sizes computed without the EIP-7594 wrapper-version byte, one byte
        # short of the actual pooled encoding. Tolerating that off-by-one is
        # required to interoperate with their announcements instead of
        # treating them as a protocol breach.
        let sizeDelta = if size.uint64 >= val.size: size.uint64 - val.size
                        else: val.size - size.uint64
        if strictMeta and sizeDelta > 0 and
            (tx.tx.txType != TxEip4844 or sizeDelta > 1):
          debug "Protocol Breach: Received transaction with size differ from announced",
            remote=peer.remote, clientId=peer.clientId,
            announced=val.size, received=size
          await peer.disconnect(BreachOfProtocol, notifyRemote = true)
          await wire.refetchFromAlternate(peer.id, packet)
          return
      do:
        debug "Protocol Breach: Received transaction with hash differ from announced",
            remote=peer.remote, clientId=peer.clientId
        await peer.disconnect(BreachOfProtocol, notifyRemote = true)
        await wire.refetchFromAlternate(peer.id, packet)
        return

      if tx.tx.isBlobCarrying and tx.blobsBundle.isNil:
        debug "Protocol Breach: Received sidecar-less blob transaction",
          remote=peer.remote, clientId=peer.clientId
        await peer.disconnect(BreachOfProtocol, notifyRemote = true)
        await wire.refetchFromAlternate(peer.id, packet)
        return

      # addTx performs the expensive KZG verification itself; on
      # InvalidBlob we treat it as a protocol breach. Yield to the
      # event loop afterwards so RPC and peer dispatch aren't starved
      # during a large batch.
      let (res, usec) = wire.timedAddTx(tx)
      # Note: the first peer to announce a hash fetches it, other announcers
      # are only tried when that fetch fails. A peer over its share delays
      # the hashes pending in its fetch, so a malicious peer can hold back
      # announce-only transactions, such as blob transactions, and is not
      # disconnected for it.
      awaitBucket(wire.peerQuota(peer.id).importTime, usec,
        "peer import time fetched")
      awaitBucket(wire.importBudget, usec, "import time")
      res.isOkOr:
        if error == txErrorInvalidBlob:
          debug "Protocol Breach: Invalid blob transaction",
            remote=peer.remote, clientId=peer.clientId
          await peer.disconnect(BreachOfProtocol, notifyRemote = true)
          await wire.refetchFromAlternate(peer.id, packet)
          return
        # Transient rejection (stale baseFee, pool full, sender max txs,
        # etc.) -- release the dedupe slot so a later re-announcement can
        # retrigger a fetch instead of being silently dropped as
        # "already seen" until cleanupSeenTransactions ages it out.
        wire.seenTransactions.del(hash)
        wire.rememberRejected(hash, error)
        await sleepAsync(ZeroDuration)
        continue

      await sleepAsync(ZeroDuration)

    # A peer may legally answer with a subset: the hash may have left its pool,
    # or the response hit SOFT_RESPONSE_LIMIT. Release the dedupe slot for
    # everything it did not deliver -- otherwise a later announcement of the
    # same hash, from this or any other peer, is dropped as "already seen"
    # until cleanupSeenTransactions ages it out twenty minutes later, and the
    # transaction never reaches the pool.
    for h in msg.txHashes:
      if not wire.txPool.containsWireHash(h):
        wire.seenTransactions.del(h)
      awaitQuota(wire, hashLookupCost, "check transaction exists in pool")

proc fetchLoop(wire: EthWireRef, peer: Peer, fetch: PeerFetchRef)
    {.async: (raises: [CancelledError]).} =
  ## Fetch the transactions `peer` announced. Hashes it announces while a
  ## request is running are requested together after it.
  let peerId = peer.id
  defer:
    # Also when cancelled: nothing stays pending for the peer, and its next
    # announcement starts a new fetch.
    wire.updatePendingAnnounced(
      peerId, -wire.pendingAnnounced.getOrDefault(peerId))
    wire.peerFetches.del(peerId)

  while fetch.pending.txHashes.len > 0:
    let
      batch = fetch.pending
      start = Moment.now()
    fetch.pending = NewPooledTransactionHashesPacket()
    await wire.fetchPooledTxs(peer, batch)
    nec_txgossip_fetch_seconds.observe((Moment.now() - start).toSeconds())
    wire.updatePendingAnnounced(peerId, -batch.txHashes.len)
    wire.updateSeenMetric()

proc queueFetch(
    wire: EthWireRef, peer: Peer, packet: NewPooledTransactionHashesPacket
) =
  ## Add announced hashes to the fetch of `peer`, starting it if needed.
  let peerId = peer.id
  var fetch = wire.peerFetches.getOrDefault(peerId)
  if fetch.isNil:
    fetch = PeerFetchRef(pending: NewPooledTransactionHashesPacket())
    wire.peerFetches[peerId] = fetch
  fetch.pending.txTypes.add packet.txTypes
  fetch.pending.txSizes.add packet.txSizes
  fetch.pending.txHashes.add packet.txHashes
  wire.updatePendingAnnounced(peerId, packet.txHashes.len)
  if fetch.loop.isNil:
    fetch.loop = wire.fetchLoop(peer, fetch)

proc handleTxHashesBroadcast*(wire: EthWireRef,
                              packet: NewPooledTransactionHashesPacket,
                              peer: Peer) {.async: (raises: [CancelledError]).} =
  nec_txgossip_hashes_per_announcement.observe(packet.txHashes.len.int64)

  # Delays this peer's next message when it sends faster than its rate.
  awaitBucket(wire.peerQuota(peer.id).hashes, packet.txHashes.len,
    "peer announcements")

  if packet.txHashes.len == 0:
    return

  trace "Received new pooled tx hashes",
    hashes = packet.txHashes.len

  if packet.txHashes.len != packet.txSizes.len or
     packet.txHashes.len != packet.txTypes.len:
    debug "Protocol Breach: new pooled tx hashes invalid params",
      hashes = packet.txHashes.len,
      sizes  = packet.txSizes.len,
      types  = packet.txTypes.len
    await peer.disconnect(BreachOfProtocol, notifyRemote = true)
    return

  # Cross-peer dedupe: drop hashes already in the pool, recently rejected or
  # being fetched already. The remaining (novel) hashes are the ones we
  # actually need to schedule a fetch for, up to the peer's limit.
  let
    nowTime = getTime()
    peerId = peer.id
    room = MAX_PENDING_ANNOUNCED_PER_PEER -
      wire.pendingAnnounced.getOrDefault(peerId)
  var
    novelTypes: seq[byte]
    novelSizes: seq[uint64]
    novelHashes: seq[Hash32]
    rejected, overCap = 0
  for i in 0 ..< packet.txHashes.len:
    let h = packet.txHashes[i]
    if wire.txPool.containsWireHash(h):
      continue
    if wire.recentlyRejected(h):
      inc rejected
      continue
    let seen = wire.seenTransactions.peek(h)
    if seen.isSome():
      seen[].peers.addSeenPeer(peerId)
      continue
    if novelHashes.len >= room:
      # Not recorded as seen, so a later announcement can still fetch it.
      inc overCap
      continue
    wire.seenTransactions.put(h,
      SeenObject(firstSeen: nowTime, peers: @[peerId]))
    novelTypes.add packet.txTypes[i]
    novelSizes.add packet.txSizes[i]
    novelHashes.add h

  wire.updateSeenMetric()
  if rejected > 0:
    nec_txgossip_known_txs_skipped.inc(rejected,
      labelValues = ["announced_rejected"])
  if overCap > 0:
    debug "Peer has too many pending announced hashes, ignoring some",
      ignored = overCap, remote = peer.remote
    nec_txgossip_dropped.inc(labelValues = ["announcement_peer_cap"])

  if novelHashes.len == 0:
    return

  wire.queueFetch(peer, NewPooledTransactionHashesPacket(
    txTypes: novelTypes,
    txSizes: novelSizes,
    txHashes: novelHashes,
  ))

proc cleanupSeenTransactions*(wire: EthWireRef) {.async: (raises: [CancelledError]).} =
  # No await while iterating the table: handlers may insert meanwhile.
  var expireds: seq[Hash32]
  let now = getTime()
  for key, seen in wire.seenTransactions:
    if now - seen.firstSeen > POOLED_STORAGE_TIME_LIMIT:
      expireds.add key

  # Deletion iterates over `expireds` (a seq), so awaiting here is safe even if
  # a concurrent handler mutates the table.
  for expire in expireds:
    wire.seenTransactions.del(expire)
    awaitQuota(wire, hashLookupCost, "cleanup seen transactions")

proc queueTransactionGossip*(wire: EthWireRef, txHash: Hash32) {.raises: [].} =
  ## Synchronous and non-blocking: safe to invoke from inside `addTx`
  ## (this is the txPool.onAddedTx callback target).
  if wire.syncerRunning():
    return

  try:
    wire.pendingTxGossip.addLastNoWait(txHash)
  except AsyncQueueFullError:
    debug "Tx gossip queue full, dropping transaction", txHash
    nec_txgossip_dropped.inc(labelValues = ["gossip_queue_full"])

proc broadcastTransactions*(wire: EthWireRef, txHashes: seq[Hash32])
    {.async: (raises: [CancelledError]).} =
  # Resolve queued hashes to live pool items; txs mined or expired since
  # queuing are silently skipped.
  var items: seq[TxItemRef]
  for txHash in txHashes:
    let item = wire.txPool.getItem(txHash).valueOr:
      continue
    items.add item
    # Peers are tracked by the hash that identifies the transaction to them:
    # the payload hash of a frame transaction (EIP-8141).
    let seen = wire.seenTransactions.peek(item.wireId)
    nec_txgossip_seen_peers_at_broadcast.observe(
      if seen.isSome(): seen[].peers.len.int64 else: 0'i64)

  if items.len == 0:
    return

  let peers = toSeq(wire.peers69OrLater(random = true))
  if peers.len == 0:
    return

  # Spec: send full transactions to a small random subset of peers,
  # announce hashes to everyone else.
  let directCount = max(1, int(ceil(sqrt(float(peers.len)))))

  for i, peer in peers:
    if peer.connectionState != ConnectionState.Connected:
      continue

    let sendFull = i < directCount
    var
      fullTxs: seq[Transaction]
      fullHashes: seq[Hash32]
      fullBytes = 0
      annTypes: seq[byte]
      annSizes: seq[uint64]
      annHashes: seq[Hash32]

    for item in items:
      let seen = wire.seenTransactions.peek(item.wireId)
      if seen.isSome() and peer.id in seen[].peers:
        continue
      # Blob transactions are never sent in full (0x02), announce-only.
      # Cap the full-tx message size; overflow degrades to announcement.
      let txSize = getEncodedLength(item.tx)
      if sendFull and not item.tx.isBlobCarrying and
         fullBytes + txSize <= SOFT_RESPONSE_LIMIT:
        fullTxs.add item.tx
        fullHashes.add item.wireId
        fullBytes += txSize
      else:
        annTypes.add item.tx.txType.byte
        # Announce the pooled encoding size (incl. blob sidecars): receivers
        # validate the announced size against the fetched PooledTransaction.
        annSizes.add uint64(getEncodedLength(item.pooledTx))
        annHashes.add item.wireId

    try:
      if fullTxs.len > 0:
        await peer.transactions(fullTxs)
        for h in fullHashes:
          wire.markSeen(h, peer.id)
        awaitQuota(wire, txGossipCost, "broadcast transactions")
      if annHashes.len > 0:
        await peer.newPooledTransactionHashes(annTypes, annSizes, annHashes)
        for h in annHashes:
          wire.markSeen(h, peer.id)
        awaitQuota(wire, txGossipCost, "announce tx hashes")
    except EthP2PError as exc:
      debug "Tx gossip to peer failed",
        remote=peer.remote, msg=exc.msg
      continue

    await sleepAsync(ZeroDuration)

proc txGossipLoop*(wire: EthWireRef) {.async: (raises: [CancelledError]).} =
  while true:
    # Sleep while idle, then debounce briefly so a burst of adds coalesces
    # into a single message per peer. Only debounce when the queue is empty:
    # under backlog the loop must flush back-to-back or a large batch
    # (e.g. 2000 txs) drains at just maxTxsPerFlush per debounce tick.
    var txHashes = @[await wire.pendingTxGossip.popFirst()]
    if wire.pendingTxGossip.len == 0:
      await sleepAsync(txGossipDebounce)
    while wire.pendingTxGossip.len > 0 and txHashes.len < maxTxsPerFlush:
      try:
        txHashes.add wire.pendingTxGossip.popFirstNoWait()
      except AsyncQueueEmptyError:
        break

    if wire.syncerRunning():
      continue

    await wire.broadcastTransactions(txHashes)
    wire.updateSeenMetric()

proc announcePooledTxsToPeer(wire: EthWireRef, peer: Peer)
    {.async: (raises: [CancelledError]).} =
  # The handshake handlers enqueue this before rlpx flips the peer to
  # `Connected`, so only bail out on states that cannot recover.
  if peer.connectionState in
      {ConnectionState.Disconnecting, ConnectionState.Disconnected}:
    return

  # Synchronous snapshot: no awaits while iterating the live pool table.
  var
    txTypes: seq[byte]
    txSizes: seq[uint64]
    txHashes: seq[Hash32]
  for item in wire.txPool.allItems:
    txTypes.add item.tx.txType.byte
    txSizes.add uint64(getEncodedLength(item.pooledTx))
    txHashes.add item.wireId

  var i = 0
  while i < txHashes.len:
    let j = min(i + MAX_TX_HASH_ANNOUNCE, txHashes.len)
    if peer.connectionState in
        {ConnectionState.Disconnecting, ConnectionState.Disconnected}:
      return
    try:
      await peer.newPooledTransactionHashes(
        txTypes[i..<j], txSizes[i..<j], txHashes[i..<j])
    except EthP2PError as exc:
      debug "Announce pool to new peer failed",
        remote=peer.remote, msg=exc.msg
      return
    for k in i ..< j:
      wire.markSeen(txHashes[k], peer.id)
    awaitQuota(wire, txGossipCost, "announce pool to new peer")
    i = j

proc announceToNewPeer(wire: EthWireRef, peer: Peer)
    {.async: (raises: [CancelledError]).} =
  defer: wire.newPeerAnnounces.del(peer.id)
  await wire.announcePooledTxsToPeer(peer)

proc scheduleTxAnnounceToNewPeer*(wire: EthWireRef, peer: Peer) =
  ## Announce our pooled transactions to a new peer in the background.
  if wire.syncerRunning():
    return
  if wire.txPool.len == 0:
    return
  if peer.id in wire.newPeerAnnounces:
    return
  let announce = wire.announceToNewPeer(peer)
  if not announce.finished():
    wire.newPeerAnnounces[peer.id] = announce

proc tickerLoop*(wire: EthWireRef) {.async: (raises: [CancelledError]).} =
  while true:
    # Create or replenish timer
    if wire.cleanupTimer.isNil or wire.cleanupTimer.finished:
      wire.cleanupTimer = sleepAsync(cleanupTicker)

    if wire.brUpdateTimer.isNil or wire.brUpdateTimer.finished:
      wire.brUpdateTimer = sleepAsync(blockRangeUpdateTicker)

    let
      res = await race(wire.cleanupTimer, wire.brUpdateTimer)

    if res == wire.cleanupTimer:
      await wire.cleanupSeenTransactions()

    if res == wire.brUpdateTimer:
      let
        packet = BlockRangeUpdatePacket(
          earliest: 0,
          latest: wire.chain.latestNumber,
          latestHash: wire.chain.latestHash,
        )

      for peer in wire.peers69OrLater:
        try:
          await peer.blockRangeUpdate(packet)
        except EthP2PError as exc:
          debug "Broadcast block range update failed",
            msg=exc.msg
        awaitQuota(wire, blockRangeUpdateCost, "broadcast blockRangeUpdate")

proc setupTokenBucket*(): TokenBucket =
  TokenBucket.new(maxOperationQuota.int, fullReplenishTime)

proc setupImportBudget*(): TokenBucket =
  TokenBucket.new(IMPORT_TIME_BURST_US, IMPORT_TIME_FILL)

proc stop*(wire: EthWireRef) {.async: (raises: [CancelledError]).} =
  # Detach the pool callback first so a late addTx cannot touch the
  # gossip queue while we are tearing down.
  if not wire.txPool.isNil:
    wire.txPool.onAddedTx = nil

  var waitedFutures = @[wire.tickerHeartbeat.cancelAndWait()]
  if not wire.txGossipHeartbeat.isNil:
    waitedFutures.add wire.txGossipHeartbeat.cancelAndWait()
  for announce in wire.newPeerAnnounces.values:
    waitedFutures.add announce.cancelAndWait()
  for fetch in wire.peerFetches.values:
    if not fetch.loop.isNil:
      waitedFutures.add fetch.loop.cancelAndWait()

  let
    timeout = chronos.seconds(5)
    completed = await withTimeout(allFutures(waitedFutures), timeout)
  if not completed:
    trace "Broadcast.stop(): timeout reached", timeout
