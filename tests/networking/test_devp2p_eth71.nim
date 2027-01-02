# nimbus-execution-client
# Copyright (c) 2018-2027 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.used.}

import
  std/typetraits,
  unittest2,
  testutils,
  chronos,
  eth/[common, rlp],
  eth/common/block_access_lists_rlp,
  stew/[endians2, interval_set],
  ../../execution_chain/networking/p2p,
  ../../execution_chain/sync/wire_protocol,
  ../../execution_chain/sync/wire_protocol/eth/eth_handler {.all.},
  ../../execution_chain/sync/beacon/worker/blocks/blocks_fetch_bal,
  ../../execution_chain/sync/beacon/worker/headers/headers_fetch,
  ../../execution_chain/sync/beacon/worker/worker_desc,
  ../../execution_chain/core/chain/header_chain_cache,
  ../../execution_chain/core/chain/forked_chain,
  ../../execution_chain/db/core_db,
  ../../execution_chain/db/core_db/core_apps,
  ./stubloglevel,
  ./p2p_test_helper

const
  UNAVAILABLE_BAL_BYTES = @[0x80.byte]
  EMPTY_BAL_BYTES       = @[0xc0.byte]

proc seedBal(env: TestEnv, hash: Hash32, bal: BlockAccessList) =
  let balToStore: BlockAccessListRef = new BlockAccessList
  balToStore[] = bal

  env.chain.latestTxFrame.persistBlockAccessList(hash, balToStore)

func makeHash(i: int): Hash32 =
  keccak256(i.uint64.toBytesLE)

procSuite "devp2p eth/71 Tests":

  asyncTest "getBlockAccessLists - BAL unavailable":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    let
      req = BlockAccessListsRequest(blockHashes: @[default(Hash32)])
      respOpt = await eth.getBlockAccessLists(peer, req, timeout = chronos.seconds(3))
    check respOpt.isSome()

    let resp = respOpt.get()
    check resp.accessLists.len() == 1

    let balBytes = resp.accessLists[0]
    check:
      distinctBase(balBytes) == UNAVAILABLE_BAL_BYTES
      RlpBuf.encode(balBytes) == UNAVAILABLE_BAL_BYTES

    await env2.close()
    await env1.close()

  asyncTest "getBlockAccessLists - empty BAL available":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    let blockHash = makeHash(2)
    seedBal(env2, blockHash, default(BlockAccessList))

    let
      req = BlockAccessListsRequest(blockHashes: @[blockHash])
      respOpt = await eth.getBlockAccessLists(peer, req, timeout = chronos.seconds(3))
    check respOpt.isSome()

    let resp = respOpt.get()
    check resp.accessLists.len() == 1

    let balBytes = resp.accessLists[0].distinctBase()
    check:
      balBytes == EMPTY_BAL_BYTES
      BlockAccessList.decode(balBytes).expect("valid BAL") == default(BlockAccessList)

    await env2.close()
    await env1.close()

  asyncTest "getBlockAccessLists - non empty BAL available":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    let blockHash = makeHash(1)

    var bal: BlockAccessList = newSeq[AccountChanges](1)
    bal[0].address = Address.fromHex("0x1234567890123456789012345678901234567890")

    seedBal(env2, blockHash, bal)

    let
      req = BlockAccessListsRequest(blockHashes: @[blockHash])
      respOpt = await eth.getBlockAccessLists(peer, req, timeout = chronos.seconds(3))
    check respOpt.isSome()

    let resp = respOpt.get()
    check resp.accessLists.len() == 1

    let balBytes = resp.accessLists[0].distinctBase()
    check:
      balBytes.len() > 0
      BlockAccessList.decode(balBytes).expect("valid BAL") == bal

    await env2.close()
    await env1.close()

  asyncTest "getBlockAccessLists - mixed unavailable, empty and non empty BALs":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    let
      unavailableHash = makeHash(3)
      emptyHash       = makeHash(4)
      nonEmptyHash    = makeHash(5)

    let emptyBal = default(BlockAccessList)

    var nonEmptyBal: BlockAccessList = newSeq[AccountChanges](1)
    nonEmptyBal[0].address = Address.fromHex("0x1111111111111111111111111111111111111111")

    seedBal(env2, emptyHash, emptyBal)
    seedBal(env2, nonEmptyHash, nonEmptyBal)

    let
      req = BlockAccessListsRequest(
        blockHashes: @[unavailableHash, emptyHash, nonEmptyHash])
      respOpt = await eth.getBlockAccessLists(peer, req, timeout = chronos.seconds(3))
    check respOpt.isSome()

    let resp = respOpt.get()
    check resp.accessLists.len() == req.blockHashes.len()

    let
      unavailableBytes = resp.accessLists[0].distinctBase()
      emptyBytes = resp.accessLists[1].distinctBase()
      nonEmptyBytes = resp.accessLists[2].distinctBase()

    check:
      unavailableBytes == UNAVAILABLE_BAL_BYTES
      emptyBytes == EMPTY_BAL_BYTES
      BlockAccessList.decode(emptyBytes).expect("valid BAL") == emptyBal
      BlockAccessList.decode(nonEmptyBytes).expect("valid BAL") == nonEmptyBal

    await env2.close()
    await env1.close()

  asyncTest "getBlockAccessLists - MAX_BALS_SERVE cap":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    let numExtra = 4
    var hashes = newSeq[Hash32](MAX_BALS_SERVE + numExtra)
    for i in 0 ..< hashes.len:
      hashes[i] = makeHash(i)

    let
      req = BlockAccessListsRequest(blockHashes: hashes)
      respOpt = await eth.getBlockAccessLists(peer, req, timeout = chronos.seconds(3))
    check respOpt.isSome()

    let resp = respOpt.get()
    check resp.accessLists.len() == MAX_BALS_SERVE

    for balBytes in resp.accessLists:
      check distinctBase(balBytes) == UNAVAILABLE_BAL_BYTES

    await env2.close()
    await env1.close()

  asyncTest "getBlockAccessLists - empty request":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    let
      req = BlockAccessListsRequest(blockHashes: @[])
      respOpt = await eth.getBlockAccessLists(peer, req, timeout = chronos.seconds(3))
    check respOpt.isSome()
    check respOpt.get().accessLists.len() == 0

    await env2.close()
    await env1.close()

  asyncTest "getBlockAccessLists - SOFT_RESPONSE_LIMIT respected":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    # Build several large BALs so the cumulative payload exceeds SOFT_RESPONSE_LIMIT.
    const
      numSeeded = 5
      entriesPerBal = 30_000
    var
      hashes = newSeq[Hash32](numSeeded)
      bals = newSeq[BlockAccessList](numSeeded)

    let testAddress = Address.fromHex("0x1111111111111111111111111111111111111111")
    for i in 0 ..< numSeeded:
      hashes[i] = makeHash(100 + i)
      var bal = newSeq[AccountChanges](entriesPerBal)
      for j in 0 ..< entriesPerBal:
        bal[j].address = testAddress
      bals[i] = bal
      seedBal(env2, hashes[i], bal)

    let
      req = BlockAccessListsRequest(blockHashes: hashes)
      respOpt = await eth.getBlockAccessLists(peer, req, timeout = chronos.seconds(10))
    check respOpt.isSome()

    let resp = respOpt.get()
    check:
      resp.accessLists.len() > 0
      resp.accessLists.len() < numSeeded

    for i, balBytes in resp.accessLists:
      check BlockAccessList.decode(balBytes.distinctBase()).expect("valid BAL") == bals[i]

    await env2.close()
    await env1.close()

  asyncTest "fetchBlockAccessListsAll - every requested BAL is returned":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    const numSeeded = 3
    var
      hashes: seq[Hash32]
      bals: seq[BlockAccessList]
    for i in 1 .. numSeeded:
      var bal: BlockAccessList = newSeq[AccountChanges](1)
      bal[0].address.data[19] = i.byte

      let blockHash = makeHash(i)
      seedBal(env2, blockHash, bal)
      hashes.add blockHash
      bals.add bal

    let ctx = BeaconCtxRef()
    ctx.pool.hdrCache = HeaderChainRef()
    let buddy = BeaconPeerRef(peer: peer, ctx: ctx)
    buddy.only.supportsBal = true

    let
      req = BlockAccessListsRequest(blockHashes: hashes)
      raws = buddy.fetchBlockAccessListsAll(req)

    check raws.isSome()
    check raws.value.len() == numSeeded

    for i, balBytes in raws.value:
      check BlockAccessList.decode(balBytes.distinctBase()).expect("valid BAL") ==
        bals[i]

    await env2.close()
    await env1.close()

  asyncTest "fetchBlockAccessListsAll - single hash request":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    let blockHash = makeHash(1)
    var bal: BlockAccessList = newSeq[AccountChanges](1)
    bal[0].address = Address.fromHex("0x1234567890123456789012345678901234567890")
    seedBal(env2, blockHash, bal)

    let ctx = BeaconCtxRef()
    ctx.pool.hdrCache = HeaderChainRef()
    let buddy = BeaconPeerRef(peer: peer, ctx: ctx)
    buddy.only.supportsBal = true

    let
      req = BlockAccessListsRequest(blockHashes: @[blockHash])
      raws = buddy.fetchBlockAccessListsAll(req)

    check raws.isSome()
    check raws.value.len() == 1
    check BlockAccessList.decode(raws.value[0].distinctBase()).expect("valid BAL") ==
      bal

    await env2.close()
    await env1.close()

  asyncTest "getBlockHeaders":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    let
      req = BlockHeadersRequest(
        startBlock: BlockHashOrNumber(isHash: false, number: 0),
        maxResults: 1,
        skip: 0,
        reverse: false)
      respOpt = await peer.getBlockHeaders(req, timeout = chronos.seconds(3))
    check respOpt.isSome()

    let resp = respOpt.get()
    check:
      resp.headers.len() == 1
      resp.headers[0].number == 0

    await env2.close()
    await env1.close()

  asyncTest "a late or repeated response is dropped without decoding":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    # env2's handle of env1, once env2 registered the incoming connection.
    var back: Peer
    for _ in 0 ..< 100:
      for p in env2.node.peers():
        back = p
      if not back.isNil:
        break
      await sleepAsync(chronos.milliseconds(10))
    check not back.isNil

    let req = BlockHeadersRequest(
      startBlock: BlockHashOrNumber(isHash: false, number: 0),
      maxResults: 1,
      skip: 0,
      reverse: false)

    # env2's request 0 is answered, no request waits any more.
    check (await back.getBlockHeaders(req, timeout = chronos.seconds(3))).isSome()

    # A second answer, with headers that do not decode: env2 would
    # disconnect if it decoded them.
    await eth71.rlpxSendMessage(
      Responder(peer: peer, reqId: 0), BlockHeadersMsg, @[1'u64, 2'u64])

    # env2 handles the messages of a peer in order, so it handled the
    # response by the time it answers this request.
    let respOpt = await peer.getBlockHeaders(req, timeout = chronos.seconds(3))
    check:
      respOpt.isSome()
      peer.connectionState == Connected

    await env2.close()
    await env1.close()

  asyncTest "a response to a request never sent disconnects the sender":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    # Valid, empty headers: only the request id is wrong, env2 sent no request.
    await eth71.rlpxSendMessage(
      Responder(peer: peer, reqId: 99), BlockHeadersMsg, newSeq[Header]())

    var tries = 0
    while peer.connectionState notin {Disconnecting, Disconnected} and
        tries < 300:
      await sleepAsync(chronos.milliseconds(10))
      inc tries
    check peer.connectionState in {Disconnecting, Disconnected}

    await env2.close()
    await env1.close()

  asyncTest "fetchHeadersReversed - header must match the requested hash":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    # `env2` answers a header request by `requested` with a header that has
    # a different hash
    let
      requested = makeHash(7)
      served = Header(number: 1000)
    check served.computeBlockHash() != requested
    env2.chain.hashToBlock[requested] = BlockRef(header: served, hash: requested)

    let ctx = BeaconCtxRef()
    ctx.pool.hdrCache = HeaderChainRef()
    let
      buddy = BeaconPeerRef(peer: peer, ctx: ctx)
      rc = buddy.fetchHeadersReversed(BnRange.new(0u, 0u), requested)
    check rc.isErr()
    if rc.isErr():
      check rc.error == EValidationError

    await env2.close()
    await env1.close()

  asyncTest "getBlockBodies":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    let
      req = BlockBodiesRequest(blockHashes: @[env2.chain.latestHash])
      respOpt = await peer.getBlockBodies(req, timeout = chronos.seconds(3))
    check respOpt.isSome()

    let resp = respOpt.get()
    check:
      resp.bodies.len() == 1

    await env2.close()
    await env1.close()

  asyncTest "getBlockBodies and eth/69 getReceipts stop at the first unknown block":
    let
      env = newTestEnv()
      wire = EthWireRef(chain: env.chain)
      known = env.chain.latestHash
      req = @[known, makeHash(1), known]

    check:
      wire.getBlockBodies(req).len == 1
      wire.getStoredReceipts(req).len == 1

    await env.close()

  asyncTest "getPooledTransactions":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    let
      req = PooledTransactionsRequest(txHashes: @[makeHash(777)])
      respOpt = await peer.getPooledTransactions(req, timeout = chronos.seconds(3))
    check respOpt.isSome()

    let resp = respOpt.get()
    check resp.transactions.len() == 0

    await env2.close()
    await env1.close()

  asyncTest "blockRangeUpdate":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    await peer.blockRangeUpdate(
      BlockRangeUpdatePacket(
        earliest: 0,
        latest: 0,
        latestHash: default(Hash32)))

    # Verify the connection remains usable after sending BlockRangeUpdate.
    let
      req = BlockAccessListsRequest(blockHashes: @[default(Hash32)])
      respOpt = await eth.getBlockAccessLists(peer, req, timeout = chronos.seconds(3))
    check respOpt.isSome()

    await env2.close()
    await env1.close()

  asyncTest "other tasks run between the handling of a peer's received messages":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    var peer2: Peer
    # env2 registers the incoming peer a bit later.
    for _ in 0 ..< 300:
      for p in env2.node.peers():
        peer2 = p
      if not peer2.isNil:
        break
      await sleepAsync(chronos.milliseconds(10))
    check not peer2.isNil

    # The block number env2 keeps from the messages, sampled once per event
    # loop step.
    const n = 20'u64
    var latest: seq[uint64]
    proc observe() {.async.} =
      while peer2.state(eth71).latest < n:
        latest.add peer2.state(eth71).latest
        await sleepAsync(ZeroDuration)
      latest.add n
    let observer = observe()

    # Each send writes immediately, so all 20 are in env2's socket before
    # env2 reads any of them.
    for i in 1'u64 .. n:
      await peer.blockRangeUpdate(BlockRangeUpdatePacket(latest: i))
    check await observer.withTimeout(chronos.seconds(5))

    var maxStep = 0'u64
    for i in 1 ..< latest.len:
      maxStep = max(maxStep, latest[i] - latest[i - 1])
    check maxStep == 1

    await env2.close()
    await env1.close()

  asyncTest "getReceipts (eth70+ format)":
    var
      env1 = newTestEnv()
      env2 = newTestEnv()

    env2.node.startListening()

    let connRes = await env1.node.rlpxConnect(newNode(env2.node.toENode()))
    check connRes.isOk()

    let peer = connRes.get()
    check peer.supports(eth71)

    let
      req = ReceiptsRequest(blockHashes: @[makeHash(888)])
      respOpt = await peer.getReceipts(0'u64, req, timeout = chronos.seconds(3))
    check respOpt.isSome()

    # Unknown block: serving stops with an empty response. Per spec,
    # lastBlockIncomplete only signals a receipt list cut mid-block, so it
    # stays false here.
    let resp = respOpt.get()
    check:
      resp.receipts.len() == 0
      not resp.lastBlockIncomplete

    await env2.close()
    await env1.close()

  asyncTest "GetReceipts eth/70+ request decodes the spec wire format (flat fields)":
    # https://github.com/ethereum/devp2p/blob/master/caps/eth.md#getreceipts-0x0f
    # eth/70+ GetReceipts is [request-id, firstBlockReceiptIndex, [blockhash₁, ...]]
    # with the fields flat in the message list, NOT [request-id, [index, hashes]].
    # This is the encoding geth sends; decoding it as a nested object used to
    # raise BreachOfProtocol ("expected list").
    let
      # Wire format: [request-id, firstBlockReceiptIndex, [blockhash₁, ...]]
      bytes = RlpBuf.encode((0x42'u64, 7'u64, @[makeHash(1), makeHash(2)]))
      peer = Peer()
    var decoded = false
    eth70.rlpxWithPacketResponder(StoredReceipts70Request, peer,
        rlpFromBytes(bytes), [firstBlockReceiptIndex, blockHashes]):
      discard response
      check:
        packet.firstBlockReceiptIndex == 7'u64
        packet.blockHashes == @[makeHash(1), makeHash(2)]
      decoded = true
    check decoded

# Unit tests for the sync-side decoding of block access lists fetched from
# peers (`blocks_bal.decodeBlockAccessList`). A peer-supplied list is only
# trusted when it matches the hash committed in the (already validated) header.
suite "eth/71 sync block access list decoding":

  func balWithAddress(addrHex: string): BlockAccessList =
    result = newSeq[AccountChanges](1)
    result[0].address = Address.fromHex(addrHex)

  func headerForBal(bal: BlockAccessList): Header =
    Header(blockAccessListHash: Opt.some(computeBlockAccessListHash(bal)))

  test "unavailable marker (0x80) decodes to none":
    let header = headerForBal(default(BlockAccessList))
    check decodeBlockAccessList(
      RawBlockAccessList(UNAVAILABLE_BAL_BYTES), header).isNone()

  test "empty raw bytes decode to none":
    let header = headerForBal(default(BlockAccessList))
    check decodeBlockAccessList(
      RawBlockAccessList(newSeq[byte](0)), header).isNone()

  test "header without a bal hash decodes to none":
    let
      bal = balWithAddress("0x1234567890123456789012345678901234567890")
      raw = RawBlockAccessList(RlpBuf.encode(bal))
      header = Header(blockAccessListHash: Opt.none(Hash32))
    check decodeBlockAccessList(raw, header).isNone()

  test "valid empty bal (0xC0) decodes to an empty list":
    let
      bal = default(BlockAccessList)
      raw = RawBlockAccessList(RlpBuf.encode(bal))
      res = decodeBlockAccessList(raw, headerForBal(bal))
    check:
      res.isSome()
      res.get()[] == bal

  test "valid non-empty bal matching the header decodes":
    let
      bal = balWithAddress("0x1234567890123456789012345678901234567890")
      raw = RawBlockAccessList(RlpBuf.encode(bal))
      res = decodeBlockAccessList(raw, headerForBal(bal))
    check:
      res.isSome()
      res.get()[] == bal

  test "bal not matching the header hash is rejected":
    let
      bal = balWithAddress("0x1234567890123456789012345678901234567890")
      otherBal = balWithAddress("0x2222222222222222222222222222222222222222")
      raw = RawBlockAccessList(RlpBuf.encode(bal))
      # The header commits to a different list, so the peer-supplied one must be
      # discarded - otherwise a bad peer could stall syncing.
      header = headerForBal(otherBal)
    check decodeBlockAccessList(raw, header).isNone()

  test "malformed rlp decodes to none":
    let
      bal = balWithAddress("0x1234567890123456789012345678901234567890")
      header = headerForBal(bal)
      # A valid RLP string item where a list (the access list) is expected.
      raw = RawBlockAccessList(@[0x82'u8, 0x12, 0x34])
    check decodeBlockAccessList(raw, header).isNone()

# Unit tests for the eth/70+ GetReceipts continuation semantics
# (https://github.com/ethereum/devp2p/blob/master/caps/eth.md#getreceipts-0x0f):
# `firstBlockReceiptIndex` offsets into the FIRST block's receipt list, receipt
# lists are cut per receipt at the soft response limit, and a mid-block cut
# sets `lastBlockIncomplete` so the requester can resume.
suite "eth/70 GetReceipts continuation":

  # ~700 KiB per receipt: two fit under SOFT_RESPONSE_LIMIT (2 MiB), a third
  # does not, forcing a mid-block cut like hive's >10MiB LargeReceiptBlock.
  const bigLogSize = 700 * 1024

  proc makeReceipt(dataSize: int): StoredReceipt =
    StoredReceipt(
      receiptType: TxLegacy,
      status: true,
      cumulativeGasUsed: 21000,
      logs: @[Log(data: newSeq[byte](dataSize))],
    )

  proc makeReceipts(n, dataSize: int): seq[StoredReceipt] =
    for _ in 0 ..< n:
      result.add makeReceipt(dataSize)

  proc seedReceiptBlock(env: TestEnv, num: uint64,
                        receipts: seq[StoredReceipt]): Hash32 =
    ## Persist a canonical header + receipts straight into the database, so
    ## receiptsByBlockHash can find them once `wireAtBase` covers them,
    ## without importing a real block.
    let
      root = makeHash(int(10_000 + num))
      blockHash = makeHash(int(20_000 + num))
      header = Header(number: num, receiptsRoot: root)
    env.chain.baseTxFrame.persistHeader(blockHash, header).expect("persistHeader")
    env.chain.baseTxFrame.persistReceipts(root, receipts)
    blockHash

  proc wireAtBase(env: TestEnv, base: uint64): EthWireRef =
    ## Persist the seeded block `base` as the base, as era import leaves it.
    ## The FC serves blocks from disk only at or below base.
    let
      com = env.chain.com
      txFrame = com.db.baseTxFrame().txFrameBegin()
    txFrame.checkpoint(base, skipSnapshot = true)
    com.db.persist(txFrame)
    EthWireRef(chain: ForkedChainRef.init(com))

  test "large block is served in resumable chunks":
    let
      env = newTestEnv()
      receipts = makeReceipts(5, bigLogSize)
      blockHash = env.seedReceiptBlock(1000, receipts)
      wire = env.wireAtBase(1000)

    # First request: only two receipts fit, block is cut mid-list.
    let first = wire.getStoredReceipts70(StoredReceipts70Request(
      firstBlockReceiptIndex: 0, blockHashes: @[blockHash]))
    check:
      first.lastBlockIncomplete
      first.receipts.len == 1
      first.receipts[0] == receipts[0..1]

    # Resume from the number of receipts received so far.
    let second = wire.getStoredReceipts70(StoredReceipts70Request(
      firstBlockReceiptIndex: 2, blockHashes: @[blockHash]))
    check:
      second.lastBlockIncomplete
      second.receipts.len == 1
      second.receipts[0] == receipts[2..3]

    let third = wire.getStoredReceipts70(StoredReceipts70Request(
      firstBlockReceiptIndex: 4, blockHashes: @[blockHash]))
    check:
      not third.lastBlockIncomplete
      third.receipts.len == 1
      third.receipts[0] == receipts[4..4]

    waitFor env.close()

  test "continuation cursor covering the whole first block yields an empty positional entry":
    let
      env = newTestEnv()
      large = makeReceipts(5, bigLogSize)
      small = makeReceipts(2, 100)
      largeHash = env.seedReceiptBlock(1001, large)
      smallHash = env.seedReceiptBlock(1002, small)
      wire = env.wireAtBase(1002)

    # The requester already has all 5 receipts of the first block and asks
    # for the rest starting at that block (geth's TestGetLargeReceipts flow).
    let resp = wire.getStoredReceipts70(StoredReceipts70Request(
      firstBlockReceiptIndex: 5, blockHashes: @[largeHash, smallHash]))
    check:
      not resp.lastBlockIncomplete
      resp.receipts.len == 2
      resp.receipts[0].len == 0
      resp.receipts[1] == small

    waitFor env.close()

  test "mid-response cut across blocks sets lastBlockIncomplete":
    let
      env = newTestEnv()
      small = makeReceipts(2, 100)
      large = makeReceipts(5, bigLogSize)
      smallHash = env.seedReceiptBlock(1003, small)
      largeHash = env.seedReceiptBlock(1004, large)
      wire = env.wireAtBase(1004)

    let resp = wire.getStoredReceipts70(StoredReceipts70Request(
      firstBlockReceiptIndex: 0, blockHashes: @[smallHash, largeHash]))
    check:
      resp.lastBlockIncomplete
      resp.receipts.len == 2
      resp.receipts[0] == small
      resp.receipts[1] == large[0..1]

    waitFor env.close()

  test "unknown block stops serving to preserve positional correspondence":
    let
      env = newTestEnv()
      small = makeReceipts(2, 100)
      small2 = makeReceipts(3, 100)
      smallHash = env.seedReceiptBlock(1005, small)
      small2Hash = env.seedReceiptBlock(1006, small2)
      wire = env.wireAtBase(1006)

    let resp = wire.getStoredReceipts70(StoredReceipts70Request(
      firstBlockReceiptIndex: 0,
      blockHashes: @[smallHash, makeHash(31337), small2Hash]))
    check:
      not resp.lastBlockIncomplete
      resp.receipts.len == 1
      resp.receipts[0] == small

    waitFor env.close()

  test "":
    let
      env = newTestEnv()
      small = makeReceipts(1, 10)
      smallHash = env.seedReceiptBlock(1, small)
      wire = env.wireAtBase(1)
      request = BlockHeadersRequest(
        startBlock: BlockHashOrNumber(isHash: false, number: 0),
        maxResults: 0,
        skip: 0,
        reverse: false,
      )
      res = wire.getBlockHeaders(request)

    check res.len == 0

    waitFor env.close()
