# Nimbus
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  ./web3_eth_conv,
  eth/common/eth_types_rlp,
  eth/trie/ordered_trie,
  ../utils/utils

# ------------------------------------------------------------------------------
# Private helpers
# ------------------------------------------------------------------------------

template append(w: var (RlpWriter | RlpBufWriter), withdrawalV1: WithdrawalV1) =
  w.append blocks.Withdrawal(
    index: distinctBase(withdrawalV1.index),
    validatorIndex: distinctBase(withdrawalV1.validatorIndex),
    address: withdrawalV1.address,
    amount: distinctBase(withdrawalV1.amount),
  )

func wdRoot(list: openArray[WithdrawalV1]): Hash32 =
  orderedTrieRoot(list)

func wdRoot(x: Opt[seq[WithdrawalV1]]): Opt[Hash32] =
  if x.isNone: Opt.none(Hash32)
  else: Opt.some(wdRoot x.value)

func balHash(bal: Opt[seq[byte]]): Opt[Hash32] =
  if bal.isNone():
    Opt.none(Hash32)
  else:
    Opt.some(keccak256(bal.value))

# ------------------------------------------------------------------------------
# Public functions
# ------------------------------------------------------------------------------

func executionPayload*(blk: Block, bal: Opt[BlockAccessListRef]): ExecutionPayload =
  ExecutionPayload(
    parentHash   : blk.header.parentHash,
    feeRecipient : blk.header.coinbase,
    stateRoot    : blk.header.stateRoot,
    receiptsRoot : blk.header.receiptsRoot,
    logsBloom    : blk.header.logsBloom,
    prevRandao   : blk.header.prevRandao,
    blockNumber  : w3Qty blk.header.number,
    gasLimit     : w3Qty blk.header.gasLimit,
    gasUsed      : w3Qty blk.header.gasUsed,
    timestamp    : w3Qty blk.header.timestamp,
    extraData    : w3ExtraData blk.header.extraData,
    baseFeePerGas: blk.header.baseFeePerGas.get(0.u256),
    blockHash    : blk.header.computeRlpHash,
    transactions : w3Txs blk.txs,
    withdrawals  : w3Withdrawals blk.withdrawals,
    blobGasUsed  : w3Qty blk.header.blobGasUsed,
    excessBlobGas: w3Qty blk.header.excessBlobGas,
    blockAccessList: w3BlockAccessList bal,
    slotNumber   : w3Qty blk.header.slotNumber,
  )

func blockHeader(p: ExecutionPayload,
                 transactionsRoot: Hash32,
                 parentBeaconBlockRoot: Opt[Hash32],
                 requestsHash: Opt[Hash32]):
                   Header =
  Header(
    parentHash     : p.parentHash,
    ommersHash     : EMPTY_UNCLE_HASH,
    coinbase       : p.feeRecipient,
    stateRoot      : p.stateRoot,
    transactionsRoot: transactionsRoot,
    receiptsRoot   : p.receiptsRoot,
    logsBloom      : p.logsBloom,
    difficulty     : 0.u256,
    number         : distinctBase(p.blockNumber),
    gasLimit       : distinctBase(p.gasLimit),
    gasUsed        : distinctBase(p.gasUsed),
    timestamp      : ethTime p.timestamp,
    extraData      : ethBlob p.extraData,
    mixHash        : p.prevRandao,
    nonce          : default(Bytes8),
    baseFeePerGas  : Opt.some(p.baseFeePerGas),
    withdrawalsRoot: wdRoot p.withdrawals,
    blobGasUsed    : u64(p.blobGasUsed),
    excessBlobGas  : u64(p.excessBlobGas),
    parentBeaconBlockRoot: parentBeaconBlockRoot,
    requestsHash   : requestsHash,
    blockAccessListHash: balHash p.blockAccessList,
    slotNumber     : u64(p.slotNumber),
  )

template blockAccessList*(
  p: ExecutionPayload
): Opt[BlockAccessListRef] =
  ethBlockAccessList p.blockAccessList

func ethBlock*(
  p: ExecutionPayload,
  parentBeaconBlockRoot: Opt[Hash32],
  requestsHash: Opt[Hash32]
): Block {.gcsafe, raises: [RlpError].} =
  var blk = Block(
    uncles      : @[],
    transactions: ethTxs p.transactions,
    withdrawals : ethWithdrawals p.withdrawals,
  )
  # EIP-8141: the transactions trie holds a hash tree root for a frame
  # transaction, in place of its encoding.
  blk.header = blockHeader(p, calcTxRoot(p.transactions, blk.transactions),
    parentBeaconBlockRoot, requestsHash)
  blk

func blockHeader*(p: ExecutionPayload,
                  parentBeaconBlockRoot: Opt[Hash32],
                  requestsHash: Opt[Hash32]):
                    Header {.raises: [RlpError].} =
  ## Decodes the transactions of `p`, see `ethBlock`.
  blockHeader(p, calcTxRoot(p.transactions, ethTxs p.transactions),
    parentBeaconBlockRoot, requestsHash)
