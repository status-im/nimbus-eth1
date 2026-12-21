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
  ../execution_chain/core/[eip8141_hash, tx_hash]

const
  # assets/eip-8141/transaction-hash-vectors.json of ethereum/EIPs at
  # c97a3d15c9bc08cfc01d02b2005c2e9b1f278895
  vectorsFile = "tests/fixtures/eip8141/transaction-hash-vectors.json"

suite "EIP-8141 transaction hash":
  test "the EIP's transaction hash vectors":
    let vectors = parseFile(vectorsFile)
    check vectors.len == 11
    for vector in vectors:
      let
        name = vector["name"].getStr
        raw = hexToSeqByte(vector["rawTransaction"].getStr)
        sigHash = Hash32.fromHex(vector["sigHash"].getStr)
        wideSigHash = array[40, byte].fromHex(vector["wideSigHash"].getStr)
        txHash = Hash32.fromHex(vector["txHash"].getStr)
        tx = rlp.decode(raw, Transaction)
      checkpoint name
      check:
        computeFrameSignatureHash40(tx) == wideSigHash
        computeFrameSignatureHash(tx) == sigHash
        computeTxHash(tx) == txHash
        computeTxHash(raw) == Result[Hash32, string].ok(txHash)
        getEncodedLengthAndTxHash(tx) == (raw.len, txHash)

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
        "0x5733d743fdecef7d017cb24e879878448008216ccad2b3e57e25b464c73b4e09db5ad640ed0ca712")
      computeFrameSignatureHash(tx) ==
        hash32"0x5733d743fdecef7d017cb24e879878448008216ccad2b3e57e25b464c73b4e09"
      computeTxHash(tx) ==
        hash32"0x762316283028cb0cbe111e12c2249833d97f64e46b8db7499b45cbe193fe115e"

