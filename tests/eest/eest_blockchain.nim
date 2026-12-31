# Nimbus
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

# To make the isMainModule functionality work
{.define: unittest2DisableParamFiltering.}

import
  std/[json, os, strutils],
  unittest2,
  chronos,
  stew/byteutils,
  eth/common/[block_access_lists_rlp, headers_rlp],
  web3/eth_api_types,
  web3/engine_api_types,
  web3/primitives,
  ../../execution_api/conversions,
  ../../execution_api/execution_types,
  ../../execution_chain/db/ledger,
  ../../execution_chain/core/chain/forked_chain,
  ../../execution_chain/core/executor/process_block,
  ../../execution_chain/evm/[state, types],
  ../../execution_chain/common/common,
  ../../execution_chain/stateless/stateless_execution,
  ../../execution_chain/stateless/stateless_guest,
  ../../execution_chain/stateless/stateless_host,
  ./eest_block_timing,
  ./eest_helpers,
  ./bal_parser

proc fromJson(T: type ExecutionWitness, n: JsonNode): ExecutionWitness =
  var res: ExecutionWitness
  for item in n["state"]:
    res.state.add(ByteList[MAX_BYTES_PER_WITNESS_NODE].init(hexToSeqByte(item.getStr)))
  for item in n["codes"]:
    res.codes.add(ByteList[MAX_BYTES_PER_CODE].init(hexToSeqByte(item.getStr)))
  if "headers" in n:
    for item in n["headers"]:
      discard
        res.headers.add(ByteList[MAX_BYTES_PER_HEADER].init(hexToSeqByte(item.getStr)))
  res

proc parseWitness(node: BlockDescNode): Opt[ExecutionWitness] =
  if node.executionWitness != nil:
    Opt.some(ExecutionWitness.fromJson(node.executionWitness))
  else:
    Opt.none(ExecutionWitness)

proc parseBAL(node: BlockDescNode, parallelEnabled: bool): Opt[BlockAccessListRef] =
  const deepValidationExceptions =
    ["INVALID_BAL_MISSING_ACCOUNT", "INVALID_BLOCK_ACCESS_LIST"]

  func doNotParseBAL(x: string): bool =
    for y in deepValidationExceptions:
      if y in x:
        return true
    false

  if node.expectException.len > 0 and doNotParseBAL(node.expectException):
    return Opt.none(BlockAccessListRef)

  if parallelEnabled and node.blockAccessList.isNil.not:
    let bal = new(BlockAccessListRef)
    bal[] = balFromJson(node.blockAccessList)
    return Opt.some(bal)

  if node.rlp_decoded.isSome:
    # Only need shallow validation
    if node.rlp_decoded.value.blockAccessList.isNil.not:
      let bal = new(BlockAccessListRef)
      bal[] = balFromJson(node.rlp_decoded.value.blockAccessList)
      return Opt.some(bal)

proc parseBlocks*(node: openArray[BlockDescNode], parallelEnabled: bool): seq[BlockDesc] =
  for x in node:
    try:
      let blk = rlp.decode(x.rlp, EthBlock)
      result.add BlockDesc(
        blk: blk,
        bal: parseBAL(x, parallelEnabled),
        badBlock: x.expectException.len > 0,
        expectException: x.expectException,
        witness: parseWitness(x),
        statelessInputBytes: x.statelessInputBytes,
        statelessOutputBytes: x.statelessOutputBytes,
      )
    except RlpError:
      # invalid rlp will not participate in block validation
      # e.g. invalid rlp received from network
      discard

proc rootExists(db: CoreDbTxRef, root: Hash32): bool =
  let state = db.getStateRoot().valueOr:
    return false
  state == root

proc shortLog(witness: ExecutionWitness): string =
  var res = "ExecutionWitness:\n"
  res.add "State:\n"
  for node in witness.state:
    res.add node.asSeq().to0xHex() & "\n"
  res.add "Codes:\n"
  for code in witness.codes:
    res.add code.asSeq().to0xHex() & "\n"
  res.add "Headers:\n"
  for header in witness.headers:
    res.add header.asSeq().to0xHex() & "\n"
  res

const
  # Fixtures with a deliberately mutated `executionWitness` (extra unused
  # nodes, or complete but unsorted) to test the resilience of the stateless
  # executor. The generated witness legitimately differs from these, so the
  # comparison falls back to the subset check instead of the strict one.
  mutatedWitnessFiles = [
    "validation_state_complete_witness_still_validates.json",
    "validation_codes_complete_witness_still_validates.json",
    "witness_headers_extra_unused_older_ancestor.json",
  ]

proc compare(
    generated, expected: ExecutionWitness, strict = false
): Result[void, string] =
  ## Compare witness state, codes and headers.
  ## When strict is true the witnesses must be identical.
  ## When strict is false, allow generated to be a subset of expected.
  ## This is because some test vectors include extra unused state nodes,
  ## code and headers in the witness to test that stateless execution
  ## still works. Same counts for the lexicographical order.

  if strict:
    if generated != expected:
      return err(
        "Witness mismatch, got: " & $generated.shortLog & " expected: " &
          $expected.shortLog
      )
  else:
    for node in generated.state:
      if node notin expected.state:
        return err(
          "Witness state node missing from expected, got: " & $generated.shortLog &
            " expected: " & $expected.shortLog
        )

    for code in generated.codes:
      if code notin expected.codes:
        return err(
          "Witness code missing from expected, got: " & $generated.shortLog &
            " expected: " & $expected.shortLog
        )

    for header in generated.headers:
      if header notin expected.headers:
        return err(
          "Witness header missing from expected, got: " & $generated.shortLog &
            " expected: " & $expected.shortLog
        )

  ok()

func isTransactionException(expectException: string): bool =
  ## Whether every exception the fixture accepts is a transaction exception.
  for exception in expectException.split('|'):
    if not exception.strip().startsWith("TransactionException."):
      return false
  expectException.len > 0

proc rejectsTransaction(env: TestEnv, blk: Block): Result[void, string] =
  ## A block that expects a transaction exception must fail in one of its
  ## transactions, not only in the checks of its header after execution.
  let
    parent = ?env.chain.headerByHash(blk.header.parentHash)
    txFrame = env.chain.txFrame(blk.header.parentHash).txFrameBegin()
    vmState = BaseVMState.new(parent, blk.header, env.chain.com, txFrame)
  defer:
    vmState.dispose()
    txFrame.dispose()

  ?vmState.procBlkPreamble(blk)
  if vmState.processTransactions(blk.header, blk.transactions, flags = {}).isOk:
    return err("Bad block's transactions all executed without error")
  ok()

proc runTest(
    env: TestEnv,
    unit: BlockchainUnitEnv,
    parallelEnabled = false,
    statelessEnabled = false,
    strictWitness = true,
    timings: BlockTimingsRef = nil,
): Future[Result[void, string]] {.async.} =
  let blocks = parseBlocks(unit.blocks, parallelEnabled)
  var latestStateRoot = unit.genesisBlockHeader.stateRoot

  for blk in blocks:
    # Stateful test
    let res =
      if timings.isNil():
        await env.chain.importBlock(blk.blk, blk.bal, finalized = true)
      else:
        timings.timeBlock(blk.blk.header.gasUsed, isOk):
          await env.chain.importBlock(blk.blk, blk.bal, finalized = false)
    if res.isOk:
      if unit.lastblockhash == blk.blk.header.computeBlockHash:
        latestStateRoot = blk.blk.header.stateRoot
      if blk.badBlock:
        return err("Bad block got imported succesfully")
    else:
      if not blk.badBlock:
        return err("Good block was rejected at import: " & res.error.msg)
      if blk.expectException.isTransactionException:
        ?env.rejectsTransaction(blk.blk)

    if not statelessEnabled:
      continue

    # Stateless test

    var expectedSuccessful = false

    # Run the full stateless guest pipeline with the test-vector bytes
    # when both input and output are provided.
    if blk.statelessInputBytes.isSome and blk.statelessOutputBytes.isSome:
      let
        expectedOutput =
          try:
            SSZ.decode(blk.statelessOutputBytes.get(), StatelessValidationResult)
          except SerializationError as e:
            return err("Failed to decode expected stateless guest output: " & e.msg)

        outputBytes = run_stateless_guest(blk.statelessInputBytes.value())
        output =
          try:
            SSZ.decode(outputBytes, StatelessValidationResult)
          except SerializationError as e:
            return err("Failed to decode stateless guest output: " & e.msg)

      expectedSuccessful = expectedOutput.successful_validation

      if output != expectedOutput:
        return err(
          "Stateless guest: validation result mismatch, got: " & $output & " expected: " &
            $expectedOutput
        )

      # Verify that the SSZ input witness matches the JSON witness field.
      # This rather validates the test vector itself, not our implementation.
      if expectedSuccessful and blk.witness.isSome:
        let statelessInput = deserialize_stateless_input(blk.statelessInputBytes.get()).valueOr:
          return err("Failed to deserialize StatelessInput: " & error)
        # Tests that rewrite the input to another chain (e.g. a crafted parent
        # state) are only checked on the guest verdict above.
        if Hash32(statelessInput.new_payload_request.executionPayload.block_hash.data) !=
            blk.blk.header.computeBlockHash():
          continue
        ?compare(statelessInput.witness, blk.witness.get(), strict = true)

    # Run the full host + guest stateless pipeline with data generated by the
    # full node during import: build the stateless input from the block, the
    # generated witness, block access list and execution requests, serialize
    # it, run the guest and verify the output. The data is only stored for
    # successfully imported blocks, so skip if import failed. Note that failed
    # import for not bad block fails early.
    if res.isOk:
      let
        blockHash = blk.blk.header.computeBlockHash()
        witnessWithKeys = env.chain.getExecutionWitness(blockHash).valueOr:
          return err("Execution witness was not found in the database")
        generatedWitness = witnessWithKeys.toExecutionWitness()

      # Only run the host + guest pipeline when the test vector carries a
      # stateless input that is expected to validate: the fixtures generator
      # stores no input for blocks it cannot represent in the current input
      # schema (EIP-8282 builder requests) and negative vectors deliberately
      # tamper with or corrupt the input, while it is also the source of the
      # execution requests below.
      if expectedSuccessful and
          env.chain.com.isAmsterdamOrLater(blk.blk.header.timestamp):
        let
          fixtureInput = deserialize_stateless_input(blk.statelessInputBytes.get()).valueOr:
            return err("Failed to deserialize StatelessInput: " & error)
          bal = env.chain.getBlockAccessList(blockHash).valueOr:
            return err("Block access list was not found in the database")
          # Note: We borrow the executionRequests from the test vector.
          # Execution requests are derived from execution output, which is no
          # longer available after import. An actualy production setup would
          # receive them prepped in the engine API newPayload call instead.
          input =
            ?build_stateless_input(
              blk.blk,
              generatedWitness,
              fixtureInput.new_payload_request.executionRequests,
              encode(bal),
              env.chain.com.chainId.truncate(uint64),
            )
          outputBytes = run_stateless_guest(serialize_stateless_input(input))
          output = ?deserialize_stateless_output(outputBytes)

        ?verify_new_payload_request_root(input, output)
        if not output.successful_validation:
          return err("Stateless guest failed to validate the host-built input")

        # Compare the host-built input and the guest output against the test
        # vector. The witness is compared separately as, for fixtures that
        # deliberately mutate the witness (see mutatedWitnessFiles), the
        # generated witness must only be a subset of the test vector witness.
        if input.new_payload_request != fixtureInput.new_payload_request or
            input.chain_id != fixtureInput.chain_id:
          return err("Host-built stateless input does not match the test vector")
        ?compare(generatedWitness, fixtureInput.witness, strict = strictWitness)

        let expectedOutput =
          ?deserialize_stateless_output(blk.statelessOutputBytes.get())
        if output != expectedOutput:
          return
            err("Guest output for the host-built input does not match the test vector")
      else:
        # Pre-Amsterdam blocks (guest only supports Amsterdam) and blocks without
        # a stateless input expected to validate: run the generated witness through
        # statelessProcessBlock directly.
        ?generatedWitness.statelessProcessBlock(env.chain.com, blk.blk)

  (env.chain.forkChoice(unit.lastblockhash, unit.lastblockhash)).isOkOr:
    return err("Fork choice failed")

  let headHash = env.chain.latestHash
  if headHash != unit.lastblockhash:
    return err(
      "Latest block hash mismatch, got: " & $headHash & " expected: " &
        $unit.lastblockhash
    )

  if not env.chain.txFrame(headHash).rootExists(latestStateRoot):
    return err("Latest stateRoot does not exist in the database")

  if unit.postStateHash.isSome and
      not env.chain.txFrame(headHash).rootExists(unit.postStateHash.get):
    return err("Latest stateRoot does not match postStateHash " & $unit.postStateHash.get)

  ok()

proc processFile*(
    filePath: string,
    statelessEnabled = false,
    parallelEnabled = false,
    skipFiles: seq[string] = @[],
    timings: BlockTimingsRef = nil,
) =
  let fixture = parseFixture(filePath, BlockchainFixture)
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
        let env = prepareEnv(
          testUnit, header, statelessEnabled, parallelEnabled
        )

        let testResult = waitFor env.runTest(
          testUnit,
          parallelEnabled,
          statelessEnabled,
          strictWitness = fileName notin mutatedWitnessFiles,
          timings = timings,
        )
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

  processFile(paramStr(1), statelessEnabled = false, parallelEnabled = true)
