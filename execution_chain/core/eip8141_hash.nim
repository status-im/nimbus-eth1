# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms

## EIP-8141 hashes: the signature hash, the transaction hash, and the payload
## hash that identifies a frame transaction in the mempool.

{.push raises: [].}

import
  eth/common/[hashes, transactions_rlp],
  eth/rlp/[length_writer, two_pass_writer, writer],
  nimcrypto/keccak as nckeccak,
  stew/[assign2, endians2],
  ../constants

export hashes

const
  ELIDED_FLAG = 0x40'u8
    ## Marks a proof frame whose proof is elided, in the data that is hashed.
    ## A transaction that sets it is invalid.
  PROOF_LENGTH_SIZE = sizeof(uint32)

type
  SignatureHash40* = array[40, byte]

  FrameTransactionHashes* = object
    txHash*: Hash32
      ## The transaction hash, shared by the variants of a transaction that
      ## differ only in proofs of the same length.
    payloadHash*: Hash32
      ## The payload hash, which identifies the transaction with its proofs.

func claimEnd*(data: openArray[byte]): int =
  ## The end of the claim `k || m || key || msg` that leads a proof frame's
  ## data, as `claim_length(data)` but clamped to `data`: a transaction is
  ## hashed before it is validated, so its claims may be malformed.
  if data.len < CLAIM_LENGTHS_SIZE:
    return data.len
  min(data.len, CLAIM_LENGTHS_SIZE + data[0].int + data[1].int)

func elidedData(data: openArray[byte]): seq[byte] =
  ## `claim || uint32be(len(proof))`
  let claimLength = claimEnd(data)
  var elided = newSeqUninit[byte](claimLength + PROOF_LENGTH_SIZE)
  assign(elided.toOpenArray(0, claimLength - 1), data.toOpenArray(0, claimLength - 1))
  assign(elided.toOpenArray(claimLength, elided.high),
    uint32(data.len - claimLength).toBytesBE())
  elided

proc appendFrame(w: var RlpWriter, frame: TransactionFrame) =
  # A frame that is already elided is hashed unchanged.
  let elide = frame.mode == PROOF_MODE and (frame.flags and ELIDED_FLAG) == 0
  w.startList(6)
  w.append(frame.mode)
  w.append(if elide: frame.flags or ELIDED_FLAG else: frame.flags)
  w.append(frame.target)
  block:
    w.startList(2)
    w.append(frame.gasLimit)
    w.append(frame.stateGasLimit)
  w.append(frame.value)
  if elide:
    w.append(elidedData(frame.data))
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

proc computeFrameTransactionHash*(tx: Transaction): Hash32 =
  ## The transaction hash is the signature hash, so that transactions that
  ## differ only in proofs of the same length share it.
  computeFrameSignatureHash(tx)

proc computeFramePayloadHash*(tx: Transaction): Hash32 =
  ## keccak256(0x06 || payload), over the exact bytes of the transaction,
  ## proofs included.
  keccak256(rlp.encode(tx))

proc computeFrameTransactionHashes*(tx: Transaction): FrameTransactionHashes =
  FrameTransactionHashes(
    txHash: computeFrameTransactionHash(tx),
    payloadHash: computeFramePayloadHash(tx))
