# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except according to those terms.

import
  std/[json, sequtils],
  unittest2,
  results,
  stew/byteutils,
  eth/common,
  eth/rlp,
  ../execution_chain/common/hardforks,
  ../execution_chain/core/[eip8141, eip8141_hash, tx_hash]

const
  # assets/eip-8141/transaction-hash-vectors.json of ethereum/EIPs at
  # 9d3f9505124460a9c2bfe1b5e3a78b052c1b16c1
  vectorsFile = "tests/fixtures/eip8141/transaction-hash-vectors.json"

suite "EIP-8141 hashes":
  let vectors = parseFile(vectorsFile)

  proc vectorTx(name: string): Transaction =
    for vector in vectors:
      if vector["name"].getStr == name:
        return rlp.decode(
          hexToSeqByte(vector["rawTransaction"].getStr), Transaction)
    raiseAssert "no vector " & name

  test "the EIP's transaction hash vectors":
    check vectors.len == 13
    for vector in vectors:
      let
        name = vector["name"].getStr
        raw = hexToSeqByte(vector["rawTransaction"].getStr)
        tx = rlp.decode(raw, Transaction)
      checkpoint name
      if "txHash" in vector:
        let
          sigHash = Hash32.fromHex(vector["sigHash"].getStr)
          wideSigHash = array[40, byte].fromHex(vector["wideSigHash"].getStr)
          txHashVal = Hash32.fromHex(vector["txHash"].getStr)
        check:
          computeFrameSignatureHash40(tx) == wideSigHash
          computeFrameSignatureHash(tx) == sigHash
          tx_hash.computeTxHash(tx) == txHashVal
          tx_hash.computeTxHash(raw) == Result[Hash32, string].ok(txHashVal)
      if "payloadHash" in vector:
        let payloadHash = Hash32.fromHex(vector["payloadHash"].getStr)
        check:
          computeFramePayloadHash(tx) == payloadHash
          computeWireHash(tx) == payloadHash
          getEncodedLengthAndTxHashes(tx) == (raw.len, TxHashes(
            txHash: tx_hash.computeTxHash(tx), wireHash: payloadHash))

  test "replacing a proof changes the payload hash only":
    let mixed = vectorTx("mixed")
    for name in ["replace-sighash-proof", "replace-explicit-proof"]:
      let replaced = vectorTx(name)
      checkpoint name
      check:
        tx_hash.computeTxHash(replaced) == tx_hash.computeTxHash(mixed)
        computeWireHash(replaced) != computeWireHash(mixed)

  test "a transaction that sets the elided flag is invalid":
    for name in ["mixed-stripped", "elided-flag-set"]:
      let tx = vectorTx(name)
      checkpoint name
      check:
        (tx.frames[0].flags and 0x40) != 0
        validateTxEip8141(tx, Bogota, tx.sender).isErr
    let valid = vectorTx("mixed")
    check validateTxEip8141(valid, Bogota, valid.sender).isOk

  test "a proof frame shorter than its claim is hashed, not read out of bounds":
    let
      verifier = address"0x00000000000000000000000000000000000081a1"
      tx = Transaction(
        txType: TxEip8141,
        chainId: 1.u256,
        nonce: 7,
        sender: address"0x00000000000000000000000000000000000081aa",
        maxFeePerGas: 10_000_000_000.u256,
        maxPriorityFeePerGas: 1_000_000_000.u256,
        frames: @[
          TransactionFrame(
            mode: 3, target: Opt.some(verifier), gasLimit: 3_000,
            data: newSeqWith(10, 0x05'u8)),
          TransactionFrame(
            mode: 1, flags: 3, gasLimit: 50_000, data: @[1'u8, 2]),
        ])
    check:
      computeFrameSignatureHash40(tx) == array[40, byte].fromHex(
        "0xa48c839497717c454a55a2f3fc94412e1cba91608a5fb71fd9ec0b14c210b5eba4cffef2a0a7ca8f")
      computeFrameSignatureHash(tx) ==
        hash32"0xa48c839497717c454a55a2f3fc94412e1cba91608a5fb71fd9ec0b14c210b5eb"
      tx_hash.computeTxHash(tx) == computeFrameSignatureHash(tx)
      computeWireHash(tx) == keccak256(RlpBuf.encode(tx))
