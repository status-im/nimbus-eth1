# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.define: unittest2DisableParamFiltering.}
{.push raises: [].}

import
  std/[os, strutils],
  unittest2,
  results,
  json_rpc/rpcclient,
  json_rpc/private/jrpc_sys,
  web3/conversions,
  ../../execution_chain/common/chain_config_loader,
  ../../execution_chain/core/chain/forked_chain,
  ../../execution_chain/db/core_db/memory_only,
  ../../execution_chain/core/block_import,
  ../../execution_chain/common/common,
  ./eest_rpc_env,
  ./eest_helpers

export
  eest_rpc_env.close

var rpcEnv: RpcTestEnv = nil

proc setupEnv*(basePath: string, parallelEnabled = true): RpcTestEnv {.raises: [CancelledError].} =
  var params: NetworkParams
  if not loadNetworkParams(basePath & "/genesis.json", params):
    debugEcho "Failed to load network params: ", basePath & "/genesis.json"
    quit(QuitFailure)

  let
    memDB = newCoreDbRef(DefaultDbMemory, enableCaches = true)
    com = CommonRef.new(memDB, params,
      statelessProvider = false,
      statelessWitnessValidation = false,
      parallelSenderRecovery = parallelEnabled,
      optimisticStatePrefetch = parallelEnabled,
      balStatePrefetch = parallelEnabled,
      balParallelExecution = parallelEnabled
    )
  com.db.mpt.parallelStateRootComputation = parallelEnabled

  if parallelEnabled:
    let taskpool = getSharedTaskpool()
    com.taskpool = taskpool
    com.db.mpt.taskpool = taskpool
    com.balPrefetchPool = getSharedBalPrefetchPool()

  let chain = ForkedChainRef.init(com, persistBatchSize = 1)
  (waitFor importRlpBlocks(basePath & "/chain.rlp", chain, true)).isOkOr:
    debugEcho "Failed to import blocks: ", error
    quit(QuitFailure)

  rpcEnv = prepareRpcEnv(chain, testingRpc = true)
  rpcEnv

type
  ExecutionApiUnit = object
    input: RequestTx
    output: ResponseRx2

  ExecutionApiFixture = object
    description: string
    units: seq[ExecutionApiUnit]

func toTx(req: RequestRx2): RequestTx =
  RequestTx(
    id: req.id,
    `method`: req.`method`,
    params: req.params.toTx,
  )

func stripPrefix(line: string, stripEol = false): string =
  if stripEol:
    line[3..^1].strip()
  else:
    line[3..^1]

proc parseFixture(fileName: string): ExecutionApiFixture =
  let lines = try: readFile(fileName).split("\n")
              except IOError as exc:
                debugEcho "ERROR: ", exc.msg
                quit(QuitFailure)
  var unit = Opt.none(ExecutionApiUnit)

  for line in lines:
    if line.len == 0:
      continue
    if line.startsWith("// "):
      if result.description.len == 0:
        result.description = line.stripPrefix(true)
      else:
        result.description.add " "
        result.description.add line.stripPrefix(true)
    elif line.startsWith(">> "):
      if unit.isSome: raiseAssert("unit should not initialized")
      try:
        unit = Opt.some(ExecutionApiUnit(
          input: JrpcSys.decode(line.stripPrefix(), RequestRx2).toTx
        ))
      except SerializationError as exc:
        debugEcho fileName
        debugEcho line.stripPrefix()
        raiseAssert(exc.msg)
    elif line.startsWith("<< "):
      if unit.isNone: raiseAssert("unit should have been initialized")
      try:
        unit.value.output = JrpcSys.decode(line.stripPrefix(), ResponseRx2)
        result.units.add unit.value
        unit = Opt.none(ExecutionApiUnit)
      except SerializationError as exc:
        debugEcho fileName
        debugEcho line.stripPrefix()
        raiseAssert(exc.msg)

# XXX explicit readValue/writeValue to avoid automatic serialization
EthJson.automaticSerialization(JsonValueRef, true)

func compareValue(lhs, rhs: JsonValueRef): bool

func compareObject(lhs, rhs: JsonValueRef): bool =
  # assume lhs.len > rhs.len
  # null field and no field are treated equals
  for k, v in lhs.objVal:
    let rhsVal = rhs.objVal.getOrDefault(k, nil)
    if rhsVal.isNil:
      if v.kind != JsonValueKind.Null:
        return false
      else:
        continue
    if not compareValue(rhsVal, v):
      return false
  true

func compareValue(lhs, rhs: JsonValueRef): bool =
  if lhs.isNil and rhs.isNil:
    return true

  if not lhs.isNil and rhs.isNil:
    return false

  if lhs.isNil and not rhs.isNil:
    return false

  if lhs.kind != rhs.kind:
    return false

  case lhs.kind
  of JsonValueKind.String:
    lhs.strVal == rhs.strVal
  of JsonValueKind.Number:
    lhs.numVal == rhs.numVal
  of JsonValueKind.Object:
    if lhs.objVal.len >= rhs.objVal.len:
      compareObject(lhs, rhs)
    else:
      compareObject(rhs, lhs)
  of JsonValueKind.Array:
    if lhs.arrayVal.len != rhs.arrayVal.len:
      return false
    for i, x in lhs.arrayVal:
      if not compareValue(x, rhs.arrayVal[i]):
        return false
    true
  of JsonValueKind.Bool:
    lhs.boolVal == rhs.boolVal
  of JsonValueKind.Null:
    true

proc callWithParams(client: RpcClient, unit: ExecutionApiUnit, fileName: string): Future[string] {.async: (raises: []).} =
  let res = unit.output
  try:
    let resJson = await client.call(unit.input.`method`, unit.input.params)
    case res.kind
    of rkResult:
      let wantVal = EthJson.decode(res.result.string, JsonValueRef[string])
      let getVal = EthJson.decode(resJson.string, JsonValueRef[string])

      if not compareValue(wantVal, getVal):
        return "EXPECT: " & res.result.string & ", GET: " & resJson.string
    of rkError:
      return "EXPECT ERROR: " & $res.error & ", GET: " & resJson.string

    return ""
  except SerializationError as exc:
    return exc.formatMsg(fileName)
  except JsonRpcError as exc:
    if res.kind == rkError:
      return ""
    return exc.msg
  except CancelledError as exc:
    return exc.msg

proc runTest(env: RpcTestEnv, unit: ExecutionApiUnit, fileName: string): Result[void, string] =
  let
    client = env.client.get()
    error = waitFor client.callWithParams(unit, fileName)

  if error.len > 0:
    return err(error)

  ok()

proc processFile*(
    filePath: string,
    statelessEnabled = false,
    parallelEnabled = false,
    skipFiles: seq[string] = @[],
) =
  let
    fixture = parseFixture(filePath)
    fileName = filePath.splitPath().tail

  for unit in fixture.units:
    let
      testName = fixture.description
      testUnit = unit
    test testName & " from " & filePath:
      let methodName = testUnit.input.`method`
      if fileName in skipFiles or methodName in skipFiles:
        skip()
      else:
        let testResult = runTest(rpcEnv, testUnit, fileName)
        check testResult == Result[void, string].ok()

when isMainModule:
  import std/cmdline

  if paramCount() == 0:
    let testFile = getAppFilename().splitPath().tail
    echo "Usage: " & testFile & " vector.json"
    quit(QuitFailure)

  let env = setupEnv("vendor/execution-apis/tests")
  processFile(paramStr(1))
  env.close()
