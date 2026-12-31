# Nimbus
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

import
  results,
  chronicles,
  chronos,
  eth/common/hashes,
  web3/primitives,
  json_rpc/errors,
  ../../core/tx_pool,
  ../web3_eth_conv,
  ../beacon_engine,
  ../payload_conv,
  ./api_utils,
  ./api_witness

{.push gcsafe, raises:[].}

logScope:
  topics = "beacon engine"

func validateVersionedHashed(txs: openArray[Transaction],
                              expected: openArray[Hash32]): bool =
  var versionedHashes: seq[VersionedHash]
  for tx in txs:
    versionedHashes.add tx.versionedHashes

  if versionedHashes.len != expected.len:
    return false

  for i, x in expected:
    if distinctBase(x) != versionedHashes[i].data:
      return false
  true

template validateVersion(com, timestamp, payloadVersion, apiVersion, payload) =
  if apiVersion == Version.V5:
    if not com.isAmsterdamOrLater(timestamp):
      raise unsupportedFork("newPayloadV5 expect payload timestamp fall within Amsterdam")

  elif apiVersion == Version.V4:
    if not com.isPragueOrLater(timestamp) or com.isAmsterdamOrLater(timestamp):
      raise unsupportedFork("newPayloadV4 expect payload timestamp fall within Prague..Osaka")

  elif apiVersion == Version.V3:
    if not com.isCancunOrLater(timestamp) or com.isPragueOrLater(timestamp):
      raise unsupportedFork("newPayloadV3 expect payload timestamp fall within Cancun")

  elif com.isCancunOrLater(timestamp):
    raise unsupportedFork("newPayload" & $apiVersion &
      " expect payload timestamp before Cancun")

  if com.isAmsterdamOrLater(timestamp):
    # TODO: probably blockAccessList field should be a seq[byte] instead of Opt[seq[byte]]
    if payload.blockAccessList.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": payload missing blockAccessList")

    if payload.slotNumber.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": payload missing slotNumber")

    if payload.excessBlobGas.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": payload missing excessBlobGas")

    if payload.blobGasUsed.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": payload missing blobGasUsed")

    if payload.withdrawals.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": payload missing withdrawals")

  elif com.isPragueOrLater(timestamp):
    if payload.excessBlobGas.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": payload missing excessBlobGas")

    if payload.blobGasUsed.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": payload missing blobGasUsed")

    if payload.withdrawals.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": payload missing withdrawals")

  elif com.isCancunOrLater(timestamp):
    if payload.excessBlobGas.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": payload missing excessBlobGas")

    if payload.blobGasUsed.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": payload missing blobGasUsed")

    if payload.withdrawals.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": payload missing withdrawals")

  elif com.isShanghaiOrLater(timestamp):
    if payload.withdrawals.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": payload missing withdrawals")

  elif payloadVersion != Version.V1:
    raise invalidParams("if timestamp is earlier than Shanghai, " &
      "payload must be ExecutionPayloadV1, got ExecutionPayload" & $payloadVersion)

  if payload.withdrawals.isSome:
    if not com.isShanghaiOrLater(EthTime payload.timestamp):
      raise invalidParams("newPayload" & $apiVersion &
        ": withdrawals appear before Shanghai")

  if payload.blobGasUsed.isSome:
    if not com.isCancunOrLater(EthTime payload.timestamp):
      raise invalidParams("newPayload" & $apiVersion &
        ": blobGasUsed appear before Cancun")

  if payload.excessBlobGas.isSome:
    if not com.isCancunOrLater(EthTime payload.timestamp):
      raise invalidParams("newPayload" & $apiVersion &
        ": excessBlobGas appear before Cancun")

  # TODO: probably blockAccessList field should be a seq[byte] instead of Opt[seq[byte]]
  if payload.blockAccessList.isSome and payload.blockAccessList.value.len > 0:
    if not com.isAmsterdamOrLater(EthTime payload.timestamp):
      raise invalidParams("newPayload" & $apiVersion &
        ": blockAccessList appear before Amsterdam")

  if payload.slotNumber.isSome:
    if not com.isAmsterdamOrLater(EthTime payload.timestamp):
      raise invalidParams("newPayload" & $apiVersion &
        ": slotNumber appear before Amsterdam")

template validatePayload(apiVersion, payload) =
  # newPayloadV2 also takes payloads from before Shanghai, which have no
  # withdrawals. `validateVersion` requires them from Shanghai on.
  if apiVersion >= Version.V3:
    if payload.withdrawals.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": withdrawals is expected from execution payload")
    if payload.blobGasUsed.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": blobGasUsed is expected from execution payload")
    if payload.excessBlobGas.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": excessBlobGas is expected from execution payload")

  if apiVersion >= Version.V5:
    if payload.blockAccessList.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": blockAccessList is expected from execution payload")
    if payload.slotNumber.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": slotNumber is expected from execution payload")

# https://github.com/ethereum/execution-apis/blob/40088597b8b4f48c45184da002e27ffc3c37641f/src/engine/prague.md#request
func validateExecutionRequest(
            com: CommonRef,
            timestamp: EthTime,
            requests: openArray[seq[byte]], 
            apiVersion: Version):
              Opt[PayloadStatus] {.raises: [RpcResponseError].} =
  var previousRequestType = -1
  for request in requests:
    if request.len == 0:
      raise invalidParams("newPayload" & $apiVersion &
        ": Execution request data must not be empty")

    let requestType = request[0]
    if requestType.int <= previousRequestType:
      raise invalidParams("newPayload" & $apiVersion &
        ": Execution requests are not in strictly ascending order")

    if request.len == 1:
      raise invalidParams("newPayload" & $apiVersion &
        ": Empty data for request type " & $requestType)

    if apiVersion >= Version.V5:
      if com.isBogotaOrLater(timestamp):
        if requestType notin [
            DEPOSIT_REQUEST_TYPE,
            WITHDRAWAL_REQUEST_TYPE,
            CONSOLIDATION_REQUEST_TYPE,
            BUILDER_DEPOSIT_REQUEST_TYPE,
            BUILDER_EXIT_REQUEST_TYPE,
            VALIDATOR_PQ_REGISTRATION_REQUEST_TYPE,
            BUILDER_PQ_REGISTRATION_REQUEST_TYPE]:
          return Opt.some(invalidStatus(
            "newPayload" & $apiVersion & ": Invalid execution request type" & $requestType))
      else:
        if requestType notin [
            DEPOSIT_REQUEST_TYPE,
            WITHDRAWAL_REQUEST_TYPE,
            CONSOLIDATION_REQUEST_TYPE,
            BUILDER_DEPOSIT_REQUEST_TYPE,
            BUILDER_EXIT_REQUEST_TYPE]:
          return Opt.some(invalidStatus(
            "newPayload" & $apiVersion & ": Invalid execution request type" & $requestType))
    else:
      if requestType notin [
        DEPOSIT_REQUEST_TYPE,
        WITHDRAWAL_REQUEST_TYPE,
        CONSOLIDATION_REQUEST_TYPE]:
        return Opt.some(invalidStatus(
          "newPayload" & $apiVersion & ": Invalid execution request type" & $requestType))

    previousRequestType = requestType.int
  Opt.none(PayloadStatus)

proc newPayload*(ben: BeaconEngineRef,
                 apiVersion: Version,
                 payload: ExecutionPayload,
                 versionedHashes = Opt.none(seq[Hash32]),
                 beaconRoot = Opt.none(Hash32),
                 executionRequests = Opt.none(seq[seq[byte]]),
                 withWitness = false):
                   Future[PayloadStatus] {.async: (raises: [CancelledError, RpcResponseError]).} =

  trace "Engine API request received",
    meth = "newPayload",
    number = payload.blockNumber,
    hash = payload.blockHash

  if apiVersion >= Version.V3:
    if beaconRoot.isNone:
      raise invalidParams("newPayloadV" & $apiVersion &
        ": expect beaconRoot but got none")

  if apiVersion >= Version.V4:
    if executionRequests.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": executionRequests is expected from execution payload")

    let res = validateExecutionRequest(
                ben.com, 
                payload.timestamp.EthTime, 
                executionRequests.value, 
                apiVersion)
    if res.isSome:
      return res.value

  let
    com = ben.com
    chain = ben.chain
    timestamp = ethTime payload.timestamp
    version = payload.version

  validatePayload(apiVersion, payload)
  validateVersion(com, timestamp, version, apiVersion, payload)

  let
    requestsHash = calcRequestsHash(executionRequests)
    blk =
      try:
        ethBlock(payload, beaconRoot, requestsHash)
      except RlpError as e:
        warn "Failed to decode payload",
          error = e.msg
        return invalidStatus("newPayload" & $apiVersion &
          ": Failed to decode block in payload: " & e.msg)
    blockAccessList =
      try:
        blockAccessList(payload)
      except RlpError as e:
        warn "Failed to decode payload",
          error = e.msg
        return invalidStatus("newPayload" & $apiVersion &
          ": Failed to decode BAL in payload: " & e.msg)

  if apiVersion >= Version.V3:
    if versionedHashes.isNone:
      raise invalidParams("newPayload" & $apiVersion &
        ": expect blobVersionedHashes but got none")

    if not validateVersionedHashed(blk.transactions, versionedHashes.value):
      return invalidStatus("newPayload" & $apiVersion &
        ": invalid blob versionedHashes")

  template header: Header = blk.header

  let blockHash = payload.blockHash
  header.validateBlockHash(blockHash, version).isOkOr:
    return error

  # If we already have the block locally, ignore the entire execution and just
  # return a fake success.
  if chain.haveBlockAndState(blockHash):
    debug "Ignoring already known payload",
      number = header.number, hash = blockHash.short
    return
      if withWitness:
        validStatus(blockHash, ben.collectWitness(blk))
      else:
        validStatus(blockHash)

  # If this block was rejected previously, keep rejecting it
  block:
    let res = ben.checkInvalidAncestor(blockHash, blockHash)
    if res.isSome:
      return res.value

  # If the parent is missing, we - in theory - could trigger a sync, but that
  # would also entail a reorg. That is problematic if multiple sibling blocks
  # are being fed to us, and even moreso, if some semi-distant uncle shortens
  # our live chain. As such, payload execution will not permit reorgs and thus
  # will not trigger a sync cycle. That is fine though, if we get a fork choice
  # update after legit payload executions.
  let parent = chain.headerByHash(header.parentHash).valueOr:
    return ben.delayPayloadImport(blockHash, blk, blockAccessList)

  # We have an existing parent, do some sanity checks to avoid the beacon client
  # triggering too early
  let ttd = com.ttd.get(high(UInt256))

  if version == Version.V1:
    let txFrame = chain.latestTxFrame()
    let ptd  = txFrame.getScore(header.parentHash).valueOr:
      0.u256
    let gptd  = txFrame.getScore(parent.parentHash)
    if ptd < ttd:
      warn "Ignoring pre-merge payload",
        number = header.number, hash = blockHash.short, ptd, ttd
      return invalidStatus()
    if parent.difficulty > 0.u256 and gptd.isSome and gptd.value >= ttd:
      warn "Ignoring pre-merge parent block",
        number = header.number, hash = blockHash.short, ptd, ttd
      return invalidStatus()

  if header.timestamp <= parent.timestamp:
    warn "Invalid timestamp",
      number = header.number, parentNumber = parent.number,
      parent = parent.timestamp, header = header.timestamp
    return invalidStatus(header.parentHash, "Invalid timestamp")

  if not chain.haveBlockAndState(header.parentHash):
    chain.quarantine.addOrphan(blockHash, blk, blockAccessList)
    warn "State not available, ignoring new payload",
      hash   = blockHash.short,
      number = header.number,
      parent = header.parentHash.short,
      head   = chain.latestNumber
    let
      blockHash = latestValidHash(parent)
    return acceptedStatus(blockHash)

  trace "Importing block without sethead",
    hash = blockHash, number = header.number

  (await chain.importBlock(blk, blockAccessList)).isOkOr:
    warn "Error importing block",
      number = header.number,
      hash = blockHash.short,
      parent = header.parentHash.short,
      error = error.msg
    ben.setInvalidAncestor(header, blockHash)
    let
      blockHash = latestValidHash(parent)
    return invalidStatus(blockHash, error.msg)

  ben.txPool.removeNewBlockTxs(blk, Opt.some(blockHash))

  info "New payload validated",
    number = header.number,
    hash = blockHash.short,
    parent = header.parentHash.short,
    txs = blk.transactions.len,
    gasUsed = header.gasUsed,
    blobGas = header.blobGasUsed.get(0'u64)

  if withWitness:
    validStatus(blockHash, ben.collectWitness(blk))
  else:
    validStatus(blockHash)
