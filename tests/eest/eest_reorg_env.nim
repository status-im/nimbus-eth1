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
  json_rpc/rpcclient,
  eth/common/headers,
  ../../execution_chain/common/common,
  ../../execution_api/execution_types,
  ./eest_rpc_env

type
  BoundPayload* = object
    payload*: ExecutionPayload
    versionedHashes*: seq[VersionedHash]
    parentBeaconBlockRoot*: Opt[Hash32]
    executionRequests*: Opt[seq[seq[byte]]]

  ReorgEnv* = ref object
    env: RpcTestEnv
    lastPayloadId*: Opt[Bytes8]
    lastPayloadAttributes*: Opt[PayloadAttributes]
    bound*: Table[string, BoundPayload]
    fixtures*: Table[string, PayloadItem]
    genesisHash*: Hash32
    genesisNumber*: uint64
    labelsByHash*: Table[Hash32, string]

proc prepareReorgEnv*(
    unit: EngineReorgUnitEnv,
    genesis: Header,
    statelessEnabled = false,
    parallelEnabled = false,
): ReorgEnv =
  let env = ReorgEnv(
    env: prepareRpcEnv(unit, genesis, statelessEnabled, parallelEnabled),
    genesisHash: unit.genesisBlockHeader.hash,
    genesisNumber: unit.genesisBlockHeader.number.uint64,
  )
  for k, v in unit.blocks:
    env.fixtures[k] = v.payload
  env

func client*(env: ReorgEnv): RpcClient =
  env.env.client.expect("client initialized")

func com*(env: ReorgEnv): CommonRef =
  env.env.chain.com

proc close*(env: ReorgEnv) =
  env.env.close()
