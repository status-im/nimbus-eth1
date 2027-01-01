# Nimbus
# Copyright (c) 2026-2027 Status Research & Development GmbH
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
  ../execution_chain/pruner/db_utils,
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

proc close(txPool: TxPoolRef) =
  waitFor txPool.chain.flushBaseLoop()
  txPool.dispose()

proc setupEnv(): (TxPoolRef, RpcHttpServer) =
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
  (txPool, server)

suite "trace_* .io conformance fixtures":
  let (txPool, server) = setupEnv()

  suiteTeardown:
    txPool.close()

  for dir in walkDirs(baseDir / "trace_*"):
    for path in walkFiles(dir / "*.io"):
      test path.splitPath.tail:
        for exchange in parseIoFile(path):
          let response = waitFor server.router.route(exchange.request)
          check parseJson(response) == parseJson(exchange.expected)

suite "trace_* calls":
  test "trace_block, trace_filter have no reward for the genesis block":
    let (txPool, server) = setupEnv()
    defer: txPool.close()

    proc call(meth: string, param: JsonNode): JsonNode =
      let request = %*{"jsonrpc": "2.0", "id": 1, "method": meth, "params": [param]}
      parseJson(waitFor server.router.route($request))["result"]

    check:
      call("trace_block", %"0x0") == newJArray()
      call("trace_filter", %*{"fromBlock": "0x0", "toBlock": "0x0"}) == newJArray()
      call("trace_filter", %*{"blockHash": txPool.com.genesisHash.to0xHex}) == newJArray()

    # Block 1 has a reward, also when the range starts at the genesis block
    let traces = call("trace_block", %"0x1")
    check:
      traces[^1]["type"].getStr == "reward"
      call("trace_filter", %*{"fromBlock": "0x0", "toBlock": "0x1"}) == traces

  test "trace_call, trace_callMany with a chainId":
    let (txPool, server) = setupEnv()
    defer: txPool.close()

    proc call(meth: string, params: JsonNode): JsonNode =
      let request = %*{"jsonrpc": "2.0", "id": 1, "method": meth, "params": params}
      parseJson(waitFor server.router.route($request))

    let
      nodeId = txPool.com.chainId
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

  test "trace_call, trace_callMany with more value than the balance":
    let (txPool, server) = setupEnv()
    defer: txPool.close()

    proc call(meth: string, params: JsonNode): JsonNode =
      let request = %*{"jsonrpc": "2.0", "id": 1, "method": meth, "params": params}
      parseJson(waitFor server.router.route($request))

    let
      # Has 42 wei in the genesis block
      sender = "0x000f3df6d732807ef1319fb7b8bb8522d0beac02"
      to = "0x597176e9a64aad0845d83afdaf698fbeff77703b"
      whole = %*[{"from": sender, "to": to, "value": "0x2a"}, ["stateDiff"]]
      more = %*[{"from": sender, "to": to, "value": "0x2b"}, ["stateDiff"]]
      one = %*[{"from": sender, "to": to, "value": "0x1"}, ["stateDiff"]]
      create = %*[{"from": sender, "value": "0x2b"}, ["stateDiff"]]

    # No fees, so the sender needs the value only
    check:
      call("trace_call", whole){"result", "stateDiff", sender, "balance", "*", "to"}.getStr == "0x0"
      call("trace_callMany", %*[[whole]]){"result"}[0]{
        "stateDiff", sender, "balance", "*", "to"}.getStr == "0x0"

    # In the last request the first call has already sent all of the balance
    for (response, have, want) in [
        (call("trace_call", more), 42, 43),
        (call("trace_call", create), 42, 43),
        (call("trace_callMany", %*[[more]]), 42, 43),
        (call("trace_callMany", %*[[whole, one]]), 0, 1)]:
      check:
        response{"error", "code"}.getInt == -38014
        response{"error", "message"}.getStr ==
          "insufficient funds for transfer: have " & $have & ", want " & $want

proc setupPragueEnv(
    sender: Address, baseDistance = 128'u64, persistBatchSize = 4'u64
): (ForkedChainRef, TxPoolRef, RpcHttpServer) =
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
    chain = ForkedChainRef.init(com, baseDistance, persistBatchSize)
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
    defer: txPool.close()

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
      let traces = call("trace_transaction", %*[computeTxHash(txs[i]).to0xHex])
      check:
        traces[0]{"result", "output"}.getStr == output
        blockTraces[i]{"result", "output"}.getStr == output
        replays[i]{"output"}.getStr == output

suite "trace_* below the base":
  # The genesis block gives the target 1 wei and every block adds 3, so its
  # balance shows which state a call ran on: 4 at block 1, 7 at the base.
  let
    key = PrivateKey.fromHex("46".repeat(32)).expect("valid key")
    target = address"0x00000000000000000000000000000000000000aa"
    (chain, txPool, server) = setupPragueEnv(
      key.toPublicKey().to(Address), baseDistance = 0, persistBatchSize = 1)
    # BALANCE of the target, PUSH0 MSTORE PUSH1 32 PUSH0 RETURN
    callArgs = %*{"input": "0x60aa315f5260205ff3"}

  suiteTeardown:
    txPool.close()

  proc call(meth: string, params: JsonNode): JsonNode =
    let request = %*{"jsonrpc": "2.0", "id": 1, "method": meth, "params": params}
    parseJson(waitFor server.router.route($request))

  var blockHashes, txHashes: seq[Hash32]
  proc importTransfer() =
    let tx = signTransaction(Transaction(
      txType: TxLegacy,
      chainId: chain.com.chainId,
      nonce: AccountNonce(txHashes.len),
      gasPrice: 30_000_000_000'u64.u256,
      gasLimit: 100_000.GasInt,
      to: Opt.some(target),
      value: 3.u256), key, eip155 = true)
    doAssert txPool.addTx(tx).isOk
    txPool.timestamp = max(EthTime.now(), chain.latestHeader.timestamp + 1)
    let blk = txPool.assembleBlock(chain.latestHash).expect("block").blk
    doAssert blk.transactions == @[tx]
    doAssert (waitFor chain.importBlock(blk)).isOk
    txPool.removeNewBlockTxs(blk)
    blockHashes.add blk.header.computeBlockHash
    txHashes.add tx.computeTxHash

  for _ in 0 ..< 4:
    importTransfer()
    doAssert chain.forkChoice(blockHashes[^1], zeroHash32).isOk

  doAssert chain.forkChoice(blockHashes[3], blockHashes[1], blockHashes[1]).isOk
  waitFor chain.flushBaseLoop()
  doAssert chain.baseNumber == 2

  proc checkPruned(meth: string, params: JsonNode) =
    let response = call(meth, params)
    checkpoint meth & " " & $params & ": " & $response
    check:
      response{"error", "code"}.getInt == 4444
      response{"error", "message"}.getStr == "Pruned history unavailable"

  test "trace_call of a blob or set code transaction with missing fields":
    # PUSH0 PUSH0 RETURN
    let create = %*{"input": "0x5f5ff3", "gas": "0x493e0"}
    check call("trace_call", %*[create, ["trace"]]
      ){"result", "trace"}[0]{"type"}.getStr == "create"

    var blobTx, codeTx, noAuthTx, noAuthToTx = create.copy()
    noAuthTx["authorizationList"] = newJArray()
    noAuthToTx["authorizationList"] = newJArray()
    noAuthToTx["to"] = %target.to0xHex
    blobTx["blobVersionedHashes"] = %["0x01" & "00".repeat(31)]
    codeTx["authorizationList"] = %*[{
      "chainId": "0x0", "address": target.to0xHex, "nonce": "0x0",
      "yParity": "0x0", "r": "0x1", "s": "0x2"}]
    for (args, msg) in [
        (blobTx, "blob transaction without a to address"),
        (codeTx, "set code transaction without a to address"),
        (noAuthTx, "set code transaction without a to address"),
        (noAuthToTx, "set code transaction missing authorizations")]:
      let
        response = call("trace_call", %*[args, ["trace"]])
        # Invalid calls have an empty record here
        record = call("trace_callMany", %*[[[args, ["trace"]]]]){"result"}[0]
      checkpoint $response & " " & $record
      check:
        response{"error", "code"}.getInt == -32602
        response{"error", "message"}.getStr == msg
        record{"output"}.getStr == "0x"
        record{"trace"}.kind == JArray
        record{"trace"}.len == 0

  test "trace_call, trace_callMany":
    for blk in [%"0x0", %"earliest", %"0x1", %blockHashes[0].to0xHex]:
      checkPruned("trace_call", %*[callArgs, ["trace"], blk])
      checkPruned("trace_callMany", %*[[[callArgs, ["trace"]]], blk])

    for (blk, balance) in [
        (%"0x2", 7), (%"finalized", 7), (%blockHashes[1].to0xHex, 7),
        (%"0x3", 10), (%"latest", 13)]:
      let output = "0x" & balance.toHex(64).toLowerAscii
      check:
        call("trace_call", %*[callArgs, ["trace"], blk]
          ){"result", "output"}.getStr == output
        call("trace_callMany", %*[[[callArgs, ["trace"]]], blk]
          )["result"][0]{"output"}.getStr == output

  test "replays need the state of the parent block":
    # The parent of the base block is below the base as well
    for i in 0 .. 1:
      let
        txHash = txHashes[i].to0xHex
        number = "0x" & $(i + 1)
      checkPruned("trace_transaction", %*[txHash])
      checkPruned("trace_get", %*[txHash, []])
      checkPruned("trace_replayTransaction", %*[txHash, ["trace"]])
      checkPruned("trace_block", %*[number])
      checkPruned("trace_replayBlockTransactions", %*[number, ["trace"]])
      checkPruned("trace_filter", %*[{"fromBlock": number, "toBlock": "latest"}])
      checkPruned("trace_filter", %*[{"blockHash": blockHashes[i].to0xHex}])

    for i in 2 .. 3:
      let
        txHash = txHashes[i].to0xHex
        number = "0x" & $(i + 1)
      for traces in [
          call("trace_transaction", %*[txHash]),
          call("trace_block", %*[number]),
          call("trace_filter", %*[{"fromBlock": number, "toBlock": number}]),
          call("trace_filter", %*[{"blockHash": blockHashes[i].to0xHex}])]:
        check:
          traces["result"].len == 1
          traces["result"][0]{"action", "value"}.getStr == "0x3"
          traces["result"][0]{"transactionHash"}.getStr == txHash
      check:
        call("trace_get", %*[txHash, []]){"result", "transactionHash"}.getStr == txHash
        call("trace_replayTransaction", %*[txHash, ["trace"]]
          )["result"]{"trace"}.len == 1
        call("trace_replayBlockTransactions", %*[number, ["trace"]]
          )["result"][0]{"trace"}.len == 1

  test "a block without transactions needs no state":
    check:
      call("trace_block", %*["0x0"]){"result"} == newJArray()
      call("trace_replayBlockTransactions", %*["0x0", ["trace"]]){"result"} == newJArray()
      call("trace_filter", %*[{"fromBlock": "0x0", "toBlock": "0x0"}]
        ){"result"} == newJArray()

  test "unknown blocks and transactions are not pruned history":
    # A transaction hash is not the hash of a block, and the other way round
    let
      noBlock = txHashes[0].to0xHex
      noTx = blockHashes[0].to0xHex
    proc checkNotFound(meth: string, params: JsonNode, blk: string) =
      let response = call(meth, params)
      checkpoint meth & " " & $params & ": " & $response
      check:
        response{"error", "code"}.getInt == -32001
        response{"error", "message"}.getStr == "block " & blk & " not found"

    for blk in [noBlock, "0x5"]:
      for (meth, params) in [
          ("trace_call", %*[callArgs, ["trace"], blk]),
          ("trace_callMany", %*[[[callArgs, ["trace"]]], blk]),
          ("trace_callMany", %*[[], blk]),
          ("trace_block", %*[blk]),
          ("trace_replayBlockTransactions", %*[blk, ["trace"]]),
          ("trace_filter", %*[{"fromBlock": blk, "toBlock": "latest"}]),
          ("trace_filter", %*[{"fromBlock": "0x3", "toBlock": blk}])]:
        checkNotFound(meth, params, blk)
    checkNotFound("trace_filter", %*[{"blockHash": noBlock}], noBlock)

    for (meth, params) in [
        ("trace_transaction", %*[noTx]),
        ("trace_get", %*[noTx, []]),
        ("trace_replayTransaction", %*[noTx, ["trace"]])]:
      let response = call(meth, params)
      check:
        "error" notin response
        response{"result"}.kind == JNull

  test "a trace_filter range ends at the head":
    # Block 5 is imported, but the head is still block 4
    importTransfer()
    let blockHash = blockHashes[4].to0xHex
    check:
      call("trace_filter", %*[{"blockHash": blockHash}])["result"].len == 1
      call("trace_filter", %*[{"fromBlock": "0x3", "toBlock": blockHash}])["result"].len == 2

  test "a pruned body is pruned history":
    # Deletes the body of the base block, so this is the last test of the suite
    let header = chain.headerByNumber(2).expect("base header")
    chain.com.db.kvt.deleteBlockBodyAndReceiptsBe(header)
    doAssert chain.blockByHash(blockHashes[1]).isErr

    let txHash = txHashes[1].to0xHex
    checkPruned("trace_transaction", %*[txHash])
    checkPruned("trace_get", %*[txHash, []])
    checkPruned("trace_replayTransaction", %*[txHash, ["trace"]])
    for blk in ["0x2", blockHashes[1].to0xHex]:
      checkPruned("trace_block", %*[blk])
      checkPruned("trace_replayBlockTransactions", %*[blk, ["trace"]])
    checkPruned("trace_filter", %*[{"fromBlock": "0x2", "toBlock": "latest"}])
    checkPruned("trace_filter", %*[{"blockHash": blockHashes[1].to0xHex}])

    # A call needs the state of the block, not its body
    check call("trace_call", %*[callArgs, ["trace"], "0x2"]
      ){"result", "output"}.getStr == "0x" & 7.toHex(64).toLowerAscii

suite "trace_* on a node that starts at a block before the merge":
  # The node has the genesis block and block 2, with an uncle and without
  # transactions
  let
    com = CommonRef.new(
      newCoreDbRef DefaultDbMemory,
      makeConfig(@["--network:" & baseDir / "genesis.json"]).computeNetworkParams())
    uncles = @[Header(number: 1)]
    header = Header(
      number: 2,
      ommersHash: keccak256(rlp.encode(uncles)),
      transactionsRoot: EMPTY_ROOT_HASH,
      receiptsRoot: EMPTY_ROOT_HASH)
    blockHash = header.computeBlockHash
    txFrame = com.db.baseTxFrame().txFrameBegin()
  txFrame.persistHeader(blockHash, header, startOfHistory = header.parentHash)
    .expect("header")
  txFrame.persistUncles(header.ommersHash, uncles)
  txFrame.checkpoint(header.number, skipSnapshot = true)
  com.db.persist(txFrame)

  let server = newRpcHttpServerWithParams("127.0.0.1:0").valueOr:
    raiseAssert "Failed to create RPC server: " & error
  let txPool = TxPoolRef.new(ForkedChainRef.init(com))
  setupTraceRpc(com, txPool, server)

  suiteTeardown:
    txPool.close()

  proc call(meth: string, params: JsonNode): JsonNode =
    let request = %*{"jsonrpc": "2.0", "id": 1, "method": meth, "params": params}
    parseJson(waitFor server.router.route($request))

  let rewardCalls = [
    ("trace_block", %*["0x2"]),
    ("trace_filter", %*[{"fromBlock": "0x2", "toBlock": "0x2"}]),
    ("trace_filter", %*[{"blockHash": blockHash.to0xHex}])]

  test "trace_filter over a missing block is pruned history":
    let response = call("trace_filter", %*[{"fromBlock": "0x0", "toBlock": "0x2"}])
    check response{"error", "code"}.getInt == 4444

  test "rewards without the uncles are pruned history":
    for (meth, params) in rewardCalls:
      let traces = call(meth, params)["result"]
      check:
        traces.len == 2
        traces[0]{"action", "rewardType"}.getStr == "block"
        traces[1]{"action", "rewardType"}.getStr == "uncle"

    com.db.kvt.deleteBlockBodyAndReceiptsBe(header)
    for (meth, params) in rewardCalls:
      check call(meth, params){"error", "code"}.getInt == 4444

    # The replay does not report rewards
    check call("trace_replayBlockTransactions", %*["0x2", ["trace"]]
      ){"result"} == newJArray()
