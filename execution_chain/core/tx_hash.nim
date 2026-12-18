# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  results,
  eth/rlp/writer,
  eth/common/[transactions_rlp, hashes],
  ./eip8141_hash,
  ./pooled_txs

proc computeTxHash*(tx: Transaction): Hash32 =
  if tx.txType == TxEip8141:
    # nim-eth computes the hegota-devnet-0 frame transaction hash, with a
    # Keccak-256 signature hash and 64-byte claims.
    computeFrameTransactionHash(tx)
  else:
    RlpBuf.computeHash(tx)

template computeTxHash*(ptx: PooledTransaction): Hash32 =
  computeTxHash(ptx.tx)

proc getEncodedLengthAndTxHash*(tx: Transaction): (int, Hash32) =
  ## The encoded length of `tx` and its transaction hash.
  if tx.txType == TxEip8141:
    (getEncodedLength(tx), computeTxHash(tx))
  else:
    getEncodedLengthAndHash(tx)

proc computeTxHash*(encodedTx: openArray[byte]): Result[Hash32, string] =
  ## The transaction hash of an EIP-2718 encoded transaction.
  if encodedTx.len > 0 and encodedTx[0] == byte(TxEip8141):
    let tx =
      try:
        rlp.decode(encodedTx, Transaction)
      except RlpError as exc:
        return err("invalid frame transaction encoding: " & exc.msg)
    ok(computeTxHash(tx))
  else:
    ok(keccak256(encodedTx))
