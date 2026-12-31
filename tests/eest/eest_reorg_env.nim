# nimbus-execution-client
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  std/tables,
  results,
  json_rpc/rpcclient,
  eth/common/headers,
  ../../execution_chain/sync/beacon,
  ../../execution_chain/common/common,
  ../../execution_api/execution_types,
  ../../execution_chain/networking/p2p,
  ../../execution_chain/sync/wire_protocol,
  ../../execution_chain/beacon/beacon_engine,
  ./eest_rpc_env

type
  SyncNode* = ref object
    node*: EthereumNode
    wire*: EthWireRef
    syncer*: BeaconSyncRef

  BoundPayload* = object
    payload*: ExecutionPayload
    versionedHashes*: seq[VersionedHash]
    parentBeaconBlockRoot*: Opt[Hash32]
    executionRequests*: Opt[seq[seq[byte]]]

  ForkchoiceSent* = object
    state*: ForkchoiceState
    version*: uint64

  ReorgEnv* = ref object
    rpc: RpcTestEnv
    syncRpc: RpcTestEnv
    node*: SyncNode
    syncNode*: SyncNode
    lastPayloadId*: Opt[Bytes8]
    lastPayloadAttributes*: Opt[PayloadAttributes]
    bound*: Table[string, BoundPayload]
    fixtures*: Table[string, EngineReorgBlock]
    genesisHash*: Hash32
    genesisNumber*: uint64
    labelsByHash*: Table[Hash32, string]
    forkchoiceSent*: Table[string, ForkchoiceSent]
    peer*: bool

proc setupTestNode(port: int): EthereumNode =
  let
    rng = newRng()
    keys1 = KeyPair.random(rng[])

  try:
    newEthereumNode(
      keys1,
      Opt.some(parseIpAddress("127.0.0.1")),
      Opt.some(Port(port)),
      Opt.some(Port(port)),
      networkId = 1.u256,
      bindUdpPort = Port(port),
      bindTcpPort = Port(port),
      rng = rng)
  except ValueError as exc:
    debugEcho "setupTestNode error: ", exc.msg
    quit(QuitFailure)

proc connect*(a: SyncNode, b: SyncNode): Result[bool, string] =
  try:
    b.node.startListening()
  except TransportOsError as exc:
    return err(exc.msg)

  try:
    if not a.syncer.start():
      return err("Cannot start syncer")

    waitFor a.node.connectToNode(b.node.toENode())
    if a.node.numPeers() == 0:
      return err("No peers connected")

    ok(true)
  except CancelledError as exc:
    err(exc.msg)

proc close(node: SyncNode) {.async: (raises: [CancelledError, CatchableError]).} =
  if node.node.listeningServer.isNil.not:
    await node.node.closeWait()
  await node.syncer.stop()
  await node.wire.stop()

proc setupSyncNode(rpc: RpcTestEnv, port: int): SyncNode =
  let
    node = setupTestNode(port)
    wire = node.addEthHandlerCapability(rpc.beaconEngine.txPool)
    syncer = BeaconSyncRef.init()

  syncer.config(node, rpc.chain, maxPeers = 5, standBy = false)

  SyncNode(
    node: node,
    wire: wire,
    syncer: syncer,
  )

proc prepareReorgEnv*(
    unit: EngineReorgUnitEnv,
    genesis: Header,
    statelessEnabled = false,
    parallelEnabled = false,
): ReorgEnv =
  let
    rpc = prepareRpcEnv(unit, genesis, statelessEnabled, parallelEnabled, port = 7717)
    syncRpc = prepareRpcEnv(unit, genesis, statelessEnabled, parallelEnabled, port = 7718)
    node = setupSyncNode(rpc, 31000)
    syncNode = setupSyncNode(syncRpc, 31001)

  ReorgEnv(
    rpc: rpc,
    syncRpc: syncRpc,
    node: node,
    syncNode: syncNode,
    genesisHash: unit.genesisBlockHeader.hash,
    genesisNumber: unit.genesisBlockHeader.number.uint64,
    fixtures: unit.blocks,
  )

func client*(env: ReorgEnv): RpcClient =
  env.rpc.client.expect("client initialized")

func com*(env: ReorgEnv): CommonRef =
  env.rpc.chain.com

func chain*(env: ReorgEnv): ForkedChainRef =
  env.rpc.chain

func syncChain*(env: ReorgEnv): ForkedChainRef =
  env.syncRpc.chain

proc close*(env: ReorgEnv) {.raises: [CancelledError, CatchableError].} =
  waitFor env.node.close()
  waitFor env.syncNode.close()
  env.rpc.close()
  env.syncRpc.close()
