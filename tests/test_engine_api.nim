# Nimbus
# Copyright (c) 2024-2027 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

import
  std/times,
  eth/common,
  json_rpc/rpcclient,
  json_rpc/rpcserver,
  unittest2

from web3/engine_api import
  engine_getPayloadV3,
  engine_getPayloadBodiesByRangeV1,
  engine_getPayloadBodiesByRangeV2

import
  eth/common/keys,
  ../execution_api/conversions,
  ../execution_api/execution_types,
  ../execution_api/execution_api,
  ../execution_chain/rpc,
  ../execution_chain/conf,
  ../execution_chain/common,
  ../execution_chain/transaction,
  ../execution_chain/core/chain,
  ../execution_chain/core/chain/forked_chain/chain_branch,
  ../execution_chain/core/tx_pool,
  ../execution_chain/db/core_db/memory_only,
  ../execution_chain/beacon/beacon_engine,
  ../execution_chain/beacon/payload_conv,
  ../execution_chain/beacon/api_handler,
  ../execution_chain/beacon/web3_eth_conv,
  ../execution_api/engine_client,
   ./shared_data/eip8282data

type
  TestEnv = ref object
    com    : CommonRef
    server : RpcHttpServer
    client : RpcHttpClient
    chain  : ForkedChainRef
    txPool : TxPoolRef
    beaconEngine: BeaconEngineRef

  NewPayloadV4Params* = object
    payload*: ExecutionPayload
    expectedBlobVersionedHashes*: Opt[seq[Hash32]]
    parentBeaconBlockRoot*: Opt[Hash32]
    executionRequests*: Opt[seq[seq[byte]]]

  TestSpec = object
    name: string
    fork: HardFork
    genesisFile: string
    baseDistance: Opt[uint64]
    persistBatchSize: Opt[uint64]
    testProc: proc(env: TestEnv): Result[void, string]

NewPayloadV4Params.useDefaultSerializationIn EthJson

const
  defaultGenesisFile = "tests/customgenesis/engine_api_genesis.json"
  mekongGenesisFile = "tests/customgenesis/mekong.json"
  wdAddress = address"0xf6c3a9edc1afa0ad5b720e4d42e1437c43d3b3ff"

let
  # Deterministic test signer, funded in the default genesis (see setupEnv) so
  # that a valid transaction can be injected into the tx pool.
  testSenderKey = PrivateKey.fromHex(
    "0x4646464646464646464646464646464646464646464646464646464646464646").expect(
    "valid private key")
  testSender = testSenderKey.toPublicKey().to(Address)

proc setupConfig(genesisFile: string): ExecutionClientConf =
  makeConfig(@[
    "--network:" & genesisFile,
    "--listen-address: 127.0.0.1",
  ])

proc setupCom(config: ExecutionClientConf, params: NetworkParams): CommonRef =
  CommonRef.new(
    newCoreDbRef DefaultDbMemory,
    params
  )

proc setupClient(port: Port): RpcHttpClient =
  let client = newRpcHttpClient()
  waitFor client.connect("127.0.0.1", port, false)
  return client

proc setupEnv(spec: TestSpec): TestEnv =
  doAssert(spec.fork >= MergeFork)

  let
    genesisFile = if spec.genesisFile.len > 0: spec.genesisFile
                  else: defaultGenesisFile
    config = setupConfig(genesisFile)
    params = config.computeNetworkParams()

  if spec.fork >= Shanghai:
    params.config.shanghaiTime = Opt.some(0.EthTime)

  if spec.fork >= Cancun:
    params.config.cancunTime = Opt.some(0.EthTime)

  if spec.fork >= Prague:
    params.config.pragueTime = Opt.some(0.EthTime)

  if spec.fork >= Osaka:
    params.config.osakaTime = Opt.some(0.EthTime)

  if spec.fork >= Amsterdam:
    params.config.bpo1Time = Opt.some(0.EthTime)
    params.config.bpo2Time = Opt.some(0.EthTime)
    params.config.amsterdamTime = Opt.some(0.EthTime)
    params.genesis.alloc[BUILDER_DEPOSIT_CONTRACT_ADDRESS] = GenesisAccount(code: builderDepositRequestCode)
    params.genesis.alloc[BUILDER_EXIT_CONTRACT_ADDRESS] = GenesisAccount(code: builderExitRequestCode)

  # Fund the test signer only for the default genesis, so tests that rely on a
  # fixed genesis/block hash (e.g. the mekong canonical test) are unaffected.
  if genesisFile == defaultGenesisFile:
    params.genesis.alloc[testSender] =
      GenesisAccount(balance: 1_000_000_000_000_000_000.u256)
    params.genesis.alloc[wdAddress] =
      GenesisAccount(balance: 1_000_000_000_000_000_000.u256)

  let
    baseDistance = spec.baseDistance.get(128'u64)
    persistBatchSize = spec.persistBatchSize.get(4'u64)
    com   = setupCom(config, params)
    chain = ForkedChainRef.init(com,
              baseDistance = baseDistance,
              persistBatchSize = persistBatchSize)
    txPool = TxPoolRef.new(chain)

  let
    server = newRpcHttpServerWithParams("127.0.0.1:0").valueOr:
      echo "Failed to create rpc server: ", error
      quit(QuitFailure)
    beaconEngine = BeaconEngineRef.new(txPool)
    serverApi = newServerAPI(txPool)

  setupServerAPI(serverApi, server, new AccountsManager)
  setupEngineAPI(beaconEngine, server)

  server.start()

  let
    client = setupClient(server.localAddress[0].port)

  TestEnv(
    com    : com,
    server : server,
    client : client,
    chain  : chain,
    txPool : txPool,
    beaconEngine: beaconEngine,
  )

proc close(env: TestEnv) =
  waitFor env.client.close()
  waitFor env.server.closeWait()
  waitFor env.beaconEngine.stop()
  waitFor env.chain.flushBaseLoop()
  env.txPool.dispose()

proc runBasicCycleTest(env: TestEnv): Result[void, string] =
  let
    client = env.client
    header = ? client.latestHeader()
    update = ForkchoiceState(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
      withdrawals:           Opt.some(newSeq[WithdrawalV1]()),
    )
    fcuRes = ? client.forkchoiceUpdated(Version.V1, update, Opt.some(attr))
    payload = ? client.getPayload(Version.V1, fcuRes.payloadId.get)
    npRes = ? client.newPayloadV1(payload.executionPayload)

  discard ? client.forkchoiceUpdated(Version.V1, ForkchoiceState(
    headBlockHash: npRes.latestValidHash.get
  ))
  let bn = ? client.blockNumber()

  if bn != 1:
    return err("Expect returned block number: 1, got: " & $bn)

  ok()

proc exchangeCapabilitiesTest(env: TestEnv): Result[void, string] =
  let
    none = ? env.client.exchangeCapabilities(@[])
    one = ? env.client.exchangeCapabilities(@["engine_newPayloadV1"])
  if "engine_getPayloadV1" notin none:
    return err("Expect EL methods, got: " & $none)
  if one != none:
    return err("Expect the same methods for any CL list, got: " & $one)
  ok()

proc makeSignedTx(env: TestEnv, nonce: AccountNonce = 0): Transaction =
  # A valid, includable legacy tx from the funded test signer.
  let tx = Transaction(
    txType:   TxLegacy,
    chainId:  env.com.chainId,
    nonce:    nonce,
    gasPrice: 30_000_000_000.u256,
    gasLimit: 70_000.GasInt,
    to:       Opt.some(default(Address)),
    value:    1.u256,
  )
  signTransaction(tx, testSenderKey, eip155 = true)

proc waitForLatestBuild(env: TestEnv, id: Bytes8) =
  # getPayload serves the newest *finished* build, so let the rebuild that the
  # last fcU scheduled complete before asking for the payload.
  while not env.beaconEngine.payloadBuildFinished(id).get(true):
    poll()

proc runPayloadRebuildTest(env: TestEnv): Result[void, string] =
  # Calling forkchoiceUpdated repeatedly with identical payload attributes must
  # rebuild the payload from a fresh transaction environment each time. This
  # guards a regression where a rebuild for the same slot reused the previous
  # pack's dirtied ledger state: on the second build every pooled tx then failed
  # the nonce check, so the body came out empty, yet the header still committed
  # to the first pack's accumulators.
  #
  # We prove it by building the SAME payload twice from the SAME pool (several
  # includable txs sitting in it the whole time): both builds must produce the
  # identical, non-empty block, and newPayload must accept it as valid.
  const numTxs = 5
  let
    client = env.client
    header = ? client.latestHeader()
    update = ForkchoiceState(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
      withdrawals:           Opt.some(newSeq[WithdrawalV1]()),
    )

  # Seed the pool with several valid transactions (consecutive nonces) before
  # any build.
  for nonce in 0 ..< numTxs:
    env.txPool.addTx(env.makeSignedTx(nonce.AccountNonce)).isOkOr:
      return err("Failed to add tx " & $nonce & " to pool: " & $error)

  # First FCU: builds a payload that includes the pooled txs.
  let
    fcuRes1 = ? client.forkchoiceUpdated(Version.V1, update, Opt.some(attr))
    id1     = fcuRes1.payloadId.get
    payload1 = ? client.getPayload(Version.V1, id1)

  if payload1.executionPayload.transactions.len != numTxs:
    return err("Expected " & $numTxs & " txs in first build, got: " &
      $payload1.executionPayload.transactions.len)

  # Second FCU with the SAME attributes and the SAME pool: must rebuild from a
  # fresh state and again include every tx. If the second pack reused the first
  # pack's dirtied ledger, the txs would fail their nonce checks and the body
  # would come out empty.
  let
    fcuRes2 = ? client.forkchoiceUpdated(Version.V1, update, Opt.some(attr))
    id2     = fcuRes2.payloadId.get
  env.waitForLatestBuild(id2)
  let payload2 = ? client.getPayload(Version.V1, id2)

  if payload2.executionPayload.transactions.len != numTxs:
    return err("Rebuild dropped txs: expected " & $numTxs & " txs, got " &
      $payload2.executionPayload.transactions.len)

  # Same head, same attributes, same txs -> byte-identical block.
  if payload2.executionPayload.blockHash != payload1.executionPayload.blockHash:
    return err("Rebuilt block differs from first build: " &
      payload1.executionPayload.blockHash.toHex & " vs " &
      payload2.executionPayload.blockHash.toHex)

  # The rebuilt block must be self-consistent: newPayload validates the header's
  # gasUsed/stateRoot/receiptsRoot against the actual body, which would fail if
  # the header committed to a stale (empty-body) pack.
  let npRes = ? client.newPayloadV1(payload2.executionPayload)
  if npRes.status != PayloadExecutionStatus.valid:
    return err("Rebuilt block rejected by newPayload: " & $npRes.status &
      " err: " & npRes.validationError.get(""))

  ok()

proc runStaleFirstBuildTest(env: TestEnv): Result[void, string] =
  # CLs send forkchoiceUpdated with the same payload attributes more than once
  # per proposal: early (right after importing the parent, pool still empty)
  # and again shortly before getPayload. Each fcU must rebuild, and getPayload
  # must serve the newest finished build: the older one while the rebuild is
  # still in flight, the rebuild once it is done. Otherwise the node keeps
  # proposing the early, empty payload.
  const numTxs = 3
  let
    ben = env.beaconEngine
    header = env.chain.latestHeader
    update = ForkchoiceStateV1(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    # No withdrawals: the handler is driven directly (below), so the attrs
    # must already be V1-shaped for a pre-Shanghai fcU V1.
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
    )

  # Drive the engine handler directly (not over HTTP) so the event loop only
  # runs the builder when the test lets it.
  template fcU(): Bytes8 =
    let res = try:
        waitFor ben.forkchoiceUpdated(Version.V1, update, Opt.some(attr))
      except CatchableError as exc:
        return err("forkchoiceUpdated failed: " & exc.msg)
    res.payloadId.valueOr:
      return err("Expected payloadId in fcU response")

  template txsServed(id: Bytes8): int =
    let bundle = (waitFor ben.getPayloadBundle(id)).valueOr:
      return err("getPayloadBundle returned none")
    bundle.payload.transactions.len

  # Early fcU with an empty pool; nothing built yet, so getPayload waits for
  # this first build.
  let id = fcU()
  if txsServed(id) != 0:
    return err("Expected the early build to be empty")

  # Txs arrive between the early fcU and the proposal.
  for nonce in 0 ..< numTxs:
    env.txPool.addTx(env.makeSignedTx(nonce.AccountNonce)).isOkOr:
      return err("Failed to add tx " & $nonce & " to pool: " & $error)

  # Pre-proposal fcU with identical attributes schedules a rebuild.
  if fcU() != id:
    return err("Identical attributes must map to the same payloadId")

  # Rebuild still in flight: the older build is served without waiting.
  if txsServed(id) != 0:
    return err("Expected the older build while the rebuild is in flight")
  if ben.payloadBuildFinished(id) != Opt.some(false):
    return err("getPayload must not wait for an in-flight rebuild")

  # Rebuild done: it replaces the older build.
  env.waitForLatestBuild(id)
  let served = txsServed(id)
  if served != numTxs:
    return err("Stale payload served: expected " & $numTxs & " txs, got " &
      $served)

  ok()

proc runBackgroundBuildTest(env: TestEnv): Result[void, string] =
  # forkchoiceUpdated must schedule the payload build in the background and
  # respond with the payloadId immediately; getPayload awaits the result.
  const numTxs = 3
  let
    ben = env.beaconEngine
    header = env.chain.latestHeader
    update = ForkchoiceStateV1(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    # No withdrawals: the handler is driven directly (below), so the attrs
    # must already be V1-shaped for a pre-Shanghai fcU V1.
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
    )

  for nonce in 0 ..< numTxs:
    env.txPool.addTx(env.makeSignedTx(nonce.AccountNonce)).isOkOr:
      return err("Failed to add tx " & $nonce & " to pool: " & $error)

  # Drive the engine handler directly (not over HTTP) so that we can observe
  # the build state right after the fcU response future completes.
  let fcuRes = try:
      waitFor ben.forkchoiceUpdated(Version.V1, update, Opt.some(attr))
    except CatchableError as exc:
      return err("forkchoiceUpdated failed: " & exc.msg)

  if fcuRes.payloadId.isNone:
    return err("Expected payloadId in fcU response")

  # The fcU response completed before the builder ran: the build future must
  # still be pending (the worker parks on idleAsync before assembling, and the
  # event loop hasn't been driven since waitFor returned).
  let
    id = fcuRes.payloadId.get
    finished = ben.payloadBuildFinished(id).valueOr:
      return err("No build tracked for payloadId")
  if finished:
    return err("Payload build completed before fcU response was returned")

  let bundle = (waitFor ben.getPayloadBundle(id)).valueOr:
    return err("getPayloadBundle returned none")

  if bundle.payload.transactions.len != numTxs:
    return err("Expected " & $numTxs & " txs in payload, got: " &
      $bundle.payload.transactions.len)

  ok()

proc runUnknownPayloadTest(env: TestEnv): Result[void, string] =
  # getPayload for a payloadId that was never scheduled must fail with
  # the unknown-payload error code.
  let
    client = env.client
    id = Bytes8([1'u8, 2, 3, 4, 5, 6, 7, 8])
    res = client.getPayload(Version.V1, id)

  if res.isOk:
    return err("getPayload should fail for unknown payloadId")

  if $engineApiUnknownPayload notin res.error:
    return err("expect error code " & $engineApiUnknownPayload &
      ", got: " & res.error)

  ok()

proc runZeroFinalizedHashSyncTest(env: TestEnv): Result[void, string] =
  var notified = false
  let hc = HeaderChainRef.init(env.chain)
  hc.start(proc() = notified = true)
  defer: hc.destroy()

  let
    client = env.client
    header = ? client.latestHeader()
    update = ForkchoiceState(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
    )
    fcuRes = ? client.forkchoiceUpdated(Version.V1, update, Opt.some(attr))
    bundle = ? client.getPayload(Version.V1, fcuRes.payloadId.get)

  # Block 2 on top of block 1, which is never sent to the EL.
  var payload = bundle.executionPayload
  payload.parentHash = payload.blockHash
  payload.blockNumber = w3Qty(2'u64)
  payload.blockHash =
    payload.blockHeader(Opt.none(Hash32), Opt.none(Hash32)).computeBlockHash

  let npRes = ? client.newPayloadV1(payload)
  if npRes.status != PayloadExecutionStatus.syncing:
    return err("newPayload should return syncing, got: " & $npRes.status)

  let fcuRes2 = ? client.forkchoiceUpdated(Version.V1, ForkchoiceState(
    headBlockHash: payload.blockHash
  ))
  if fcuRes2.payloadStatus.status != PayloadExecutionStatus.syncing:
    return err("forkchoiceUpdated should return syncing, got: " &
      $fcuRes2.payloadStatus.status)

  if not notified:
    return err("No header chain session was started")
  if hc.state != collecting:
    return err("Header chain should be collecting, got: " & $hc.state)
  if hc.head.number != 2:
    return err("Header chain head should be block 2, got: " & $hc.head.number)

  ok()

proc hugeBlockNumberSyncTest(env: TestEnv): Result[void, string] =
  let hc = HeaderChainRef.init(env.chain)
  hc.start(proc() = discard)
  defer: hc.destroy()

  let
    client = env.client
    header = ? client.latestHeader()
    fcuRes = ? client.forkchoiceUpdated(Version.V1,
      ForkchoiceState(headBlockHash: header.computeBlockHash),
      Opt.some(PayloadAttributes(timestamp: w3Qty(getTime().toUnix + 1))))
    bundle = ? client.getPayload(Version.V1, fcuRes.payloadId.get)

  # The parent is unknown, so the block number cannot be validated
  var payload = bundle.executionPayload
  payload.parentHash = payload.blockHash
  payload.blockNumber = w3Qty(1'u64 shl 63)
  payload.blockHash =
    payload.blockHeader(Opt.none(Hash32), Opt.none(Hash32)).computeBlockHash

  discard ? client.newPayloadV1(payload)
  let res = ? client.forkchoiceUpdated(Version.V1,
    ForkchoiceState(headBlockHash: payload.blockHash))
  if res.payloadStatus.status != PayloadExecutionStatus.syncing:
    return err("forkchoiceUpdated should return syncing, got: " &
      $res.payloadStatus.status)

  ok()

proc payloadIdTargetGasLimitTest(env: TestEnv): Result[void, string] =
  let
    header = ? env.client.latestHeader()
    update = ForkchoiceState(headBlockHash: header.computeBlockHash)
  var attr = PayloadAttributes(
    timestamp:             w3Qty(getTime().toUnix + 1),
    withdrawals:           Opt.some(newSeq[WithdrawalV1]()),
    parentBeaconBlockRoot: Opt.some(default(Hash32)),
    slotNumber:            Opt.some(w3Qty(1'u64)),
    targetGasLimit:        Opt.some(w3Qty(60_000_000'u64)),
  )
  let first = ? env.client.forkchoiceUpdated(Version.V4, update, Opt.some(attr))
  attr.targetGasLimit = Opt.some(w3Qty(100_000_000'u64))
  let second = ? env.client.forkchoiceUpdated(Version.V4, update, Opt.some(attr))

  if first.payloadId == second.payloadId:
    return err("Expect distinct payloadIds for distinct targetGasLimits")
  ok()

proc runSiblingHeadPayloadTest(env: TestEnv): Result[void, string] =
  # Regression: when two VALID sibling payloads exist at the same height, the
  # payload built for a forkchoiceUpdated carrying attributes must sit on the
  # fcU headBlockHash, not on whichever sibling happened to be imported last.
  # The build parent used to be ForkedChain.latest (the most recently imported
  # block), so getPayload returned a payload with the wrong parent hash and the
  # consensus client refused to sign it, missing the proposal.
  let
    client = env.client
    genesisHeader = ? client.latestHeader()
    genesisHash = genesisHeader.computeBlockHash
    update = ForkchoiceState(
      headBlockHash: genesisHash
    )
    time = getTime().toUnix
    attrA = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
      withdrawals:           Opt.some(newSeq[WithdrawalV1]()),
    )
  var attrB = attrA
  attrB.prevRandao = Bytes32 EMPTY_UNCLE_HASH

  # Build two distinct sibling payloads on top of genesis.
  let
    fcuResA  = ? client.forkchoiceUpdated(Version.V1, update, Opt.some(attrA))
    payloadA = (? client.getPayload(Version.V1, fcuResA.payloadId.get)).executionPayload
    fcuResB  = ? client.forkchoiceUpdated(Version.V1, update, Opt.some(attrB))
    payloadB = (? client.getPayload(Version.V1, fcuResB.payloadId.get)).executionPayload

  if payloadA.blockHash == payloadB.blockHash:
    return err("Expected two distinct sibling payloads")

  let npResA = ? client.newPayloadV1(payloadA)
  if npResA.status != PayloadExecutionStatus.valid:
    return err("newPayload(A) should be valid, got: " & $npResA.status)

  let npResB = ? client.newPayloadV1(payloadB)
  if npResB.status != PayloadExecutionStatus.valid:
    return err("newPayload(B) should be valid, got: " & $npResB.status)

  # Sibling B was imported last. Request a payload on top of sibling A.
  let
    attrC = PayloadAttributes(
      timestamp:             w3Qty(time + 2),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
      withdrawals:           Opt.some(newSeq[WithdrawalV1]()),
    )
    updateC = ForkchoiceState(
      headBlockHash: payloadA.blockHash,
      finalizedBlockHash: genesisHash,
    )
    fcuResC  = ? client.forkchoiceUpdated(Version.V1, updateC, Opt.some(attrC))
    payloadC = (? client.getPayload(Version.V1, fcuResC.payloadId.get)).executionPayload

  if payloadC.parentHash != payloadA.blockHash:
    return err("Payload must be built on the fcU head " &
      payloadA.blockHash.toHex & ", got parent: " & payloadC.parentHash.toHex)

  if uint64(payloadC.blockNumber) != 2:
    return err("Expected block number 2, got: " & $payloadC.blockNumber)

  ok()

proc runNewPayloadV4Test(env: TestEnv): Result[void, string] =
  let
    client = env.client
    header = ? client.latestHeader()
    update = ForkchoiceState(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
      withdrawals:           Opt.some(newSeq[WithdrawalV1]()),
      parentBeaconBlockRoot: Opt.some(default(Hash32))
    )
    fcuRes = ? client.forkchoiceUpdated(Version.V3, update, Opt.some(attr))
    payload = ? client.getPayload(Version.V4, fcuRes.payloadId.get)
    res = ? client.newPayloadV4(payload.executionPayload,
      Opt.some(default(seq[Hash32])),
      attr.parentBeaconBlockRoot,
      payload.executionRequests)

  if res.status != PayloadExecutionStatus.valid:
    return err("res.status should equals to PayloadExecutionStatus.valid")

  if res.latestValidHash.isNone or
     res.latestValidHash.get != payload.executionPayload.blockHash:
    return err("lastestValidHash mismatch")

  if res.validationError.isSome:
    return err("validationError should empty")

  ok()

proc newPayloadV4ParamsTest(env: TestEnv): Result[void, string] =
  const
    paramsFiles = [
      "tests/engine_api/newPayloadV4_invalid_blockhash.json",
      "tests/engine_api/newPayloadV4_requests_order.json"
    ]

  for paramsFile in paramsFiles:
    let
      client = env.client
      params = EthJson.loadFile(paramsFile, NewPayloadV4Params)
      res = ?client.newPayloadV4(
        params.payload,
        params.expectedBlobVersionedHashes,
        params.parentBeaconBlockRoot,
        params.executionRequests)

    if res.status != PayloadExecutionStatus.syncing:
      return err("res.status should equals to PayloadExecutionStatus.syncing")

    if res.latestValidHash.isSome:
      return err("lastestValidHash should empty")

    if res.validationError.isSome:
      return err("validationError should empty")

  ok()

template failsWithUnsupportedFork(call: untyped): bool =
  try:
    discard waitFor call
    false
  except RpcResponseError as exc:
    exc.code == engineApiUnsupportedFork
  except CatchableError:
    false

proc olderMethodsRejectLaterForkTest(env: TestEnv): Result[void, string] =
  let
    client = env.client
    header = ? client.latestHeader()
    attr = PayloadAttributes(
      timestamp:             w3Qty(getTime().toUnix + 1),
      withdrawals:           Opt.some(newSeq[WithdrawalV1]()),
      parentBeaconBlockRoot: Opt.some(default(Hash32)),
    )
    fcuRes = ? client.forkchoiceUpdated(Version.V3,
      ForkchoiceState(headBlockHash: header.computeBlockHash), Opt.some(attr))
    id = fcuRes.payloadId.get

  if not failsWithUnsupportedFork(client.engine_getPayloadV3(id)):
    return err("getPayloadV3 of a Prague payload should fail with unsupported fork")

  let payload = (? client.getPayload(Version.V4, id)).executionPayload
  if not failsWithUnsupportedFork(client.engine_newPayloadV2(payload)):
    return err("newPayloadV2 of a Prague payload should fail with unsupported fork")

  ok()

template failsWithInvalidParams(call: untyped): bool =
  try:
    discard waitFor call
    false
  except RpcResponseError as exc:
    exc.code == engineApiInvalidParams
  except CatchableError:
    false

proc newPayloadV2WithdrawalsTest(env: TestEnv): Result[void, string] =
  # newPayloadV2 takes an ExecutionPayloadV1 before Shanghai, and an
  # ExecutionPayloadV2 from Shanghai on.
  let
    client = env.client
    header = ? client.latestHeader()
    timestamp = getTime().toUnix + 1
    isShanghai = env.com.isShanghaiOrLater(EthTime(timestamp))
    noWithdrawals = Opt.some(newSeq[WithdrawalV1]())
    attr = PayloadAttributes(
      timestamp:   w3Qty(timestamp),
      withdrawals: if isShanghai: noWithdrawals
                   else: Opt.none(seq[WithdrawalV1]),
    )
    fcuRes = ? client.forkchoiceUpdated(Version.V2,
      ForkchoiceState(headBlockHash: header.computeBlockHash), Opt.some(attr))
    payload = (? client.getPayload(
      Version.V2, fcuRes.payloadId.get)).executionPayload

  if payload.withdrawals.isSome != isShanghai:
    return err("Only a Shanghai payload should have withdrawals")

  var wrongVersion = payload
  wrongVersion.withdrawals =
    if isShanghai: Opt.none(seq[WithdrawalV1]) else: noWithdrawals
  if not failsWithInvalidParams(client.engine_newPayloadV2(wrongVersion)):
    return err("The wrong payload version should fail with invalid params")

  let res = ? client.newPayloadV2(payload)
  if res.status != PayloadExecutionStatus.valid:
    return err("newPayloadV2 should return valid, got: " & $res.status)

  ok()

proc genesisShouldCanonicalTest(env: TestEnv): Result[void, string] =
  const
    paramsFile = "tests/engine_api/genesis_base_canonical.json"

  let
    client = env.client
    params = EthJson.loadFile(paramsFile, NewPayloadV4Params)
    res = ? client.newPayloadV3(
      params.payload,
      params.expectedBlobVersionedHashes,
      params.parentBeaconBlockRoot)

  if res.status != PayloadExecutionStatus.valid:
    return err("res.status should equals to PayloadExecutionStatus.valid")

  if res.latestValidHash.isNone:
    return err("lastestValidHash should not empty")

  let
    update = ForkchoiceState(
      headBlockHash: params.payload.blockHash,
      safeBlockHash: params.payload.parentHash,
      finalizedBlockHash: params.payload.parentHash,
    )
    fcuRes = ? client.forkchoiceUpdated(Version.V3, update)

  if fcuRes.payloadStatus.status != PayloadExecutionStatus.valid:
    return err("fcuRes.payloadStatus.status should equals to PayloadExecutionStatus.valid")

  ok()

proc newPayloadV4InvalidRequests(env: TestEnv): Result[void, string] =
  const
    paramsFiles = [
      "tests/engine_api/newPayloadV4_invalid_requests.json",
      "tests/engine_api/newPayloadV4_empty_requests_data.json",
      "tests/engine_api/newPayloadV4_invalid_requests_order.json",
    ]

  for paramsFile in paramsFiles:
    let
      client = env.client
      params = EthJson.loadFile(paramsFile, NewPayloadV4Params)
      res = client.newPayloadV4(
        params.payload,
        params.expectedBlobVersionedHashes,
        params.parentBeaconBlockRoot,
        params.executionRequests)

    if res.isOk:
      return err("res should error")

    if $engineApiInvalidParams notin res.error:
      return err("invalid error code: " & res.error & " expect: " & $engineApiInvalidParams)

    if "request" notin res.error:
      return err("expect \"request\" in error message: " & res.error)

  ok()

proc newPayloadInvalidRLP(env: TestEnv): Result[void, string] =
  const paramsFile = "tests/engine_api/newPayload_invalid_rlp.json"

  let
    client = env.client
    params = EthJson.loadFile(paramsFile, NewPayloadV4Params)
    res = client.newPayloadV4(
      params.payload,
      params.expectedBlobVersionedHashes,
      params.parentBeaconBlockRoot,
      params.executionRequests)

  # An undecodable payload is an invalid block, not an invalid request, so it
  # is reported as an invalid payload status.
  if res.isErr:
    return err("res should not error on undecodable payload: " & res.error)

  if res.get.status != PayloadExecutionStatus.invalid:
    return err("res.status should be equal to PayloadExecutionStatus.invalid")

  if res.get.latestValidHash.isSome:
    return err("latestValidHash should be none for an undecodable payload")

  ok()

proc newPayloadV5UndecodableBAL(env: TestEnv): Result[void, string] =
  let
    client = env.client
    header = ? client.latestHeader()
    update = ForkchoiceState(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
      withdrawals:           Opt.some(newSeq[WithdrawalV1]()),
      parentBeaconBlockRoot: Opt.some(default(Hash32)),
      slotNumber:            Opt.some(w3Qty(9'u64)),
      targetGasLimit:        Opt.some(w3Qty(60_000_000'u64)),
    )

  let
    fcuRes = ? client.forkchoiceUpdated(Version.V4, update, Opt.some(attr))
    bundle = ? client.getPayload(Version.V6, fcuRes.payloadId.get)

  var payload = bundle.executionPayload
  payload.blockAccessList = Opt.some(@[0xde'u8, 0xad'u8, 0xbe'u8, 0xef'u8])

  # An undecodable blockAccessList is an invalid block, not an invalid request,
  # so it is reported as an invalid payload status.
  let res = client.newPayloadV5(
    payload,
    Opt.some(newSeq[Hash32]()),
    Opt.some(default(Hash32)),
    bundle.executionRequests)

  if res.isErr:
    return err("res should not error on undecodable BAL: " & res.error)

  if res.get.status != PayloadExecutionStatus.invalid:
    return err("res.status should be equal to PayloadExecutionStatus.invalid")

  if res.get.latestValidHash.isSome:
    return err("latestValidHash should be none for an undecodable BAL")

  ok()

proc newPayloadV4InvalidRequestType(env: TestEnv): Result[void, string] =
  const
    paramsFile = "tests/engine_api/newPayloadV4_invalid_requests_type.json"

  let
    client = env.client
    params = EthJson.loadFile(paramsFile, NewPayloadV4Params)
    res = client.newPayloadV4(
      params.payload,
      params.expectedBlobVersionedHashes,
      params.parentBeaconBlockRoot,
      params.executionRequests)

  if res.isErr:
    return err("res should success")

  if res.get.status != PayloadExecutionStatus.invalid:
    return err("res.status should be equal to PayloadExecutionStatus.invalid")

  # The payload is rejected before its ancestry is known, so the most recent
  # valid block cannot be determined. It must never be the rejected block itself.
  if res.get.latestValidHash.isSome:
    return err("latestValidHash should be none for an invalid request type")

  ok()

proc payloadAttrV4PreserveWithdrawalsTest(env: TestEnv): Result[void, string] =
  # Regression: setWithdrawals used to drop withdrawals for V4 (Amsterdam) payload
  # attributes. A PayloadAttributes with a targetGasLimit resolves to Version.V4,
  # which fell into the `else` branch and had its withdrawals replaced with an empty
  # seq, so the assembled payload carried no withdrawals even when the attributes
  # requested some. Verify they are preserved.
  let
    client = env.client
    header = ? client.latestHeader()
    update = ForkchoiceState(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    wd = WithdrawalV1(
      index: w3Qty(0'u64),
      validatorIndex: w3Qty(0'u64),
      address: wdAddress,
      amount: w3Qty(7'u64),
    )
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
      withdrawals:           Opt.some(@[wd]),
      parentBeaconBlockRoot: Opt.some(default(Hash32)),
      slotNumber:            Opt.some(w3Qty(9'u64)),
      targetGasLimit:        Opt.some(w3Qty(60_000_000'u64)),
    )

  let
    fcuRes  = ? client.forkchoiceUpdated(Version.V4, update, Opt.some(attr))
    id      = fcuRes.payloadId.get
    payload = ? client.getPayload(Version.V6, id)

  if payload.executionPayload.transactions.len != 0:
    return err("Expected empty payload before injecting tx, got: " &
      $payload.executionPayload.transactions.len & " txs")

  if payload.executionPayload.withdrawals.isNone:
    return err("Expected non empty withdrawals")

  let wds = payload.executionPayload.withdrawals.value
  if wds.len != 1:
    return err("Expected withdrawals len 1, got: " & $wds.len)

  if wds[0].amount.uint64 != wd.amount.uint64:
    return err("Expected withdrawals[0].amount = " & $wd.amount.uint64 &
      ", got : " & $wds[0].amount)

  if wds[0].address != wdAddress:
    return err("Expected withdrawals[0].address = " & $wdAddress &
      ", got : " & $wds[0].address)

  let slotNumber = payload.executionPayload.slotNumber
  if slotNumber != attr.slotNumber:
    return err("Expected slotNumber: " & $attr.slotNumber &
      ", got : " & $slotNumber)

  ok()

proc getPayloadBodiesByHashV2ReturnsBALForBlocksWithoutWD(env: TestEnv): Result[void, string] =
  let
    client = env.client
    header = ? client.latestHeader()
    update = ForkchoiceState(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
      withdrawals:           Opt.some(newSeq[WithdrawalV1]()),
      parentBeaconBlockRoot: Opt.some(default(Hash32)),
      slotNumber:            Opt.some(w3Qty(9'u64)),
      targetGasLimit:        Opt.some(w3Qty(60_000_000'u64)),
    )

  let
    fcuRes = ? client.forkchoiceUpdated(Version.V4, update, Opt.some(attr))
    bundle = ? client.getPayload(Version.V6, fcuRes.payloadId.get)

  var payload = bundle.executionPayload

  # An undecodable blockAccessList is an invalid block, not an invalid request,
  # so it is reported as an invalid payload status.
  let res = client.newPayloadV5(
    payload,
    Opt.some(newSeq[Hash32]()),
    Opt.some(default(Hash32)),
    bundle.executionRequests)

  if res.isErr:
    return err("res should not error: " & res.error)

  if res.get.status != PayloadExecutionStatus.valid:
    return err("res.status should be equal to PayloadExecutionStatus.valid")

  if res.get.latestValidHash.isNone:
    return err("latestValidHash should have some value")

  if res.get.latestValidHash.get != payload.blockHash:
    return err("latestValidHash should be equal to: " & $payload.blockHash)

  let bodies = ? client.getPayloadBodiesByHashV2(@[payload.blockHash])

  if bodies.len != 1:
    return err("bodies len should == 1")

  if bodies[0].isNone:
    return err("bodies at[0] should have something")

  if bodies[0].value.blockAccessList.isNone:
    return err("bodies should have BAL")

  ok()

proc getPayloadBodiesByRangeV1ServesFromFcuHead(env: TestEnv): Result[void, string] =
  let
    client = env.client
    header = ? client.latestHeader()

  var
    wd = WithdrawalV1(
      index: w3Qty(0'u64),
      validatorIndex: w3Qty(0'u64),
      address: wdAddress,
      amount: w3Qty(1'u64),
    )
    update = ForkchoiceState(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
      withdrawals:           Opt.some(@[wd]),
      parentBeaconBlockRoot: Opt.some(default(Hash32)),
    )
    branch: Hash32
    prevHead: Hash32

  for i in 0..8:
    let
      fcuRes = ? client.forkchoiceUpdated(Version.V3, update, Opt.some(attr))
      bundle = ? client.getPayload(Version.V5, fcuRes.payloadId.get)
      npRes = ? client.newPayloadV4(bundle.executionPayload,
                  Opt.some(default(seq[Hash32])),
                  attr.parentBeaconBlockRoot,
                  bundle.executionRequests)
    time = time + 7
    update.headBlockHash = npRes.latestValidHash.valueOr:
                             return err("latestValidHash expected")
    wd.amount = w3Qty(wd.amount.uint64 + 1)
    attr.withdrawals = Opt.some(@[wd])
    attr.timestamp = w3Qty(time)
    if i == 4:
      branch = update.headBlockHash

    if i == 8:
      prevHead = update.headBlockHash

  var
    fcuRes = ? client.forkchoiceUpdated(Version.V3, ForkchoiceState(
      headBlockHash: prevHead,
      finalizedBlockHash: branch
    ))

  update.headBlockHash = branch
  attr.withdrawals = Opt.some(newSeq[WithdrawalV1]())
  for i in 6..10:
    let
      fcuRes = ? client.forkchoiceUpdated(Version.V3, update, Opt.some(attr))
      bundle = ? client.getPayload(Version.V5, fcuRes.payloadId.get)
      npRes = ? client.newPayloadV4(bundle.executionPayload,
                  Opt.some(default(seq[Hash32])),
                  attr.parentBeaconBlockRoot,
                  bundle.executionRequests)
    time = time + 7
    update.headBlockHash = npRes.latestValidHash.valueOr:
                             return err("latestValidHash expected")
    attr.timestamp = w3Qty(time)

  update.headBlockHash = prevHead
  fcuRes = ? client.forkchoiceUpdated(Version.V3, update)

  if fcuRes.payloadStatus.latestValidHash != Opt.some(prevHead):
    return err("unexpected latestValidHash")

  if env.chain.base.number != 5:
    return err("unexpected base number")

  try:
    # start from 4, count 7 blocks
    let res = waitFor client.engine_getPayloadBodiesByRangeV1(4.Quantity, 7.Quantity)
    if res.len != 6:
      # should clamp to headNumber rather than latestNumber
      return err("unexpected result length " & $res.len)
    for i, x in res:
      if x.isNone:
        return err("all blocks must exists")

      if x.get().withdrawals.get()[0].amount != (4 + i).Quantity:
        return err("mismatch withdrawal amount")

  except CatchableError as exc:
    return err(exc.msg)

  ok()

proc getPayloadBodiesByRangeV2ServesFromFcuHead(env: TestEnv): Result[void, string] =
  let
    client = env.client
    header = ? client.latestHeader()

  var
    wd = WithdrawalV1(
      index: w3Qty(0'u64),
      validatorIndex: w3Qty(0'u64),
      address: wdAddress,
      amount: w3Qty(1'u64),
    )
    update = ForkchoiceState(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
      withdrawals:           Opt.some(@[wd]),
      parentBeaconBlockRoot: Opt.some(default(Hash32)),
      slotNumber:            Opt.some(w3Qty(9'u64)),
      targetGasLimit:        Opt.some(w3Qty(60_000_000'u64)),
    )
    branch: Hash32
    prevHead: Hash32

  for i in 0..8:
    let
      fcuRes = ? client.forkchoiceUpdated(Version.V4, update, Opt.some(attr))
      bundle = ? client.getPayload(Version.V6, fcuRes.payloadId.get)
      npRes = ? client.newPayloadV5(bundle.executionPayload,
                  Opt.some(default(seq[Hash32])),
                  attr.parentBeaconBlockRoot,
                  bundle.executionRequests)
    time = time + 7
    update.headBlockHash = npRes.latestValidHash.valueOr:
                             return err("latestValidHash expected")
    wd.amount = w3Qty(wd.amount.uint64 + 1)
    attr.withdrawals = Opt.some(@[wd])
    attr.timestamp = w3Qty(time)
    if i == 4:
      branch = update.headBlockHash

    if i == 8:
      prevHead = update.headBlockHash

  var
    fcuRes = ? client.forkchoiceUpdated(Version.V4, ForkchoiceState(
      headBlockHash: prevHead,
      finalizedBlockHash: branch
    ))

  update.headBlockHash = branch
  attr.withdrawals = Opt.some(newSeq[WithdrawalV1]())
  for i in 6..10:
    let
      fcuRes = ? client.forkchoiceUpdated(Version.V4, update, Opt.some(attr))
      bundle = ? client.getPayload(Version.V6, fcuRes.payloadId.get)
      npRes = ? client.newPayloadV5(bundle.executionPayload,
                  Opt.some(default(seq[Hash32])),
                  attr.parentBeaconBlockRoot,
                  bundle.executionRequests)
    time = time + 7
    update.headBlockHash = npRes.latestValidHash.valueOr:
                             return err("latestValidHash expected")
    attr.timestamp = w3Qty(time)

  update.headBlockHash = prevHead
  fcuRes = ? client.forkchoiceUpdated(Version.V4, update)

  if fcuRes.payloadStatus.latestValidHash != Opt.some(prevHead):
    return err("unexpected latestValidHash")

  if env.chain.base.number != 5:
    return err("unexpected base number")

  try:
    # start from 4, count 7 blocks
    let res = waitFor client.engine_getPayloadBodiesByRangeV2(4.Quantity, 7.Quantity)
    if res.len != 6:
      # should clamp to headNumber rather than latestNumber
      return err("unexpected result length " & $res.len)
    for i, x in res:
      if x.isNone:
        return err("all blocks must exists")

      if x.get().withdrawals.get()[0].amount != (4 + i).Quantity:
        return err("mismatch withdrawal amount")

  except CatchableError as exc:
    return err(exc.msg)

  ok()

proc newPayloadV5BALWithTrailingBytes(env: TestEnv): Result[void, string] =
  let
    client = env.client
    header = ? client.latestHeader()
    wd = WithdrawalV1(
      index: w3Qty(0'u64),
      validatorIndex: w3Qty(0'u64),
      address: wdAddress,
      amount: w3Qty(1'u64),
    )
    update = ForkchoiceState(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
      withdrawals:           Opt.some(@[wd]),
      parentBeaconBlockRoot: Opt.some(default(Hash32)),
      slotNumber:            Opt.some(w3Qty(9'u64)),
      targetGasLimit:        Opt.some(w3Qty(60_000_000'u64)),
    )
    fcuRes = ? client.forkchoiceUpdated(Version.V4, update, Opt.some(attr))

  var
    bundle = ? client.getPayload(Version.V6, fcuRes.payloadId.get)
    bytes = bundle.executionPayload.blockAccessList.get()

  bundle.executionPayload.blockAccessList = Opt.some(bytes & @[1.byte, 0, 0])

  let
    npRes = ? client.newPayloadV5(bundle.executionPayload,
                  Opt.some(default(seq[Hash32])),
                  attr.parentBeaconBlockRoot,
                  bundle.executionRequests)

  if npRes.status != PayloadExecutionStatus.invalid:
    return err("unexpected status")

  if npRes.validationError.isNone or "has trailing bytes" notin npRes.validationError.get():
    return err("unexpected validationError")

  if npRes.latestValidHash.isSome:
    return err("unexpedted latestValidHash")

  ok()

proc newPayloadNonNullLatestValidHashWhenParentStateIsPruned(env: TestEnv): Result[void, string] =
  let
    client = env.client
    header = ? client.latestHeader()

  var
    update = ForkchoiceState(
      headBlockHash: header.computeBlockHash
    )
    time = getTime().toUnix
    attr = PayloadAttributes(
      timestamp:             w3Qty(time + 1),
      prevRandao:            default(Bytes32),
      suggestedFeeRecipient: default(Address),
      withdrawals:           Opt.some(newSeq[WithdrawalV1]()),
      parentBeaconBlockRoot: Opt.some(default(Hash32)),
    )
    branch: Hash32
    prevHead: Hash32
    finalized: Hash32

  for i in 0..8:
    let
      fcuRes = ? client.forkchoiceUpdated(Version.V3, update, Opt.some(attr))
      bundle = ? client.getPayload(Version.V5, fcuRes.payloadId.get)
      npRes = ? client.newPayloadV4(bundle.executionPayload,
                  Opt.some(default(seq[Hash32])),
                  attr.parentBeaconBlockRoot,
                  bundle.executionRequests)
    time = time + 7
    update.headBlockHash = npRes.latestValidHash.valueOr:
                             return err("latestValidHash expected")
    attr.timestamp = w3Qty(time)
    if i == 2:
      branch = update.headBlockHash

    if i == 4:
      finalized = update.headBlockHash

    if i == 8:
      prevHead = update.headBlockHash

  update.headBlockHash = branch
  attr.timestamp = w3Qty(time + 5)
  let
    fcu = ? client.forkchoiceUpdated(Version.V3, update, Opt.some(attr))
    bundle = ? client.getPayload(Version.V5, fcu.payloadId.get)

  var
    fcuRes = ? client.forkchoiceUpdated(Version.V3, ForkchoiceState(
      headBlockHash: prevHead,
      finalizedBlockHash: finalized
    ))

  if fcuRes.payloadStatus.status != PayloadExecutionStatus.valid:
    return err("unexpected payload status")

  if env.chain.base.number != 5:
    return err("unexpected base number")

  # make sure branch parent is below base
  if bundle.executionPayload.blockNumber.uint64 >= env.chain.base.number:
    return err("unexpected branch number")

  let
    np = ? client.newPayloadV4(bundle.executionPayload,
             Opt.some(default(seq[Hash32])),
             attr.parentBeaconBlockRoot,
             bundle.executionRequests)

  if np.status != PayloadExecutionStatus.accepted:
    return err("unexpected newPayload status")

  if np.latestValidHash != Opt.none(Hash32):
    return err("unexpected newPayload latestValidHash")

  if np.validationError != Opt.none(string):
    return err("unexpected newPayload validationError")

  ok()

const testList = [
  TestSpec(
    name: "Basic cycle",
    fork: MergeFork,
    testProc: runBasicCycleTest
  ),
  TestSpec(
    name: "exchangeCapabilities returns the EL methods",
    fork: MergeFork,
    testProc: exchangeCapabilitiesTest
  ),
  TestSpec(
    name: "Payload rebuild for identical FCU",
    fork: MergeFork,
    testProc: runPayloadRebuildTest
  ),
  TestSpec(
    name: "Repeated fcU rebuilds, getPayload serves newest finished build",
    fork: MergeFork,
    testProc: runStaleFirstBuildTest
  ),
  TestSpec(
    name: "Payload built on fcU head, not last imported sibling",
    fork: MergeFork,
    testProc: runSiblingHeadPayloadTest
  ),
  TestSpec(
    name: "Payload built in background, fcU responds first",
    fork: MergeFork,
    testProc: runBackgroundBuildTest
  ),
  TestSpec(
    name: "getPayload with unknown payloadId",
    fork: MergeFork,
    testProc: runUnknownPayloadTest
  ),
  TestSpec(
    name: "Zero finalized hash starts sync to a head with a missing parent",
    fork: MergeFork,
    testProc: runZeroFinalizedHashSyncTest
  ),
  TestSpec(
    name: "Sync to a head with a block number above int64",
    fork: MergeFork,
    testProc: hugeBlockNumberSyncTest
  ),
  TestSpec(
    name: "payloadId depends on targetGasLimit",
    fork: Amsterdam,
    testProc: payloadIdTargetGasLimitTest
  ),
  TestSpec(
    name: "newPayloadV4",
    fork: Prague,
    testProc: runNewPayloadV4Test
  ),
  TestSpec(
    name: "newPayloadV4 params",
    fork: Prague,
    testProc: newPayloadV4ParamsTest
  ),
  TestSpec(
    name: "Older methods reject payloads of a later fork",
    fork: Prague,
    testProc: olderMethodsRejectLaterForkTest
  ),
  TestSpec(
    name: "newPayloadV2 before Shanghai",
    fork: MergeFork,
    testProc: newPayloadV2WithdrawalsTest
  ),
  TestSpec(
    name: "newPayloadV2 in Shanghai",
    fork: Shanghai,
    testProc: newPayloadV2WithdrawalsTest
  ),
  TestSpec(
    name: "Genesis block hash should canonical",
    fork: Cancun,
    testProc: genesisShouldCanonicalTest,
    genesisFile: mekongGenesisFile
  ),
  TestSpec(
    name: "newPayloadV4 invalid execution requests",
    fork: Prague,
    testProc: newPayloadV4InvalidRequests
  ),
  TestSpec(
    name: "newPayloadV4 invalid execution request type",
    fork: Prague,
    testProc: newPayloadV4InvalidRequestType
  ),
  TestSpec(
    name: "newPayload undecodable RLP payload",
    fork: Prague,
    testProc: newPayloadInvalidRLP
  ),
  TestSpec(
    name: "newPayloadV5 undecodable block access list",
    fork: Amsterdam,
    testProc: newPayloadV5UndecodableBAL
  ),
  TestSpec(
    name: "PayloadAttributesV4 preserve withdrawals",
    fork: Amsterdam,
    testProc: payloadAttrV4PreserveWithdrawalsTest
  ),
  TestSpec(
    name: "getPayloadBodiesByHashV2 returns BAL for blocks without withdrawals",
    fork: Amsterdam,
    testProc: getPayloadBodiesByHashV2ReturnsBALForBlocksWithoutWD
  ),
  TestSpec(
    name: "getPayloadBodiesByRangeV1 serves from fcu head",
    fork: Osaka,
    baseDistance: Opt.some(3'u64),
    persistBatchSize: Opt.some(1'u64),
    testProc: getPayloadBodiesByRangeV1ServesFromFcuHead
  ),
  TestSpec(
    name: "getPayloadBodiesByRangeV2 serves from fcu head",
    fork: Amsterdam,
    baseDistance: Opt.some(3'u64),
    persistBatchSize: Opt.some(1'u64),
    testProc: getPayloadBodiesByRangeV2ServesFromFcuHead
  ),
  TestSpec(
    name: "newPayloadV5 BAL with trailing bytes",
    fork: Amsterdam,
    testProc: newPayloadV5BALWithTrailingBytes
  ),
  TestSpec(
    name: "newPayload non null latestValidHash when parent state is pruned",
    fork: Osaka,
    baseDistance: Opt.some(3'u64),
    persistBatchSize: Opt.some(1'u64),
    testProc: newPayloadNonNullLatestValidHashWhenParentStateIsPruned
  ),
  ]

suite "Engine API":
  for spec in testList:
    test spec.name:
      let env = setupEnv(spec)
      let res = spec.testProc(env)
      if res.isErr:
        debugEcho "FAILED TO EXECUTE ", spec.name, ": ", res.error
      check res.isOk
      env.close()
