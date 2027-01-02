# Nimbus
# Copyright (c) 2026-2027 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

## Parity-style trace_* RPC handlers.
## Tentative spec: https://github.com/ethereum/execution-apis/pull/895
## Cross-client decisions and evidence: https://github.com/banteg/trace-interop

{.push raises: [].}

import
  std/[json, strutils],
  stew/byteutils,
  stint,
  json_rpc/rpcserver,
  web3/[eth_api_types, conversions],
  eth/common/eth_types_rlp,
  ./params,
  ./rpc_utils,
  ./rpc_types,
  ./trace_types,
  ../evm/[types, state],
  ../evm/tracer/parity_tracer,
  ../transaction,
  ../transaction/call_evm_rpc,
  ../common/common,
  ../core/tx_pool,
  ../core/chain/forked_chain,
  ../core/executor,
  ../core/eip7702,
  ../constants

func blockRewardWei(fork: EVMFork): UInt256 =
  func eth(n: int): UInt256 {.compileTime.} =
    n.u256 * pow(10.u256, 18)
  const
    w5 = 5.eth
    w3 = 3.eth
    w2 = 2.eth
  if   fork < FkByzantium:      w5
  elif fork < FkConstantinople: w3
  elif fork < FkParis:          w2
  else:                         0.u256

func zeroFeeArgs(args: TransactionArgs): bool =
  args.gasPrice.get(0.u256).isZero and
    args.maxFeePerGas.get(0.u256).isZero and
    args.maxPriorityFeePerGas.get(0.u256).isZero

proc settleCallFees(vmState: BaseVMState, args: TransactionArgs,
                    header: Header, gasUsed: GasInt) =
  if zeroFeeArgs(args):
    return
  let
    baseFee  = header.baseFeePerGas.get(0.u256)
    gasPrice = args.gasPrice.get(0.u256)
    effPrice =
      if gasPrice > 0.u256:
        gasPrice
      else:
        min(args.maxPriorityFeePerGas.get(0.u256) + baseFee,
            args.maxFeePerGas.get(0.u256))
  if effPrice > baseFee:
    vmState.ledger.addBalance(header.coinbase,
                              (effPrice - baseFee) * gasUsed.u256,
                              vmState.fork.checkEmptyAccount())

proc parseTraceTypes(types: seq[string]): set[TraceTypeFlag] =
  for t in types:
    case t
    of "trace":     result.incl TraceTypeFlag.ttTrace
    of "stateDiff": result.incl TraceTypeFlag.ttStateDiff
    of "vmTrace":   result.incl TraceTypeFlag.ttVmTrace
    else: discard

func filterAddrs(t: TraceObject): (Opt[Address], Opt[Address]) =
  case t.action.kind
  of takCall:
    (Opt.some(t.action.callAction.`from`), Opt.some(t.action.callAction.to))
  of takCreate:
    let created =
      if t.result.isSome and t.result.get.kind == trkCreate:
        t.result.get.createResult.address
      else:
        Opt.none(Address)
    (Opt.some(t.action.createAction.`from`), created)
  of takSuicide:
    (Opt.some(t.action.suicideAction.address),
     Opt.some(t.action.suicideAction.refundAddress))
  of takReward:
    (Opt.none(Address), Opt.some(t.action.rewardAction.author))

func matchesFilter(t: TraceObject, f: TraceFilterRequest): bool =
  let
    froms = f.fromAddress.get(@[])
    tos   = f.toAddress.get(@[])
    (fromA, toA) = filterAddrs(t)
    fromHit = fromA.isSome and fromA.get in froms
    toHit   = toA.isSome and toA.get in tos
  if f.mode.get("intersection") == "union":
    if froms.len == 0 and tos.len == 0:
      return true
    (froms.len > 0 and fromHit) or (tos.len > 0 and toHit)
  else:
    (froms.len == 0 or fromHit) and (tos.len == 0 or toHit)

proc actionToJson(action: TraceAction): JsonNode =
  result = newJObject()
  case action.kind
  of takCall:
    let a = action.callAction
    result["callType"] = newJString($a.callType)
    result["from"]     = newJString(a.`from`.to0xHex)
    result["to"]       = newJString(a.to.to0xHex)
    result["gas"]      = newJString($a.gas)
    result["input"]    = newJString(a.input.to0xHex)
    result["value"]    = newJString("0x" & a.value.toHex)
  of takCreate:
    let a = action.createAction
    result["from"]  = newJString(a.`from`.to0xHex)
    result["gas"]   = newJString($a.gas)
    result["init"]  = newJString(a.init.to0xHex)
    result["value"] = newJString("0x" & a.value.toHex)
    if a.creationMethod.len > 0:
      result["creationMethod"] = newJString(a.creationMethod)
  of takSuicide:
    let a = action.suicideAction
    result["address"]       = newJString(a.address.to0xHex)
    result["refundAddress"] = newJString(a.refundAddress.to0xHex)
    result["balance"]       = newJString("0x" & a.balance.toHex)
  of takReward:
    let a = action.rewardAction
    result["author"]     = newJString(a.author.to0xHex)
    result["rewardType"] = newJString(a.rewardType)
    result["value"]      = newJString("0x" & a.value.toHex)

proc resultToJson(r: TraceResult): JsonNode =
  result = newJObject()
  case r.kind
  of trkCall:
    result["gasUsed"] = newJString($r.callResult.gasUsed)
    result["output"]  = newJString(r.callResult.output.to0xHex)
  of trkCreate:
    result["gasUsed"] = newJString($r.createResult.gasUsed)
    result["code"]    = newJString(r.createResult.code.to0xHex)
    if r.createResult.address.isSome:
      result["address"] = newJString(r.createResult.address.get.to0xHex)

proc traceObjectToJson(t: TraceObject): JsonNode =
  result = newJObject()
  result["action"] = actionToJson(t.action)
  result["result"] =
    if t.result.isSome: resultToJson(t.result.get)
    else: newJNull()
  if t.error.isSome:
    result["error"] = newJString(t.error.get)
  result["subtraces"] = newJInt(t.subtraces)
  let addrArr = newJArray()
  for a in t.traceAddress:
    addrArr.add newJInt(a)
  result["traceAddress"] = addrArr
  result["type"] = newJString(t.`type`)
  if t.blockHash.isSome:
    result["blockHash"] = newJString(t.blockHash.get.to0xHex)
  if t.blockNumber.isSome:
    result["blockNumber"] = newJInt(t.blockNumber.get.int64)
  if t.blockHash.isSome:
    result["transactionHash"] =
      if t.transactionHash.isSome: newJString(t.transactionHash.get.to0xHex)
      else: newJNull()
    result["transactionPosition"] =
      if t.transactionPosition.isSome: newJInt(t.transactionPosition.get)
      else: newJNull()
  else:
    if t.transactionHash.isSome:
      result["transactionHash"] = newJString(t.transactionHash.get.to0xHex)
    if t.transactionPosition.isSome:
      result["transactionPosition"] = newJInt(t.transactionPosition.get)

proc tracesToJson(traces: seq[TraceObject]): JsonNode =
  result = newJArray()
  for t in traces:
    result.add traceObjectToJson(t)

proc vmTraceToJson(vt: VmTrace): JsonNode {.gcsafe.}

proc vmTraceOpToJson(op: VmTraceOp): JsonNode {.gcsafe.} =
  result = newJObject()
  result["pc"]   = newJInt(op.pc)
  result["cost"] = newJInt(op.cost.BiggestInt)
  if op.op.len > 0:
    result["op"] = newJString(op.op)
  if op.ex.isSome:
    let ex  = op.ex.get
    let exJ = newJObject()
    if ex.mem.isSome:
      let m = ex.mem.get
      let mJ = newJObject()
      mJ["off"]  = newJInt(m.off)
      mJ["data"] = newJString(m.data.to0xHex)
      exJ["mem"] = mJ
    else:
      exJ["mem"] = newJNull()
    let pushArr = newJArray()
    for v in ex.push:
      pushArr.add newJString("0x" & v.toHex)
    exJ["push"]  = pushArr
    if ex.store.isSome:
      let s  = ex.store.get
      let sJ = newJObject()
      sJ["key"] = newJString("0x" & s.key.toHex)
      sJ["val"] = newJString("0x" & s.val.toHex)
      exJ["store"] = sJ
    else:
      exJ["store"] = newJNull()
    exJ["used"]  = newJInt(ex.used.BiggestInt)
    result["ex"] = exJ
  else:
    result["ex"] = newJNull()
  if op.sub.isSome:
    result["sub"] = vmTraceToJson(op.sub.get)
  else:
    result["sub"] = newJNull()

proc vmTraceToJson(vt: VmTrace): JsonNode {.gcsafe.} =
  result = newJObject()
  result["code"] = newJString(vt.code.to0xHex)
  let ops = newJArray()
  for op in vt.ops:
    ops.add vmTraceOpToJson(op)
  result["ops"] = ops

func minHex(v: UInt256): string =
  "0x" & v.toHex

func minHex(v: uint64): string =
  minHex(v.u256)

func word32(v: UInt256): string =
  "0x" & v.toBytesBE.to0xHex[2..^1]

proc blockNotFound(tag: BlockTag): ref RpcResponseError =
  let name =
    case tag.kind
    of bidNumber: minHex(tag.number.uint64)
    of bidHash: tag.hash.to0xHex
    of bidAlias: tag.alias
  (ref RpcResponseError)(code: -32001, msg: "block " & name & " not found")

proc markerJson(marker: string, a, b: JsonNode): JsonNode =
  result = newJObject()
  case marker
  of "+": result["+"] = b
  of "-": result["-"] = a
  else:
    let inner = newJObject()
    inner["from"] = a
    inner["to"]   = b
    result["*"]   = inner

proc fieldJson(born, died: bool, changed: bool, a, b: JsonNode): JsonNode =
  if born:    markerJson("+", a, b)
  elif died:  markerJson("-", a, b)
  elif changed: markerJson("*", a, b)
  else: newJString("=")

proc stateDiffToJson(sd: StateDiff): JsonNode =
  result = newJObject()
  for acct, diff in sd:
    let addrJ = newJObject()
    addrJ["balance"] =
      if diff.balance.isSome:
        let b = diff.balance.get
        fieldJson(diff.born, diff.died, true,
                  newJString(minHex(b.`from`)), newJString(minHex(b.to)))
      else:
        newJString("=")
    addrJ["nonce"] =
      if diff.nonce.isSome:
        let n = diff.nonce.get
        fieldJson(diff.born, diff.died, true,
                  newJString(minHex(n.`from`)), newJString(minHex(n.to)))
      else:
        newJString("=")
    addrJ["code"] =
      if diff.code.isSome:
        let c = diff.code.get
        fieldJson(diff.born, diff.died, true,
                  newJString(c.`from`.to0xHex), newJString(c.to.to0xHex))
      else:
        newJString("=")
    let storJ = newJObject()
    for slot, sDiff in diff.storage:
      storJ[word32(slot)] =
        if diff.born:
          markerJson("+", newJNull(), newJString(word32(sDiff.to)))
        else:
          markerJson("*", newJString(word32(sDiff.`from`)),
                     newJString(word32(sDiff.to)))
    addrJ["storage"] = storJ
    result[acct.to0xHex] = addrJ

proc replayTx(com: CommonRef, chain: ForkedChainRef, blk: Block,
              txIndex: int, blockHash: Hash32,
              traceTypes: set[TraceTypeFlag],
              setLoc = true): ParityTracer {.raises: [RpcResponseError].} =
  let
    txFrame    = chain.txFrameOrPruned(
      blk.header.number - 1, blk.header.parentHash).txFrameBegin()
    tracerInst = newParityTracer(traceTypes)
    vmState    = BaseVMState.new(
      Header(number: blk.header.number - 1), blk.header, com, txFrame)
  defer:
    vmState.dispose()
    txFrame.dispose()
  # The system calls that the block runs before its transactions
  vmState.procBlkPreamble(blk).isOkOr:
    raise invalidParams(error)
  for idx, tx in blk.transactions:
    let sender = tx.recoverSenderCached().expect("valid signature")
    if idx == txIndex:
      vmState.tracer = tracerInst
      if ttStateDiff in traceTypes:
        tracerInst.preSnap(vmState.ledger, sender)
        tracerInst.preSnap(vmState.ledger, blk.header.coinbase)
        if tx.to.isSome:
          tracerInst.preSnap(vmState.ledger, tx.to.get)
        for auth in tx.authorizationList:
          let authAddr = authority(auth).valueOr:
            continue
          tracerInst.preSnap(vmState.ledger, authAddr)
    discard vmState.processTransaction(tx, sender)
    if idx == txIndex:
      break
  tracerInst.finalizeStateDiff(vmState.ledger)
  if setLoc:
    let txHash = computeTxHash(blk.transactions[txIndex])
    for i in 0 ..< tracerInst.results.len:
      tracerInst.results[i].blockHash            = Opt.some(blockHash)
      tracerInst.results[i].blockNumber          = Opt.some(blk.header.number)
      tracerInst.results[i].transactionHash      = Opt.some(txHash)
      tracerInst.results[i].transactionPosition  = Opt.some(txIndex)
  tracerInst

proc rewardTraceObject(author: Address, value: UInt256,
                       rewardType: string, blockHash: Hash32,
                       blockNumber: uint64): TraceObject =
  TraceObject(
    action: TraceAction(kind: takReward,
      rewardAction: TraceRewardAction(
        author:     author,
        rewardType: rewardType,
        value:      value)),
    result:              Opt.none(TraceResult),
    error:               Opt.none(string),
    subtraces:           0,
    traceAddress:        @[],
    `type`:              "reward",
    blockHash:           Opt.some(blockHash),
    blockNumber:         Opt.some(blockNumber),
    transactionHash:     Opt.none(Hash32),
    transactionPosition: Opt.none(int))

proc buildRewardTraces(com: CommonRef, header: Header, blk: Block,
                       blockHash: Hash32): seq[TraceObject]
                      {.raises: [RpcResponseError].} =
  # Nobody mined the genesis block
  if header.number == 0:
    return
  let fork   = com.toEVMFork(header)
  let reward = blockRewardWei(fork)
  if reward == 0.u256:
    return
  # Uncles that are not stored read back as an empty list.
  if blk.uncles.len == 0 and header.ommersHash != EMPTY_UNCLE_HASH:
    raise prunedHistory()
  let mainReward = reward + (reward div 32.u256) * blk.uncles.len.u256
  result.add rewardTraceObject(header.coinbase, mainReward,
                               "block", blockHash, header.number)
  for uncle in blk.uncles:
    var uncleReward = uncle.number.u256 + 8.u256
    uncleReward    -= header.number.u256
    uncleReward     = uncleReward * reward
    uncleReward     = uncleReward div 8.u256
    result.add rewardTraceObject(uncle.coinbase, uncleReward,
                                 "uncle", blockHash, header.number)

proc setupTraceRpc*(
    com: CommonRef, txPool: TxPoolRef, server: RpcServer,
    gasCap = DEFAULT_RPC_GAS_CAP) =
  let chain = txPool.chain

  server.rpc(EthJson):
    proc trace_call(args: TransactionArgs, traceTypes: seq[string],
                    quantityTag: Opt[BlockTag]): JsonNode {.raises: [RpcResponseError].} =
      args.checkChainId(com.chainId).isOkOr:
        raise invalidParams(error)
      let
        tag        = quantityTag.get(blockId("latest"))
        header     = chain.headerFromTag(tag).valueOr:
          raise blockNotFound(tag)
        txFrame    = chain.txFrameOrPruned(
          header.number, header.computeBlockHash).txFrameBegin()
        flags      = parseTraceTypes(traceTypes)
        tracerInst = newParityTracer(flags)
        vmState    = BaseVMState.new(
          Header(number: header.number - 1), header, com, txFrame, tracerInst)
      defer:
        vmState.dispose()
        txFrame.dispose()
      if zeroFeeArgs(args):
        vmState.blockCtx.baseFeePerGas = 0
      if ttStateDiff in flags:
        tracerInst.preSnap(vmState.ledger, args.`from`.get(default(Address)))
        tracerInst.preSnap(vmState.ledger, header.coinbase)
        if args.to.isSome:
          tracerInst.preSnap(vmState.ledger, args.to.get)
      args.checkCallValue(vmState).isOkOr:
        raise insufficientFunds(error)
      let callRes = rpcCallEvm(args, header, vmState, gasCap).valueOr:
        raise invalidParams(error)
      settleCallFees(vmState, args, header, callRes.gasUsed)
      vmState.ledger.persist(clearEmptyAccounts = false)
      tracerInst.finalizeStateDiff(vmState.ledger)
      let res = newJObject()
      res["output"] = newJString(tracerInst.output.to0xHex)
      res["stateDiff"] =
        if ttStateDiff in flags: stateDiffToJson(tracerInst.stateDiff)
        else: newJNull()
      res["trace"] = tracesToJson(tracerInst.results)
      res["vmTrace"] =
        if ttVmTrace in flags and tracerInst.vmTrace.isSome:
          vmTraceToJson(tracerInst.vmTrace.get)
        else: newJNull()
      res

    proc trace_callMany(calls: JsonNode,
                        quantityTag: Opt[BlockTag]): JsonNode {.raises: [RpcResponseError].} =
      if calls.kind != JArray:
        raise invalidParams("calls must be an array")
      let
        tag     = quantityTag.get(blockId("latest"))
        header  = chain.headerFromTag(tag).valueOr:
          raise blockNotFound(tag)
        txFrame = chain.txFrameOrPruned(
          header.number, header.computeBlockHash).txFrameBegin()
      defer:
        txFrame.dispose()
      let res = newJArray()
      for callItem in calls:
        if callItem.kind != JArray or callItem.len < 2:
          raise invalidParams("each call must be [TransactionArgs, traceTypes]")
        let args =
          try:
            EthJson.decode($(callItem[0]), TransactionArgs)
          except SerializationError as e:
            raise invalidParams("invalid call args: " & e.msg)
        args.checkChainId(com.chainId).isOkOr:
          raise invalidParams(error)
        var traceTypeStrs: seq[string]
        if callItem[1].kind == JArray:
          for t in callItem[1]:
            if t.kind == JString:
              traceTypeStrs.add t.str
        let
          flags      = parseTraceTypes(traceTypeStrs)
          tracerInst = newParityTracer(flags)
          vmState    = BaseVMState.new(
            Header(number: header.number - 1), header, com, txFrame, tracerInst)
        if zeroFeeArgs(args):
          vmState.blockCtx.baseFeePerGas = 0
        if ttStateDiff in flags:
          tracerInst.preSnap(vmState.ledger, args.`from`.get(default(Address)))
          tracerInst.preSnap(vmState.ledger, header.coinbase)
          if args.to.isSome:
            tracerInst.preSnap(vmState.ledger, args.to.get)
        args.checkCallValue(vmState).isOkOr:
          vmState.dispose()
          raise insufficientFunds(error)
        let callRes = rpcCallEvm(args, header, vmState, gasCap)
        if callRes.isOk:
          settleCallFees(vmState, args, header, callRes.get.gasUsed)
        vmState.ledger.persist(clearEmptyAccounts = false)
        tracerInst.finalizeStateDiff(vmState.ledger)
        vmState.dispose()
        let entry = newJObject()
        entry["output"] = newJString(
          if callRes.isOk: tracerInst.output.to0xHex else: "0x")
        entry["stateDiff"] =
          if ttStateDiff in flags: stateDiffToJson(tracerInst.stateDiff)
          else: newJNull()
        entry["trace"]   = tracesToJson(tracerInst.results)
        entry["vmTrace"] =
          if ttVmTrace in flags and tracerInst.vmTrace.isSome:
            vmTraceToJson(tracerInst.vmTrace.get)
          else: newJNull()
        res.add entry
      res

    proc trace_transaction(txHash: Hash32): JsonNode {.raises: [RpcResponseError].} =
      let
        (blockHash, txIndex) = chain.txDetailsByTxHash(txHash).valueOr:
          return newJNull()
        blk = chain.blockByHash(blockHash).valueOr:
          raise prunedHistory()
        tracer = replayTx(com, chain, blk, int(txIndex), blockHash,
                          {TraceTypeFlag.ttTrace})
      tracesToJson(tracer.results)

    proc trace_get(txHash: Hash32, positions: seq[string]): JsonNode {.raises: [RpcResponseError].} =
      var path: seq[int]
      for p in positions:
        try:
          path.add parseHexInt(p)
        except ValueError:
          raise invalidParams("position entries must be hex quantities")
      let
        (blockHash, txIndex) = chain.txDetailsByTxHash(txHash).valueOr:
          return newJNull()
        blk = chain.blockByHash(blockHash).valueOr:
          raise prunedHistory()
        tracer = replayTx(com, chain, blk, int(txIndex), blockHash,
                          {TraceTypeFlag.ttTrace})
      for t in tracer.results:
        if t.traceAddress == path:
          return traceObjectToJson(t)
      newJNull()

    proc trace_block(quantityTag: BlockTag): JsonNode {.raises: [RpcResponseError].} =
      let
        header    = chain.headerFromTag(quantityTag).valueOr:
          raise blockNotFound(quantityTag)
        blockHash = header.computeBlockHash()
        blk       = chain.blockByHash(blockHash).valueOr:
          raise prunedHistory()
      let res = newJArray()
      for i in 0 ..< blk.transactions.len:
        let tracer = replayTx(com, chain, blk, i, blockHash,
                              {TraceTypeFlag.ttTrace})
        for t in tracer.results:
          res.add traceObjectToJson(t)
      for t in buildRewardTraces(com, header, blk, blockHash):
        res.add traceObjectToJson(t)
      res

    proc trace_replayTransaction(txHash: Hash32,
                                 traceTypes: seq[string]): JsonNode {.raises: [RpcResponseError].} =
      let
        (blockHash, txIndex) = chain.txDetailsByTxHash(txHash).valueOr:
          return newJNull()
        blk = chain.blockByHash(blockHash).valueOr:
          raise prunedHistory()
        flags  = parseTraceTypes(traceTypes)
        tracer = replayTx(com, chain, blk, int(txIndex), blockHash, flags,
                          setLoc = false)
      let res = newJObject()
      res["output"] = newJString(tracer.output.to0xHex)
      res["transactionHash"] = newJString(
        computeTxHash(blk.transactions[txIndex]).to0xHex)
      res["stateDiff"] =
        if ttStateDiff in flags: stateDiffToJson(tracer.stateDiff)
        else: newJNull()
      res["trace"] = tracesToJson(tracer.results)
      res["vmTrace"] =
        if ttVmTrace in flags and tracer.vmTrace.isSome:
          vmTraceToJson(tracer.vmTrace.get)
        else: newJNull()
      res

    proc trace_replayBlockTransactions(quantityTag: BlockTag,
                                       traceTypes: seq[string]): JsonNode {.raises: [RpcResponseError].} =
      let
        header    = chain.headerFromTag(quantityTag).valueOr:
          raise blockNotFound(quantityTag)
        blockHash = header.computeBlockHash()
        blk       = chain.blockByHash(blockHash).valueOr:
          raise prunedHistory()
        flags     = parseTraceTypes(traceTypes)
      let res = newJArray()
      for i in 0 ..< blk.transactions.len:
        let tracer = replayTx(com, chain, blk, i, blockHash, flags,
                              setLoc = false)
        let entry  = newJObject()
        entry["output"] = newJString(tracer.output.to0xHex)
        entry["transactionHash"] = newJString(
          computeTxHash(blk.transactions[i]).to0xHex)
        entry["stateDiff"] =
          if ttStateDiff in flags: stateDiffToJson(tracer.stateDiff)
          else: newJNull()
        entry["trace"]   = tracesToJson(tracer.results)
        entry["vmTrace"] =
          if ttVmTrace in flags and tracer.vmTrace.isSome:
            vmTraceToJson(tracer.vmTrace.get)
          else: newJNull()
        res.add entry
      res

    proc trace_rawTransaction(txData: seq[byte],
                              traceTypes: seq[string]): JsonNode {.raises: [RpcResponseError].} =
      let tx =
        try:
          rlp.decode(txData, Transaction)
        except RlpError as e:
          raise invalidParams("invalid raw transaction: " & e.msg)
      let sender = tx.recoverSenderCached().valueOr:
        raise invalidParams("invalid transaction signature")
      let
        header     = chain.headerFromTag(blockId("latest")).valueOr:
          raise invalidParams(error)
        txFrame    = chain.txFrame(header).txFrameBegin()
        flags      = parseTraceTypes(traceTypes)
        tracerInst = newParityTracer(flags)
        vmState    = BaseVMState.new(
          Header(number: header.number - 1), header, com, txFrame, tracerInst)
      defer:
        vmState.dispose()
        txFrame.dispose()
      if ttStateDiff in flags:
        tracerInst.preSnap(vmState.ledger, sender)
        tracerInst.preSnap(vmState.ledger, header.coinbase)
        if tx.to.isSome:
          tracerInst.preSnap(vmState.ledger, tx.to.get)
      let execRes = vmState.processTransaction(tx, sender)
      if execRes.isErr:
        raise invalidParams(execRes.error)
      tracerInst.finalizeStateDiff(vmState.ledger)
      let res = newJObject()
      res["output"] = newJString(tracerInst.output.to0xHex)
      res["stateDiff"] =
        if ttStateDiff in flags: stateDiffToJson(tracerInst.stateDiff)
        else: newJNull()
      res["trace"] = tracesToJson(tracerInst.results)
      res["vmTrace"] =
        if ttVmTrace in flags and tracerInst.vmTrace.isSome:
          vmTraceToJson(tracerInst.vmTrace.get)
        else: newJNull()
      res

    proc trace_filter(filterReq: TraceFilterRequest): JsonNode {.raises: [RpcResponseError].} =
      if filterReq.mode.isSome and
         filterReq.mode.get notin ["intersection", "union"]:
        raise invalidParams("unknown filter mode")
      if filterReq.after.get(0) < 0:
        raise invalidParams("after must not be negative")
      if filterReq.count.get(0) < 0:
        raise invalidParams("count must not be negative")
      var traces: seq[TraceObject]

      template collectBlock(header: Header, blockHash: Hash32, blk: Block) =
        for i in 0 ..< blk.transactions.len:
          let tracer = replayTx(com, chain, blk, i, blockHash,
                                {TraceTypeFlag.ttTrace})
          for t in tracer.results:
            if matchesFilter(t, filterReq):
              traces.add t
        for t in buildRewardTraces(com, header, blk, blockHash):
          if matchesFilter(t, filterReq):
            traces.add t

      if filterReq.blockHash.isSome:
        let blockHash = filterReq.blockHash.get
        let blk = chain.blockOrPruned(blockTag(blockHash)).valueOr:
          raise blockNotFound(blockTag(blockHash))
        collectBlock(blk.header, blockHash, blk)
      else:
        let
          fromTag    = filterReq.fromBlock.get(blockId("latest"))
          toTag      = filterReq.toBlock.get(blockId("latest"))
          fromHeader = chain.headerFromTag(fromTag).valueOr:
            raise blockNotFound(fromTag)
          toHeader   = chain.headerFromTag(toTag).valueOr:
            raise blockNotFound(toTag)
          last       = min(toHeader.number, chain.headNumber)
        var blockNum = fromHeader.number
        while blockNum <= last:
          let header    = chain.headerByNumber(blockNum).valueOr:
            raise prunedHistory()
          let blockHash = header.computeBlockHash()
          let blk       = chain.blockByHash(blockHash).valueOr:
            raise prunedHistory()
          collectBlock(header, blockHash, blk)
          inc blockNum
      let
        afterIdx = filterReq.after.get(0)
        count    = filterReq.count.get(traces.len)
        sliced   =
          if afterIdx < traces.len:
            # compare against the remaining length so that a huge `count`
            # cannot overflow `afterIdx + count`
            traces[afterIdx ..< afterIdx + min(count, traces.len - afterIdx)]
          else:
            @[]
      tracesToJson(sliced)
