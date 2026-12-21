# nimbus_verified_proxy
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed and distributed under either of
#   * MIT license (license terms in the root directory or at https://opensource.org/licenses/MIT).
#   * Apache v2 license (license terms in the root directory or at https://www.apache.org/licenses/LICENSE-2.0).
# at your option. This file may not be copied, modified, or distributed except according to those terms.

{.push raises: [], gcsafe.}

import
  stint,
  results,
  eth/common/eth_types_rlp,
  eth/trie/[ordered_trie, trie_defs],
  web3/[eth_api_types, eth_api],
  ./types,
  ../../execution_chain/beacon/web3_eth_conv,
  ../../execution_chain/core/tx_hash,
  ../../execution_chain/utils/utils

proc toTransaction(tx: TransactionObject): Transaction =
  Transaction(
    txType: tx.`type`.get(0.Web3Quantity).TxType,
    chainId: tx.chainId.get(0.u256),
    nonce: tx.nonce.AccountNonce,
    gasPrice: tx.gasPrice,
    maxPriorityFeePerGas: tx.maxPriorityFeePerGas.get(0.u256),
    maxFeePerGas: tx.maxFeePerGas.get(0.u256),
    gasLimit: tx.gas.GasInt,
    to: tx.to,
    value: tx.value,
    payload: tx.input,
    accessList: tx.accessList.get(@[]),
    maxFeePerBlobGas: tx.maxFeePerBlobGas.get(0.u256),
    versionedHashes: tx.blobVersionedHashes.get(@[]),
    V: tx.v.uint64,
    R: tx.r,
    S: tx.s,
    authorizationList: tx.authorizationList.get(@[]),
  )

proc toTransactions*(txs: openArray[TxOrHash]): EngineResult[seq[Transaction]] =
  var convertedTxs = newSeqOfCap[Transaction](txs.len)
  for x in txs:
    if x.kind == tohTx:
      convertedTxs.add toTransaction(x.tx)
    else:
      # untagged(-1) so the relevant backend can be tagged
      return err(
        (
          VerificationError, "cannot construct a transaction trie using only txhashes",
          UNTAGGED,
        )
      )

  return ok(convertedTxs)

proc checkTxHash*(txObj: TransactionObject, txHash: Hash32): bool =
  toTransaction(txObj).computeTxHash() == txHash

proc verifyTransactions*(
    txRoot: Hash32, transactions: seq[TxOrHash]
): EngineResult[void] =
  let
    txs = ?toTransactions(transactions)
    rootHash = calcTxRoot(txs)

  if rootHash == txRoot:
    return ok()

  # untagged(-1) so the relevant backend can be tagged
  err(
    (
      VerificationError,
      "calculated tx trie root doesn't match the provided tx trie root", UNTAGGED,
    )
  )
