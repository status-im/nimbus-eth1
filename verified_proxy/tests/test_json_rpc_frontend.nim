# Nimbus
# Copyright (c) 2026-2027 Status Research & Development GmbH
# Licensed and distributed under either of
#   * MIT license (license terms in the root directory or at https://opensource.org/licenses/MIT).
#   * Apache v2 license (license terms in the root directory or at https://www.apache.org/licenses/LICENSE-2.0).
# at your option. This file may not be copied, modified, or distributed except according to those terms.

{.used.}

import
  std/[importutils, strutils],
  unittest2,
  chronos,
  json_rpc/[rpcclient, rpcserver],
  web3/[eth_api, eth_api_types],
  ../engine/types,
  ../json_rpc_frontend

privateAccess(JsonRpcServer)

suite "JSON-RPC frontend":
  var
    # Arguments of the last call that reached the frontend
    lastTag: string # encoded as JSON
    lastOptimisticFetch: bool

  template stateMethod(T: type): untyped =
    proc(
        address: Address, blockId: BlockTag
    ): Future[EngineResult[T]] {.async: (raises: [CancelledError]).} =
      {.gcsafe.}:
        lastTag = EthJson.encode(blockId)
      EngineResult[T].ok(default(T))

  template callMethod(T: type): untyped =
    proc(
        args: TransactionArgs, blockId: BlockTag, optimisticFetch: bool = true
    ): Future[EngineResult[T]] {.async: (raises: [CancelledError]).} =
      {.gcsafe.}:
        lastTag = EthJson.encode(blockId)
        lastOptimisticFetch = optimisticFetch
      EngineResult[T].ok(default(T))

  let
    frontend = ExecutionApiFrontend(
      eth_getBalance: stateMethod(UInt256),
      eth_getTransactionCount: stateMethod(Quantity),
      eth_getCode: stateMethod(seq[byte]),
      eth_getStorageAt: proc(
          address: Address, slot: UInt256, blockId: BlockTag
      ): Future[EngineResult[FixedBytes[32]]] {.async: (raises: [CancelledError]).} =
        {.gcsafe.}:
          lastTag = EthJson.encode(blockId)
        EngineResult[FixedBytes[32]].ok(default(FixedBytes[32])),
      eth_call: callMethod(seq[byte]),
      eth_createAccessList: callMethod(AccessListResult),
      eth_estimateGas: callMethod(Quantity),
    )
    server = JsonRpcServer.init("http://127.0.0.1:0").expect("valid url")
    client = newRpcHttpClient()

    address = %"0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2"
    blockHash = "0x" & "ab".repeat(32)
    stateCalls = {
      "eth_getBalance": %[address],
      "eth_getTransactionCount": %[address],
      "eth_getCode": %[address],
      "eth_getStorageAt": %[address, %"0x1"],
    }
    evmCalls = {
      "eth_call": %[%*{"to": address}],
      "eth_createAccessList": %[%*{"to": address}],
      "eth_estimateGas": %[%*{"to": address}],
    }

  server.injectEngineFrontend(frontend)
  server.start().expect("server started")
  waitFor client.connect("http://" & $server.httpServer.localAddress[0])

  proc call(name: string, params: JsonNode, extra: varargs[JsonNode]) =
    lastTag = ""
    lastOptimisticFetch = false
    let allParams = params.copy()
    for param in extra:
      allParams.add(param)
    discard waitFor client.call(name, allParams, EthJson)

  test "The block parameter defaults to latest":
    for (name, params) in @stateCalls & @evmCalls:
      checkpoint name
      call(name, params)
      check lastTag == "\"latest\""

      call(name, params, newJNull())
      check lastTag == "\"latest\""

      for blockTag in [%"0x10", %blockHash, %"finalized"]:
        call(name, params, blockTag)
        check lastTag == $blockTag

  test "The state is fetched optimistically by default":
    for (name, params) in evmCalls:
      checkpoint name
      call(name, params)
      check lastOptimisticFetch

      call(name, params, newJNull(), %false)
      check:
        lastTag == "\"latest\""
        not lastOptimisticFetch

  waitFor client.close()
  waitFor server.stop()
