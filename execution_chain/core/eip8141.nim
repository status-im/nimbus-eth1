# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms

{.push raises: [].}

import
  results,
  stew/assign2,
  eth/common/keys,
  eth/common/hashes,
  eth/common/transactions_rlp,
  ../evm/[evm_errors, state],
  ../constants,
  ../compile_info,
  ../transaction/call_types

from ./eip8037 import CREATE_ACCOUNT_STATE_GAS

func zeroMsg(msg: openArray[byte]): bool =
  for x in msg:
    if x != 0.byte:
      return false
  true

type
  ResolvedClaim* = object
    key*: Bytes32
    msg*: Bytes32
    proof*: seq[byte]

func resolveClaim*(frame: TransactionFrame, signatureHash: Hash32): ResolvedClaim =
  # Split a [`PROOF`][p] frame's data into its `key`, `msg` and proof,
  # substituting the canonical signature hash for a zero `msg`.
  if zeroMsg(frame.data.toOpenArray(32, PROOF_CLAIM_LENGTH-1)):
    ResolvedClaim(
      key: Bytes32.copyFrom(frame.data.toOpenArray(0, 31)),
      msg: Bytes32.copyFrom(signatureHash.data),
      proof: @(frame.data.toOpenArray(PROOF_CLAIM_LENGTH, frame.data.len-1)),
    )
  else:
    ResolvedClaim(
      key: Bytes32.copyFrom(frame.data.toOpenArray(0, 31)),
      msg: Bytes32.copyFrom(frame.data.toOpenArray(32, PROOF_CLAIM_LENGTH-1)),
      proof: @(frame.data.toOpenArray(PROOF_CLAIM_LENGTH, frame.data.len-1)),
    )

func resolveClaimBytes*(frame: TransactionFrame, signatureHash: Hash32): seq[byte] =
  if zeroMsg(frame.data.toOpenArray(32, PROOF_CLAIM_LENGTH-1)):
    result = newSeq[byte](frame.data.len)
    assign(result.toOpenArray(0, 31), frame.data.toOpenArray(0, 31))
    assign(result.toOpenArray(32, PROOF_CLAIM_LENGTH-1), signatureHash.data)
    assign(result.toOpenArray(PROOF_CLAIM_LENGTH, result.len-1),
      frame.data.toOpenArray(PROOF_CLAIM_LENGTH, frame.data.len-1))
  else:
    assign(result, frame.data)

func validateProofFrame(tx: Transaction, frame: TransactionFrame, index: int): Result[void, string] =
  if index > 0 and tx.frames[index - 1].mode != PROOF_MODE:
    return err("proof frames must lead the frame list")
  if frame.flags != 0:
    return err("invalid flags for a proof frame")
  if frame.stateGasLimit != 0.GasInt:
    return err("proof frame with state gas")
  if frame.data.len < PROOF_CLAIM_LENGTH:
    return err("proof frame data must hold a claim")
  if zeroMsg(frame.data.toOpenArray(0, 31)):
    return err("proof frame key cannot be zero")
  ok()

func validateTxEip8141*(tx: Transaction, intrinsic: IntrinsicGas): Result[void, string] =
  if tx.versionedHashes.len > MAX_BLOBS_PER_TX.int:
    return err("invalid tx: exceeds MAX_BLOBS_PER_TX, got: " &
      $tx.versionedHashes.len)

  for h in tx.versionedHashes:
    if h.data[0] != VERSIONED_HASH_VERSION_KZG:
      return err("invalid tx: invalid blob versioned hash")

  if tx.frames.len == 0 or tx.frames.len > MAX_FRAMES:
    return err("invalid tx: num of frames must in the range of 1.." & $MAX_FRAMES)

  var
    totalFrameGas = 0.u256
    totalFrameExecutionGas = 0.GasInt
    hasExpiryVerifierFrame = false

  for i, frame in tx.frames:
    if frame.mode > 3:
      return err("invalid tx: frame mode exceeds 3, got: " & $frame.mode)

    if frame.flags >= 8:
      return err("invalid tx: frame flags exceeds 8, got: " & $frame.flags)

    if frame.mode != SENDER_MODE and frame.value.isZero.not:
      return err("invalid tx: only sender frame can have non zero value, got: " & $frame.value)

    totalFrameExecutionGas += frame.gasLimit
    totalFrameGas += frame.gasLimit.u256 + frame.stateGasLimit.u256
    if totalFrameGas > uint64.high.u256:
      return err("invalid tx: total frame gas overflows")

    if frame.mode == PROOF_MODE:
      ? validateProofFrame(tx, frame, i)

    # Approval of execution is allowed only when target equals to None or tx.sender.
    if (frame.flags and APPROVE_EXECUTION_FLAG) != 0:
      if frame.target.isSome and frame.target.value != tx.sender:
        return err("invalid tx: frame target not equal to sender for execution approval")

    # Atomic batch flag is only valid on non-VERIFY frames and requires
    # a subsequent non-VERIFY frame to batch with.
    if (frame.flags and ATOMIC_BATCH_FLAG) != 0:
      if frame.mode == VERIFY_MODE:
        return err("invalid tx: atomic batch frame cannot have VERIFY mode")

      # must not be last frame
      if i + 1 == tx.frames.len:
        return err("invalid tx: atomic batch frame must not be last frame")

      # batches never contain VERIFY frames
      if tx.frames[i + 1].mode == VERIFY_MODE:
        return err("invalid tx: atomic batch frame must never contain VERIFY frames")

    # Approval scope is disallowed on every frame of an atomic
    # batch, including its terminating frame. A frame belongs to a
    # batch when it or its predecessor carries the flag. Keeping the
    # approval context constant across a batch means unrolling one
    # can never withdraw an execution approval that later SENDER
    # frames rely on, and whether the transaction sets a payer never
    # depends on a batch outcome.
    if ((frame.flags and ATOMIC_BATCH_FLAG) != 0) or
       (i > 0 and ((tx.frames[i - 1].flags and ATOMIC_BATCH_FLAG) != 0)):
      if (frame.flags and APPROVE_SCOPE_MASK) != 0:
        return err("invalid tx: atomic batch frames cannot carry approval scope")

    if frame.mode == VERIFY_MODE and frame.target.get(zeroAddress) == EXPIRY_VERIFIER_ADDRESS:
      if hasExpiryVerifierFrame:
        return err("invalid tx: multiple expiry verifier frames")
      hasExpiryVerifierFrame = true
      if frame.flags != 0:
        return err("invalid tx: expiry verifier frame with flags")
      if frame.value.isZero.not:
        return err("invalid tx: expiry verifier frame with value")
      if frame.stateGasLimit != 0:
        return err("invalid tx: expiry verifier frame with state gas")
      if frame.data.len != EXPIRY_DATA_LENGTH:
        return err("invalid tx: expiry verifier frame data must be an expiry timestamp")

  # Intrinsic and execution gas must fit the EIP-7825 transaction cap.
  let
    executionGasCapUsage = max(
      intrinsic.execution + totalFrameExecutionGas,
      intrinsic.floorDataGas)

  if executionGasCapUsage > TX_MAX_GAS_LIMIT:
    return err("invalid tx: Derived execution gas limit exceeds TX_MAX_GAS_LIMIT")

  ok()

func exceedsVerifyGas*(tx: Transaction): bool =
  var used = 0.GasInt
  for frame in tx.frames:
    if frame.gasLimit > MAX_VERIFY_GAS - used:
      return true
    used += frame.gasLimit
    if frame.mode == VERIFY_MODE and (frame.flags and APPROVE_PAYMENT_FLAG) != 0:
      return false

  false

func resolveFrameTarget*(tx: Transaction, frame: TransactionFrame): Address =
  if frame.target.isNone:
    return tx.sender
  frame.target.value

func provesClaim*(tx: Transaction,
                  signatureHash: Hash32,
                  verifier: Bytes32,
                  key: Bytes32,
                  msg: Bytes32): bool =
  for frame in tx.frames:
    if frame.mode != PROOF_MODE:
      continue
    let
      frameVerifier = resolveFrameTarget(tx, frame).to(Bytes32)
      claim = resolveClaim(frame, signatureHash)
    if verifier == frameVerifier and
       key == claim.key and
       msg == claim.msg:
      return true
  false

proc appendFrame(w: var RlpWriter, frame: TransactionFrame) =
  w.startList(6)
  w.append(frame.mode)
  w.append(frame.flags)
  w.append(frame.target)
  block:
    w.startList(2)
    w.append(frame.gasLimit)
    w.append(frame.stateGasLimit)
  w.append(frame.value)
  if frame.mode == PROOF_MODE:
    w.startList(2)
    w.append(frame.data.toOpenArray(0, PROOF_CLAIM_LENGTH-1))
    w.append(uint64(frame.data.len - PROOF_CLAIM_LENGTH))
  else:
    w.append(frame.data)

proc appendFrames(w: var RlpWriter, frames: openArray[TransactionFrame]) =
  w.startList(frames.len)
  for frame in frames:
    w.appendFrame(frame)

proc encodeFrameTransaction(w: var RlpWriter, tx: Transaction) =
  w.appendDetached(uint8(TxEip8141))
  w.startList(7)
  w.append(tx.chainId)
  w.append(tx.nonceKeys)
  w.append(tx.nonceSeq)
  w.append(tx.sender)
  w.appendFrames(tx.frames)
  block:
    w.startList(2)
    w.append(tx.maxFeePerGas)
    w.append(tx.maxPriorityFeePerGas)
  w.append(tx.versionedHashes)

proc computeFrameSignatureHash*(tx: Transaction): Hash32 =
  var tracker: DynamicRlpLengthTracker
  tracker.initLengthTracker()
  tracker.encodeFrameTransaction(tx)
  var writer = initHashWriter(tracker)
  writer.encodeFrameTransaction(tx)
  writer.finish

type
  HashHolder = object
    signatureHash: Hash32
    witnessHash: Hash32

proc append*(w: var RlpWriter, h: HashHolder) =
  w.appendDetached(uint8(TxEip8141))
  w.startList(2)
  w.append(h.signatureHash)
  w.append(h.witnessHash)

proc computeFrameTransactionHash*(tx: Transaction): Hash32 =
  proc computeWitnessHash(tx: Transaction): Hash32 =
    withKeccak256:
      for frame in tx.frames:
        if frame.mode == PROOF_MODE:
          let hash = keccak256(frame.data.toOpenArray(PROOF_CLAIM_LENGTH, frame.data.len-1))
          h.update(hash.data)
  let
    h = HashHolder(
      signatureHash: computeFrameSignatureHash(tx),
      witnessHash: computeWitnessHash(tx),
    )
  computeRlpHash(h)

proc attemptApproval*(vmState: BaseVMState,
                     frame: TransactionFrame,
                     scope: uint,
                     resolvedTarget: addresses.Address): EvmResult[bool] =
  let
    tx = vmState.getTransaction()
    allowedScope = frame.flags.uint and APPROVE_SCOPE_MASK

  # An empty scope, or one beyond the frame's allowed flags.
  if (scope == 0) or ((scope and not allowedScope) != 0):
    return ok(false)

  let
    approvesExecution = (scope and APPROVE_EXECUTION_FLAG) != 0
    approvesPayment = (scope and APPROVE_PAYMENT_FLAG) != 0
    ledger = vmState.ledger

  if approvesExecution:
    # Execution is already approved.
    if vmState.senderApproved:
      return ok(false)
    # Only the sender may approve execution on its own behalf.
    if resolvedTarget != tx.sender:
      return ok(false)

  if approvesPayment:
    # Payment is already approved.
    if vmState.payer.isSome:
      return ok(false)
    # Payment approval requires execution approval first.
    if not (vmState.senderApproved or approvesExecution):
      return ok(false)

    if vmState.balTrackerEnabled:
      vmState.balTracker.trackAddressAccess(resolvedTarget)
    let
      payerBalance = ledger.getBalance(resolvedTarget)
    # The payer cannot cover the transaction's maximum cost.
    if payerBalance < vmState.getMaxCost():
      return ok(false)

  if approvesExecution:
    vmState.senderApproved(true)

  if approvesPayment:
    if ledger.isAccountEmpty(tx.sender):
      ? vmState.chargeFrameStateGas(CREATE_ACCOUNT_STATE_GAS, "attemptApproval")

    if vmState.balTrackerEnabled:
      vmState.balTracker.trackIncNonceChange(tx.sender)
    ledger.incNonce(tx.sender)

    let maxCost = vmState.getMaxCost()
    if vmState.balTrackerEnabled:
      vmState.balTracker.trackSubBalanceChange(resolvedTarget, maxCost)
    ledger.subBalance(resolvedTarget, maxCost)

    vmState.payer(resolvedTarget)

  ok(true)
