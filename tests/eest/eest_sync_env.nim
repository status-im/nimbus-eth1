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
  json_rpc/rpcclient,
  eth/common/headers,
  ../../execution_chain/sync/beacon,
  ../../execution_api/execution_types,
  ../../execution_chain/common/common,
  ../../execution_chain/networking/p2p,
  ../../execution_chain/sync/wire_protocol,
  ../../execution_chain/beacon/beacon_engine,
  ./eest_rpc_env

export 
  p2p, wire_protocol
  
type
  SyncNode* = ref object
    node*: EthereumNode
    wire*: EthWireRef
    syncer*: BeaconSyncRef

  SyncEnv* = ref object
    rpc: RpcTestEnv
    syncRpc: RpcTestEnv
    node*: SyncNode
    syncNode*: SyncNode
    lastValidBlockHash*: Hash32
    lastValidBlockForkchoiceState*: ForkchoiceState

var nextTestPort = 31000

proc setupTestNode(): EthereumNode =
  let
    rng = newRng()
    keys1 = KeyPair.random(rng[])
    port = nextTestPort
  nextTestPort.inc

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

proc close(node: SyncNode) {.async: (raises: [CancelledError, CatchableError]).} =
  if node.node.listeningServer.isNil.not:
    await node.node.closeWait()
  await node.syncer.stop()
  await node.wire.stop()

proc setupSyncNode(rpc: RpcTestEnv): SyncNode =
  let
    node = setupTestNode()
    wire = node.addEthHandlerCapability(rpc.beaconEngine.txPool)
    syncer = BeaconSyncRef.init()

  syncer.config(node, rpc.chain, maxPeers = 5, standBy = false)

  SyncNode(
    node: node,
    wire: wire,
    syncer: syncer,
  )

proc prepareSyncEnv*(
    unit: SyncUnitEnv,
    genesis: Header,
    statelessEnabled = false,
    parallelEnabled = false,
): SyncEnv =
  let
    rpc = prepareRpcEnv(unit, genesis, statelessEnabled, parallelEnabled)
    syncRpc = prepareRpcEnv(unit, genesis, statelessEnabled, parallelEnabled)
    node = setupSyncNode(rpc)
    syncNode = setupSyncNode(syncRpc)

  SyncEnv(
    rpc: rpc,
    syncRpc: syncRpc,
    node: node,
    syncNode: syncNode,
  )

func client*(env: SyncEnv): RpcClient =
  env.rpc.client.expect("client initialized")

func syncClient*(env: SyncEnv): RpcClient =
  env.syncRpc.client.expect("client initialized")

func com*(env: SyncEnv): CommonRef =
  env.rpc.chain.com

func syncCom*(env: SyncEnv): CommonRef =
  env.syncRpc.chain.com

proc close*(env: SyncEnv) {.raises: [CancelledError, CatchableError].} =
  env.rpc.close()
  env.syncRpc.close()
  waitFor env.node.close()
  waitFor env.syncNode.close()
