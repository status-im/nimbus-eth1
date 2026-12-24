# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [], gcsafe.}

import
  eth/common/blocks_rlp,
  web3/[eth_api_types, conversions],
  stew/[io2, byteutils],
  ./stateless_execution

from ../../execution_api/engine_client import toBlockHeader, toTransactions

export stateless_execution

ExecutionWitnessWithKeys.useDefaultSerializationIn EthJson

proc readFileToStr*(filePath: string): Result[string, string] =
  let fileStr = io2.readAllChars(filePath).valueOr:
    return err("Error reading file: " & filePath)
  ok(fileStr)

func toBytes*(hexStr: string): Result[seq[byte], string] =
  try:
    ok(hexToSeqByte(hexStr))
  except ValueError as e:
    err("Error converting hex string to bytes: " & e.msg)

func decodeJson*(T: type ExecutionWitnessWithKeys, jsonStr: string): Result[T, string] =
  try:
    ok(EthJson.decode(jsonStr, T))
  except SerializationError as e:
    err("Error decoding json string: " & e.msg)

func decodeJson*(T: type BlockObject, jsonStr: string): Result[T, string] =
  try:
    ok(EthJson.decode(jsonStr, T))
  except SerializationError as e:
    err("Error decoding json string: " & e.msg)

func toBlock*(blockObject: BlockObject): Result[Block, string] =
  try:
    ok(
      Block.init(
        ?blockObject.toBlockHeader(),
        BlockBody(
          transactions: blockObject.transactions.toTransactions(),
          withdrawals: blockObject.withdrawals,
        ),
      )
    )
  except ValueError as exc:
    err(exc.msg)

func decodeRlp*(
    T: type ExecutionWitnessWithKeys, rlpBytes: openArray[byte]
): Result[T, string] =
  try:
    ok(rlp.decode(rlpBytes, T))
  except RlpError as e:
    err("Error decoding rlp bytes: " & e.msg)

func decodeRlp*(T: type Block, rlpBytes: openArray[byte]): Result[T, string] =
  try:
    ok(rlp.decode(rlpBytes, T))
  except RlpError as e:
    err("Error decoding rlp bytes: " & e.msg)

proc statelessProcessBlockRlp*(
    witnessRlpBytes: openArray[byte], com: CommonRef, blkRlpBytes: openArray[byte]
): Result[void, string] =
  let
    witness = ?ExecutionWitnessWithKeys.decodeRlp(witnessRlpBytes)
    blk = ?Block.decodeRlp(blkRlpBytes)
  statelessProcessBlock(witness.toExecutionWitness(), com, blk)

proc statelessProcessBlockRlp*(
    witnessRlpStr: string, com: CommonRef, blkRlpStr: string
): Result[void, string] =
  let
    witnessRlpBytes = ?witnessRlpStr.toBytes()
    blkRlpBytes = ?blkRlpStr.toBytes()
  statelessProcessBlockRlp(witnessRlpBytes, com, blkRlpBytes)

proc statelessProcessBlockJson*(
    witnessJson: string, com: CommonRef, blkJson: string
): Result[void, string] =
  let
    witness = ?ExecutionWitnessWithKeys.decodeJson(witnessJson)
    blkObject = ?BlockObject.decodeJson(blkJson)
  statelessProcessBlock(witness.toExecutionWitness(), com, ?blkObject.toBlock())

proc statelessProcessBlockJsonFiles*(
    witnessJsonFilePath: string, com: CommonRef, blockJsonFilePath: string
): Result[void, string] =
  let
    witnessJson = ?readFileToStr(witnessJsonFilePath)
    blkJson = ?readFileToStr(blockJsonFilePath)
  statelessProcessBlockJson(witnessJson, com, blkJson)
