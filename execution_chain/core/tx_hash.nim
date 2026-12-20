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
  eth/rlp,
  eth/rlp/hash_writer,
  eth/rlp/length_writer,
  eth/rlp/writer,
  eth/common/[transactions_rlp, hashes],
  ./eip8141_hash,
  ./pooled_txs

proc computeTxHash*(tx: Transaction): Hash32 =
  mixin append

  if tx.txType == TxEip8141:
    # EIP-8141: the hash binds the signature hash and the proofs, not the
    # encoding.
    return computeFrameTransactionHash(tx)

  withTracker(RlpHashWriter, tx):
    var writer = initHashWriter(tracker)
    writer.append(tx)
    return writer.finish()

proc computeTxHash*(tx: PooledTransaction): Hash32 =
  computeTxHash(tx.tx)

proc getEncodedLengthAndTxHash*(tx: Transaction): (int, Hash32) =
  ## The encoded length of `tx` and its transaction hash.
  if tx.txType == TxEip8141:
    (getEncodedLength(tx), computeFrameTransactionHash(tx))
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
    ok(computeFrameTransactionHash(tx))
  else:
    ok(keccak256(encodedTx))
