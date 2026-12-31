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
  std/[os, strutils, typetraits, algorithm],
  unittest2,
  stew/byteutils,
  eth/common/headers_rlp,
  web3/eth_api_types,
  web3/engine_api_types,
  web3/primitives,
  web3/conversions,
  web3/eth_api,
  json_rpc/rpcclient,
  ../../execution_api/[execution_types, execution_api],
  ../../execution_chain/core/chain/forked_chain,
  ../../execution_chain/core/eip4844,
  ../../execution_chain/beacon/[beacon_engine, payload_conv],
  ../../execution_chain/sync/beacon,
  ../../execution_chain/common/common,
  ../../execution_chain/utils/utils,
  ../../execution_api/engine_client,
  ./eest_parser,
  ./eest_reorg_env,
  ./eest_reorg_steps

type
  TxPair = object
    label: string
    index: uint64

  AssertHeadStep = object
    latest: string
    safe: string
    finalized: string

  CanonicalPair = object
    number: uint64
    label: string

  AssertCanonicalStep = object
    blocks: seq[CanonicalPair]

  TxStatus {.pure.} = enum
    dropped
    pending
    included

  AssertTxStatusStep = object
    tx: TxPair
    expect: seq[TxStatus]
    includedIn: string

  StateAccount = object
    balance: Opt[UInt256]
    nonce: Opt[uint64]
    code: Opt[seq[byte]]
    storage: Table[UInt256, FixedBytes[32]]

  AssertStateStep = object
    at: string
    accounts: Table[Address, StateAccount]

  AssertReceiptStep = object
    tx: TxPair
    blockLabel: string
    status: Opt[bool]

  AssertLogsStep = object
    fromBlock: string
    toBlock: string
    address: Address
    blocks: seq[string]

  SendRawTransactionStep = object
    tx: TxPair
    expect: seq[string]

  GetPayloadStep = object
    version: uint64
    parent: string
    bindLabel: string
    transactionsInclude: seq[TxPair]
    transactionsExclude: seq[TxPair]

  Observed = object
    status: Opt[PayloadExecutionStatus]
    latestValidHash: Opt[Hash32]
    validationError: Opt[string]
    errorCode: Opt[int]
    errorMessage: Opt[string]
    payloadId: Opt[Bytes8]
    headMoved: Opt[bool]

  Outcome = object
    id: string
    disputed: string
    status: Opt[PayloadExecutionStatus]
    latestValidHash: string
    errorCode: Opt[int]
    anyError: bool
    headMoved: Opt[bool]
    validationError: Opt[string]
    payloadId: string

  NewPayloadStep = object
    blockLabel: string
    expect: seq[Outcome]
    branches: Table[string, seq[Step]]

  ForkchoiceUpdatedStep = object
    version: uint64
    head: string
    safe: string
    finalized: string
    payloadAttributes: Opt[PayloadAttributes]
    expect: seq[Outcome]
    branches: Table[string, seq[Step]]

  ServePeerStep = object
    head: string

  AwaitHeadStep = object
    latest: string

  Step = object
    case kind: StepKind
    of AssertHead:
      assertHead: AssertHeadStep
    of AssertCanonical:
      assertCanonical: AssertCanonicalStep
    of AssertTxStatus:
      assertTxStatus: AssertTxStatusStep
    of AssertState:
      assertState: AssertStateStep
    of AssertReceipt:
      assertReceipt: AssertReceiptStep
    of AssertLogs:
      assertLogs: AssertLogsStep
    of SendRawTransaction:
      sendRawTransaction: SendRawTransactionStep
    of GetPayload:
      getPayload: GetPayloadStep
    of NewPayload:
      newPayload: NewPayloadStep
    of ForkchoiceUpdated:
      forkchoiceUpdated: ForkchoiceUpdatedStep
    of ServePeer:
      servePeer: ServePeerStep
    of AwaitHead:
      awaitHead: AwaitHeadStep

const
  debugMode = false
  GENESIS_LABEL = "genesis"
  NULL_LABEL = "null"
  ZERO_LABEL = "zero"
  ANY_LABEL = "any"
  NONE_LABEL = "none"
  REQUIRED_LABEL = "required"

func isNone(x: string): bool =
  x.len == 0

func isSome(x: string): bool =
  x.len > 0

func resolve(env: ReorgEnv, label: string): Result[Opt[Hash32], string] =
  env.bound.withValue(label, val):
    return ok(Opt.some(val.payload.blockHash))

  if label == GENESIS_LABEL:
    return ok(Opt.some(env.genesisHash))

  if label == ZERO_LABEL:
    return ok(Opt.some(default(Hash32)))

  if label == NULL_LABEL:
    return ok(Opt.none(Hash32))

  env.fixtures.withValue(label, val):
    ok(Opt.some(val.payload.params.payload.blockHash))
  do:
    err("resolve: unknown block " & label)

func txHash(env: ReorgEnv, x: TxPair): Result[Hash32, string] =
  env.bound.withValue(x.label, val):
    if x.index >= val.payload.transactions.len.uint64:
      return err("resolveTx: tx index out of bounds " & $x.index)
    else:
      return ok(keccak256(distinctBase val.payload.transactions[x.index]))

  env.fixtures.withValue(x.label, val):
    if x.index >= val.payload.params.payload.transactions.len.uint64:
      err("resolveTx: tx index out of bounds " & $x.index)
    else:
      ok(keccak256(distinctBase val.payload.params.payload.transactions[x.index]))
  do:
    err("resolve: unknown block " & x.label)

func blockNumber(env: ReorgEnv, label: string): Result[uint64, string] =
  if label == GENESIS_LABEL:
    return ok(env.genesisNumber)

  env.bound.withValue(label, val):
    return ok(val.payload.blockNumber.uint64)

  env.fixtures.withValue(label, val):
    ok(val.payload.params.payload.blockNumber.uint64)
  do:
    err("resolve: unknown block " & label)

func txRlp(env: ReorgEnv, x: TxPair): Result[seq[byte], string] =
  env.bound.withValue(x.label, val):
    if x.index >= val.payload.transactions.len.uint64:
      return err("txRlp: tx index out of bounds " & $x.index)
    else:
      return ok(distinctBase val.payload.transactions[x.index])

  env.fixtures.withValue(x.label, val):
    if x.index >= val.payload.params.payload.transactions.len.uint64:
      err("txRlp: tx index out of bounds " & $x.index)
    else:
      ok(distinctBase val.payload.params.payload.transactions[x.index])
  do:
    err("txRlp: unknown block " & x.label)

func labelOf(env: ReorgEnv, h: Hash32): string =
  env.labelsByHash.getOrDefault(h, $h)

func labelOf(env: ReorgEnv, h: Opt[Hash32]): string =
  if h.isNone:
    return NULL_LABEL
  env.labelOf(h.get())

proc assertHead(env: ReorgEnv, step: AssertHeadStep): Result[void, string] =
  const
    HEAD_TAGS = ["latest", "safe", "finalized"]
  let labels = [step.latest, step.safe, step.finalized]
  when debugMode:
    debugEcho "ASSERT HEAD: ", step.latest, ", safe: ", step.safe, ", finalized: ", step.finalized
  for i, label in labels:
    if label.isNone:
      continue
    let
      tag = HEAD_TAGS[i]
      got = ? env.client.headHash(tag)
      want = ? env.resolve(label)
    if got != want:
      return err("assertHead error, want: " & label & ", got: " & env.labelOf(got))
  ok()

proc checkCanonical(env: ReorgEnv, number: uint64, label: string): Result[void, string] =
  let
    got = ? env.client.canonicalHead(number)
    want = if label.isNone: Opt.none(Hash32) else: ? env.resolve(label)
  if got != want:
    return err("checkCanoninal " & $number & " error, want: " & $want & ", got: " & $got)
  ok()

proc assertCanonical(env: ReorgEnv, step: AssertCanonicalStep): Result[void, string] =
  for pair in step.blocks:
    ? env.checkCanonical(pair.number, pair.label)
  ok()

proc assertTxStatus(env: ReorgEnv, step: AssertTxStatusStep): Result[void, string] =
  let
    txHash = ? env.txHash(step.tx)
    tx = ? env.client.optTxByHash(txHash)
    status = if tx.isNone: TxStatus.dropped
             elif tx.get().blockHash.isNone: TxStatus.pending
             else: TxStatus.included

  if status notin step.expect:
    return err("tx status error, want: " & $step.expect & ", got: " & $status)

  if status == TxStatus.included and step.includedIn.isSome:
    doAssert tx.isSome and tx.get().blockHash.isSome
    let includedIn = ? env.resolve(step.includedIn)
    if tx.get().blockHash != includedIn:
      return err("tx status included in error, want " & step.includedIn & ", got: " & $tx.get().blockHash)
  ok()

proc assertState(env: ReorgEnv, step: AssertStateStep): Result[void, string] =
  var at = blockId(step.at)
  if step.at != "latest":
    let number = ? env.blockNumber(step.at)
    at = blockId(number)
    ? env.checkCanonical(number, step.at)

  for address, expected in step.accounts:
    if expected.balance.isSome:
      let gotBalance = ? env.client.balanceAt(address, at)
      if gotBalance != expected.balance.value:
        return err("balance error, want: " & $expected.balance.value & ", got: " & $gotBalance)

    if expected.nonce.isSome:
      let gotNonce = ? env.client.nonceAt(address, at)
      if gotNonce != expected.nonce.value:
        return err("nonce error, want: " & $expected.nonce.value & ", got: " & $gotNonce)

    if expected.code.isSome:
      let gotCode = ? env.client.codeAt(address, at)
      if gotCode != expected.code.value:
        return err("code error, want: " & toHex(expected.code.value) & ", got: " & toHex(gotCode))

    if expected.storage.len > 0:
      for key, value in expected.storage:
        let got = ? env.client.storageAt(address, key, at)
        if got != value:
          return err("storage error, want: " & $value & ", got: " & $got &
                     ", of: [" & $address & ", " & $key & "]")
  ok()

proc assertReceipt(env: ReorgEnv, step: AssertReceiptStep): Result[void, string] =
  let
    txHash = ? env.txHash(step.tx)
    receipt = ? env.client.optTxReceipt(txHash)

  if step.blockLabel.isNone:
    if receipt.isSome:
      return err("tx " & $step.tx & " has a receipt in block " &
                 $receipt.get().blockHash & ", expected none")
    return ok()

  if receipt.isNone:
    return err("tx " & $step.tx & " has no receipt, expected block " & step.blockLabel)

  let
    got = Opt.some(receipt.get().blockHash)
    blockHash = ? env.resolve(step.blockLabel)

  if got != blockHash:
    return err("tx " & $step.tx & " receipt is in " & $got & ", expected " & step.blockLabel)

  if step.status.isSome and receipt.get().status != step.status:
    return err("tx " & $step.tx & " receipt status " & $receipt.get().status &
               ", expected " & $step.status)
  ok()

func toBlockId(x: string): RtBlockIdentifier =
  try:
    blockId(parseInt(x).uint64)
  except ValueError:
    blockId(x)

func toAddressOrList(x: Address): AddressOrList =
  AddressOrList(kind: slkSingle, single: x)

func toFilterOptions(x: AssertLogsStep): FilterOptions =
  FilterOptions(
    fromBlock: Opt.some(toBlockId(x.fromBlock)),
    toBlock: Opt.some(toBlockId(x.toBlock)),
    address: toAddressOrList(x.address),
  )

proc assertLogs(env: ReorgEnv, step: AssertLogsStep): Result[void, string] =
  let
    opts = toFilterOptions(step)
    logs = ? env.client.getLogs(opts)

  var
    gotHashes: seq[Hash32]
    wantHashes: seq[Hash32]

  for label in step.blocks:
    let resolved = ? env.resolve(label)
    doAssert(resolved.isSome) # a block label never resolves null
    wantHashes.add(resolved.value)

  for log in logs:
    if log.blockHash.isSome:
      gotHashes.add log.blockHash.value
    else:
      return err("assertLogs error: missing blockHash")

  proc cmpHash(a, b: Hash32): int =
    cmpMem(a.data[0].addr, b.data[0].addr, sizeof(Hash32))

  gotHashes.sort(cmpHash)
  wantHashes.sort(cmpHash)

  if gotHashes != wantHashes:
    return err("log hashes mismatch")
  ok()

proc sendRawTransaction(env: ReorgEnv, step: SendRawTransactionStep): Result[void, string] =
  var getResult = "accepted"

  try:
    let txRlp = ? env.txRlp(step.tx)
    discard waitFor env.client.eth_sendRawTransaction(txRlp)
    getResult = "accepted"
  except RpcResponseError:
    getResult = "rejected"
  except CatchableError as ex:
    return err("sendRawTransaction: " & ex.msg)

  if getResult notin step.expect:
    return err("sendRawTransaction getResult: " & getResult & ", expected: " & $step.expect)
  ok()

proc getPayload(env: ReorgEnv, step: GetPayloadStep): Result[void, string] =
  if env.lastPayloadId.isNone:
    return err("no payloadId to retrieve")

  if step.version > Version.high.uint64:
    return err("unsupported getPayload version: " & $ step.version)

  let
    version = Version(step.version)
    payloadId = env.lastPayloadId.value
    response = ? env.client.getPayload(version, payloadId)
    payload = response.executionPayload
    wantParent = ? env.resolve(step.parent)

  if Opt.some(payload.parentHash) != wantParent:
    return err("built payload parent is " & $payload.parentHash &
               ", expected " & $wantParent)

  let attributes = env.lastPayloadAttributes
  if attributes.isSome and (
     payload.timestamp.uint64 != attributes.value.timestamp.uint64 or
     payload.prevRandao != attributes.value.prevRandao):
    return err("built payload has timestamp " & $payload.timestamp.uint64 &
               " and prevRandao " & $payload.prevRandao &
               ", requested " & $attributes.value.timestamp.uint64 &
               " and " & $attributes.value.prevRandao)

  let previous = env.labelsByHash.getOrDefault(payload.blockHash, "NO LABEL")
  if previous in env.bound and previous != step.bindLabel:
    return err("built payload is the one bound to " & $previous)

  var included: seq[Hash32]
  for tx in payload.transactions:
    included.add(keccak256(distinctBase tx))

  for tx in step.transactionsInclude:
    let txref = ? env.txHash(tx)
    if txref notin included:
      return err("built payload misses tx " & $txref)

  for tx in step.transactionsExclude:
    let txref = ? env.txHash(tx)
    if txref in included:
      return err("built payload includes tx " & $txref)

  var versionedHashes: seq[VersionedHash]
  if response.blobsBundle.isSome:
    for c in response.blobsBundle.value.commitments:
      versionedHashes.add(kzgToVersionedHash(c.data))

  env.bound[step.bindLabel] = BoundPayload(
    payload: payload,
    versionedHashes: versionedHashes,
    parentBeaconBlockRoot: if attributes.isSome: attributes.value.parentBeaconBlockRoot
                           else: Opt.none(Hash32),
    executionRequests: response.executionRequests,
  )
  env.labelsByHash[payload.blockHash] = step.bindLabel
  ok()

func newPayloadVersion(com: CommonRef, number: uint64, time: EthTime): Opt[uint64] =
  let fork = com.toHardFork(ForkDeterminationInfo(number: number, time: Opt.some(time)))
  if fork <= London:
    err()
  elif fork == MergeFork:
    ok(1'u64)
  elif fork == Shanghai:
    ok(2'u64)
  elif fork == Cancun:
    ok(3'u64)
  elif fork in [Prague, Osaka]:
    ok(4'u64)
  else:
    ok(5'u64)

proc newPayloadParams(env: ReorgEnv, label: string): (PayloadParam, uint64) =
  if label notin env.bound:
    try:
      let payload = env.fixtures[label].payload
      return (payload.params, uint64(payload.newPayloadVersion))
    except KeyError as exc:
      raiseAssert(exc.msg)

  let
    bound = try: env.bound[label]
            except KeyError as exc:
              raiseAssert(exc.msg)
    version = env.com.newPayloadVersion(
                bound.payload.blockNumber.uint64, bound.payload.timestamp.EthTime)
  doAssert version.isSome

  let
    params = PayloadParam(
      payload: bound.payload,
      versionedHashes: Opt.some(bound.versionedHashes),
      parentBeaconBlockRoot: bound.parentBeaconBlockRoot,
      executionRequests: bound.executionRequests,
    )
  (params, version.value)

func matches(env: ReorgEnv, outcome: Outcome, observed: Observed): Result[bool, string] =
  if outcome.errorCode.isSome:
    return ok(observed.errorCode == outcome.errorCode)
  if outcome.anyError:
    return ok(observed.errorCode.isSome)
  if observed.errorCode.isSome:
    return ok(false)
  if outcome.status.isSome and observed.status != outcome.status:
    return ok(false)
  if outcome.latestValidHash.isSome:
    let want = outcome.latestValidHash
    if want == NULL_LABEL:
      if observed.latestValidHash.isSome:
        return ok(false)
    elif want != ANY_LABEL:
      let resolvedWant = ? env.resolve(want)
      if observed.latestValidHash != resolvedWant:
        return ok(false)
  if outcome.validationError == Opt.some(REQUIRED_LABEL):
    if observed.validationError.isNone:
      return ok(false)
  elif outcome.validationError == Opt.some(NONE_LABEL):
    if observed.validationError.isSome:
      return ok(false)
  if outcome.payloadId == "nonNull" and observed.payloadId.isNone:
    return ok(false)
  if outcome.payloadId == NULL_LABEL and observed.payloadId.isSome:
    return ok(false)
  if outcome.headMoved.isSome and observed.headMoved != outcome.headMoved:
    return ok(false)
  return ok(true)

func selectFunc(env: ReorgEnv, expect: seq[Outcome], observed: Observed): Result[Outcome, string] =
  if expect.len == 0:
    return err("fixture step has no expected outcomes (unannotated fixture)")

  for outcome in expect:
    let match = ? env.matches(outcome, observed)
    if match:
      return ok(outcome)

  err("no outcome match")

proc sendNewPayload(env: ReorgEnv, version: uint64, param: PayloadParam): Result[Observed, string] =
  if version <= 0 or version > 5:
    return err("Unsupported NewPayload version: " & $version)

  try:
    let client = env.client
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
    ok(Observed(
       status: Opt.some(status.status),
       latestValidHash: status.latestValidHash,
       validationError: status.validationError,
    ))
  except RpcResponseError as ex:
    ok(Observed(errorCode: Opt.some(ex.code), errorMessage: Opt.some(ex.msg)))
  except CatchableError as ex:
    err(ex.msg)

proc runSteps(env: ReorgEnv, steps: openArray[Step], depth = 0): Result[void, string]

proc newPayload(env: ReorgEnv, step: NewPayloadStep, depth: int): Result[void, string] =
  when debugMode:
    debugEcho "NEWPAYLOAD: ", step.blockLabel
  let
    (params, version) = env.newPayloadParams(step.blockLabel)
    observed = ? env.sendNewPayload(version, params)
    outcome = ? env.selectFunc(step.expect, observed)
    branches = step.branches.getOrDefault(outcome.id)

  env.runSteps(branches, depth + 1)

proc sendFCU(env: ReorgEnv,
             version: uint64,
             state: ForkchoiceState,
             attributes: Opt[PayloadAttributes]): Result[Observed, string] =
  if version <= 0 or version > 4:
    return err("Unsupported FCU version: " & $version)

  try:
    let client = env.client
    let response =
      if version == 1:
        waitFor client.engine_forkchoiceUpdatedV1(state, attributes)
      elif version == 2:
        waitFor client.engine_forkchoiceUpdatedV2(state, attributes)
      elif version == 3:
        waitFor client.engine_forkchoiceUpdatedV3(state, attributes)
      else:
        waitFor client.engine_forkchoiceUpdatedV4(state, attributes, custodyColumns = Opt.none(FixedBytes[16]))

    let
      ps = response.payloadStatus

    env.lastPayloadId = response.payloadId
    env.lastPayloadAttributes = attributes

    ok(Observed(
      status: Opt.some(ps.status),
      latestValidHash: ps.latestValidHash,
      validationError: ps.validationError,
      payloadId: response.payloadId,
    ))
  except RpcResponseError as ex:
    ok(Observed(errorCode: Opt.some(ex.code), errorMessage: Opt.some(ex.msg)))
  except CatchableError as ex:
    err(ex.msg)

proc forkchoiceUpdated(env: ReorgEnv, step: ForkchoiceUpdatedStep, depth: int): Result[void, string] =
  doAssert step.version != 0

  let
    head = ? env.resolve(step.head)
    safe = ? env.resolve(step.safe)
    finalized = ? env.resolve(step.finalized)
    state = ForkchoiceState(
      headBlockHash: head.get(default(Hash32)),
      safeBlockHash: safe.get(default(Hash32)),
      finalizedBlockHash: finalized.get(default(Hash32)),
    )

  when debugMode:
    debugEcho "FCU head: ", step.head, ", safe: ", step.safe, ", finalized: ", step.finalized
  var observed = ? env.sendFCU(step.version, state, step.payloadAttributes)

  if observed.status == Opt.some(PayloadExecutionStatus.syncing):
    env.forkchoiceSent[step.head] = ForkchoiceSent(
      state: state,
      version: step.version,
    )

  func anyFunc(step: ForkchoiceUpdatedStep): bool =
    for x in step.expect:
      if x.headMoved.isSome:
        return true
    false

  if observed.errorCode.isNone and anyFunc(step):
    let headHash = ? env.client.headHash("latest")
    observed.headMoved = Opt.some(headHash == head)

  let
    outcome = ? env.selectFunc(step.expect, observed)
    branches = step.branches.getOrDefault(outcome.id)

  env.runSteps(branches, depth + 1)

proc setChain(env: ReorgEnv, label: string): Result[void, string] =
  var
    label = label
    payloads: seq[PayloadItem]

  while label != GENESIS_LABEL:
    env.fixtures.withValue(label, item):
      payloads.add(item.payload)
      label = item.parent
    do:
      return err(label & " not found")

  let
    chain = env.syncChain()

  try:
    for i in countdown(payloads.len-1, 0):
      let
        params = payloads[i].params
        requestsHash = calcRequestsHash(params.executionRequests)
        blk =
          try:
            ethBlock(params.payload, params.parentBeaconBlockRoot, requestsHash)
          except RlpError as e:
            return err("Failed to decode block in payload: " & e.msg)
        blockAccessList =
          try:
            blockAccessList(params.payload)
          except RlpError as e:
            return err("Failed to decode BAL in payload: " & e.msg)

      (waitFor chain.importBlock(blk, blockAccessList)).isOkOr:
        return err(error.msg)

    if payloads.len > 0:
      let
        payload = payloads[0].params.payload
      ? chain.forkChoice(payload.blockHash, zeroHash32, zeroHash32)

      # TODO: make the syncer react faster to sync request
      # com.headerTargetRequest took 10s before triggering the sync
      # syncer.configTarget took 5s
      env.node.syncer.configTarget(payload.blockHash, true)

  except CancelledError as exc:
    return err(exc.msg)

  ok()

proc servePeer(env: ReorgEnv, step: ServePeerStep): Result[void, string] =
  ? env.setChain(step.head)
  if not env.peer:
    env.peer = ? env.node.connect(env.syncNode)
  ok()

proc awaitHead(env: ReorgEnv, step: AwaitHeadStep): Result[void, string] =
  const
    SYNC_TIMEOUT = seconds(60)
    SYNC_POLL_INTERVAL = milliseconds(500)

  if step.latest notin env.forkchoiceSent:
    return err("no forkchoiceUpdated to " & step.latest &
      " was answered SYNCING")
  let
    target = ? env.resolve(step.latest)
    start = Moment.now()

  try:
    while true:
      let head = ? env.client.headHash("latest")
      if head == target:
        break
      if Moment.now() - start >= SYNC_TIMEOUT:
        return err("sync timeout")
      waitFor sleepAsync(SYNC_POLL_INTERVAL)
  except CancelledError as exc:
    return err(exc.msg)
  ok()

proc runSteps(env: ReorgEnv, steps: openArray[Step], depth = 0): Result[void, string] =
  for i, step in steps:
    when debugMode:
      debugEcho depth, ".", i, ": ", step.kind
    case step.kind
    of AssertHead: ?env.assertHead(step.assertHead)
    of AssertCanonical: ?env.assertCanonical(step.assertCanonical)
    of AssertTxStatus: ?env.assertTxStatus(step.assertTxStatus)
    of AssertState: ?env.assertState(step.assertState)
    of AssertReceipt: ?env.assertReceipt(step.assertReceipt)
    of AssertLogs: ?env.assertLogs(step.assertLogs)
    of SendRawTransaction: ?env.sendRawTransaction(step.sendRawTransaction)
    of GetPayload: ?env.getPayload(step.getPayload)
    of NewPayload: ?env.newPayload(step.newPayload, depth)
    of ForkchoiceUpdated: ?env.forkchoiceUpdated(step.forkchoiceUpdated, depth)
    of ServePeer: ?env.servePeer(step.servePeer)
    of AwaitHead: ?env.awaitHead(step.awaitHead)
  ok()

proc readValue*(
    r: var JsonReader[EthJson], val: var TxPair
) {.gcsafe, raises: [IOError, SerializationError].} =
  wrapValueError:
    r.parseObject(key):
      case key:
      of "block": val.label = r.parseString()
      of "index": val.index = parseInt(r.parseString()).uint64
      else: discard r.parseAsString()

proc readValue*(
    r: var JsonReader[EthJson], val: var seq[CanonicalPair]
) {.gcsafe, raises: [IOError, SerializationError].} =
  wrapValueError:
    for key in r.readObjectFields(Numero):
      val.add CanonicalPair(
        number: key.uint64,
        label: r.parseString(),
      )

proc readValue*(
    r: var JsonReader[EthJson], val: var StateAccount
) {.gcsafe, raises: [IOError, SerializationError].} =
  wrapValueError:
    r.parseObject(key):
      case key
      of "balance": val.balance = Opt.some(r.readValue(UInt256))
      of "nonce": val.nonce = Opt.some(r.readValue(Numero).uint64)
      of "code": val.code = Opt.some(r.readValue(seq[byte]))
      of "storage":
        for slot in r.readObjectFields(UInt256):
          val.storage[slot] = r.readValue(FixedBytes[32])
      else: discard r.parseAsString()

proc readValue*(
    r: var JsonReader[EthJson], val: var Table[Address, StateAccount]
) {.gcsafe, raises: [IOError, SerializationError].} =
  wrapValueError:
    for key in r.readObjectFields(Address):
      val[key] = r.readValue(StateAccount)

proc readValue*(
    r: var JsonReader[EthJson], val: var Outcome
) {.gcsafe, raises: [IOError, SerializationError].} =
  wrapValueError:
    r.parseObject(key):
      case key
      of "id": val.id = r.parseString()
      of "disputed": val.disputed = r.parseString()
      of "status": val.status = Opt.some(r.readValue(PayloadExecutionStatus))
      of "latestValidHash": val.latestValidHash = r.parseString()
      of "errorCode":
        let code = r.parseString()
        val.errorCode = Opt.some(parseInt(code))
      of "anyError": val.anyError = r.parseBool()
      of "headMoved": val.headMoved = Opt.some(r.parseBool())
      of "validationError": val.validationError = Opt.some(r.parseString())
      of "payloadId": val.payloadId = r.parseString()
      else: discard r.parseAsString()

func decodeJson(data: JsonString, T: typedesc): Result[T, string]=
  {.noSideEffect.}:
    try:
      ok(EthJson.decode(data.string, T))
    except CatchableError as exc:
      err(exc.msg)

func decodeAddress(data: JsonString): Result[Address, string]=
  {.noSideEffect.}:
    try:
      ok(Address.fromHex(data.string))
    except CatchableError as exc:
      err(exc.msg)

func decodeU64(data: JsonString): Result[uint64, string]=
  {.noSideEffect.}:
    try:
      ok(parseInt(data.string).uint64)
    except CatchableError as exc:
      err(exc.msg)

func initStep(step: var AssertHeadStep, raw: RawStep): Result[void, string] =
  for x in raw.fields:
    case x.name:
    of "latest": step.latest = x.data.string
    of "safe": step.safe = x.data.string
    of "finalized": step.finalized = x.data.string
    else: return err("AssertHead unknown field: " & x.name)
  ok()

func initStep(step: var AssertCanonicalStep, raw: RawStep): Result[void, string] =
  for x in raw.fields:
    case x.name:
    of "blocks": step.blocks = ? decodeJson(x.data, seq[CanonicalPair])
    else: return err("AssertCanonical unknown field: " & x.name)
  ok()

func initStep(step: var AssertTxStatusStep, raw: RawStep): Result[void, string] =
  for x in raw.fields:
    case x.name:
    of "tx": step.tx = ? decodeJson(x.data, TxPair)
    of "expect":
      let node = ? decodeJson(x.data, seq[string])
      for z in node:
        case z:
        of "dropped": step.expect.add TxStatus.dropped
        of "pending": step.expect.add TxStatus.pending
        of "included": step.expect.add TxStatus.included
        else: return err("AssertTxStatus unknown status: " & z)
    of "includedIn": step.includedIn = x.data.string
    else: return err("AssertTxStatus unknown field: " & x.name)
  ok()

func initStep(step: var AssertStateStep, raw: RawStep): Result[void, string] =
  for x in raw.fields:
    case x.name:
    of "at": step.at = x.data.string
    of "accounts": step.accounts = ? decodeJson(x.data, Table[Address, StateAccount])
    else: return err("AssertReceipt unknown field: " & x.name)
  ok()

func initStep(step: var AssertReceiptStep, raw: RawStep): Result[void, string] =
  for x in raw.fields:
    case x.name:
    of "tx": step.tx = ? decodeJson(x.data, TxPair)
    of "block": step.blockLabel = x.data.string
    of "status": step.status = Opt.some(if x.data.string == "true": true else: false)
    else: return err("AssertReceipt unknown field: " & x.name)
  ok()

func initStep(step: var AssertLogsStep, raw: RawStep): Result[void, string] =
  for x in raw.fields:
    case x.name:
    of "fromBlock": step.fromBlock = x.data.string
    of "toBlock": step.toBlock = x.data.string
    of "address": step.address = ? decodeAddress(x.data)
    of "blocks": step.blocks = ? decodeJson(x.data, seq[string])
    else: return err("AssertLogs unknown field: " & x.name)
  ok()

func initStep(step: var SendRawTransactionStep, raw: RawStep): Result[void, string] =
  for x in raw.fields:
    case x.name:
    of "tx": step.tx = ? decodeJson(x.data, TxPair)
    of "expect": step.expect = ? decodeJson(x.data, seq[string])
    else: return err("SendRawTransaction unknown field: " & x.name)
  ok()

func initStep(step: var GetPayloadStep, raw: RawStep): Result[void, string] =
  for x in raw.fields:
    case x.name:
    of "version": step.version = ? decodeU64(x.data)
    of "parent": step.parent = x.data.string
    of "bind": step.bindLabel = x.data.string
    of "transactionsInclude": step.transactionsInclude = ? decodeJson(x.data, seq[TxPair])
    of "transactionsExclude": step.transactionsExclude = ? decodeJson(x.data, seq[TxPair])
    else: return err("GetPayload unknown field: " & x.name)
  ok()

func buildSteps(steps: openArray[RawStep]): Result[seq[Step], string]

func initStep(step: var NewPayloadStep, raw: RawStep): Result[void, string] =
  for x in raw.fields:
    case x.name:
    of "block": step.blockLabel = x.data.string
    of "expect": step.expect = ? decodeJson(x.data, seq[Outcome])
    else:
      return err("NewPayload unknown field: " & x.name)
  for x in raw.branches:
    step.branches[x.id] = ? buildSteps(x.steps)
  ok()

func initStep(step: var ForkchoiceUpdatedStep, raw: RawStep): Result[void, string] =
  for x in raw.fields:
    case x.name:
    of "version": step.version = ? decodeU64(x.data)
    of "head": step.head = x.data.string
    of "safe": step.safe = x.data.string
    of "finalized": step.finalized = x.data.string
    of "payloadAttributes":
      let attr = ? decodeJson(x.data, PayloadAttributes)
      step.payloadAttributes = Opt.some(attr)
    of "expect": step.expect = ? decodeJson(x.data, seq[Outcome])
    else: return err("ForkchoiceUpdated unknown field: " & x.name)
  for x in raw.branches:
    step.branches[x.id] = ? buildSteps(x.steps)
  ok()

func initStep(step: var ServePeerStep, raw: RawStep): Result[void, string] =
  for x in raw.fields:
    case x.name:
    of "head": step.head = x.data.string
    else:
      return err("ServePeer unknown field: " & x.name)
  ok()

func initStep(step: var AwaitHeadStep, raw: RawStep): Result[void, string] =
  for x in raw.fields:
    case x.name:
    of "latest": step.latest = x.data.string
    else:
      return err("AwaitHead unknown field: " & x.name)
  ok()

func buildSteps(steps: openArray[RawStep]): Result[seq[Step], string] =
  var res: seq[Step]
  for raw in steps:
    var step = Step(kind: raw.kind)
    case raw.kind
    of AssertHead:
      ? step.assertHead.initStep(raw)
    of AssertCanonical:
      ? step.assertCanonical.initStep(raw)
    of AssertTxStatus:
      ? step.assertTxStatus.initStep(raw)
    of AssertState:
      ? step.assertState.initStep(raw)
    of AssertReceipt:
      ? step.assertReceipt.initStep(raw)
    of AssertLogs:
      ? step.assertLogs.initStep(raw)
    of SendRawTransaction:
      ? step.sendRawTransaction.initStep(raw)
    of GetPayload:
      ? step.getPayload.initStep(raw)
    of NewPayload:
      ? step.newPayload.initStep(raw)
    of ForkchoiceUpdated:
      ? step.forkchoiceUpdated.initStep(raw)
    of ServePeer:
      ? step.servePeer.initStep(raw)
    of AwaitHead:
      ? step.awaitHead.initStep(raw)
    res.add(step)
  ok(move(res))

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

proc sendForkchoiceUpdateToGenesis(env: ReorgEnv, unit: EngineReorgUnitEnv): Result[Observed, string] =
  let
    version = env.com.fcuVersion(0, unit.genesisBlockHeader.timestamp.EthTime).valueOr:
      return err("genesis: fcu version not available")
    state=ForkchoiceState(
      headBlockHash: unit.genesisBlockHeader.hash,
    )
  env.sendFCU(version, state, Opt.none(PayloadAttributes))

proc verifyGenesisBlockHash(env: ReorgEnv, observed: Observed): Result[void, string] =
  if observed.status != Opt.some(PayloadExecutionStatus.valid):
    return err("genesis: status not valid: " & $ observed.status)

  let canon = ? env.client.canonicalHead(0'u64)
  if observed.latestValidHash != canon:
    return err("want: " & $env.genesisHash &
      ", fcu: " & $observed.latestValidHash &
      ", rpc: " & $canon
    )
  ok()

proc processFile*(filePath: string, statelessEnabled = false, parallelEnabled = false, skipFiles: seq[string] = @[]) =
  let fixture = parseFixture(filePath, EngineReorgFixture)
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
          env = prepareReorgEnv(testUnit, header, statelessEnabled, parallelEnabled)
          steps = buildSteps(testUnit.steps).expect("no error")
          observed = env.sendForkchoiceUpdateToGenesis(testUnit).expect("no error")

        let verify = env.verifyGenesisBlockHash(observed)
        check verify == Result[void, string].ok()

        if verify.isOk:
          let res = env.runSteps(steps)
          check res == Result[void, string].ok()

        env.close()

when isMainModule:
  import std/cmdline

  if paramCount() == 0:
    let testFile = getAppFilename().splitPath().tail
    echo "Usage: " & testFile & " vector.json"
    quit(QuitFailure)

  processFile(paramStr(1))
