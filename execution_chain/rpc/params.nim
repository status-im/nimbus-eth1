# Nimbus
# Copyright (c) 2026-2027 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  results,
  chronicles,
  eth/common/[addresses, headers],
  web3/eth_api_types,
  web3/transactions_conv,
  ../transaction,
  ../transaction/call_common,
  ../common/evmforks,
  ../evm/types,
  ../constants

const
  ZeroAddr = ZERO_ADDRESS

func sender*(args: TransactionArgs): Address =
  args.source.get(ZeroAddr)

func checkChainId*(args: TransactionArgs, chainId: ChainId): Result[void, string] =
  ## Refuses a call or transaction for another chain. `toTransaction` can't do
  ## this: the verified proxy runs OP calls with the chain config of the L1.
  let requestedChainId = args.chainId.get(chainId)
  if requestedChainId != chainId:
    return err("chainId does not match node's (have=" & $requestedChainId &
      ", want=" & $chainId & ")")
  ok()

func checkTypedTx*(args: TransactionArgs): Result[void, string] =
  ## Blob and set code transactions can't create a contract, and need at least
  ## one blob hash or authorization (EIP-4844, EIP-7702).
  if args.blobVersionedHashes.isSome and args.blobVersionedHashes.get.len == 0:
    return err("blob transaction missing blob hashes")

  case args.txType
  of TxEip4844:
    if args.to.isNone:
      return err("blob transaction without a to address")
  of TxEip7702:
    if args.to.isNone:
      return err("set code transaction without a to address")
    if args.authorizationList.get.len == 0:
      return err("set code transaction missing authorizations")
  else:
    discard
  ok()

proc toTransaction*(vmState: BaseVMState,
                    args: TransactionArgs,
                    globalGasCap: GasInt): Result[Transaction, string] =
  if args.accessList.isSome and vmState.fork < FkBerlin:
    return err("accessList field before Berlin")

  if (args.maxFeePerGas.isSome or args.maxPriorityFeePerGas.isSome) and vmState.fork < FkLondon:
    return err("maxFeePerGas or maxPriorityFeePerGas field before London")

  if args.blobVersionedHashes.isSome and vmState.fork < FkCancun:
    return err("blobVersionedHashes field before Cancun")

  if args.authorizationList.isSome and vmState.fork < FkPrague:
    return err("authorizationList field before Prague")

  if (args.frames.isSome) and vmState.fork < FkBogota2:
    return err("frames field before Bogota2")

  # Reject invalid combinations of pre- and post-1559 fee styles
  if args.gasPrice.isSome and
    (args.maxFeePerGas.isSome or args.maxPriorityFeePerGas.isSome):
    return err("Invalid combinations of pre and post 1559 fee styles")

  if args.maxFeePerBlobGas.isSome and
      (args.blobVersionedHashes.isNone or args.blobVersionedHashes.get.len == 0):
    return err("maxFeePerBlobGas specified without blobVersionedHashes")

  ? args.checkTypedTx()

  # A frame transaction's max fee is a total budget, not a per gas cap
  let
    isFrameTx = args.frames.isSome
    baseFee = vmState.blockCtx.baseFeePerGas
    feeCap =
      if isFrameTx: 0.u256
      else: args.gasPrice.get(args.maxFeePerGas.get(0.u256))
    tipCap =
      if isFrameTx: 0.u256
      else: args.gasPrice.get(args.maxPriorityFeePerGas.get(0.u256))
  if not feeCap.isZero or not tipCap.isZero:
    if tipCap > feeCap:
      return err("max priority fee per gas higher than max fee per gas")
    if feeCap < baseFee.u256:
      return err("max fee per gas less than block base fee")

  # Set default gas & gas price if none were set
  var gasLimit = globalGasCap
  if gasLimit == 0:
    gasLimit = high(uint64) div 2

  if args.gas.isSome:
    gasLimit = GasInt args.gas.get()

  if globalGasCap != 0 and globalGasCap < gasLimit:
    warn "Caller gas above allowance, capping",
      requested = gasLimit,
      cap = globalGasCap
    gasLimit = globalGasCap

  # The fee cap is a full UInt256: reject a gas cost that would wrap, as no
  # balance can cover it
  if not feeCap.isZero and gasLimit.u256 > high(UInt256) div feeCap:
    return err("insufficient funds for gas * price: required balance exceeds 256 bits")

  for frame in args.frames.get(@[]):
    # TODO: drop this check once nim-web3 decodes mode and flags as uint8.
    if frame.mode.uint64 > high(uint8) or frame.flags.uint64 > high(uint8):
      return err("frame mode or flags out of range")

  var tx = to(args, Transaction)
  tx.gasLimit = gasLimit

  ok(tx)

{.pop.}
