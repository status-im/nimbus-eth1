# Nimbus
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
  chronicles,
  eth/common/[addresses, headers],
  web3/eth_api_types,
  ../transaction,
  ../transaction/call_common,
  ../common/evmforks,
  ../evm/types,
  ../constants,
  ../beacon/web3_eth_conv

const
  ZeroAddr = ZERO_ADDRESS

func sender*(args: TransactionArgs): Address =
  args.source.get(ZeroAddr)

func txType(n: TransactionArgs): TxType =
  if n.frames.isSome:
    return TxEip8141
  if n.authorizationList.isSome:
    return TxEip7702
  if n.blobVersionedHashes.isSome:
    return TxEip4844
  if n.maxFeePerGas.isSome or n.maxPriorityFeePerGas.isSome:
    return TxEip1559
  if n.accessList.isSome:
    return TxEip2930
  TxLegacy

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

  if (args.frames.isSome) and vmState.fork < FkBogota:
    return err("frames field before Bogota")

  # Reject invalid combinations of pre- and post-1559 fee styles
  if args.gasPrice.isSome and
    (args.maxFeePerGas.isSome or args.maxPriorityFeePerGas.isSome):
    return err("Invalid combinations of pre and post 1559 fee styles")

  if args.maxFeePerBlobGas.isSome and
      (args.blobVersionedHashes.isNone or args.blobVersionedHashes.get.len == 0):
    return err("maxFeePerBlobGas specified without blobVersionedHashes")
  if args.blobVersionedHashes.isSome and args.blobVersionedHashes.get.len == 0:
    return err("blob transaction missing blob hashes")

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

  var frames: seq[TransactionFrame]
  for frame in args.frames.get(@[]):
    # TODO: drop this check once nim-web3 decodes mode and flags as uint8.
    if frame.mode.uint64 > high(uint8) or frame.flags.uint64 > high(uint8):
      return err("frame mode or flags out of range")
    frames.add frame.ethFrame

  template versionedHashes(args: TransactionArgs): seq[VersionedHash] =
    if args.blobVersionedHashes.isSome:
      args.blobVersionedHashes.get
    else:
      @[]

  ok(Transaction(
    txType:               txType(args),
    chainId:              args.chainId.get(0.u256),
    nonce:                args.nonce.get(0.Quantity).AccountNonce,
    gasPrice:             args.gasPrice.get(0.u256),
    maxPriorityFeePerGas: args.maxPriorityFeePerGas.get(0.u256),
    maxFeePerGas:
      if isFrameTx: args.maxFee.get(0.u256)
      else: args.maxFeePerGas.get(0.u256),
    gasLimit:             gasLimit,
    to:                   args.to,
    value:                args.value.get(0.u256),
    payload:              args.payload(),
    accessList:           args.accessList.get(@[]),
    maxFeePerBlobGas:     args.maxFeePerBlobGas.get(0.u256),
    versionedHashes:      args.versionedHashes,
    authorizationList:    args.authorizationList.get(@[]),
    sender:               args.sender,
    frames:               frames,
    nonceKeys:            args.nonceKeys.get(@[]),
  ))

{.pop.}
