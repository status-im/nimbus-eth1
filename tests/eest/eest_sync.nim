# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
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
  std/[os, typetraits, strutils],
  unittest2,
  web3/eth_api_types,
  web3/engine_api_types,
  web3/primitives,
  web3/conversions,
  web3/eth_api,
  json_rpc/rpcclient,
  ../../execution_api/[execution_types, execution_api],
  ../../execution_chain/common/common,
  ../../execution_api/engine_client,
  ./eest_parser,
  ./eest_sync_env

type
  Observed = object
    error: bool
    payloadResponse: PayloadStatus

func getErrorCode(payload: PayloadItem): Opt[int] =
  if payload.errorCode.isNone:
    return err()
  try:
    ok(parseInt(payload.errorCode.get()))
  except ValueError:
    err()

proc sendNewPayload(client: RpcClient, version: uint64, payload: PayloadItem): Result[Observed, string] =
  if version <= 0 or version > 5:
    return err("Unsupported NewPayload version: " & $version)

  template param(): PayloadParam =
    payload.params

  try:
    let status =
      if version == 1:
        waitFor client.engine_newPayloadV1(param.payload)
      elif version == 2:
        waitFor client.engine_newPayloadV2(param.payload)
      elif version == 3:
        waitFor client.engine_newPayloadV3(
          param.payload,
          param.versionedHashes,
          param.parentBeaconBlockRoot)
      elif version == 4:
        waitFor client.engine_newPayloadV4(
          param.payload,
          param.versionedHashes,
          param.parentBeaconBlockRoot,
          param.executionRequests)
      else:
        waitFor client.engine_newPayloadV5(
          param.payload,
          param.versionedHashes,
          param.parentBeaconBlockRoot,
          param.executionRequests)
    ok(Observed(error: false, payloadResponse: status))
  except RpcResponseError as ex:
    if payload.errorCode.isNone:
      return err("Unexpected error: " & $ex.code &
        " - " & ex.msg)
    let errorCode = payload.getErrorCode().expect("ok")
    if ex.code != errorCode:
      return err("Unexpected error code: " & $ex.code &
        " expected: " & $payload.errorCode)
    ok(Observed(error: true))
  except CatchableError as ex:
    err(ex.msg)

proc sendFCU(client: RpcClient,
             version: uint64,
             state: ForkchoiceState,
             attributes = Opt.none(PayloadAttributes)): Result[ForkchoiceUpdatedResponse, string] =
  if version <= 0 or version > 4:
    return err("Unsupported FCU version: " & $version)

  try:
    let response =
      if version == 1:
        waitFor client.engine_forkchoiceUpdatedV1(state, attributes)
      elif version == 2:
        waitFor client.engine_forkchoiceUpdatedV2(state, attributes)
      elif version == 3:
        waitFor client.engine_forkchoiceUpdatedV3(state, attributes)
      else:
        waitFor client.engine_forkchoiceUpdatedV4(state, attributes, custodyColumns = Opt.none(FixedBytes[16]))
    ok(response)
  except RpcResponseError as ex:
    err(ex.msg)
  except CatchableError as ex:
    err(ex.msg)

func fcuVersion(com: CommonRef, number: uint64, time: EthTime): Opt[uint64] =
  let fork = com.toHardFork(ForkDeterminationInfo(number: number, time: Opt.some(time)))
  if fork <= London:
    err()
  elif fork == MergeFork:
    ok(1'u64)
  elif fork == Shanghai:
    ok(2'u64)
  elif fork in [Cancun, Prague, Osaka]:
    ok(3'u64)
  else:
    ok(4'u64)

proc sendForkchoiceUpdateToGenesis(client: RpcClient, com: CommonRef, unit: SyncUnitEnv): Result[void, string] =
  let
    version = com.fcuVersion(0, unit.genesisBlockHeader.timestamp.EthTime).valueOr:
      return err("genesis: fcu version not available")
    state=ForkchoiceState(
      headBlockHash: unit.genesisBlockHeader.hash,
    )
    res = ? client.sendFCU(version, state)

  if res.payloadStatus.status != PayloadExecutionStatus.valid:
    return err("Unexpected status on forkchoice updated to genesis: " &
      $res.payloadStatus.status)

  if res.payloadStatus.latestValidHash != Opt.some(unit.genesisBlockHeader.hash):
    return err("Unexpected latestValidHash: " &
      $res.payloadStatus.latestValidHash)

  let canon = ? client.canonicalHead(0'u64)
  if res.payloadStatus.latestValidHash != canon:
    return err("Genesis block hash mismatch: " &
      $canon)
  ok()

func valid(payload: PayloadItem): bool =
  payload.validationError.isNone

proc sendPayloads(env: SyncEnv, unit: SyncUnitEnv): Result[void, string] =
  # Execute all payloads on client under test
  env.lastValidBlockHash = unit.genesisBlockHeader.hash

  for payload in unit.engineNewPayloads:
    let
      version = distinctBase payload.newPayloadVersion
      observed = ? env.client.sendNewPayload(version, payload)

    if not observed.error:
      let
        payloadResponse = observed.payloadResponse
        status = payloadResponse.status
        expectedValidity = if payload.valid(): PayloadExecutionStatus.valid
                          else: PayloadExecutionStatus.invalid
      if payloadResponse.status != expectedValidity:
        return err("unexpected status: want " & $expectedValidity &
          " got " & $payloadResponse.status)

      if payload.errorCode.isSome:
        return err("Client failed to raise expected Engine API " &
          "error code: " & $payload.errorCode)
      elif payloadResponse.status == PayloadExecutionStatus.invalid:
        if payloadResponse.validationError.isNone:
          return err("Client returned INVALID but no validation error was provided.")

        debugEcho "Implement validationError check: ", payloadResponse.validationError
        #[if isinstance(
        payload_response.validation_error,
        UndefinedException,
        ):
          if strict_exception_matching:
            raise LoggedError(message)
          else:
            logger.warning(message)
        else:
          if (
            payload.validation_error
            not in payload_response.validation_error
          ):
            if strict_exception_matching:
            raise LoggedError(message)
            else:
            logger.warning(message)]#

    if payload.valid():
      let
        version = distinctBase payload.forkchoiceUpdatedVersion
        forkchoiceState = ForkchoiceState(
          headBlockHash: payload.params.payload.blockHash,
        )
        forkchoiceResponse = ? env.client.sendFCU(version, forkchoiceState)
        status = forkchoiceResponse.payloadStatus.status

      if forkchoiceResponse.payloadStatus.status != PayloadExecutionStatus.valid:
        let status = forkchoiceResponse.payloadStatus.status
        return err("unexpected status: want VALID, got " & $status)
      env.lastValidBlockHash = payload.params.payload.blockHash

  ok()

proc initializeSync(env: SyncEnv, unit: SyncUnitEnv): Result[void, string] =
  # syncPayload creates the final block that the sync client will sync to
  if unit.syncPayload.isNone:
    return err("Sync tests require a syncPayload that is not present in this test.")

  let
    syncPayload = unit.syncPayload.get()
    version = distinctBase syncPayload.newPayloadVersion
    observed = ? env.client.sendNewPayload(version, syncPayload)

  doAssert(not observed.error)

  let
    syncResponse = observed.payloadResponse

  if syncResponse.status == PayloadExecutionStatus.valid:
    # Update forkchoice on client under test to include sync block
    let
      version = distinctBase syncPayload.forkchoiceUpdatedVersion
      forkchoiceState = ForkchoiceState(
        headBlockHash: syncPayload.params.payload.blockHash,
      )
      forkchoiceResponse = ? env.client.sendFCU(version, forkchoiceState)
      status = forkchoiceResponse.payloadStatus.status

    env.lastValidBlockHash = syncPayload.params.payload.blockHash
  else:
    return err("Sync payload validation failed: " & $syncResponse.status)
  ok()

proc connect*(a: SyncNode, b: SyncNode): Result[void, string] =
  try:
    b.node.startListening()
  except TransportOsError as exc:
    return err(exc.msg)

  try:
    let peer = (waitFor a.node.rlpxConnect(newNode(b.node.toENode()))).valueOr:
      return err($error)
  except CancelledError as exc:
    return err(exc.msg)

  ok()

proc triggerSync(env: SyncEnv, unit: SyncUnitEnv): Result[void, string] =
  # Find the last valid payload to send to sync client
  var lastValidPayloadOpt = Opt.none(PayloadItem)
  if unit.syncPayload.isSome and
     env.lastValidBlockHash == unit.syncPayload.value.params.payload.blockHash:
    lastValidPayloadOpt = unit.syncPayload
  else:
    # Find the payload that matches last_valid_block_hash
    for payload in unit.engineNewPayloads:
      if payload.params.payload.blockHash == env.lastValidBlockHash and
         payload.valid():
        lastValidPayloadOpt = Opt.some(payload)
        break

  if lastValidPayloadOpt.isNone:
    return err("Could not find payload for block " & $env.lastValidBlockHash &
      "send to sync client")

  let
    lastValidPayload = lastValidPayloadOpt.get()
    forkchoiceState = ForkchoiceState(
      headBlockHash: env.lastValidBlockHash,
      safeBlockHash: env.lastValidBlockHash,
      finalizedBlockHash: unit.genesisBlockHeader.hash,
    )
    version = distinctBase lastValidPayload.newPayloadVersion
    observed = ? env.syncClient.sendNewPayload(version, lastValidPayload)

  if observed.error:
    return err("unexpected error")

  let
    syncPayloadResponse = observed.payloadResponse
    #status = syncPayloadResponse.status
    fcuVersion = distinctBase lastValidPayload.forkchoiceUpdatedVersion
    syncForkchoiceResponse = ? env.syncClient.sendFCU(fcuVersion, forkchoiceState)
    status = syncForkchoiceResponse.payloadStatus.status

  if status notin [PayloadExecutionStatus.syncing, PayloadExecutionStatus.accepted]:
    return err("unexpected status " & $status)

  env.lastValidBlockForkchoiceState = forkchoiceState
  ok()

proc waitForSynchronization(env: SyncEnv, unit: SyncUnitEnv): Result[void, string] =
  # Wait for synchronization with continuous forkchoice updates

  # Get the target block number for logging
  let
    targetBlock = ? env.client.headerByHash(env.lastValidBlockHash)
    targetBlockNumber = targetBlock.number
    forkchoiceState = env.lastValidBlockForkchoiceState
    fcuVersion = distinctBase unit.syncPayload.get().forkchoiceUpdatedVersion
    response = ? env.syncClient.sendFCU(fcuVersion, forkchoiceState)

  if response.payloadStatus.status != PayloadExecutionStatus.valid:
    return err("Sync client failed to sync to block " &
      $env.lastValidBlockHash & " unexpected status " &
      $response.payloadStatus.status)

  # Verify the final state by fetching blocks from both clients
  # Note: Block unavailability is acceptable - FCU VALID is authoritative

  #client_block = None
  #sync_block = None

  #try:
  #  client_block = eth_rpc.get_block_by_hash_with_retry(
  #    last_valid_block_hash,
  #    max_attempts=5,
  #    wait_fixed=1.0,
  #  )
  #except BlockNotAvailableError as e:
  #  logger.debug(
  #    f"Block not available on client under test (acceptable): {e}"
  #  )
  #
  #try:
  #  sync_block = sync_eth_rpc.get_block_by_hash_with_retry(
  #    last_valid_block_hash,
  #    max_attempts=5,
  #    wait_fixed=1.0,
  #  )
  #except BlockNotAvailableError as e:
  #  logger.debug(
  #    f"Block not available on sync client (acceptable): {e}"
  #  )

  #[if sync_block is not None and client_block is not None:
    if sync_block["stateRoot"] != client_block["stateRoot"]:
      raise LoggedError(
        f"State root mismatch after sync. "
        f"Sync client: {sync_block['stateRoot']}, "
        f"Client under test: {client_block['stateRoot']}"
      )

    # Verify against expected post-state hash if provided
    if fixture.post_state_hash:
      if sync_block["stateRoot"] != str(fixture.post_state_hash):
        raise LoggedError(
          f"Final state root mismatch. "
          f"Expected: {fixture.post_state_hash}, "
          f"Got: {sync_block['stateRoot']}"
        )

    logger.info(
      f"Block state verified via eth_getBlockByHash: "
      f"{sync_block['stateRoot']}"
    )

  logger.info("Sync test completed successfully!")]#
  ok()

proc runTest(env: SyncEnv, unit: SyncUnitEnv): Result[void, string] =
  ? env.client.sendForkchoiceUpdateToGenesis(env.com, unit)
  ? env.sendPayloads(unit)
  ? env.initializeSync(unit)
  ? env.syncClient.sendForkchoiceUpdateToGenesis(env.syncCom, unit)
  ? env.node.connect(env.syncNode)
  ? env.triggerSync(unit)
  env.waitForSynchronization(unit)

proc processFile*(filePath: string, statelessEnabled = false, parallelEnabled = false, skipFiles: seq[string] = @[]) =
  let fixture = parseFixture(filePath, SyncFixture)
  let fileName = filePath.splitPath().tail

  for idx, unit in fixture.units:
    #if idx != 1:
    #  continue
    let
      testName = unit.name
      testUnit = unit.unit
    test testName & " from " & filePath:
      if fileName in skipFiles:
        skip()
      else:
        let header = testUnit.genesisBlockHeader.to(Header)
        check testUnit.genesisBlockHeader.hash == header.computeBlockHash()
        let
          env = prepareSyncEnv(testUnit, header, statelessEnabled, parallelEnabled)
          verify = env.runTest(testUnit)
        check verify == Result[void, string].ok()
        env.close()

when isMainModule:
  import std/cmdline

  if paramCount() == 0:
    let testFile = getAppFilename().splitPath().tail
    echo "Usage: " & testFile & " vector.json"
    quit(QuitFailure)

  processFile(paramStr(1))
