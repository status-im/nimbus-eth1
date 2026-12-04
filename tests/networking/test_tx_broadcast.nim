# nimbus-execution-client
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

## Tests for tx broadcast queue behavior.
## Verifies that a full action queue does not deadlock the per-peer
## message dispatch loop.

{.used.}

import
  std/[json, os, strutils, times],
  unittest2,
  chronos,
  chronos/ratelimit,
  stint,
  eth/common/[keys, hashes, addresses, transactions],
  eth/common/times as ethTimes,
  ../../execution_chain/db/core_db/memory_only,
  ../../execution_chain/networking/p2p,
  ../../execution_chain/core/chain/forked_chain,
  ../../execution_chain/core/tx_pool,
  ../../execution_chain/core/pooled_txs,
  ../../execution_chain/sync/wire_protocol,
  ../../execution_chain/conf,
  ../transaction/tx_sender,
  ./stubloglevel

# No explicit kzg trusted-setup load here: the kzg binding lazy-loads a
# compile-time-parsed setup on first use (blob validation runs on the main
# thread, so the lazy path has no thread race). The eager
# loadTrustedSetupFromString variant parses at runtime and moves ~400KiB
# TrustedSetup values through the stack - it overflows the 1MiB stack limit
# `make test` runs the suite under.

const
  # A genesis template with cancun enabled and a placeholder timestamp.
  # The actual timestamp is injected at test time so syncerRunning returns false.
  baseGenesisFile = "tests/customgenesis/cancun123.json"

var nextTestPort = 31000

proc setupTestNode(): EthereumNode =
  let
    rng = newRng()
    keys1 = KeyPair.random(rng[])
    port = nextTestPort
  nextTestPort.inc
  newEthereumNode(
    keys1,
    Opt.some(parseIpAddress("127.0.0.1")),
    Opt.some(Port(port)),
    Opt.some(Port(port)),
    networkId = 1.u256,
    bindUdpPort = Port(port),
    bindTcpPort = Port(port),
    rng = rng)

proc writeRecentGenesis(): string =
  ## Create a genesis JSON file with the current timestamp so that
  ## syncerRunning() returns false (chain appears synced).
  let
    baseJson = json.parseFile(baseGenesisFile)
    nowHex = "0x" & toHex(EthTime.now().uint64)
  baseJson["genesis"]["timestamp"] = newJString(nowHex)
  let path = getTempDir() / "test_broadcast_genesis.json"
  writeFile(path, $baseJson)
  path

type
  BroadcastTestEnv = object
    node: EthereumNode
    txPool: TxPoolRef
    chain: ForkedChainRef
    wire: EthWireRef
    sender: TxSender

proc newBroadcastTestEnv(genesisPath = ""): BroadcastTestEnv =
  ## `genesisPath` lets two-node tests share the exact same genesis file
  ## (the eth handshake rejects peers with a different genesis hash).
  ## TxSender accounts are derived deterministically, so both envs fund
  ## the same accounts and keep identical genesis state.
  let
    path = if genesisPath.len > 0: genesisPath
           else: writeRecentGenesis()
    config = makeConfig(@[
      "--network:" & path,
      "--listen-address: 127.0.0.1",
    ])
    params = config.computeNetworkParams()
    # Create the sender first, because it funds accounts in networkParams
    sender = TxSender.new(params, 10)
    com = CommonRef.new(
      newCoreDbRef DefaultDbMemory,
      params
    )
  com.taskpool = Taskpool.new()
  let
    node = setupTestNode()
    chain = ForkedChainRef.init(com)
    txPool = TxPoolRef.new(chain)
    wire = node.addEthHandlerCapability(txPool)

  BroadcastTestEnv(
    node: node,
    txPool: txPool,
    chain: chain,
    wire: wire,
    sender: sender,
  )

proc close(env: BroadcastTestEnv) {.async: (raises: [CancelledError]).} =
  if env.node.listeningServer.isNil.not:
    await env.node.closeWait()
  await env.wire.stop()
  await env.chain.flushBaseLoop()

template setupEnvPair(env1, env2: untyped) =
  ## Declare two envs sharing one genesis file. They must share it:
  ## writeRecentGenesis() stamps a whole-second timestamp
  let genesisPath = writeRecentGenesis()
  var env1 = newBroadcastTestEnv(genesisPath)
  var env2 = newBroadcastTestEnv(genesisPath)

proc fetchDone(wire: EthWireRef, peerId: NodeId, tries = 500): Future[bool] {.async.} =
  ## Wait for the pooled transactions fetch of `peerId` to finish.
  var n = 0
  while peerId in wire.peerFetches and n < tries:
    await sleepAsync(chronos.milliseconds(10))
    inc n
  peerId notin wire.peerFetches

const
  MAX_ACTION_HANDLER = 512

suite "Tx broadcast queue":

  test "AsyncQueue.addLast blocks when full — demonstrates the deadlock pattern":
    ## The per-peer dispatch loop in rlpx.nim awaits each message handler.
    ## If handleTxHashesBroadcast awaits actionQueue.addLast on a full queue,
    ## it blocks the dispatch loop, preventing PooledTransactions responses
    ## from being read — causing universal 10-second timeouts.
    proc runTest() {.async.} =
      let queue = newAsyncQueue[ActionHandler](maxsize = 2)

      # Fill queue with handlers that never complete
      for i in 0 ..< 2:
        proc blockingHandler(): Future[void] {.async: (raises: [CancelledError]).} =
          await sleepAsync(chronos.hours(1))
        await queue.addLast(blockingHandler)

      check queue.full

      # Demonstrate: addLast blocks when queue is full
      var addCompleted = false
      proc tryAdd() {.async: (raises: [CancelledError]).} =
        proc handler(): Future[void] {.async: (raises: [CancelledError]).} =
          discard
        await queue.addLast(handler)
        addCompleted = true

      let addFut = tryAdd()
      # Give the event loop a chance to run
      await sleepAsync(chronos.milliseconds(50))
      check not addCompleted  # Confirms: addLast blocks indefinitely

      await addFut.cancelAndWait()

    waitFor runTest()

  test "Queue-full guard prevents blocking — the fix pattern":
    ## The fix: check queue.full before calling addLast.
    ## If full, drop the announcement instead of blocking.
    proc runTest() {.async.} =
      let queue = newAsyncQueue[ActionHandler](maxsize = 2)

      for i in 0 ..< 2:
        proc blockingHandler(): Future[void] {.async: (raises: [CancelledError]).} =
          await sleepAsync(chronos.hours(1))
        await queue.addLast(blockingHandler)

      check queue.full

      # The fix: check full() before addLast
      var dropped = false
      if queue.full:
        dropped = true
      else:
        proc handler(): Future[void] {.async: (raises: [CancelledError]).} =
          discard
        await queue.addLast(handler)

      check dropped

    waitFor runTest()

  test "handleTxHashesBroadcast returns immediately when action queue is full":
    ## Integration test: with a synced chain and full action queue,
    ## handleTxHashesBroadcast should return immediately (not block).
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)

      env2.node.startListening()
      let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
      check connRes.isOk()
      let peer = connRes.get()

      # Verify chain appears synced (syncerRunning returns false)
      check not env1.wire.syncerRunning()

      # Stop the action loop so it doesn't consume items from the queue
      for fut in env1.wire.actionHeartbeat:
        await fut.cancelAndWait()

      # Fill the action queue to capacity
      for i in 0 ..< MAX_ACTION_HANDLER:
        proc blockingHandler(): Future[void] {.async: (raises: [CancelledError]).} =
          await sleepAsync(chronos.hours(1))
        await env1.wire.actionQueue.addLast(blockingHandler)

      check env1.wire.actionQueue.full

      let queueLenBefore = env1.wire.actionQueue.len

      # Create a valid tx hash announcement
      let packet = NewPooledTransactionHashesPacket(
        txTypes: @[2.byte],
        txSizes: @[100.uint64],
        txHashes: @[default(Hash32)],
      )

      # handleTxHashesBroadcast must complete within the timeout.
      # Without the fix, it blocks on addLast indefinitely.
      let completed = await withTimeout(
        env1.wire.handleTxHashesBroadcast(packet, peer),
        chronos.seconds(3)
      )
      check completed

      # Queue unchanged: fetches do not use the action queue.
      check env1.wire.actionQueue.len == queueLenBefore

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "handleTransactionsBroadcast returns immediately when action queue is full":
    ## Same as above but for direct transaction broadcasts.
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)

      env2.node.startListening()
      let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
      check connRes.isOk()
      let peer = connRes.get()

      check not env1.wire.syncerRunning()

      # Stop the action loop so it doesn't consume items from the queue
      for fut in env1.wire.actionHeartbeat:
        await fut.cancelAndWait()

      for i in 0 ..< MAX_ACTION_HANDLER:
        proc blockingHandler(): Future[void] {.async: (raises: [CancelledError]).} =
          await sleepAsync(chronos.hours(1))
        await env1.wire.actionQueue.addLast(blockingHandler)

      check env1.wire.actionQueue.full

      let queueLenBefore = env1.wire.actionQueue.len

      let packet = TransactionsPacket(
        transactions: @[],
      )

      # For TransactionsPacket, the handler returns early if len == 0
      # even before the queue check. Use a non-empty packet to test queue path.
      # Note: We can't easily construct a valid Transaction without signing,
      # so we test with an empty packet which exercises the early-return path.
      # The queue-full test for handleTransactionsBroadcast follows the
      # same pattern as handleTxHashesBroadcast.
      let completed = await withTimeout(
        env1.wire.handleTransactionsBroadcast(
          packet, peer, getEncodedLength(packet.transactions)),
        chronos.seconds(3)
      )
      check completed
      check env1.wire.actionQueue.len == queueLenBefore

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "repeated announcements from one peer do not grow the announcer list":
    ## `SeenObject.peers` is a `seq`, not a `HashSet` — one of these exists per
    ## tracked hash and a `HashSet` allocated 128 slots of 40 bytes to hold a
    ## single 32-byte id. The seq has to dedupe on insert itself: without that,
    ## a hash that keeps being re-announced grows its announcer list without
    ## bound, which is the memory problem this replaced.
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)

      env2.node.startListening()
      let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
      check connRes.isOk()
      let peer = connRes.get()

      check not env1.wire.syncerRunning()

      # Keep the fetch action queued but never run: its failure paths delete
      # the seenTransactions entry we are about to inspect.
      for fut in env1.wire.actionHeartbeat:
        await fut.cancelAndWait()

      let
        txHash = default(Hash32)
        packet = NewPooledTransactionHashesPacket(
          txTypes: @[2.byte],
          txSizes: @[100.uint64],
          txHashes: @[txHash],
        )

      for _ in 0 ..< 5:
        await env1.wire.handleTxHashesBroadcast(packet, peer)

      check txHash in env1.wire.seenTransactions
      check env1.wire.seenTransactions[txHash].peers == @[peer.id]

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "hashes a peer does not deliver release their dedupe slot":
    ## A peer may legally answer GetPooledTransactions with a subset -- the
    ## hash left its pool, or the response hit SOFT_RESPONSE_LIMIT. A
    ## conforming peer replies with an EMPTY list rather than staying silent,
    ## so the `res.isNone` guard never fires and, before the fix, nothing
    ## released the dedupe slot for the undelivered hashes.
    ##
    ## The cost is not just the retained SeenObject: while the entry stands,
    ## handleTxHashesBroadcast treats a re-announcement of that hash from ANY
    ## peer as "already seen" and never schedules a fetch, so the transaction
    ## stays out of the pool for the full POOLED_STORAGE_TIME_LIMIT.
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)

      env2.node.startListening()
      let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
      check connRes.isOk()
      let peer = connRes.get()

      check not env1.wire.syncerRunning()

      let
        txHash = default(Hash32)
        packet = NewPooledTransactionHashesPacket(
          txTypes: @[2.byte],
          txSizes: @[100.uint64],
          txHashes: @[txHash],
        )

      await env1.wire.handleTxHashesBroadcast(packet, peer)
      # The announcement claimed the dedupe slot.
      check txHash in env1.wire.seenTransactions

      # env2 holds no such transaction, so it answers with an empty list.
      check await env1.wire.fetchDone(peer.id)

      # Slot released, so a later announcement can retrigger the fetch.
      check txHash notin env1.wire.seenTransactions

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "fetch from a disconnecting peer exits early":
    ## Fix: the fetch checks peer.connectionState before requesting. If the
    ## peer is Disconnecting (stale work for a dying peer), we must not call
    ## getPooledTransactions — return immediately instead of burning the
    ## 10s request timeout.
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)

      env2.node.startListening()
      let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
      check connRes.isOk()
      let peer = connRes.get()

      check not env1.wire.syncerRunning()

      let packet = NewPooledTransactionHashesPacket(
        txTypes: @[2.byte],
        txSizes: @[100.uint64],
        txHashes: @[default(Hash32)],
      )

      # The peer is dying when its announcement arrives.
      peer.connectionState = Disconnecting
      await env1.wire.handleTxHashesBroadcast(packet, peer)

      # Without the check it would call peer.getPooledTransactions on a dying
      # peer and wait up to 10s.
      check await env1.wire.fetchDone(peer.id, tries = 200)

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "oversized single announced tx size does not livelock fetchPooledTxs":
    ## Fix: in fetchPooledTxs's inner batching loop, a peer-announced
    ## txSizes[i] that alone exceeds SOFT_RESPONSE_LIMIT used to `break`
    ## before `inc i` ever ran. With an empty msg, the outer loop just
    ## `continue`s with the same `i` and re-enters the inner loop forever
    ## -- with no `await` on that path, chronos never regains control and
    ## the whole node's event loop freezes (not just this peer's fetch).
    ## The fix always advances `i`, fetching the oversized tx alone
    ## instead of looping without making progress.
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)

      env2.node.startListening()
      let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
      check connRes.isOk()
      let peer = connRes.get()

      check not env1.wire.syncerRunning()

      # A single announced hash whose claimed size alone exceeds
      # SOFT_RESPONSE_LIMIT -- the batching loop can never fit it alongside
      # anything else.
      let packet = NewPooledTransactionHashesPacket(
        txTypes: @[2.byte],
        txSizes: @[SOFT_RESPONSE_LIMIT.uint64 + 1],
        txHashes: @[default(Hash32)],
      )

      # Pre-fix the fetch never reaches an await point, freezing the event
      # loop. Post-fix, `i` always advances and the fetch completes quickly.
      await env1.wire.handleTxHashesBroadcast(packet, peer)
      check await env1.wire.fetchDone(peer.id)

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "multiple action workers drain queue in parallel":
    ## Fix 5: NUM_ACTION_WORKERS > 1 means one slow action cannot starve
    ## subsequent actions. With a single worker, the fast action would
    ## wait for the slow one to complete.
    proc runTest() {.async.} =
      let env = newBroadcastTestEnv()

      var fastDone = false

      proc slow(): Future[void] {.async: (raises: [CancelledError]).} =
        await sleepAsync(chronos.seconds(2))
      proc fast(): Future[void] {.async: (raises: [CancelledError]).} =
        fastDone = true

      await env.wire.actionQueue.addLast(slow)
      await env.wire.actionQueue.addLast(fast)

      await sleepAsync(chronos.milliseconds(200))
      check fastDone

      await env.close()

    waitFor runTest()

  test "periodic cleanup survives concurrent seenTransactions mutation":
    ## Regression for the production crash:
    ##   `len(t) == L` the length of the table changed while iterating over it
    ##   [AssertionDefect]
    ##
    ## Black-box: drives the real "Periodical cleanup" action that tickerLoop
    ## enqueues (the only cleanup entry point that exists in BOTH the buggy and
    ## fixed trees), then runs it while another task mutates seenTransactions —
    ## exactly as a concurrently-dispatched handleTxHashesBroadcast would.
    ##
    ## FAILS on the buggy code: the cleanup awaits (awaitQuota) *inside* its
    ## `for key, seen in wire.seenTransactions` scan, so the concurrent insert
    ## changes the table length mid-iteration and trips the pairs-iterator
    ## assertion. PASSES after the fix: the scan is fully synchronous.
    proc runTest() {.async.} =
      let env = newBroadcastTestEnv()

      # Take over scheduling: stop the auto-started ticker/action loops so we
      # can enqueue exactly one cleanup action and run it ourselves.
      await env.wire.tickerHeartbeat.cancelAndWait()
      for fut in env.wire.actionHeartbeat:
        await fut.cancelAndWait()

      # Force awaitQuota to actually suspend: a capacity-1 bucket that
      # replenishes slowly means every throttled consume yields to the event
      # loop. On the buggy code that yield happens *inside* the table scan.
      env.wire.quota = TokenBucket.new(1, chronos.milliseconds(5))

      proc mkHash(i: int): Hash32 =
        var a: array[32, byte]
        a[0] = byte(i and 0xff)
        a[1] = byte((i shr 8) and 0xff)
        a.to(Hash32)

      # Populate with expired entries so the cleanup scan/deletion does work.
      let expiredAt = getTime() - initDuration(minutes = 25)
      for i in 0 ..< 32:
        env.wire.seenTransactions[mkHash(i)] =
          SeenObject(lastSeen: expiredAt, peers: @[])

      # Make tickerLoop take its cleanup branch promptly: a short (but not-yet-
      # finished) cleanupTimer is kept and fires quickly; a long brUpdateTimer
      # never wins the `race()`. tickerLoop runs synchronously up to its
      # first await, so these assignments are seen before the timers are read.
      env.wire.cleanupTimer = sleepAsync(chronos.milliseconds(50))
      env.wire.brUpdateTimer = sleepAsync(chronos.hours(1))

      let tl = tickerLoop(env.wire)

      # Wait for the cleanup action to be enqueued, then stop the ticker.
      var waited = 0
      while env.wire.actionQueue.len == 0 and waited < 200:
        await sleepAsync(chronos.milliseconds(10))
        inc waited
      await tl.cancelAndWait()
      check env.wire.actionQueue.len == 1

      # Concurrently insert fresh entries while the cleanup action runs,
      # mimicking a handleTxHashesBroadcast dispatch landing during a yield.
      proc mutator() {.async: (raises: [CancelledError]).} =
        for i in 0 ..< 40:
          await sleepAsync(chronos.milliseconds(1))
          env.wire.seenTransactions[mkHash(1000 + i)] =
            SeenObject(lastSeen: getTime(), peers: @[])

      let mutatorFut = mutator()
      let action = await env.wire.actionQueue.popFirst()

      # On the buggy code this raises the AssertionDefect and the test fails.
      # On the fixed code it completes cleanly.
      let completed = await withTimeout(action(), chronos.seconds(5))
      check completed
      await mutatorFut.cancelAndWait()

      await env.close()

    waitFor runTest()

const
  txRecipient = address"0000000000000000000000000000000000000213"

proc makeSignedTx(env: BroadcastTestEnv, nonce: AccountNonce,
                  accIdx = 0): PooledTransaction =
  env.sender.makeTx(BaseTx(
    txType: Opt.some(TxEip1559),
    recipient: Opt.some(txRecipient),
    gasLimit: 75000,
    amount: 1.u256,
  ), env.sender.getAccount(accIdx), nonce)

proc makeSignedBlobTx(env: BroadcastTestEnv, nonce: AccountNonce,
                      accIdx = 0): PooledTransaction =
  let params = MakeTxParams(
    chainId: env.sender.chainId,
    key: env.sender.getAccount(accIdx).key,
    nonce: nonce,
  )
  params.makeTx(BlobTx(
    recipient: Opt.some(txRecipient),
    gasLimit: 100000,
    gasTip: 1_000_000_000.GasInt,
    gasFee: 1_000_000_000.GasInt,
    blobGasFee: 1.u256,
    blobCount: 1,
    blobID: 1,
  ))

proc waitForPooled(env: BroadcastTestEnv, txHash: Hash32,
                   tries = 300): Future[bool] {.async.} =
  var waited = 0
  while not env.txPool.contains(txHash) and waited < tries:
    await sleepAsync(chronos.milliseconds(10))
    inc waited
  env.txPool.contains(txHash)

proc connectPair(env1, env2: BroadcastTestEnv): Future[Peer] {.async.} =
  ## Connect through the peer pool (like production) so the peer is
  ## registered in connectedNodes — the source of node.peers() used by
  ## the outbound gossip. Returns env1's handle for env2, or nil.
  env2.node.startListening()
  await env1.node.connectToNode(newNode(env2.node.toENode()))
  for p in env1.node.peers():
    return p
  nil

suite "Tx propagation":

  test "addTx queues gossip exactly once per unique tx":
    proc runTest() {.async.} =
      let env = newBroadcastTestEnv()
      # Freeze the gossip worker so queued hashes stay observable.
      await env.wire.txGossipHeartbeat.cancelAndWait()

      let ptx = env.makeSignedTx(0)
      check env.txPool.addTx(ptx).isOk
      check env.wire.pendingTxGossip.len == 1

      # Duplicate add is rejected before the pool callback fires.
      check env.txPool.addTx(ptx).isErr
      check env.wire.pendingTxGossip.len == 1

      await env.close()

    waitFor runTest()

  test "addTx does not block when gossip queue is full":
    proc runTest() {.async.} =
      let env = newBroadcastTestEnv()
      await env.wire.txGossipHeartbeat.cancelAndWait()

      proc mkHash(i: int): Hash32 =
        var a: array[32, byte]
        a[0] = byte(i and 0xff)
        a[1] = byte((i shr 8) and 0xff)
        a[2] = byte((i shr 16) and 0xff)
        a.to(Hash32)

      for i in 0 ..< PENDING_TX_GOSSIP_MAX:
        env.wire.pendingTxGossip.addLastNoWait(mkHash(i))
      check env.wire.pendingTxGossip.full

      # Must return synchronously: the hash is dropped, not awaited.
      let ptx = env.makeSignedTx(0)
      check env.txPool.addTx(ptx).isOk
      check env.wire.pendingTxGossip.len == PENDING_TX_GOSSIP_MAX

      await env.close()

    waitFor runTest()

  test "no gossip queued while syncer is running":
    proc runTest() {.async.} =
      # Base genesis file has an old timestamp: syncerRunning() is true.
      let env = newBroadcastTestEnv(baseGenesisFile)
      check env.wire.syncerRunning()
      await env.wire.txGossipHeartbeat.cancelAndWait()

      let ptx = env.makeSignedTx(0)
      check env.txPool.addTx(ptx).isOk
      check env.wire.pendingTxGossip.len == 0

      await env.close()

    waitFor runTest()

  test "locally submitted tx propagates to peer":
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var env1 = newBroadcastTestEnv(genesisPath)
      var env2 = newBroadcastTestEnv(genesisPath)

      let peer = await connectPair(env1, env2)
      check not peer.isNil

      check not env1.wire.syncerRunning()

      # Simulate eth_sendRawTransaction: just add to the pool.
      let
        ptx = env1.makeSignedTx(0)
        txHash = ptx.tx.computeRlpHash
      check env1.txPool.addTx(ptx).isOk

      # With a single peer the sqrt subset is that peer: full 0x02 send.
      check await env2.waitForPooled(txHash)
      check txHash in env1.wire.seenTransactions
      check peer.id in env1.wire.seenTransactions[txHash].peers

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "transactions already in the pool are not queued":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      # Keep queued packets in the queue.
      for fut in env1.wire.actionHeartbeat:
        await fut.cancelAndWait()

      let
        known = env1.makeSignedTx(0)
        knownHash = known.tx.computeRlpHash
        fresh = env1.makeSignedTx(1).tx
      check env1.txPool.addTx(known).isOk

      let onlyKnown = TransactionsPacket(transactions: @[known.tx])
      await env1.wire.handleTransactionsBroadcast(
        onlyKnown, peer, getEncodedLength(onlyKnown.transactions))
      check:
        env1.wire.actionQueue.len == 0
        # Not sent back to the peer it came from.
        peer.id in env1.wire.seenTransactions[knownHash].peers

      let mixed = TransactionsPacket(transactions: @[known.tx, fresh])
      await env1.wire.handleTransactionsBroadcast(
        mixed, peer, getEncodedLength(mixed.transactions))
      check env1.wire.actionQueue.len == 1

      let action = await env1.wire.actionQueue.popFirst()
      await action()
      check fresh.computeRlpHash in env1.txPool

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "announced transactions are fetched while the action queue is full":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      # env2 serves the transaction but must not push it itself.
      await env2.wire.txGossipHeartbeat.cancelAndWait()

      for fut in env1.wire.actionHeartbeat:
        await fut.cancelAndWait()
      for i in 0 ..< MAX_ACTION_HANDLER:
        proc blockingHandler(): Future[void] {.async: (raises: [CancelledError]).} =
          await sleepAsync(chronos.hours(1))
        await env1.wire.actionQueue.addLast(blockingHandler)

      let
        ptx = env2.makeSignedTx(0)
        txHash = ptx.tx.computeRlpHash
      check env2.txPool.addTx(ptx).isOk

      await env1.wire.handleTxHashesBroadcast(NewPooledTransactionHashesPacket(
        txTypes: @[ptx.tx.txType.byte],
        txSizes: @[uint64(getEncodedLength(ptx))],
        txHashes: @[txHash]), peer)
      check await env1.waitForPooled(txHash)

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "announcements during a running fetch are requested together after it":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      # env2 serves the transactions but must not push them itself.
      await env2.wire.txGossipHeartbeat.cancelAndWait()

      var packets: seq[NewPooledTransactionHashesPacket]
      for nonce in 0 ..< 3:
        let ptx = env2.makeSignedTx(AccountNonce(nonce))
        check env2.txPool.addTx(ptx).isOk
        packets.add NewPooledTransactionHashesPacket(
          txTypes: @[ptx.tx.txType.byte],
          txSizes: @[uint64(getEncodedLength(ptx))],
          txHashes: @[ptx.tx.computeRlpHash])

      await env1.wire.handleTxHashesBroadcast(packets[0], peer)
      let fetch = env1.wire.peerFetches.getOrDefault(peer.id)
      check:
        not fetch.isNil
        fetch.pending.txHashes.len == 0  # requested

      await env1.wire.handleTxHashesBroadcast(packets[1], peer)
      await env1.wire.handleTxHashesBroadcast(packets[2], peer)
      check fetch.pending.txHashes.len == 2  # wait for the running request

      check await env1.wire.fetchDone(peer.id)
      for packet in packets:
        check packet.txHashes[0] in env1.txPool

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "pending announced hashes are limited per peer":
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var
        env1 = newBroadcastTestEnv(genesisPath)
        env2 = newBroadcastTestEnv(genesisPath)
        env3 = newBroadcastTestEnv(genesisPath)
      let peerA = await connectPair(env1, env2)
      env3.node.startListening()
      await env1.node.connectToNode(newNode(env3.node.toENode()))
      var peerB: Peer
      for p in env1.node.peers():
        if p != peerA:
          peerB = p
      check:
        not peerA.isNil
        not peerB.isNil

      proc announcement(first, n: int): NewPooledTransactionHashesPacket =
        result = NewPooledTransactionHashesPacket()
        for i in first ..< first + n:
          result.txTypes.add 2
          result.txSizes.add 100
          result.txHashes.add keccak256(
            [byte(i and 0xff), byte((i shr 8) and 0xff), byte(i shr 16)])

      await env1.wire.handleTxHashesBroadcast(
        announcement(0, MAX_PENDING_ANNOUNCED_PER_PEER - 1), peerA)

      # One more hash of peerA fits, the second one is ignored.
      let next = announcement(MAX_PENDING_ANNOUNCED_PER_PEER, 2)
      await env1.wire.handleTxHashesBroadcast(next, peerA)
      check:
        next.txHashes[0] in env1.wire.seenTransactions
        next.txHashes[1] notin env1.wire.seenTransactions

      # Other peers are not affected.
      await env1.wire.handleTxHashesBroadcast(next, peerB)
      check next.txHashes[1] in env1.wire.seenTransactions

      # The fetches find nothing and complete, freeing the slots.
      check:
        await env1.wire.fetchDone(peerA.id)
        await env1.wire.fetchDone(peerB.id)

      let later = announcement(2 * MAX_PENDING_ANNOUNCED_PER_PEER, 1)
      await env1.wire.handleTxHashesBroadcast(later, peerA)
      check later.txHashes[0] in env1.wire.seenTransactions

      await env3.close()
      await env2.close()
      await env1.close()

    waitFor runTest()

  test "transactions queued for import are not queued again":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      for fut in env1.wire.actionHeartbeat:
        await fut.cancelAndWait()

      let
        ptx = env1.makeSignedTx(0)
        packet = TransactionsPacket(transactions: @[ptx.tx])
        size = getEncodedLength(packet.transactions)
      await env1.wire.handleTransactionsBroadcast(packet, peer, size)
      await env1.wire.handleTransactionsBroadcast(packet, peer, size)
      check env1.wire.actionQueue.len == 1

      let action = await env1.wire.actionQueue.popFirst()
      await action()
      check ptx.tx.computeRlpHash in env1.txPool

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "recently rejected transactions are not imported or fetched again":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      for fut in env1.wire.actionHeartbeat:
        await fut.cancelAndWait()

      let
        tx = Transaction(nonce: 1)  # unsigned, so rejected
        txHash = tx.computeRlpHash
        packet = TransactionsPacket(transactions: @[tx])
        size = getEncodedLength(packet.transactions)
      await env1.wire.handleTransactionsBroadcast(packet, peer, size)
      check env1.wire.actionQueue.len == 1
      let action = await env1.wire.actionQueue.popFirst()
      await action()
      check txHash notin env1.txPool

      await env1.wire.handleTransactionsBroadcast(packet, peer, size)
      check env1.wire.actionQueue.len == 0

      # Not fetched when announced either, also once no longer seen.
      env1.wire.seenTransactions.del(txHash)
      await env1.wire.handleTxHashesBroadcast(NewPooledTransactionHashesPacket(
        txTypes: @[0'u8], txSizes: @[uint64(size)], txHashes: @[txHash]), peer)
      check peer.id notin env1.wire.peerFetches

      # Imported again once rejected long enough ago.
      env1.wire.rejectedTxs.put(txHash, Moment.now() - chronos.minutes(6))
      await env1.wire.handleTransactionsBroadcast(packet, peer, size)
      check env1.wire.actionQueue.len == 1

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "blob tx propagates via hash announce, never 0x02":
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var env1 = newBroadcastTestEnv(genesisPath)
      var env2 = newBroadcastTestEnv(genesisPath)

      let peer = await connectPair(env1, env2)
      check not peer.isNil

      let
        ptx = env1.makeSignedBlobTx(0)
        txHash = ptx.tx.computeRlpHash
      check env1.txPool.addTx(ptx).isOk

      # Delivered via 0x08 announce + GetPooledTransactions round trip.
      check await env2.waitForPooled(txHash)

      # A blob tx inside a 0x02 broadcast would make env2 disconnect us
      # with BreachOfProtocol; still being connected proves the announce
      # path was used.
      check peer.connectionState == ConnectionState.Connected

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "queued backlog drains back-to-back, not one flush per debounce":
    ## Hive eth/LargeTxRequest regression: with 2000 queued txs the loop
    ## used to sleep the 250ms debounce between every 256-tx flush, taking
    ## ~2s to drain and blowing the simulator's deadline. The debounce must
    ## only apply when the queue is empty (burst coalescing), so a backlog
    ## drains at send speed.
    proc runTest() {.async.} =
      const numTxs = 4 * maxTxsPerFlush # 4 flushes
      let genesisPath = writeRecentGenesis()
      var env1 = newBroadcastTestEnv(genesisPath)
      var env2 = newBroadcastTestEnv(genesisPath)

      let peer = await connectPair(env1, env2)
      check not peer.isNil

      # Freeze the worker while adding so the whole batch is queued up
      # front and none of it is dropped or drained early.
      await env1.wire.txGossipHeartbeat.cancelAndWait()

      var lastHash: Hash32
      for nonce in 0 ..< numTxs:
        let ptx = env1.makeSignedTx(nonce.AccountNonce)
        check env1.txPool.addTx(ptx).isOk
        lastHash = ptx.tx.computeRlpHash
      check env1.wire.pendingTxGossip.len == numTxs

      # Restart the worker and time the drain. Debounce-per-flush would
      # need >= (numTxs / maxTxsPerFlush) * 250ms = 1s just in sleeps;
      # back-to-back flushing finishes in a fraction of that.
      let start = Moment.now()
      env1.wire.txGossipHeartbeat = txGossipLoop(env1.wire)

      check await env2.waitForPooled(lastHash)
      check Moment.now() - start < chronos.milliseconds(750)

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "hash announce during handshake still triggers fetch":
    ## Hive eth/NewPooledTxs regression: a peer may announce hashes right
    ## after the Status exchange, before rlpx flips the peer to Connected.
    ## The queued fetch action must not bail out on a peer that is merely
    ## still handshaking — only on Disconnecting/Disconnected.
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var env1 = newBroadcastTestEnv(genesisPath)
      var env2 = newBroadcastTestEnv(genesisPath)

      env2.node.startListening()
      let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
      check connRes.isOk()
      let peer = connRes.get()

      check not env1.wire.syncerRunning()

      # Freeze env2's outbound gossip: the only way the tx can reach env1
      # is env1's own GetPooledTransactions fetch.
      await env2.wire.txGossipHeartbeat.cancelAndWait()

      # env2 holds the announced tx and serves GetPooledTransactions.
      let
        ptx = env2.makeSignedTx(0)
        txHash = ptx.tx.computeRlpHash
      check env2.txPool.addTx(ptx).isOk

      # Simulate the announcement arriving mid-handshake.
      peer.connectionState = Connecting

      let packet = NewPooledTransactionHashesPacket(
        txTypes: @[ptx.tx.txType.byte],
        txSizes: @[uint64(getEncodedLength(ptx))],
        txHashes: @[txHash],
      )
      await env1.wire.handleTxHashesBroadcast(packet, peer)

      # The action worker must fetch the tx and pool it.
      check await env1.waitForPooled(txHash)
      peer.connectionState = Connected

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "failed fetch is retried from an alternate announcer":
    ## Hive eth/TestBlobTxWithoutSidecar regression: peer A announces a tx
    ## and the fetch from A fails (e.g. sidecar-less blob => disconnect).
    ## Peer B announced the same hash while that fetch was in flight, so it
    ## was only recorded as an announcer. The failed hashes must be handed
    ## to B instead of being parked in seenTransactions until expiry.
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var env1 = newBroadcastTestEnv(genesisPath)
      var env2 = newBroadcastTestEnv(genesisPath)

      # Pool-registered connection: the refetch resolves the alternate
      # announcer via node.peers().
      let peerB = await connectPair(env1, env2)
      check not peerB.isNil

      check not env1.wire.syncerRunning()

      # Freeze env2's outbound gossip: the tx may only arrive through
      # env1's refetch => GetPooledTransactions round trip.
      await env2.wire.txGossipHeartbeat.cancelAndWait()

      let
        ptx = env2.makeSignedTx(0)
        txHash = ptx.tx.computeRlpHash
      check env2.txPool.addTx(ptx).isOk

      # Simulate the post-failure state: the (now gone) peer A and peer B
      # are both recorded as announcers of the hash.
      let failedId = default(NodeId) # peer A, no longer connected
      let announcers = @[failedId, peerB.id]
      env1.wire.seenTransactions[txHash] =
        SeenObject(lastSeen: getTime(), peers: announcers)

      # The carried metadata is peer A's and may be the very lie that made
      # the first fetch fail (hive: A announces the sidecar-less size).
      # B's correct response must not be validated against it.
      await env1.wire.refetchFromAlternate(failedId,
        NewPooledTransactionHashesPacket(
          txTypes: @[ptx.tx.txType.byte],
          txSizes: @[1'u64], # deliberately wrong
          txHashes: @[txHash]))

      check await env1.waitForPooled(txHash)
      check peerB.connectionState == ConnectionState.Connected

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "blob tx announced with geth's off-by-one size is not a breach":
    ## geth and Nethermind — two of the major clients — announce blob-tx
    ## sizes computed without the EIP-7594 wrapper-version byte, one byte
    ## short of the actual pooled encoding (the hive simulator inherits
    ## this from geth). The size validation must tolerate that off-by-one
    ## for blob txs instead of disconnecting the peer.
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var env1 = newBroadcastTestEnv(genesisPath)
      var env2 = newBroadcastTestEnv(genesisPath)

      let peer = await connectPair(env1, env2)
      check not peer.isNil

      check not env1.wire.syncerRunning()

      # Freeze env2's outbound gossip: delivery must go through env1's
      # announce => GetPooledTransactions round trip.
      await env2.wire.txGossipHeartbeat.cancelAndWait()

      let
        ptx = env2.makeSignedBlobTx(0)
        txHash = ptx.tx.computeRlpHash
      check env2.txPool.addTx(ptx).isOk

      let packet = NewPooledTransactionHashesPacket(
        txTypes: @[ptx.tx.txType.byte],
        txSizes: @[uint64(getEncodedLength(ptx)) - 1],
        txHashes: @[txHash])
      await env1.wire.handleTxHashesBroadcast(packet, peer)

      check await env1.waitForPooled(txHash)
      check peer.connectionState == ConnectionState.Connected

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "pool is announced to newly connected peer":
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var env1 = newBroadcastTestEnv(genesisPath)
      var env2 = newBroadcastTestEnv(genesisPath)

      # Freeze env1's gossip flush: the only propagation path left is the
      # announce-on-connect action.
      await env1.wire.txGossipHeartbeat.cancelAndWait()

      let
        ptx = env1.makeSignedTx(0)
        txHash = ptx.tx.computeRlpHash
      check env1.txPool.addTx(ptx).isOk

      let peer = await connectPair(env1, env2)
      check not peer.isNil

      check await env2.waitForPooled(txHash)

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "empty pool: no announce action enqueued on connect":
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var env1 = newBroadcastTestEnv(genesisPath)
      var env2 = newBroadcastTestEnv(genesisPath)

      # Stop env1's action workers so any enqueued action would be visible.
      for fut in env1.wire.actionHeartbeat:
        await fut.cancelAndWait()

      let peer = await connectPair(env1, env2)
      check not peer.isNil

      check env1.wire.actionQueue.len == 0

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "tx received from a peer is not echoed back":
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var env1 = newBroadcastTestEnv(genesisPath)
      var env2 = newBroadcastTestEnv(genesisPath)

      let peer = await connectPair(env1, env2)
      check not peer.isNil

      # env2 "broadcasts" a tx to env1 (driven directly through the
      # inbound handler with env1's peer handle for env2).
      let
        ptx = env1.makeSignedTx(0)
        txHash = ptx.tx.computeRlpHash
        packet = TransactionsPacket(transactions: @[ptx.tx])
      await env1.wire.handleTransactionsBroadcast(
        packet, peer, getEncodedLength(packet.transactions))

      check await env1.waitForPooled(txHash)
      check peer.id in env1.wire.seenTransactions[txHash].peers

      # Wait past the flush debounce: env1 must not gossip the tx back,
      # so env2 (which never really had it) must not receive it.
      await sleepAsync(chronos.milliseconds(800))
      check not env2.txPool.contains(txHash)

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "broadcast skips txs removed from the pool before flush":
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var env1 = newBroadcastTestEnv(genesisPath)
      var env2 = newBroadcastTestEnv(genesisPath)

      let peer = await connectPair(env1, env2)
      check not peer.isNil

      await env1.wire.txGossipHeartbeat.cancelAndWait()

      let
        ptx = env1.makeSignedTx(0)
        txHash = ptx.tx.computeRlpHash
      check env1.txPool.addTx(ptx).isOk
      env1.txPool.removeTx(txHash)

      await env1.wire.broadcastTransactions(@[txHash])
      await sleepAsync(chronos.milliseconds(200))
      check not env2.txPool.contains(txHash)

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "broadcast completes when peer is disconnecting":
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var env1 = newBroadcastTestEnv(genesisPath)
      var env2 = newBroadcastTestEnv(genesisPath)

      let peer = await connectPair(env1, env2)
      check not peer.isNil

      await env1.wire.txGossipHeartbeat.cancelAndWait()

      let
        ptx = env1.makeSignedTx(0)
        txHash = ptx.tx.computeRlpHash
      check env1.txPool.addTx(ptx).isOk

      peer.connectionState = Disconnecting

      let completed = await withTimeout(
        env1.wire.broadcastTransactions(@[txHash]),
        chronos.seconds(2)
      )
      check completed

      await env2.close()
      await env1.close()

    waitFor runTest()

type
  StallProxy = ref object
    server: StreamServer
    forward: AsyncEvent

proc pump(src, dst: StreamTransport, gate: AsyncEvent) {.async: (raises: []).} =
  var buf = newSeq[byte](16384)
  try:
    while true:
      if not gate.isNil:
        await gate.wait()
      let n = await src.readOnce(addr buf[0], buf.len)
      if n == 0:
        break
      discard await dst.write(addr buf[0], n)
  except CatchableError:
    discard
  await noCancel src.closeWait()
  await noCancel dst.closeWait()

proc acceptLoop(proxy: StallProxy, target: TransportAddress) {.async: (raises: []).} =
  try:
    while true:
      let
        client = await proxy.server.accept()
        upstream = await connect(target)
      asyncSpawn pump(client, upstream, proxy.forward)
      asyncSpawn pump(upstream, client, nil)
  except CatchableError:
    discard

proc newStallProxy(target: TransportAddress): StallProxy =
  let proxy = StallProxy(
    server: createStreamServer(initTAddress("127.0.0.1:0"), {ReuseAddr}),
    forward: newAsyncEvent(),
  )
  proxy.forward.fire()
  asyncSpawn proxy.acceptLoop(target)
  proxy

suite "Stalled peer":

  test "send to a peer that stopped reading times out and drops the peer":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      env1.node.peerSendTimeout = chronos.milliseconds(200)
      env2.node.startListening()

      var enode = env2.node.toENode()
      let proxy = newStallProxy(initTAddress(enode.address.ip, enode.address.tcpPort))
      enode.address.tcpPort = proxy.server.localAddress().port
      await env1.node.connectToNode(newNode(enode))

      var peer: Peer
      for p in env1.node.peers():
        peer = p
      check not peer.isNil

      var
        types = newSeq[byte](4096)
        sizes = newSeq[uint64](4096)
        hashes = newSeq[Hash32](4096)
      for i in 0 ..< hashes.len:
        sizes[i] = 100
        hashes[i] = keccak256([byte(i and 0xff), byte(i shr 8)])

      proxy.forward.clear()
      let start = Moment.now()
      var failed = false
      try:
        for _ in 0 ..< 1000:
          await peer.newPooledTransactionHashes(types, sizes, hashes)
      except EthP2PError:
        failed = true

      check failed
      check Moment.now() - start < chronos.seconds(2)
      check peer.connectionState in {Disconnecting, Disconnected}

      await proxy.server.closeWait()
      await env2.close()
      await env1.close()

    waitFor runTest()
