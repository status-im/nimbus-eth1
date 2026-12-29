# nimbus-execution-client
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

## Tests for tx gossip: receiving, fetching and relaying transactions, and
## its limits.

{.used.}

import
  std/[json, os, sequtils, strutils, times],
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
  ../../execution_chain/core/pooled_txs_rlp,
  ../../execution_chain/sync/wire_protocol,
  ../../execution_chain/sync/wire_protocol/eth/eth_handler,
  ../../execution_chain/[conf, constants],
  ../transaction/[frame_proofs, tx_sender],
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

  # Pays for the frame transactions of `makeFrameTx`.
  framePayer = address"0x0000000000000000000000000000000000008142"
  # PUSH1 3 PUSH1 0 PUSH1 0 APPROVE: approves payment and execution
  framePayerCode = [0x60'u8, 0x03, 0x60, 0x00, 0x60, 0x00, 0xaa]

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

proc newBroadcastTestEnv(
    genesisPath = "", frameTxs = false): BroadcastTestEnv =
  ## `genesisPath` lets two-node tests share the exact same genesis file
  ## (the eth handshake rejects peers with a different genesis hash).
  ## TxSender accounts are derived deterministically, so both envs fund
  ## the same accounts and keep identical genesis state.
  ## `frameTxs` enables the fork of EIP-8141 and funds `framePayer`.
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
  if frameTxs:
    params.config.pragueTime = Opt.some(0.EthTime)
    params.config.osakaTime = Opt.some(0.EthTime)
    params.config.amsterdamTime = Opt.some(0.EthTime)
    params.config.bogotaTime = Opt.some(0.EthTime)
    params.genesis.alloc[framePayer] = GenesisAccount(
      balance: 1_000_000_000_000_000_000.u256,
      nonce: 1,
      code: @framePayerCode)
  let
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

proc fetchDone(
    wire: EthWireRef, peerId: NodeId, tries = 500
): Future[bool] {.async.} =
  ## Wait for the pooled transactions fetch of `peerId` to finish.
  var n = 0
  while peerId in wire.peerFetches and n < tries:
    await sleepAsync(chronos.milliseconds(10))
    inc n
  peerId notin wire.peerFetches

suite "Tx broadcast":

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

      # The handler calls complete without waiting, so the fetch they start
      # has not answered yet: its failure paths delete the seenTransactions
      # entry we are about to inspect.

      let
        txHashVal = default(Hash32)
        packet = NewPooledTransactionHashesPacket(
          txTypes: @[2.byte],
          txSizes: @[100.uint64],
          txHashes: @[txHashVal],
        )

      for _ in 0 ..< 5:
        await env1.wire.handleTxHashesBroadcast(packet, peer)

      check txHashVal in env1.wire.seenTransactions
      check env1.wire.seenTransactions.peek(txHashVal).get().peers == @[peer.id]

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
        txHashVal = default(Hash32)
        packet = NewPooledTransactionHashesPacket(
          txTypes: @[2.byte],
          txSizes: @[100.uint64],
          txHashes: @[txHashVal],
        )

      await env1.wire.handleTxHashesBroadcast(packet, peer)
      # The announcement claimed the dedupe slot.
      check txHashVal in env1.wire.seenTransactions

      # env2 holds no such transaction, so it answers with an empty list.
      check await env1.wire.fetchDone(peer.id)

      # Slot released, so a later announcement can retrigger the fetch.
      check txHashVal notin env1.wire.seenTransactions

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

  test "seen transactions cleanup works while entries are inserted":
    ## The cleanup must not await while it iterates `seenTransactions`, as
    ## announcement handlers insert entries meanwhile. Checks that expired
    ## entries are removed and the inserted ones kept.
    proc runTest() {.async.} =
      let env = newBroadcastTestEnv()

      # Take over scheduling: stop the auto-started ticker.
      await env.wire.tickerHeartbeat.cancelAndWait()

      # A bucket of one token, refilled every 5 ms: each awaitQuota of the
      # cleanup suspends, and the inserts below run meanwhile.
      env.wire.quota = TokenBucket.new(1, chronos.milliseconds(5))

      proc mkHash(i: int): Hash32 =
        var a: array[32, byte]
        a[0] = byte(i and 0xff)
        a[1] = byte((i shr 8) and 0xff)
        a.to(Hash32)

      # Populate with expired entries so the cleanup scan/deletion does work.
      let expiredAt = getTime() - initDuration(minutes = 25)
      for i in 0 ..< 32:
        env.wire.seenTransactions.put(mkHash(i),
          SeenObject(firstSeen: expiredAt, peers: @[]))

      # Make tickerLoop take its cleanup branch promptly: a short (but not-yet-
      # finished) cleanupTimer is kept and fires quickly; a long brUpdateTimer
      # never wins the `race()`. tickerLoop runs synchronously up to its
      # first await, so these assignments are seen before the timers are read.
      env.wire.cleanupTimer = sleepAsync(chronos.milliseconds(50))
      env.wire.brUpdateTimer = sleepAsync(chronos.hours(1))

      # Concurrently insert fresh entries while the cleanup runs, mimicking a
      # handleTxHashesBroadcast dispatch landing during a yield.
      proc mutator() {.async: (raises: [CancelledError]).} =
        for i in 0 ..< 40:
          await sleepAsync(chronos.milliseconds(5))
          env.wire.seenTransactions.put(mkHash(1000 + i),
            SeenObject(firstSeen: getTime(), peers: @[]))

      let
        mutatorFut = mutator()
        tl = tickerLoop(env.wire)

      # Wait for the cleanup to remove the last expired entry.
      var waited = 0
      while mkHash(31) in env.wire.seenTransactions and waited < 300:
        await sleepAsync(chronos.milliseconds(10))
        inc waited
      await mutatorFut
      await tl.cancelAndWait()

      for i in 0 ..< 32:
        check mkHash(i) notin env.wire.seenTransactions
      for i in 0 ..< 40:
        check mkHash(1000 + i) in env.wire.seenTransactions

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

proc makeFrameTx(env: BroadcastTestEnv, variant: byte): Transaction =
  ## A frame transaction of `framePayer` with a secp256k1 proof. Those made with
  ## another `variant` have another valid proof, and the same transaction hash.
  Transaction(
    txType: TxEip8141,
    chainId: env.chain.com.chainId,
    nonce: 1,
    maxFeePerGas: 10_000_000_000.u256,
    maxPriorityFeePerGas: 1_000_000_000.u256,
    sender: framePayer,
    frames: @[TransactionFrame(
      mode: VERIFY_MODE,
      flags: APPROVE_PAYMENT_FLAG + APPROVE_EXECUTION_FLAG,
      target: Opt.some(framePayer),
      gasLimit: 50_000)]
  ).withSecp256k1Proofs([env.sender.getAccount(0).key], variant)

proc waitForPooled(env: BroadcastTestEnv, txHashVal: Hash32,
                   tries = 300): Future[bool] {.async.} =
  var waited = 0
  while not env.txPool.contains(txHashVal) and waited < tries:
    await sleepAsync(chronos.milliseconds(10))
    inc waited
  env.txPool.contains(txHashVal)

proc announcement(first, n: int): NewPooledTransactionHashesPacket =
  ## `n` type 2 announcements of distinct hashes, from `first` on.
  func hash(i: int): Hash32 =
    keccak256([byte(i and 0xff), byte((i shr 8) and 0xff), byte(i shr 16)])
  NewPooledTransactionHashesPacket(
    txTypes: newSeqWith(n, 2'u8),
    txSizes: newSeqWith(n, 100'u64),
    txHashes: toSeq(first ..< first + n).mapIt(hash(it)))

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
        txHashVal = tx_hash.computeTxHash(ptx.tx)
      check env1.txPool.addTx(ptx).isOk

      # With a single peer the sqrt subset is that peer: full 0x02 send.
      check await env2.waitForPooled(txHashVal)
      check txHashVal in env1.wire.seenTransactions
      check peer.id in env1.wire.seenTransactions.peek(txHashVal).get().peers

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "known transactions record the sender, new ones are imported":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      let
        known = env1.makeSignedTx(0)
        knownHash = tx_hash.computeTxHash(known.tx)
        fresh = env1.makeSignedTx(1).tx
      check env1.txPool.addTx(known).isOk

      await env1.wire.handleTransactionsBroadcast(
        TransactionsPacket(transactions: @[known.tx, fresh]), peer)
      check:
        # Not sent back to the peer it came from.
        peer.id in env1.wire.seenTransactions.peek(knownHash).get().peers
        tx_hash.computeTxHash(fresh) in env1.txPool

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
          txSizes: @[uint64(RlpBuf.len(ptx))],
          txHashes: @[tx_hash.computeTxHash(ptx.tx)])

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

  test "recently rejected transactions are not imported or fetched again":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      let
        tx = Transaction(nonce: 1)  # unsigned, so rejected
        txHashVal = tx_hash.computeTxHash(tx)
        packet = TransactionsPacket(transactions: @[tx])
      await env1.wire.handleTransactionsBroadcast(packet, peer)
      check:
        txHashVal notin env1.txPool
        txHashVal in env1.wire.rejectedTxs

      # Skipped: a new rejection would update when it was rejected.
      let rejectedAt = Moment.now() - chronos.minutes(1)
      env1.wire.rejectedTxs.put(txHashVal, rejectedAt)
      await env1.wire.handleTransactionsBroadcast(packet, peer)
      check env1.wire.rejectedTxs.peek(txHashVal).get() == rejectedAt

      # Not fetched when announced either, also once no longer seen.
      env1.wire.seenTransactions.del(txHashVal)
      await env1.wire.handleTxHashesBroadcast(NewPooledTransactionHashesPacket(
        txTypes: @[0'u8], txSizes: @[uint64(RlpBuf.len(tx))],
        txHashes: @[txHashVal]), peer)
      check peer.id notin env1.wire.peerFetches

      # Imported, and rejected, again once rejected long enough ago.
      env1.wire.rejectedTxs.put(txHashVal, Moment.now() - chronos.minutes(6))
      await env1.wire.handleTransactionsBroadcast(packet, peer)
      check env1.wire.rejectedTxs.peek(txHashVal).get() > rejectedAt

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "a frame transaction is requested and served by its payload hash":
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var
        env1 = newBroadcastTestEnv(genesisPath, frameTxs = true)
        env2 = newBroadcastTestEnv(genesisPath, frameTxs = true)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      # env2 serves the transaction but must not push it itself.
      await env2.wire.txGossipHeartbeat.cancelAndWait()

      let
        tx = env2.makeFrameTx(variant = 1)
        txHashVal = tx_hash.computeTxHash(tx)
        payloadHash = tx.computeWireHash
      check:
        payloadHash != txHashVal
        env2.txPool.addTx(tx).isOk

      template announce(hash: Hash32) =
        await env1.wire.handleTxHashesBroadcast(
          NewPooledTransactionHashesPacket(
            txTypes: @[tx.txType.byte],
            txSizes: @[uint64(getEncodedLength(tx))],
            txHashes: @[hash]), peer)
        check await env1.wire.fetchDone(peer.id)

      # The transaction hash does not identify it to peers, as the variants
      # with other proofs share it: nothing is served for it.
      announce(txHashVal)
      check txHashVal notin env1.txPool

      announce(payloadHash)
      check:
        txHashVal in env1.txPool
        env1.txPool.containsWireHash(payloadHash)
        peer.id in env1.wire.seenTransactions.peek(payloadHash).get().peers

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "a frame transaction variant is dropped and remembered by its payload hash":
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var
        env1 = newBroadcastTestEnv(genesisPath, frameTxs = true)
        env2 = newBroadcastTestEnv(genesisPath, frameTxs = true)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      let
        tx = env1.makeFrameTx(variant = 1)
        variant = env1.makeFrameTx(variant = 2)
        txHashVal = tx_hash.computeTxHash(tx)
        payloadHash = tx.computeWireHash
        variantHash = variant.computeWireHash
      check:
        tx_hash.computeTxHash(variant) == txHashVal
        variantHash != payloadHash
        env1.txPool.addTx(tx).isOk

      # Pushed to the peer, which is tracked by the payload hash.
      check:
        await env2.waitForPooled(txHashVal)
        env2.txPool.containsWireHash(payloadHash)
        peer.id in env1.wire.seenTransactions.peek(payloadHash).get().peers
        txHashVal notin env1.wire.seenTransactions

      # The pool does not hold this payload, so the variant is imported, and
      # dropped for its transaction hash.
      await env1.wire.handleTransactionsBroadcast(
        TransactionsPacket(transactions: @[variant]), peer)
      check:
        env1.txPool.containsWireHash(payloadHash)
        not env1.txPool.containsWireHash(variantHash)
        variantHash in env1.wire.rejectedTxs
        peer.id in env1.wire.seenTransactions.peek(variantHash).get().peers
        # Rejecting one variant does not reject another.
        payloadHash notin env1.wire.rejectedTxs
        txHashVal notin env1.wire.rejectedTxs

      # Not fetched when announced either, also once no longer seen.
      env1.wire.seenTransactions.del(variantHash)
      await env1.wire.handleTxHashesBroadcast(NewPooledTransactionHashesPacket(
        txTypes: @[variant.txType.byte],
        txSizes: @[uint64(getEncodedLength(variant))],
        txHashes: @[variantHash]), peer)
      check peer.id notin env1.wire.peerFetches

      # The pooled transaction itself is skipped, not rejected.
      await env1.wire.handleTransactionsBroadcast(
        TransactionsPacket(transactions: @[tx]), peer)
      check payloadHash notin env1.wire.rejectedTxs

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "a frame transaction with a forged proof does not keep out the valid one":
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var
        env1 = newBroadcastTestEnv(genesisPath, frameTxs = true)
        env2 = newBroadcastTestEnv(genesisPath, frameTxs = true)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      let tx = env1.makeFrameTx(variant = 1)
      var forged = tx
      forged.frames[0].data[^1] = forged.frames[0].data[^1] xor 1
      let
        txHashVal = tx_hash.computeTxHash(tx)
        forgedHash = forged.computeWireHash
      check tx_hash.computeTxHash(forged) == txHashVal

      await env1.wire.handleTransactionsBroadcast(
        TransactionsPacket(transactions: @[forged]), peer)
      check:
        txHashVal notin env1.txPool
        forgedHash in env1.wire.rejectedTxs

      await env1.wire.handleTransactionsBroadcast(
        TransactionsPacket(transactions: @[tx]), peer)
      check:
        env1.txPool.containsWireHash(tx.computeWireHash)
        not env1.txPool.containsWireHash(forgedHash)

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
        txHashVal = tx_hash.computeTxHash(ptx.tx)
      check env1.txPool.addTx(ptx).isOk

      # Delivered via 0x08 announce + GetPooledTransactions round trip.
      check await env2.waitForPooled(txHashVal)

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
        lastHash = tx_hash.computeTxHash(ptx.tx)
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
    ## The fetch must not bail out on a peer that is merely still
    ## handshaking — only on Disconnecting/Disconnected.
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
        txHashVal = tx_hash.computeTxHash(ptx.tx)
      check env2.txPool.addTx(ptx).isOk

      # Simulate the announcement arriving mid-handshake.
      peer.connectionState = Connecting

      let packet = NewPooledTransactionHashesPacket(
        txTypes: @[ptx.tx.txType.byte],
        txSizes: @[uint64(RlpBuf.len(ptx))],
        txHashes: @[txHashVal],
      )
      await env1.wire.handleTxHashesBroadcast(packet, peer)

      # The fetch must get the tx and pool it.
      check await env1.waitForPooled(txHashVal)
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
        txHashVal = tx_hash.computeTxHash(ptx.tx)
      check env2.txPool.addTx(ptx).isOk

      # Simulate the post-failure state: the (now gone) peer A and peer B
      # are both recorded as announcers of the hash.
      let failedId = default(NodeId) # peer A, no longer connected
      let announcers = @[failedId, peerB.id]
      env1.wire.seenTransactions.put(txHashVal,
        SeenObject(firstSeen: getTime(), peers: announcers))

      # The carried metadata is peer A's and may be the very lie that made
      # the first fetch fail (hive: A announces the sidecar-less size).
      # B's correct response must not be validated against it.
      await env1.wire.refetchFromAlternate(failedId,
        NewPooledTransactionHashesPacket(
          txTypes: @[ptx.tx.txType.byte],
          txSizes: @[1'u64], # deliberately wrong
          txHashes: @[txHashVal]))

      check await env1.waitForPooled(txHashVal)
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
        txHashVal = tx_hash.computeTxHash(ptx.tx)
      check env2.txPool.addTx(ptx).isOk

      let packet = NewPooledTransactionHashesPacket(
        txTypes: @[ptx.tx.txType.byte],
        txSizes: @[uint64(RlpBuf.len(ptx)) - 1],
        txHashes: @[txHashVal])
      await env1.wire.handleTxHashesBroadcast(packet, peer)

      check await env1.waitForPooled(txHashVal)
      check peer.connectionState == ConnectionState.Connected

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "a blob tx fetched before the tx filling its nonce gap is fetched again":
    proc runTest() {.async.} =
      let genesisPath = writeRecentGenesis()
      var env1 = newBroadcastTestEnv(genesisPath)
      var env2 = newBroadcastTestEnv(genesisPath)

      let peer = await connectPair(env1, env2)
      check not peer.isNil
      await env2.wire.txGossipHeartbeat.cancelAndWait()

      let
        ptx0 = env2.makeSignedBlobTx(0)
        ptx1 = env2.makeSignedBlobTx(1)
        hash1 = tx_hash.computeTxHash(ptx1.tx)
      check:
        env2.txPool.addTx(ptx0).isOk
        env2.txPool.addTx(ptx1).isOk

      template announce(ptx: PooledTransaction) =
        await env1.wire.handleTxHashesBroadcast(NewPooledTransactionHashesPacket(
          txTypes: @[ptx.tx.txType.byte],
          txSizes: @[uint64(RlpBuf.len(ptx))],
          txHashes: @[tx_hash.computeTxHash(ptx.tx)]), peer)

      # Fetched first, and rejected for the nonce gap
      announce(ptx1)
      var tries = 0
      while env1.wire.seenTransactions.peek(hash1).isSome and tries < 300:
        await sleepAsync(chronos.milliseconds(10))
        inc tries
      check hash1 notin env1.txPool

      announce(ptx0)
      check await env1.waitForPooled(tx_hash.computeTxHash(ptx0.tx))
      announce(ptx1)
      check await env1.waitForPooled(hash1)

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
        txHashVal = tx_hash.computeTxHash(ptx.tx)
      check env1.txPool.addTx(ptx).isOk

      let peer = await connectPair(env1, env2)
      check not peer.isNil

      check await env2.waitForPooled(txHashVal)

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
        txHashVal = tx_hash.computeTxHash(ptx.tx)
        packet = TransactionsPacket(transactions: @[ptx.tx])
      await env1.wire.handleTransactionsBroadcast(packet, peer)

      check await env1.waitForPooled(txHashVal)
      check peer.id in env1.wire.seenTransactions.peek(txHashVal).get().peers

      # Wait past the flush debounce: env1 must not gossip the tx back,
      # so env2 (which never really had it) must not receive it.
      await sleepAsync(chronos.milliseconds(800))
      check not env2.txPool.contains(txHashVal)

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
        txHashVal = tx_hash.computeTxHash(ptx.tx)
      check env1.txPool.addTx(ptx).isOk
      env1.txPool.removeTx(txHashVal)

      await env1.wire.broadcastTransactions(@[txHashVal])
      await sleepAsync(chronos.milliseconds(200))
      check not env2.txPool.contains(txHashVal)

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
        txHashVal = tx_hash.computeTxHash(ptx.tx)
      check env1.txPool.addTx(ptx).isOk

      peer.connectionState = Disconnecting

      let completed = await withTimeout(
        env1.wire.broadcastTransactions(@[txHashVal]),
        chronos.seconds(2)
      )
      check completed

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "pooled transactions are looked up for a limited number of hashes":
    proc runTest() {.async.} =
      let env = newBroadcastTestEnv()
      await env.wire.txGossipHeartbeat.cancelAndWait()

      let
        ptx = env.makeSignedTx(0)
        known = tx_hash.computeTxHash(ptx.tx)
      check env.txPool.addTx(ptx).isOk

      var unknown: seq[Hash32]
      for i in 1 .. MAX_TXS_SERVE:
        var a: array[32, byte]
        a[0] = byte(i and 0xff)
        a[1] = byte(i shr 8)
        unknown.add a.to(Hash32)

      # The known hash is served while it is within the lookup limit.
      check:
        env.wire.getPooledTransactions(
          unknown[0 ..< MAX_TXS_SERVE - 1] & known).len == 1
        env.wire.getPooledTransactions(unknown & known).len == 0

      await env.close()

    waitFor runTest()

proc announcementOf(h: Hash32): NewPooledTransactionHashesPacket =
  NewPooledTransactionHashesPacket(
    txTypes: @[2'u8], txSizes: @[100'u64], txHashes: @[h])

proc fakePeer(wire: EthWireRef, i: int): Peer =
  ## Enough of a peer for the announcement handler. Its fetch is marked as
  ## running, so none is started.
  let peer = Peer(remote: Node(id: i.u256))
  wire.peerFetches[peer.id] = PeerFetchRef(
    pending: NewPooledTransactionHashesPacket(),
    loop: Future[void].Raising([CancelledError]).init("fake fetch"))
  peer

suite "Seen transactions bounds":

  test "seen transactions beyond the table size evict the oldest":
    proc runTest() {.async.} =
      let env = newBroadcastTestEnv()
      env.wire.seenTransactions = LruCache[Hash32, SeenObject].init(4)

      let peer = env.wire.fakePeer(1)
      for n in 0 ..< 4:
        await env.wire.handleTxHashesBroadcast(
          announcementOf(keccak256([byte n])), peer)
      # Announced again, which does not make it newer.
      await env.wire.handleTxHashesBroadcast(
        announcementOf(keccak256([byte 0])), env.wire.fakePeer(2))
      await env.wire.handleTxHashesBroadcast(
        announcementOf(keccak256([byte 4])), peer)

      check:
        env.wire.seenTransactions.len == 4
        keccak256([byte 0]) notin env.wire.seenTransactions
        keccak256([byte 1]) in env.wire.seenTransactions
        keccak256([byte 4]) in env.wire.seenTransactions

      await env.close()

    waitFor runTest()

  test "announcing a seen transaction again does not extend its lifetime":
    proc runTest() {.async.} =
      let
        env = newBroadcastTestEnv()
        h = keccak256([byte 1])
      env.wire.seenTransactions.put(h, SeenObject(
        firstSeen: getTime() - initDuration(minutes = 21), peers: @[]))

      await env.wire.handleTxHashesBroadcast(
        announcementOf(h), env.wire.fakePeer(1))
      check h in env.wire.seenTransactions

      await env.wire.cleanupSeenTransactions()
      check h notin env.wire.seenTransactions

      await env.close()

    waitFor runTest()

  test "a seen transaction records a limited number of peers":
    proc runTest() {.async.} =
      let env = newBroadcastTestEnv()

      let h = keccak256([byte 1])
      for i in 1 .. MAX_SEEN_PEERS + 4:
        await env.wire.handleTxHashesBroadcast(
          announcementOf(h), env.wire.fakePeer(i))
      check env.wire.seenTransactions.peek(h).get().peers.len == MAX_SEEN_PEERS

      await env.close()

    waitFor runTest()

proc unsignedTxs(first, n: int): TransactionsPacket =
  ## Distinct transactions that addTx rejects.
  let txs = toSeq(first ..< first + n).mapIt(Transaction(nonce: it.uint64))
  TransactionsPacket(transactions: txs)

suite "Tx gossip rate limits":

  test "a peer announcing faster than its rate is delayed, other peers are not":
    proc runTest() {.async.} =
      let
        env = newBroadcastTestEnv()
        peerA = env.wire.fakePeer(1)
        peerB = env.wire.fakePeer(2)

      # A rate limit of 10 hashes that only the test refills.
      let hashes = TokenBucket.new(10, ZeroDuration)
      env.wire.peerQuotas.put(peerA.id, PeerGossipQuota(
        txs: TokenBucket.new(10, ZeroDuration), hashes: hashes,
        importTime: TokenBucket.new(1_000_000, ZeroDuration)))

      let
        fromA = announcement(0, 20)
        fromB = announcement(100, 20)
        throttled = env.wire.handleTxHashesBroadcast(fromA, peerA)
      await env.wire.handleTxHashesBroadcast(fromB, peerB)
      check:
        not throttled.finished()
        fromA.txHashes[0] notin env.wire.seenTransactions
        fromB.txHashes[0] in env.wire.seenTransactions

      hashes.replenish(10)
      await throttled
      check fromA.txHashes[0] in env.wire.seenTransactions

      await env.close()

    waitFor runTest()

  test "pushed transactions and announced hashes have separate rate limits":
    proc runTest() {.async.} =
      let
        env = newBroadcastTestEnv()
        peer = env.wire.fakePeer(1)
        txs = TokenBucket.new(10, ZeroDuration)
      env.wire.peerQuotas.put(peer.id, PeerGossipQuota(
        txs: txs, hashes: TokenBucket.new(10, ZeroDuration),
        importTime: TokenBucket.new(1_000_000, ZeroDuration)))

      # Uses up the transactions limit.
      await env.wire.handleTransactionsBroadcast(unsignedTxs(0, 10), peer)
      let throttled =
        env.wire.handleTransactionsBroadcast(unsignedTxs(10, 1), peer)

      # Announcements are not held up by it.
      let announced = env.wire.handleTxHashesBroadcast(
        announcementOf(keccak256([byte 1])), peer)
      check:
        await announced.withTimeout(chronos.seconds(5))
        keccak256([byte 1]) in env.wire.seenTransactions
        not throttled.finished()

      txs.replenish(1)
      await throttled

      await env.close()

    waitFor runTest()

  test "rejected transactions are charged to the import time budget":
    proc runTest() {.async.} =
      let
        env = newBroadcastTestEnv()
        budget = TokenBucket.new(1, ZeroDuration)  # refilled by the test only
      check budget.tryConsume(1)
      env.wire.importBudget = budget

      let running = env.wire.handleTransactionsBroadcast(
        unsignedTxs(0, 2), env.wire.fakePeer(1))
      await sleepAsync(chronos.milliseconds(50))
      check not running.finished()

      var tries = 0
      while not running.finished() and tries < 100:
        budget.replenish(1_000_000)
        await sleepAsync(chronos.milliseconds(1))
        inc tries
      check running.finished()

      await env.close()

    waitFor runTest()

  test "a peer over its import time share is delayed, other peers are not":
    proc runTest() {.async.} =
      let
        env = newBroadcastTestEnv()
        peerA = env.wire.fakePeer(1)
        peerB = env.wire.fakePeer(2)
        importTime = TokenBucket.new(1, ZeroDuration)  # refilled by the test only
      check importTime.tryConsume(1)
      env.wire.peerQuotas.put(peerA.id, PeerGossipQuota(
        txs: TokenBucket.new(10, ZeroDuration),
        hashes: TokenBucket.new(10, ZeroDuration),
        importTime: importTime))

      let throttled =
        env.wire.handleTransactionsBroadcast(unsignedTxs(0, 2), peerA)
      await env.wire.handleTransactionsBroadcast(unsignedTxs(100, 2), peerB)
      check not throttled.finished()

      var tries = 0
      while not throttled.finished() and tries < 100:
        importTime.replenish(1_000_000)
        await sleepAsync(chronos.milliseconds(1))
        inc tries
      check throttled.finished()

      await env.close()

    waitFor runTest()

  test "a peer waiting for its import time share holds back no transactions":
    proc runTest() {.async.} =
      let
        env = newBroadcastTestEnv()
        peerA = env.wire.fakePeer(1)
        peerB = env.wire.fakePeer(2)
        importTime = TokenBucket.new(1, ZeroDuration)  # refilled by the test only
        tx0 = env.makeSignedTx(0).tx
        tx1 = env.makeSignedTx(1).tx
      check importTime.tryConsume(1)
      env.wire.peerQuotas.put(peerA.id, PeerGossipQuota(
        txs: TokenBucket.new(10, ZeroDuration),
        hashes: TokenBucket.new(10, ZeroDuration),
        importTime: importTime))

      # A waits after importing tx0, with tx1 still to import.
      let throttled = env.wire.handleTransactionsBroadcast(
        TransactionsPacket(transactions: @[tx0, tx1]), peerA)
      check tx_hash.computeTxHash(tx0) in env.txPool

      await env.wire.handleTransactionsBroadcast(
        TransactionsPacket(transactions: @[tx1]), peerB)
      check:
        not throttled.finished()
        tx_hash.computeTxHash(tx1) in env.txPool

      var tries = 0
      while not throttled.finished() and tries < 100:
        importTime.replenish(1_000_000)
        await sleepAsync(chronos.milliseconds(1))
        inc tries
      check throttled.finished()

      await env.close()

    waitFor runTest()

  test "imports of fetched transactions are charged to the serving peer":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      # env2 serves the transactions but must not push them itself.
      await env2.wire.txGossipHeartbeat.cancelAndWait()

      let importTime = TokenBucket.new(1, ZeroDuration)  # refilled by the test only
      check importTime.tryConsume(1)
      env1.wire.peerQuotas.put(peer.id, PeerGossipQuota(
        txs: TokenBucket.new(10, ZeroDuration),
        hashes: TokenBucket.new(10, ZeroDuration),
        importTime: importTime))

      let packet = NewPooledTransactionHashesPacket()
      for nonce in 0 ..< 2:
        let ptx = env2.makeSignedTx(AccountNonce(nonce))
        check env2.txPool.addTx(ptx).isOk
        packet.txTypes.add ptx.tx.txType.byte
        packet.txSizes.add uint64(RlpBuf.len(ptx))
        packet.txHashes.add tx_hash.computeTxHash(ptx.tx)

      # The first import uses up the share: the fetch waits before the second.
      await env1.wire.handleTxHashesBroadcast(packet, peer)
      check await env1.waitForPooled(packet.txHashes[0])
      await sleepAsync(chronos.milliseconds(50))
      check packet.txHashes[1] notin env1.txPool

      var tries = 0
      while peer.id in env1.wire.peerFetches and tries < 100:
        importTime.replenish(1_000_000)
        await sleepAsync(chronos.milliseconds(10))
        inc tries
      check:
        peer.id notin env1.wire.peerFetches
        packet.txHashes[1] in env1.txPool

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

proc waitDisconnected(peer: Peer): Future[bool] {.async.} =
  var tries = 0
  while peer.connectionState notin {Disconnecting, Disconnected} and
      tries < 300:
    await sleepAsync(chronos.milliseconds(10))
    inc tries
  peer.connectionState in {Disconnecting, Disconnected}

suite "Tx gossip message limits":

  test "Transactions with too many transactions disconnect the sender":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      # At the limit the message is processed: the transactions are marked
      # as seen, then rejected by the pool.
      await peer.transactions(newSeq[Transaction](MAX_TXS_BROADCAST))
      let txHashVal = tx_hash.computeTxHash(Transaction())
      var tries = 0
      while txHashVal notin env2.wire.seenTransactions and tries < 300:
        await sleepAsync(chronos.milliseconds(10))
        inc tries
      check:
        txHashVal in env2.wire.seenTransactions
        peer.connectionState == Connected

      await peer.transactions(newSeq[Transaction](MAX_TXS_BROADCAST + 1))
      check await peer.waitDisconnected()

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "NewPooledTransactionHashes with too many hashes disconnects the sender":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      const n = MAX_TX_HASH_ANNOUNCE + 1
      var hashes = newSeq[Hash32](n)
      for i in 0 ..< n:
        hashes[i] = keccak256([byte(i and 0xff), byte(i shr 8)])
      await peer.newPooledTransactionHashes(
        newSeq[byte](n), newSeq[uint64](n), hashes)
      check await peer.waitDisconnected()

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "announcement with differing list lengths disconnects the sender":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      await peer.newPooledTransactionHashes(
        @[0'u8], @[100'u64, 100], @[keccak256([byte 1])])
      check await peer.waitDisconnected()

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "PooledTransactions with too many transactions disconnects the sender":
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      await Responder(peer: peer, reqId: 1).pooledTransactions(
        newSeq[PooledTransaction](MAX_POOLED_TXS_REQUEST + 1))
      check await peer.waitDisconnected()

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "tx gossip is not decoded while the node is syncing":
    proc runTest() {.async.} =
      # The genesis timestamp is old, so the nodes count as syncing.
      var
        env1 = newBroadcastTestEnv(baseGenesisFile)
        env2 = newBroadcastTestEnv(baseGenesisFile)
      let peer = await connectPair(env1, env2)
      check:
        not peer.isNil
        env2.wire.syncerRunning()

      # The item counts pass the checks before decoding, the items do not
      # decode: env2 would disconnect if it decoded them.
      block:
        await eth71.rlpxSendMessage(peer, TransactionMsg, @[1'u64, 2'u64])
      block:
        await eth71.rlpxSendMessage(peer, NewPooledTransactionHashesMsg,
          @[2'u8], @[100'u64], @[@[1'u8, 2, 3]])

      # env2 handles the messages of a peer in order, so it handled both by
      # the time it answers this request.
      let respOpt = await peer.getBlockHeaders(BlockHeadersRequest(
        startBlock: BlockHashOrNumber(isHash: false, number: 0),
        maxResults: 1), timeout = chronos.seconds(3))
      check:
        respOpt.isSome()
        peer.connectionState == Connected

      await env2.close()
      await env1.close()

    waitFor runTest()

  test "announced transactions are fetched in requests of limited size":
    ## The responder serves at most 256 transactions per request, so a
    ## larger request leaves the rest unfetched.
    proc runTest() {.async.} =
      setupEnvPair(env1, env2)
      let peer = await connectPair(env1, env2)
      check not peer.isNil

      # env2 serves the transactions but must not push them itself.
      await env2.wire.txGossipHeartbeat.cancelAndWait()

      let packet = NewPooledTransactionHashesPacket()
      for acc in 0 ..< 10:
        for nonce in 0 ..< 30:
          let ptx = env2.makeSignedTx(AccountNonce(nonce), acc)
          check env2.txPool.addTx(ptx).isOk
          packet.txTypes.add ptx.tx.txType.byte
          packet.txSizes.add uint64(RlpBuf.len(ptx))
          packet.txHashes.add tx_hash.computeTxHash(ptx.tx)
      check packet.txHashes.len > MAX_POOLED_TXS_REQUEST

      await env1.wire.handleTxHashesBroadcast(packet, peer)

      var tries = 0
      while env1.txPool.len < packet.txHashes.len and tries < 300:
        await sleepAsync(chronos.milliseconds(10))
        inc tries
      check env1.txPool.len == packet.txHashes.len

      await env2.close()
      await env1.close()

    waitFor runTest()
