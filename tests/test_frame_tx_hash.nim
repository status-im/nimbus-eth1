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
  # d44d2fd4d748a6b5620529e377349d865e9fc7f0, the EIP-8141 commit of
  # hegota-devnet-0
  vectorsFile = "tests/fixtures/eip8141/transaction-hash-vectors.json"

suite "EIP-8141 transaction hash":
  test "the EIP's transaction hash vectors":
    let vectors = parseFile(vectorsFile)
    check vectors.len == 5
    for vector in vectors:
      let
        name = vector["name"].getStr
        raw = hexToSeqByte(vector["rawTransaction"].getStr)
        sigHash = Hash32.fromHex(vector["sigHash"].getStr)
        txHash = Hash32.fromHex(vector["txHash"].getStr)
        tx = rlp.decode(raw, Transaction)
      checkpoint name
      check:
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
      computeFrameSignatureHash(tx) ==
        hash32"0xfc91183e2ae6dbca4875cd2c4f083911d26634cb78b7800408c7c2ff283cffdc"
      computeTxHash(tx) ==
        hash32"0xe632c3bfdf94f443732ebbc031ab8c5493f75380cc077c4be187d674c2e264b3"

