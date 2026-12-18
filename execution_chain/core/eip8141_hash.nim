# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms

## EIP-8141 signature hash and transaction hash.

{.push raises: [].}

import
  eth/common/[hashes, transactions_rlp],
  eth/rlp/[hash_writer, length_writer, two_pass_writer, writer],
  nimcrypto/keccak as nckeccak,
  ../constants

export hashes

type
  SignatureHash40* = array[40, byte]

func claimEnd*(data: openArray[byte]): int =
  ## The end of the claim `k || m || key || msg` that leads a proof frame's
  ## data, as `claim_length(data)` but clamped to `data`: a transaction is
  ## hashed before it is validated, so its claims may be malformed.
  if data.len < CLAIM_LENGTHS_SIZE:
    return data.len
  min(data.len, CLAIM_LENGTHS_SIZE + data[0].int + data[1].int)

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
    # [claim, len(proof)]
    let claimLength = claimEnd(frame.data)
    w.startList(2)
    w.append(frame.data.toOpenArray(0, claimLength-1))
    w.append(uint64(frame.data.len - claimLength))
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

proc computeFrameSignatureHash40*(tx: Transaction): SignatureHash40 =
  ## shake256(0x06 || rlp(elided_tx), 40)
  var tracker: DynamicRlpLengthTracker[RlpTwoPassWriter]
  tracker.initLengthTracker()
  tracker.encodeFrameTransaction(tx)
  var writer = initTwoPassWriter(tracker)
  writer.encodeFrameTransaction(tx)
  # TODO: nim-eth's keccak has no SHAKE256, so nimcrypto's is used here. Add
  # a one-shot `shake256Xkcp(input, output)` next to `keccak256Xkcp` in
  # nim-eth's `keccak_xkcp.nim`, with the 0x1F padding and a squeeze of
  # `output.len` bytes, and use it instead, so that all hashing goes through
  # the same `keccakF`.
  var ctx: nckeccak.shake256
  ctx.init()
  ctx.update(writer.finish)
  ctx.xof()
  var sigHash: SignatureHash40
  discard ctx.output(sigHash)
  sigHash

func signatureHash32*(sigHash: SignatureHash40): Hash32 =
  ## The canonical 32-byte signature hash, the first 32 bytes of the 40-byte
  ## signature hash.
  Hash32.copyFrom(sigHash.toOpenArray(0, 31))

proc computeFrameSignatureHash*(tx: Transaction): Hash32 =
  computeFrameSignatureHash40(tx).signatureHash32

type
  HashHolder = object
    signatureHash: Hash32
    witnessHash: Hash32

proc append(w: var RlpWriter, h: HashHolder) =
  w.appendDetached(uint8(TxEip8141))
  w.startList(2)
  w.append(h.signatureHash)
  w.append(h.witnessHash)

proc computeFrameTransactionHash*(tx: Transaction): Hash32 =
  ## keccak(0x06 || rlp([compute_sig_hash(tx), witness_hash])), where the
  ## witness hash binds the proofs that the signature hash elides.
  let witnessHash = withKeccak256:
    for frame in tx.frames:
      if frame.mode == PROOF_MODE:
        let proofStart = claimEnd(frame.data)
        h.update(keccak256(frame.data.toOpenArray(proofStart, frame.data.len-1)).data)
  computeRlpHash(HashHolder(
    signatureHash: computeFrameSignatureHash(tx),
    witnessHash: witnessHash,
  ))
