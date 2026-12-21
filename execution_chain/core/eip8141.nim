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
  ../evm/[evm_errors, protocol_verifiers, state],
  ../evm/interpreter/gas_costs,
  ../common/hardforks,
  ../constants,
  ../compile_info,
  ../transaction/call_types,
  ./[eip8141_hash, tx_hash]

export eip8141_hash, tx_hash

from ./eip8037 import CREATE_ACCOUNT_STATE_GAS

static:
  doAssert constants.PROOF_MODE == transactions_rlp.EIP8141_PROOF_MODE
  doAssert constants.MAX_FRAMES == transactions_rlp.EIP8141_MAX_FRAMES

func allZero(bytes: openArray[byte]): bool =
  for x in bytes:
    if x != 0.byte:
      return false
  true

func mulCapped*(a, b, cap: UInt256): UInt256 =
  ## `min(a * b, cap)`, without the product wrapping at 2^256.
  if b.isZero or a <= cap div b: a * b else: cap

func claimLength*(data: openArray[byte]): Opt[int] =
  ## Return the length of the claim leading a `PROOF` frame's `data`,
  ## which holds the claim followed by the proof.
  ##
  ## A claim is `k || m || key || msg`: one byte `k` giving the length of
  ## `key`, one byte `m` giving the length of `msg`, then the two fields.
  ## Both lengths lie between `MIN_CLAIM_FIELD_LENGTH` and
  ## `MAX_CLAIM_FIELD_LENGTH`, and the two length bytes keep
  ## different splits of the same bytes apart. The key cannot be all zero
  ## bytes. A frame whose data holds no such claim is invalid.
  if data.len < CLAIM_LENGTHS_SIZE:
    return Opt.none(int)
  let
    k = data[0].int
    m = data[1].int
  if k notin MIN_CLAIM_FIELD_LENGTH .. MAX_CLAIM_FIELD_LENGTH or
     m notin MIN_CLAIM_FIELD_LENGTH .. MAX_CLAIM_FIELD_LENGTH:
    return Opt.none(int)
  let
    keyEnd = CLAIM_LENGTHS_SIZE + k
    msgEnd = keyEnd + m
  if data.len < msgEnd or allZero(data.toOpenArray(CLAIM_LENGTHS_SIZE, keyEnd - 1)):
    return Opt.none(int)
  Opt.some(msgEnd)

func encodeClaim*(key, msg: openArray[byte]): seq[byte] =
  ## Encode the claim of `key` and `msg`, each preceded in turn by its
  ## length (see `claim_length`).
  doAssert key.len in MIN_CLAIM_FIELD_LENGTH .. MAX_CLAIM_FIELD_LENGTH
  doAssert msg.len in MIN_CLAIM_FIELD_LENGTH .. MAX_CLAIM_FIELD_LENGTH
  var claim = newSeqUninit[byte](CLAIM_LENGTHS_SIZE + key.len + msg.len)
  claim[0] = byte(key.len)
  claim[1] = byte(msg.len)
  assign(claim.toOpenArray(CLAIM_LENGTHS_SIZE, CLAIM_LENGTHS_SIZE + key.len - 1), key)
  assign(claim.toOpenArray(CLAIM_LENGTHS_SIZE + key.len, claim.high), msg)
  claim

func standsForSignatureHash(claim: openArray[byte]): bool =
  # "A `msg` of exactly 32 or 40 zero bytes stands for the signature hash of
  # the same length."
  let
    start = CLAIM_LENGTHS_SIZE + claim[0].int
    m = claim[1].int
  (m == 32 or m == 40) and allZero(claim.toOpenArray(start, start + m - 1))

func resolveClaim*(data: openArray[byte], signatureHash: SignatureHash40): seq[byte] =
  ## Return the claim leading a `PROOF` frame's `data`, with the
  ## signature hash in place of a zero `msg` of a signature hash's length.
  ##
  ## A `msg` of exactly 32 or 40 zero bytes stands for the signature hash
  ## of the same length: that many leading bytes of the 40-byte hash (see
  ## `compute_frame_signature_hash_40`). Every other `msg` is
  ## literal, including an all-zero `msg` of another length. Both length
  ## bytes stay in the claim, which is what the verifier receives and what
  ## `HASCLAIM` compares.
  let
    start = CLAIM_LENGTHS_SIZE + data[0].int
    m = data[1].int
  var claim: seq[byte]
  assign(claim, data.toOpenArray(0, start + m - 1))
  if standsForSignatureHash(data):
    assign(claim.toOpenArray(start, start + m - 1),
      signatureHash.toOpenArray(0, m - 1))
  claim

func resolvedClaimsEqual(a, b: openArray[byte], signatureHash: SignatureHash40): bool =
  # Whether `resolve_claim(a, sig_hash_40) == resolve_claim(b, sig_hash_40)`
  # for two valid claims of the same length.
  let start = CLAIM_LENGTHS_SIZE + a[0].int
  for i in 0 ..< start:
    if a[i] != b[i]:
      return false
  let
    m = a[1].int
    aResolves = standsForSignatureHash(a)
    bResolves = standsForSignatureHash(b)
  for i in 0 ..< m:
    let
      x = if aResolves: signatureHash[i] else: a[start + i]
      y = if bResolves: signatureHash[i] else: b[start + i]
    if x != y:
      return false
  true

func resolveFrameTarget*(tx: Transaction, frame: TransactionFrame): Address =
  if frame.target.isNone:
    return tx.sender
  frame.target.value

func validateProofFrame(tx: Transaction, frame: TransactionFrame, index: int): Result[void, string] =
  ## Check the static constraints of the `PROOF` frame at `index`.
  ##
  ## Proof frames lead the frame list, so every claim is verified before
  ## any other frame executes. A proof frame sets no flags, its state gas
  ## budget is zero, and its data starts with a claim (see
  ## `claim_length`).
  if index > 0 and tx.frames[index - 1].mode != PROOF_MODE:
    return err("proof frames must lead the frame list")
  if frame.flags != 0:
    return err("invalid flags for a proof frame")
  if frame.stateGasLimit != 0.GasInt:
    return err("proof frame with state gas")
  if claimLength(frame.data).isNone:
    return err("proof frame data must start with a valid claim")
  ok()

func validateTxEip8141*(
    tx: Transaction, fork: HardFork, sender: Address): Result[IntrinsicGas, string] =
  # Both fee fields fit 128 bits, so that no fee product exceeds 256 bits.
  if tx.maxFeePerGas > high(UInt128).stuint(256):
    return err("invalid tx: max fee exceeds 128 bits, got: " & $tx.maxFeePerGas)
  if tx.maxPriorityFeePerGas > high(UInt128).stuint(256):
    return err("invalid tx: max priority fee per gas exceeds 128 bits, got: " &
      $tx.maxPriorityFeePerGas)

  if tx.versionedHashes.len > MAX_BLOBS_PER_TX.int:
    return err("invalid tx: exceeds MAX_BLOBS_PER_TX, got: " &
      $tx.versionedHashes.len)

  for h in tx.versionedHashes:
    if h.data[0] != VERSIONED_HASH_VERSION_KZG:
      return err("invalid tx: invalid blob versioned hash")

  if tx.frames.len == 0 or tx.frames.len > MAX_FRAMES:
    return err("invalid tx: num of frames must in the range of 1.." & $MAX_FRAMES)

  var
    totalFrameStateGas = 0.GasInt
    totalFrameExecutionGas = 0.GasInt
    hasExpiryVerifierFrame = false

  for i, frame in tx.frames:
    if frame.mode > 3:
      return err("invalid tx: frame mode exceeds 3, got: " & $frame.mode)

    if frame.flags >= 8:
      return err("invalid tx: frame flags exceeds 8, got: " & $frame.flags)

    # `len(frame.target) == 20`: a target of another length than 0 or 20
    # does not decode.
    # TODO: drop this once `TransactionFrame.target` is an `Address` in nim-eth.
    if frame.target.isNone:
      return err("invalid tx: frame has no target")

    if frame.mode != SENDER_MODE and frame.value.isZero.not:
      return err("invalid tx: only sender frame can have non zero value, got: " & $frame.value)

    if GasInt.high - totalFrameExecutionGas < frame.gasLimit:
      return err("invalid tx: total frame execution gas overflows")
    totalFrameExecutionGas += frame.gasLimit

    if GasInt.high - totalFrameStateGas < frame.stateGasLimit:
      return err("invalid tx: total frame state gas overflows")
    totalFrameStateGas += frame.stateGasLimit

    if frame.mode == PROOF_MODE:
      ? validateProofFrame(tx, frame, i)

    # Approval of execution is allowed only when target equals tx.sender.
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

  let intrinsic = tx.intrinsicGas(fork, sender)

  # The sum below must not wrap
  if high(GasInt) - intrinsic.execution < totalFrameExecutionGas:
    return err("invalid tx: Derived execution gas limit exceeds TX_MAX_GAS_LIMIT")

  # The EIP-7825 transaction cap bounds the execution dimension: the intrinsic
  # gas and the frames' execution gas, or the calldata floor if it is larger.
  let maxExecutionGas = max(
    intrinsic.execution + totalFrameExecutionGas,
    intrinsic.floorDataGas)

  if maxExecutionGas > TX_MAX_GAS_LIMIT:
    return err("invalid tx: Derived execution gas limit exceeds TX_MAX_GAS_LIMIT")

  # The frames' state gas is added to that, and the total must fit the
  # transaction cap of EIP-8037. `prepareFrameProcessing` relies on it for its
  # gas sums not to wrap.
  if totalFrameStateGas > TX_MAX_TOTAL_GAS_LIMIT - maxExecutionGas:
    return err("invalid tx: Derived gas limit exceeds TX_MAX_TOTAL_GAS_LIMIT")

  ok(intrinsic)

func verifierInput*(data: openArray[byte], signatureHash: SignatureHash40): seq[byte] =
  ## The input of the verifier of a proof frame with `data`: the claim, as
  ## `resolveClaim` returns it with both length bytes, followed by the proof.
  result = resolveClaim(data, signatureHash)
  result.add data.toOpenArray(result.len, data.high)

proc protocolProofsHold*(tx: Transaction): bool =
  ## Whether every proof frame targets a protocol verifier that accepts its
  ## proof within the frame's gas, as executing the transaction checks it.
  ## That depends on nothing but the transaction, which must have passed
  ## `validateTxEip8141`.
  let signatureHash = computeFrameSignatureHash40(tx)
  for frame in tx.frames:
    if frame.mode != PROOF_MODE:
      continue
    let verifier = getProtocolVerifier(resolveFrameTarget(tx, frame)).valueOr:
      return false
    if frame.gasLimit < WARM_ACCESS + verifier.gasCost or
        not verifier.verify(verifierInput(frame.data, signatureHash)):
      return false
  true

func hasPublicMempoolShape*(tx: Transaction): bool =
  ## Whether the frames are ones the public mempool admits. The validation
  ## prefix must consist of proof frames that target protocol verifiers, then
  ## optionally the expiry verifier frame, then a `VERIFY` frame in which the
  ## sender may approve both execution and payment. No `VERIFY` frame may
  ## follow, and any other frame may.
  var i = 0
  while i < tx.frames.len and tx.frames[i].mode == PROOF_MODE and
      resolveFrameTarget(tx, tx.frames[i]) in PROTOCOL_VERIFIERS:
    inc i
  if i < tx.frames.len and tx.frames[i].mode == VERIFY_MODE and
      tx.frames[i].target == Opt.some(EXPIRY_VERIFIER_ADDRESS):
    inc i
  if i >= tx.frames.len or tx.frames[i].mode != VERIFY_MODE or
      tx.frames[i].flags != APPROVE_SCOPE_MASK or
      resolveFrameTarget(tx, tx.frames[i]) != tx.sender:
    return false
  for j in i + 1 ..< tx.frames.len:
    if tx.frames[j].mode == VERIFY_MODE:
      return false
  true

func exceedsVerifyGas*(tx: Transaction): bool =
  var used = 0.GasInt
  for frame in tx.frames:
    if frame.gasLimit > MAX_VERIFY_GAS - used:
      return true
    used += frame.gasLimit
    if frame.mode == VERIFY_MODE and (frame.flags and APPROVE_PAYMENT_FLAG) != 0:
      return false

  false

func provesClaim*(tx: Transaction,
                  signatureHash: SignatureHash40,
                  verifier: Bytes32,
                  claim: openArray[byte]): bool =
  ## Check whether some `PROOF` frame of the transaction proves
  ## `claim` under `verifier`.
  ##
  ## `verifier` is compared as a whole word with a proof frame's resolved
  ## target, left-padded, and `claim`, resolved as by `resolve_claim`, byte
  ## for byte with the claim that `resolve_claim` returns for it, both
  ## length bytes included. A zero 32- or 40-byte message in `claim` thus
  ## stands for the signature hash, as in a proof frame. The result depends
  ## on the set of claims the proof frames prove, not on their order, on
  ## how many prove the same claim, or on their proofs.
  ##
  ## A transaction is valid only if every claim holds, and the proof frames
  ## run before any other frame, so code testing for a claim can treat it
  ## as verified.
  for frame in tx.frames:
    if frame.mode != PROOF_MODE:
      continue
    if resolveFrameTarget(tx, frame).to(Bytes32) == verifier and
       claimEnd(frame.data) == claim.len and
       resolvedClaimsEqual(frame.data, claim, signatureHash):
      return true
  false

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

    # The sender's nonce has no room for the increment: earlier frames can
    # bring it to its maximum by creating contracts from the sender.
    if ledger.getNonce(tx.sender) == high(AccountNonce):
      return err(opErr(NonceOverflow))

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
