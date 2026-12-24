# Nimbus
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [], gcsafe.}

# To make the isMainModule functionality work
{.define: unittest2DisableParamFiltering.}

import
  std/os,
  unittest2,
  eth/common/headers_rlp,
  web3/eth_api_types,
  web3/engine_api_types,
  web3/primitives,
  web3/conversions,
  json_rpc/rpcclient,
  json_rpc/rpcserver,
  ../../execution_api/execution_types,
  ../../execution_chain/db/ledger,
  ../../execution_chain/core/chain/forked_chain,
  ../../execution_chain/core/tx_pool,
  ../../execution_chain/beacon/beacon_engine,
  ../../execution_chain/common/common,
  ../../execution_api/engine_client,
  ./eest_block_timing,
  ./eest_rpc_env

proc sendNewPayload(env: RpcTestEnv, version: uint64, param: PayloadParam): Result[PayloadStatus, string] =
  if not env.client.isSome:
    return err("Client is not initialized")

  if version == 1:
    env.client.get().newPayloadV1(
      param.payload)
  elif version == 2:
    env.client.get().newPayloadV2(
      param.payload)
  elif version == 3:
    env.client.get().newPayloadV3(
      param.payload,
      param.versionedHashes,
      param.parentBeaconBlockRoot)
  elif version == 4:
    env.client.get().newPayloadV4(
      param.payload,
      param.versionedHashes,
      param.parentBeaconBlockRoot,
      param.executionRequests)
  elif version == 5:
    env.client.get().newPayloadV5(
      param.payload,
      param.versionedHashes,
      param.parentBeaconBlockRoot,
      param.executionRequests)
  else:
    err("Unsupported NewPayload version: " & $version)

proc sendFCU(env: RpcTestEnv, version: uint64, param: PayloadParam): Result[ForkchoiceUpdatedResponse, string] =
  if not env.client.isSome:
    return err("Client is not initialized")

  let update = ForkchoiceState(
    headblockHash:      param.payload.blockHash,
    finalizedblockHash: param.payload.blockHash
  )

  if version == 1:
    env.client.get().forkchoiceUpdatedV1(update)
  elif version == 2:
    env.client.get().forkchoiceUpdatedV2(update)
  elif version == 3:
    env.client.get().forkchoiceUpdatedV3(update)
  elif version == 4:
    env.client.get().forkchoiceUpdatedV4(update)
  else:
    err("Unsupported FCU version: " & $version)

template isValid(res: Result[PayloadStatus, string]): bool =
  res.isOk and res.value.status == PayloadExecutionStatus.valid

proc runTest(
    env: RpcTestEnv, unit: EngineUnitEnv, timings: BlockTimingsRef = nil
): Result[void, string] =
  if not env.client.isSome:
    return err("Client is not initialized")

  for enp in unit.engineNewPayloads:
    let res =
      if timings.isNil():
        env.sendNewPayload(enp.newPayloadVersion.uint64, enp.params)
      else:
        timings.timeBlock(enp.params.payload.gasUsed.uint64, isValid):
          env.sendNewPayload(enp.newPayloadVersion.uint64, enp.params)
    if res.isErr:
      if enp.errorCode.isSome:
        if enp.errorCode.value in res.error:
          continue
        else:
          return err("newPayload produce error code " & res.error &
            ", expect " & enp.errorCode.value)
      else:
        return err("Unexpected newPayload error: " & res.error)
    else:
      if enp.errorCode.isSome:
        return err("newPayload failed to produce error code " & enp.errorCode.value &
          ", got: " & $res.value)

    let status = res.value
    if status.validationError.isSome:
      if enp.validationError.isNone:
        return err("Expect no validation error, but got " & status.validationError.value)
    else:
      if enp.validationError.isSome:
        return err("Expect validation error: " & enp.validationError.value & ", but got none")

    if enp.validationError.isNone and status.status != PayloadExecutionStatus.valid:
      return err("Expect newPayload status VALID, but got " & $status.status)

    let y = env.sendFCU(enp.forkchoiceUpdatedVersion.uint64, enp.params).valueOr:
      return err(error)

    if enp.validationError.isNone and y.payloadStatus.status != PayloadExecutionStatus.valid:
      return err("Expect forkchoiceUpdated status VALID, but got " & $y.payloadStatus.status)

  let header = env.chain.latestHeader()
  if unit.lastblockhash != header.computeBlockHash():
    return err("last block hash mismatch")

  if unit.postStateHash.isSome:
    let stateRoot = env.chain.latestTxFrame().getStateRoot().valueOr:
      return err("Latest stateRoot is not readable")
    if stateRoot != unit.postStateHash.get:
      return err(
        "Latest stateRoot mismatch, got: " & $stateRoot & " expected: " &
          $unit.postStateHash.get
      )

  ok()

proc processFile*(
    filePath: string,
    statelessEnabled = false,
    parallelEnabled = false,
    skipFiles: seq[string] = @[],
    timings: BlockTimingsRef = nil,
) =
  let fixture = parseFixture(filePath, EngineFixture)
  let fileName = filePath.splitPath().tail

  for unit in fixture.units:
    let
      testName = unit.name
      testUnit = unit.unit
    test testName & " from " & filePath:
      if fileName in skipFiles:
        skip()
      else:
        let header = testUnit.genesisBlockHeader.to(Header)
        check testUnit.genesisBlockHeader.hash == header.computeBlockHash()
        let env = prepareRpcEnv(testUnit, header, statelessEnabled, parallelEnabled)

        let testResult = env.runTest(testUnit, timings)
        check testResult == Result[void, string].ok()
        if not timings.isNil():
          timings.endTest(testName, testResult.isOk)

        env.close()

when isMainModule:
  import std/cmdline

  if paramCount() == 0:
    let testFile = getAppFilename().splitPath().tail
    echo "Usage: " & testFile & " vector.json"
    quit(QuitFailure)

  processFile(paramStr(1))
