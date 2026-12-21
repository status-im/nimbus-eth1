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
  ../execution_chain/beacon/payload_conv,
  ../execution_chain/common/hardforks,
  ../execution_chain/core/[eip8141, eip8141_hash, tx_hash],
  ../execution_chain/utils/utils

const
  # assets/eip-8141 of ethereum/EIPs#12845 at
  # c3fefb29439e41d6c278ed60683b688477a14c8b
  vectorsFile = "tests/fixtures/eip8141/transaction-hash-vectors.json"
  receiptVectorsFile = "tests/fixtures/eip8141/receipt-vectors.json"

func trieRoot(root: Root40): Hash32 =
  ## The root of a trie whose only value, at index 0, is the
  ## `FRAME_TX_TYPE || root` that the transaction and receipt tries hold:
  ## the hash of the leaf node `[hex_prefix(rlp(0)), value]`.
  let value = @[byte(TxEip8141)] & @root
  keccak256(@[0xc0'u8 + 3 + 1 + 41, 0x82, 0x20, 0x80, 0x80 + 41] & value)

proc toUint64(n: JsonNode): uint64 =
  UInt256.fromHex(n.getStr).truncate(uint64)

proc toLog(n: JsonNode): Log =
  Log(
    address: Address.fromHex(n["address"].getStr),
    topics: n["topics"].mapIt(Topic(Bytes32.fromHex(it.getStr))),
    data: hexToSeqByte(n["data"].getStr))

proc toFrameReceipt(n: JsonNode): FrameReceipt =
  FrameReceipt(
    status: uint8(n["status"].toUint64),
    gasUsed: GasInt(n["gasUsed"]["execution"].toUint64),
    stateGasUsed: GasInt(n["gasUsed"]["state"].toUint64),
    logs: n["logs"].mapIt(it.toLog))

suite "EIP-8141 hashes":
  test "the EIP's transaction hash vectors":
    let vectors = parseFile(vectorsFile)
    check vectors.len == 11
    for vector in vectors:
      let
        name = vector["name"].getStr
        raw = hexToSeqByte(vector["rawTransaction"].getStr)
        sigHash = Hash32.fromHex(vector["sigHash"].getStr)
        wideSigHash = Root40.fromHex(vector["wideSigHash"].getStr)
        txHash = Hash32.fromHex(vector["txHash"].getStr)
        payloadHash = Hash32.fromHex(vector["payloadHash"].getStr)
        txRoot = Root40.fromHex(vector["txRoot"].getStr)
        tx = rlp.decode(raw, Transaction)
      checkpoint name
      check:
        computeFrameSignatureHash40(tx) == wideSigHash
        computeFrameSignatureHash(tx) == sigHash
        computeFrameTransactionRoot(tx) == txRoot
        computeFramePayloadHash(tx) == payloadHash
        computeFrameTransactionHashes(tx) ==
          FrameTransactionHashes(txHash: txHash, payloadHash: payloadHash)
        computeTxHash(tx) == txHash
        computeTxHash(raw) == Result[Hash32, string].ok(txHash)
        computeWireHash(tx) == payloadHash
        getEncodedLengthAndTxHashes(tx) ==
          (raw.len, TxHashes(txHash: txHash, wireHash: payloadHash))
        # The transaction trie holds the root, not the encoding.
        calcTxRoot([tx]) == trieRoot(txRoot)

  test "a block's transactions root holds encodings and roots side by side":
    let
      vectors = parseFile(vectorsFile)
      rawFrameTx = hexToSeqByte(vectors[2]["rawTransaction"].getStr)
      frameTx = rlp.decode(rawFrameTx, Transaction)
      legacyTx = Transaction(txType: TxLegacy, nonce: 1, gasLimit: 21_000)
      dynamicTx = Transaction(
        txType: TxEip1559, chainId: 1.u256, nonce: 2, gasLimit: 21_000)
      txs = [legacyTx, frameTx, dynamicTx, frameTx]
      encodedTxs = [
        rlp.encode(legacyTx), rawFrameTx, rlp.encode(dynamicTx), rawFrameTx]
      root = calcTxRoot(txs)
    check:
      # From the transactions alone, and along with their encodings
      calcTxRoot(encodedTxs, txs) == root
      root != orderedTrieRoot(txs)
      # Without frame transactions, the trie holds the encodings only
      calcTxRoot([legacyTx, dynamicTx]) == orderedTrieRoot([legacyTx, dynamicTx])
      calcTxRoot(
        [rlp.encode(legacyTx), rlp.encode(dynamicTx)], [legacyTx, dynamicTx]) ==
        orderedTrieRoot([legacyTx, dynamicTx])

    # An execution payload carries the encodings, of which its block header
    # commits to the roots of the frame transactions.
    let
      none = Opt.none(Hash32)
      payload = executionPayload(
        Block(header: Header(transactionsRoot: root), transactions: @txs),
        Opt.none(BlockAccessListRef))
    check:
      payload.transactions.len == txs.len
      payload.ethBlock(none, none).header.transactionsRoot == root
      payload.blockHeader(none, none).transactionsRoot == root

  test "replacing a proof changes the payload hash only":
    let vectors = parseFile(vectorsFile)
    var txs: seq[Transaction]
    for vector in vectors:
      if vector["name"].getStr in
          ["mixed", "replace-sighash-proof", "replace-explicit-proof"]:
        txs.add rlp.decode(
          hexToSeqByte(vector["rawTransaction"].getStr), Transaction)
    check txs.len == 3
    for i in 1 .. 2:
      check:
        computeTxHash(txs[i]) == computeTxHash(txs[0])
        computeWireHash(txs[i]) != computeWireHash(txs[0])

  test "the EIP's receipt vectors":
    let vectors = parseFile(receiptVectorsFile)
    check vectors.len == 1
    for vector in vectors:
      let
        receiptRoot = Root40.fromHex(vector["receiptRoot"].getStr)
        receipt = StoredReceipt(
          receiptType: Eip8141Receipt,
          cumulativeGasUsed: GasInt(vector["cumulativeGasUsed"].toUint64),
          payer: Address.fromHex(vector["payer"].getStr),
          frameReceipts: vector["frameReceipts"].mapIt(it.toFrameReceipt))
      checkpoint vector["name"].getStr
      check:
        computeFrameReceiptRoot(receipt) == receiptRoot
        computeFrameReceiptRoot(receipt.to(Receipt)) == receiptRoot
        # The receipt trie holds the root, not the encoding.
        calcReceiptsRoot([receipt]) == trieRoot(receiptRoot)
        calcReceiptsRoot([receipt], [receipt.txLogsBloom()]) == trieRoot(receiptRoot)
        calcReceiptsRoot([receipt.to(Receipt)]) == trieRoot(receiptRoot)

  test "a frame without a target is invalid and shares no hash with a valid one":
    proc encodeFrameTx(target: openArray[byte]): seq[byte] =
      var w = initRlpWriter()
      w.startList(7)
      w.append(1.u256)                 # chain_id
      w.startList(0)                   # nonce_keys
      w.append(0'u64)                  # nonce
      w.append(address"0x00000000000000000000000000000000000081aa")
      w.startList(1)                   # frames
      w.startList(6)
      w.append(1'u8)                   # mode
      w.append(3'u8)                   # flags
      w.append(target)
      w.startList(2)                   # limits
      w.append(50_000'u64)
      w.append(0'u64)
      w.append(0.u256)                 # value
      w.append(default(seq[byte]))     # data
      w.startList(2)                   # fees
      w.append(10_000_000_000.u256)
      w.append(1_000_000_000.u256)
      w.startList(0)                   # blob_versioned_hashes
      @[byte(TxEip8141)] & w.finish()

    let
      sender = address"0x00000000000000000000000000000000000081aa"
      withTarget = rlp.decode(encodeFrameTx(sender.data), Transaction)
      zeroTarget = rlp.decode(encodeFrameTx(default(Address).data), Transaction)
      noTarget = rlp.decode(encodeFrameTx(default(seq[byte])), Transaction)
    check:
      withTarget.frames[0].target == Opt.some(sender)
      zeroTarget.frames[0].target == Opt.some(default(Address))
      noTarget.frames[0].target.isNone
      validateTxEip8141(withTarget, Bogota, sender).isOk
      validateTxEip8141(noTarget, Bogota, sender).error ==
        "invalid tx: frame has no target"
      # It is hashed before it is found to be invalid.
      computeTxHash(noTarget) != computeTxHash(zeroTarget)
      computeWireHash(noTarget) != computeWireHash(zeroTarget)
      computeFrameTransactionRoot(noTarget) != computeFrameTransactionRoot(zeroTarget)
    expect RlpError:
      discard rlp.decode(encodeFrameTx(sender.data.toOpenArray(0, 18)), Transaction)

  test "a proof frame shorter than its claim is hashed, not read out of bounds":
    let
      verifier = address"0x00000000000000000000000000000000000081a1"
      sender = address"0x00000000000000000000000000000000000081aa"
      tx = Transaction(
        txType: TxEip8141,
        chainId: 1.u256,
        nonce: 7,
        sender: sender,
        maxFeePerGas: 10_000_000_000.u256,
        maxPriorityFeePerGas: 1_000_000_000.u256,
        frames: @[
          TransactionFrame(
            mode: 3, target: Opt.some(verifier), gasLimit: 3_000,
            data: newSeqWith(10, 0x05'u8)),
          TransactionFrame(
            mode: 1, flags: 3, target: Opt.some(sender), gasLimit: 50_000,
            data: @[1'u8, 2]),
        ])
    check:
      computeTxHash(tx) == computeFrameSignatureHash(tx)
      computeWireHash(tx) != computeTxHash(tx)
