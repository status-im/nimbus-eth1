# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

## Replays the trace_* conformance fixtures from the execution-apis test
## suite (.io request/response files) against the in-process RPC router.
## Fixture provenance: tests/trace_compat/SOURCE.txt

import
  std/[json, os, strutils, tables],
  unittest2,
  chronos,
  stint,
  eth/common/[keys, transaction_utils],
  json_rpc/rpcserver,
  ../execution_chain/conf,
  ../execution_chain/common/common,
  ../execution_chain/db/core_db/memory_only,
  ../execution_chain/core/[tx_pool, chain, block_import],
  ../execution_chain/[constants, transaction],
  ../execution_chain/rpc,
  ../execution_chain/rpc/trace

const
  baseDir = "tests" / "trace_compat"

type
  IoExchange = object
    request:  string
    expected: string

proc parseIoFile(path: string): seq[IoExchange] =
  var pending = ""
  for line in lines(path):
    if line.startsWith(">> "):
      pending = line[3..^1]
    elif line.startsWith("<< "):
      result.add IoExchange(request: pending, expected: line[3..^1])

proc setupEnv(): (CommonRef, RpcHttpServer) =
  let
    conf = makeConfig(@["--network:" & baseDir / "genesis.json"])
    com  = CommonRef.new(newCoreDbRef DefaultDbMemory, conf.computeNetworkParams())
    chain = ForkedChainRef.init(com)
    txPool = TxPoolRef.new(chain)

  let res = waitFor importRlpBlocks(baseDir / "chain.rlp", chain, finalize = true)
  doAssert res.isOk, "chain.rlp import failed: " & res.error

  let server = newRpcHttpServerWithParams("127.0.0.1:0").valueOr:
    raiseAssert "Failed to create RPC server: " & error
  setupTraceRpc(com, txPool, server)
  (com, server)

suite "trace_* .io conformance fixtures":
  let (com, server) = setupEnv()
  discard com

  for dir in walkDirs(baseDir / "trace_*"):
    for path in walkFiles(dir / "*.io"):
      test path.splitPath.tail:
        for exchange in parseIoFile(path):
          let response = waitFor server.router.route(exchange.request)
          check parseJson(response) == parseJson(exchange.expected)

suite "trace_* calls":
  test "trace_block, trace_filter have no reward for the genesis block":
    let (com, server) = setupEnv()

    proc call(meth: string, param: JsonNode): JsonNode =
      let request = %*{"jsonrpc": "2.0", "id": 1, "method": meth, "params": [param]}
      parseJson(waitFor server.router.route($request))["result"]

    check:
      call("trace_block", %"0x0") == newJArray()
      call("trace_filter", %*{"fromBlock": "0x0", "toBlock": "0x0"}) == newJArray()
      call("trace_filter", %*{"blockHash": com.genesisHash.to0xHex}) == newJArray()

    # Block 1 has a reward, also when the range starts at the genesis block
    let traces = call("trace_block", %"0x1")
    check:
      traces[^1]["type"].getStr == "reward"
      call("trace_filter", %*{"fromBlock": "0x0", "toBlock": "0x1"}) == traces

  test "trace_call, trace_callMany with a chainId":
    let (com, server) = setupEnv()

    proc call(meth: string, params: JsonNode): JsonNode =
      let request = %*{"jsonrpc": "2.0", "id": 1, "method": meth, "params": params}
      parseJson(waitFor server.router.route($request))

    let
      nodeId = com.chainId
      # Returns the chain id: CHAINID PUSH0 MSTORE PUSH1 32 PUSH0 RETURN
      args = %*{"input": "0x465f5260205ff3", "chainId": "0x" & nodeId.toHex}
      valid = %*[args, ["trace"]]
      output = "0x" & nodeId.toHex.align(64, '0')
    check:
      call("trace_call", valid){"result", "output"}.getStr == output
      call("trace_callMany", %*[[valid]]){"result"}[0]{"output"}.getStr == output

    for chainId in [0.u256, nodeId + 1.u256, nodeId + (1.u256 shl 64)]:
      let
        other = %*[{"input": "0x465f5260205ff3", "chainId": "0x" & chainId.toHex}, ["trace"]]
        msg = "chainId does not match node's (have=" & $chainId &
          ", want=" & $nodeId & ")"
      for response in [
          call("trace_call", other), call("trace_callMany", %*[[valid, other]])]:
        check:
          response{"error", "code"}.getInt == -32602
          response{"error", "message"}.getStr == msg

proc setupPragueEnv(sender: Address): (ForkedChainRef, TxPoolRef, RpcHttpServer) =
  let
    fixtures = makeConfig(@["--network:" & baseDir / "genesis.json"])
      .computeNetworkParams()
    params = makeConfig(@["--network:tests/customgenesis/prague.json"])
      .computeNetworkParams()
  for contract in [
      BEACON_ROOTS_ADDRESS, HISTORY_STORAGE_ADDRESS,
      WITHDRAWAL_REQUEST_PREDEPLOY_ADDRESS,
      CONSOLIDATION_REQUEST_PREDEPLOY_ADDRESS]:
    params.genesis.alloc[contract] = fixtures.genesis.alloc[contract]
  params.genesis.alloc[sender] = GenesisAccount(balance: 10.u256.pow(18))
  params.config.osakaTime = Opt.none(EthTime)

  let
    com = CommonRef.new(newCoreDbRef DefaultDbMemory, params)
    chain = ForkedChainRef.init(com)
    txPool = TxPoolRef.new(chain)
    server = newRpcHttpServerWithParams("127.0.0.1:0").valueOr:
      raiseAssert "Failed to create RPC server: " & error
  setupTraceRpc(com, txPool, server)
  (chain, txPool, server)

suite "trace_* replay":
  test "a replayed transaction sees the system calls of its block":
    let
      key = PrivateKey.fromHex("46".repeat(32)).expect("valid key")
      beaconRoot = Hash32.fromHex("0x" & "ab".repeat(32))
      (chain, txPool, server) = setupPragueEnv(key.toPublicKey().to(Address))
      parentHash = chain.latestHash
      timestamp = EthTime.now()

    # One transaction reads the beacon root of its own block, the other one the
    # hash of the parent block, which has number 0
    var txs: seq[Transaction]
    for (contract, input) in [
        (BEACON_ROOTS_ADDRESS, timestamp.uint64.u256),
        (HISTORY_STORAGE_ADDRESS, 0.u256)]:
      let tx = signTransaction(Transaction(
        txType: TxLegacy,
        chainId: chain.com.chainId,
        nonce: AccountNonce(txs.len),
        gasPrice: 30_000_000_000'u64.u256,
        gasLimit: 100_000.GasInt,
        to: Opt.some(contract),
        payload: @(input.toBytesBE)), key, eip155 = true)
      check txPool.addTx(tx).isOk
      txs.add tx

    txPool.timestamp = timestamp
    txPool.parentBeaconBlockRoot = beaconRoot
    let
      blk = txPool.assembleBlock(parentHash).expect("block").blk
      blockHash = blk.header.computeBlockHash
    check:
      blk.transactions == txs
      (waitFor chain.importBlock(blk)).isOk
      chain.forkChoice(blockHash, zeroHash32).isOk
    for receipt in chain.receiptsByBlockHash(blockHash).expect("receipts"):
      check receipt.status

    proc call(meth: string, params: JsonNode): JsonNode =
      let request = %*{"jsonrpc": "2.0", "id": 1, "method": meth, "params": params}
      parseJson(waitFor server.router.route($request))["result"]

    let
      expected = [beaconRoot.to0xHex, parentHash.to0xHex]
      blockTraces = call("trace_block", %*["0x1"])
      replays = call("trace_replayBlockTransactions", %*["0x1", ["trace"]])
    for i, output in expected:
      let traces = call("trace_transaction", %*[txs[i].computeTxHash.to0xHex])
      check:
        traces[0]{"result", "output"}.getStr == output
        blockTraces[i]{"result", "output"}.getStr == output
        replays[i]{"output"}.getStr == output
