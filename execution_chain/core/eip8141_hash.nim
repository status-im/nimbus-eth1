# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms

## EIP-8141 hashes: the signature hash, the transaction hash, the payload
## hash and the values that the transaction trie and the receipt trie hold
## for a frame transaction.
##
## All of them are computed over the SSZ objects of the EIP's "Merkleization"
## section, Merkleized with `Hasher.shake256_320` (EIP-8526): SHAKE256 with an
## output of 40 bytes, over chunks of 40 bytes. The objects are Merkleized
## and never serialized, so their roots are computed here directly from the
## transaction and the receipt.

{.push raises: [].}

import
  eth/common/[addresses, base, hashes, receipts, transactions],
  nimcrypto/keccak as nckeccak,
  stew/endians2,
  stint,
  ../constants

export hashes

const
  BYTES_PER_CHUNK = 40
  DOMAIN_FRAME_TX = [0x06'u8, 0x00, 0x00, 0x08]
  SHAKE256_320_SSZ_SIGNING_PREFIX = 0x81'u8
    ## EIP-6493: first byte of the data hashed into a SHAKE256/320 SSZ
    ## signing hash.
  MAX_TOPICS_PER_LOG = 4

  # Selectors of the `CompatibleUnion`s (EIP-8016)
  BASIC_FRAME_SELECTOR = 0x01'u8
  BASIC_FRAME_TX_PAYLOAD_SELECTOR = 0x01'u8
  BASIC_FRAME_RECEIPT_SELECTOR = 0x01'u8
  FRAME_TX_RECEIPT_SELECTOR = 0x01'u8

  MAX_TREE_DEPTH = 64

type
  Root40* = array[BYTES_PER_CHUNK, byte]
    ## A chunk, and so also a root, of `Hasher.shake256_320`.

  SignatureHash40* = Root40

  FrameTransactionHashes* = object
    txHash*: Hash32
      ## The transaction hash, shared by the variants of a transaction that
      ## differ only in proofs of the same length.
    payloadHash*: Hash32
      ## The payload hash, which identifies the transaction with its proofs.

# ------------------------------------------------------------------------------
# SSZ Merkleization with `Hasher.shake256_320` (EIP-8526)
# ------------------------------------------------------------------------------

func hashNodes(a, b: Root40): Root40 =
  ## `hash(a, b)`
  var
    ctx: nckeccak.shake256
    res {.noinit.}: Root40
  ctx.init()
  ctx.update(a)
  ctx.update(b)
  ctx.xof()
  discard ctx.output(res)
  res

func computeZeroHashes(): array[MAX_TREE_DEPTH, Root40] =
  var res: array[MAX_TREE_DEPTH, Root40]
  for depth in 1 ..< MAX_TREE_DEPTH:
    res[depth] = hashNodes(res[depth - 1], res[depth - 1])
  res

const zeroHashes = computeZeroHashes()
  ## The roots of the trees of the given depth with only zeroed chunks.

func chunk(data: openArray[byte]): Root40 =
  ## `data`, of at most `BYTES_PER_CHUNK` bytes, right-padded with zeroes.
  var res: Root40
  for i, b in data:
    res[i] = b
  res

func chunk(v: uint8): Root40 =
  var res: Root40
  res[0] = v
  res

func chunk(v: uint64): Root40 =
  var res: Root40
  for i in 0 ..< sizeof(v):
    res[i] = byte((v shr (8 * i)) and 0xff)
  res

func chunk(v: UInt256): Root40 =
  chunk(v.toBytesLE())

func merkleize(chunks: openArray[Root40], depth: int): Root40 =
  ## `merkleize(chunks, limit=2**depth)`
  doAssert depth < MAX_TREE_DEPTH and chunks.len <= (1 shl depth)
  if chunks.len == 0:
    return zeroHashes[depth]
  var layer = @chunks
  for d in 0 ..< depth:
    let parents = (layer.len + 1) div 2
    for i in 0 ..< parents:
      layer[i] = hashNodes(
        layer[2 * i],
        if 2 * i + 1 < layer.len: layer[2 * i + 1] else: zeroHashes[d])
    layer.setLen(parents)
  layer[0]

func merkleizeProgressive(chunks: openArray[Root40]): Root40 =
  ## `merkleize_progressive(chunks)` of EIP-7916: subtrees of 1, 4, 16, ...
  ## chunks, each hashed with the root of the subtrees that follow it.
  var
    subtrees: seq[Root40]
    pos = 0
    depth = 0
  while pos < chunks.len:
    let n = min(1 shl depth, chunks.len - pos)
    subtrees.add merkleize(chunks.toOpenArray(pos, pos + n - 1), depth)
    pos += n
    depth += 2
  var res: Root40
  for i in countdown(subtrees.high, 0):
    res = hashNodes(subtrees[i], res)
  res

func mixInLength(root: Root40, length: int): Root40 =
  hashNodes(root, chunk(length.u256))

func progressiveListRoot(roots: openArray[Root40]): Root40 =
  ## `ProgressiveList[type]` of a composite type, or of a basic type of
  ## which only one object fits a chunk.
  mixInLength(merkleizeProgressive(roots), roots.len)

func progressiveByteListRoot(a, b: openArray[byte]): Root40 =
  ## `ProgressiveByteList` of `a` followed by `b`.
  let length = a.len + b.len
  var chunks = newSeq[Root40]((length + BYTES_PER_CHUNK - 1) div BYTES_PER_CHUNK)
  for i, x in a:
    chunks[i div BYTES_PER_CHUNK][i mod BYTES_PER_CHUNK] = x
  for i, x in b:
    chunks[(a.len + i) div BYTES_PER_CHUNK][(a.len + i) mod BYTES_PER_CHUNK] = x
  mixInLength(merkleizeProgressive(chunks), length)

func progressiveByteListRoot(data: openArray[byte]): Root40 =
  progressiveByteListRoot(data, default(array[0, byte]))

func progressiveContainerRoot(fieldRoots: openArray[Root40]): Root40 =
  ## `ProgressiveContainer(active_fields=[1] * len(fieldRoots))` (EIP-7495)
  doAssert fieldRoots.len in 1 .. 8
  hashNodes(
    merkleizeProgressive(fieldRoots),
    chunk(uint8((1 shl fieldRoots.len) - 1)))

func compatibleUnionRoot(root: Root40, selector: uint8): Root40 =
  ## `CompatibleUnion` (EIP-8016)
  hashNodes(root, chunk(selector))

# ------------------------------------------------------------------------------
# Transaction
# ------------------------------------------------------------------------------

func claimEnd*(data: openArray[byte]): int =
  ## The end of the claim `k || m || key || msg` that leads a proof frame's
  ## data, as `claim_length(data)` but clamped to `data`: a transaction is
  ## hashed before it is validated, so its claims may be malformed.
  if data.len < CLAIM_LENGTHS_SIZE:
    return data.len
  min(data.len, CLAIM_LENGTHS_SIZE + data[0].int + data[1].int)

func gasAmountsRoot(execution, state: GasInt): Root40 =
  ## `FrameGasAmounts`
  progressiveContainerRoot([chunk(uint64(execution)), chunk(uint64(state))])

func targetChunk(target: Opt[Address]): Root40 =
  ## A frame without a target is invalid, but a transaction is hashed before
  ## it is validated, and such a frame must not share its root with a valid
  ## one: its chunk is set where the chunk of an address is padded.
  # TODO: drop this once `TransactionFrame.target` is an `Address` in nim-eth.
  if target.isSome:
    return chunk(target.value.data)
  var res: Root40
  res[^1] = 1
  res

func frameRoot(frame: TransactionFrame): Root40 =
  ## `ssz_frame`, where the data of a proof frame is its claim followed by
  ## the length of its proof: the proofs are held by `Transaction.proofs`.
  let dataRoot =
    if frame.mode == PROOF_MODE:
      let
        claimLength = claimEnd(frame.data)
        proofLength = uint32(frame.data.len - claimLength)
      progressiveByteListRoot(
        frame.data.toOpenArray(0, claimLength - 1), proofLength.toBytesBE())
    else:
      progressiveByteListRoot(frame.data)
  compatibleUnionRoot(progressiveContainerRoot([
    chunk(frame.mode),
    chunk(frame.flags),
    targetChunk(frame.target),
    gasAmountsRoot(frame.gasLimit, frame.stateGasLimit),
    chunk(frame.value),
    dataRoot,
  ]), BASIC_FRAME_SELECTOR)

func payloadRoot(tx: Transaction): Root40 =
  ## `ssz_transaction(tx).payload`
  var
    nonceKeys = newSeqOfCap[Root40](tx.nonceKeys.len)
    frames = newSeqOfCap[Root40](tx.frames.len)
    versionedHashes = newSeqOfCap[Root40](tx.versionedHashes.len)
  for key in tx.nonceKeys:
    nonceKeys.add chunk(key)
  for frame in tx.frames:
    frames.add frameRoot(frame)
  for versionedHash in tx.versionedHashes:
    versionedHashes.add chunk(versionedHash.data)
  compatibleUnionRoot(progressiveContainerRoot([
    chunk(tx.chainId),
    progressiveListRoot(nonceKeys),
    chunk(uint64(tx.nonce)),
    chunk(tx.sender.data),
    progressiveListRoot(frames),
    progressiveContainerRoot([ # `FrameTxFees`
      chunk(tx.maxFeePerGas),
      chunk(tx.maxPriorityFeePerGas),
    ]),
    progressiveListRoot(versionedHashes),
  ]), BASIC_FRAME_TX_PAYLOAD_SELECTOR)

func proofsRoot(tx: Transaction): Root40 =
  ## `ssz_transaction(tx).proofs`
  var proofs: seq[Root40]
  for frame in tx.frames:
    if frame.mode == PROOF_MODE:
      proofs.add progressiveByteListRoot(
        frame.data.toOpenArray(claimEnd(frame.data), frame.data.high))
  progressiveListRoot(proofs)

func signingHash(payloadRoot: Root40): SignatureHash40 =
  ## `compute_ssz_sig_hash(payload, DOMAIN_FRAME_TX)` of EIP-6493:
  ## SHAKE256/320 over the prefix and the serialized `SigningData`, which
  ## is the root of the payload followed by the domain.
  var
    domain: Root40
    ctx: nckeccak.shake256
    res {.noinit.}: SignatureHash40
  for i, b in DOMAIN_FRAME_TX:
    domain[i] = b
  ctx.init()
  ctx.update([SHAKE256_320_SSZ_SIGNING_PREFIX])
  ctx.update(payloadRoot)
  ctx.update(domain)
  ctx.xof()
  discard ctx.output(res)
  res

func first32(root: Root40): Hash32 =
  Hash32.copyFrom(root.toOpenArray(0, 31))

func computeFrameSignatureHash40*(tx: Transaction): SignatureHash40 =
  ## `compute_sig_hash_40(tx)`
  signingHash(payloadRoot(tx))

func signatureHash32*(sigHash: SignatureHash40): Hash32 =
  ## The canonical 32-byte signature hash, the first 32 bytes of the 40-byte
  ## signature hash.
  first32(sigHash)

func computeFrameSignatureHash*(tx: Transaction): Hash32 =
  ## `compute_sig_hash(tx)`
  computeFrameSignatureHash40(tx).signatureHash32

func computeFrameTransactionHash*(tx: Transaction): Hash32 =
  ## `compute_tx_hash(tx)`: the 32-byte signature hash, so that transactions
  ## that differ only in proofs of the same length share it.
  computeFrameSignatureHash(tx)

func computeFrameTransactionRoot*(tx: Transaction): Root40 =
  ## `hash_tree_root(ssz_transaction(tx))`. The transaction trie holds
  ## `FRAME_TX_TYPE` followed by this root.
  hashNodes(payloadRoot(tx), proofsRoot(tx))

func computeFramePayloadHash*(tx: Transaction): Hash32 =
  ## The payload hash, which identifies a frame transaction with its proofs
  ## in the mempool: the first 32 bytes of `hash_tree_root(ssz_transaction(tx))`.
  first32(computeFrameTransactionRoot(tx))

func computeFrameTransactionHashes*(tx: Transaction): FrameTransactionHashes =
  ## The transaction hash and the payload hash, sharing the root of the
  ## payload that both are derived from.
  let payloadRoot = payloadRoot(tx)
  FrameTransactionHashes(
    txHash: signingHash(payloadRoot).signatureHash32,
    payloadHash: first32(hashNodes(payloadRoot, proofsRoot(tx))))

# ------------------------------------------------------------------------------
# Receipt
# ------------------------------------------------------------------------------

func logRoot(log: Log): Root40 =
  ## `Log`, a container of 3 fields and so a tree of 4 chunks.
  doAssert log.topics.len <= MAX_TOPICS_PER_LOG
  var topics: array[MAX_TOPICS_PER_LOG, Root40]
  for i, topic in log.topics:
    topics[i] = chunk(topic.data)
  merkleize([
    chunk(log.address.data),
    mixInLength(merkleize(topics.toOpenArray(0, log.topics.high), 2), log.topics.len),
    progressiveByteListRoot(log.data),
  ], 2)

func frameReceiptRoot(frameReceipt: FrameReceipt): Root40 =
  ## `FrameReceipt`
  var logs = newSeqOfCap[Root40](frameReceipt.logs.len)
  for log in frameReceipt.logs:
    logs.add logRoot(log)
  compatibleUnionRoot(progressiveContainerRoot([
    chunk(frameReceipt.status),
    gasAmountsRoot(frameReceipt.gasUsed, frameReceipt.stateGasUsed),
    progressiveListRoot(logs),
  ]), BASIC_FRAME_RECEIPT_SELECTOR)

func computeFrameReceiptRoot*(
    cumulativeGasUsed: GasInt,
    payer: Address,
    frameReceipts: openArray[FrameReceipt]): Root40 =
  ## `hash_tree_root(ssz_receipt(cumulative_gas_used, payer, frame_receipts))`.
  ## The receipt trie holds `FRAME_TX_TYPE` followed by this root.
  var roots = newSeqOfCap[Root40](frameReceipts.len)
  for frameReceipt in frameReceipts:
    roots.add frameReceiptRoot(frameReceipt)
  compatibleUnionRoot(progressiveContainerRoot([
    chunk(uint64(cumulativeGasUsed)),
    chunk(payer.data),
    progressiveListRoot(roots),
  ]), FRAME_TX_RECEIPT_SELECTOR)

func computeFrameReceiptRoot*(rec: Receipt | StoredReceipt): Root40 =
  computeFrameReceiptRoot(rec.cumulativeGasUsed, rec.payer, rec.frameReceipts)
