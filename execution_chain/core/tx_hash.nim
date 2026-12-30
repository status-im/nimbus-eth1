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
  eth/common/[transactions_rlp, hashes],
  ./pooled_txs

export
  transactions_rlp, hashes
  
proc computeTxHash*(ptx: PooledTransaction): Hash32 =
  computeTxHash(ptx.tx)

type
  TxHashes* = object
    txHash*: Hash32
    wireHash*: Hash32 ## see `computeWireHash`

proc getEncodedLengthAndTxHashes*(tx: Transaction): (int, TxHashes) =
  ## The encoded length of `tx`, its transaction hash and its wire hash.
  (RlpBuf.len(tx),
    TxHashes(txHash: computeTxHash(tx), wireHash: computeWireHash(tx)))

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
