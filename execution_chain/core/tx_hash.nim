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
  ./pooled_txs

when declared(transactions_rlp.computeTxHash):
  export transactions_rlp
else:
  template computeTxHash*(tx: Transaction): Hash32 =
    ## Upstream nim-eth support calculation of transaction hash
    ## for every supported transaction types. But lesson learned from
    ## Frame Transaction, there might be case where
    ## the computation might need special handling too.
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

template computeFrameSignatureHash*(tx: Transaction): Hash32 =
  ## Repurpose `computeHashForSigning` to compute Frame Transaction's
  ## signature hash
  RlpBuf.computeHashForSigning(tx, true)
