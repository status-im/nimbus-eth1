# Nimbus
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.push raises: [].}

import
  std/[math, typetraits],
  eth/[common/eth_types_rlp, trie/ordered_trie],
  stew/byteutils,
  stew/assign2,
  nimcrypto/sha2,
  ../constants,
  ../core/eip8141_hash

from beacon_chain/spec/datatypes/constants import
  DEPOSIT_REQUEST_TYPE, WITHDRAWAL_REQUEST_TYPE, CONSOLIDATION_REQUEST_TYPE,
  BUILDER_DEPOSIT_REQUEST_TYPE, BUILDER_EXIT_REQUEST_TYPE

export
  eth_types_rlp, ordered_trie, DEPOSIT_REQUEST_TYPE, WITHDRAWAL_REQUEST_TYPE,
  CONSOLIDATION_REQUEST_TYPE, BUILDER_DEPOSIT_REQUEST_TYPE,
  BUILDER_EXIT_REQUEST_TYPE

const
  VALIDATOR_PQ_REGISTRATION_REQUEST_TYPE* = 0x05'u8
  BUILDER_PQ_REGISTRATION_REQUEST_TYPE* = 0x06'u8

# EIP-8141: for a frame transaction, the transaction trie and the receipt trie
# hold `FRAME_TX_TYPE || hash_tree_root`, in place of the EIP-2718 encoding.

proc appendFrameTrieValue(w: var RlpBufWriter, root: Root40) =
  w.appendRawBytes([byte(TxEip8141)])
  w.appendRawBytes(root)

type
  TrieTransaction = object
    tx: ptr Transaction
    root: Root40 ## `hash_tree_root` of a frame transaction

proc append(w: var RlpBufWriter, item: TrieTransaction) =
  if item.tx[].txType == TxEip8141:
    w.appendFrameTrieValue(item.root)
  else:
    w.append(item.tx[])

func calcTxRoot*(transactions: openArray[Transaction]): Root =
  var hasFrameTx = false
  for tx in transactions:
    if tx.txType == TxEip8141:
      hasFrameTx = true
      break
  if not hasFrameTx:
    return orderedTrieRoot(transactions)

  # The trie encodes each of its values twice, so hash the frame transactions
  # ahead of it.
  var items = newSeq[TrieTransaction](transactions.len)
  for i in 0 ..< transactions.len:
    items[i].tx = addr transactions[i]
    if transactions[i].txType == TxEip8141:
      items[i].root = computeFrameTransactionRoot(transactions[i])
  orderedTrieRoot(items)

type
  TrieEncodedTransaction = object
    encoded: ptr UncheckedArray[byte]
    len: int
    isFrameTx: bool
    root: Root40 ## `hash_tree_root` of a frame transaction

proc append(w: var RlpBufWriter, item: TrieEncodedTransaction) =
  if item.isFrameTx:
    w.appendFrameTrieValue(item.root)
  else:
    w.appendRawBytes(item.encoded.toOpenArray(0, item.len - 1))

func encodedTxRoot(items: openArray[TrieEncodedTransaction]): Root =
  # Not generic, for `orderedTrieRoot` to find `append` in this module.
  orderedTrieRoot(items)

func calcTxRoot*[T: seq[byte] | distinct](
    encodedTxs: openArray[T], transactions: openArray[Transaction]): Root =
  ## The transactions root of `transactions`, given the EIP-2718 encodings
  ## that they were decoded from: these are hashed as they are, in place of
  ## encoding the transactions again.
  doAssert encodedTxs.len == transactions.len
  var items = newSeq[TrieEncodedTransaction](encodedTxs.len)
  for i in 0 ..< encodedTxs.len:
    template encoded(): seq[byte] = distinctBase(encodedTxs[i])
    if transactions[i].txType == TxEip8141:
      items[i].isFrameTx = true
      items[i].root = computeFrameTransactionRoot(transactions[i])
    elif encoded.len > 0:
      items[i].encoded = cast[ptr UncheckedArray[byte]](addr encoded[0])
      items[i].len = encoded.len
  encodedTxRoot(items)

template calcWithdrawalsRoot*(withdrawals: openArray[Withdrawal]): Root =
  orderedTrieRoot(withdrawals)

func inclBloomBits(bloom: var Bloom, h: Hash32) {.inline.} =
  for i in [0, 2, 4]:
    let bit = ((h.data[i].int shl 8) or h.data[i + 1].int) and 2047
    bloom.data[255 - (bit shr 3)] = bloom.data[255 - (bit shr 3)] or byte(1 shl (bit and 7))

func accumLogsBloom*(bloom: var Bloom, logs: openArray[Log]) =
  for log in logs:
    bloom.inclBloomBits keccak256(log.address.data)
    for topic in log.topics:
      bloom.inclBloomBits keccak256(topic.data)

func calcLogsBloom*(logs: openArray[Log]): Bloom =
  if logs.len == 0:
    return
  result.accumLogsBloom(logs)

func calcLogsBloom*(logs: openArray[Log], bloom: var Bloom) =
  bloom.reset()
  bloom.accumLogsBloom(logs)

# EIP-8141: a frame transaction's receipt has no logs of its own, its logs are
# those of its frames, in frame order.

iterator txLogs*(rec: StoredReceipt | Receipt): lent Log =
  if rec.receiptType == Eip8141Receipt:
    for frame in rec.frameReceipts:
      for log in frame.logs:
        yield log
  else:
    for log in rec.logs:
      yield log

func txLogsLen*(rec: StoredReceipt): int =
  if rec.receiptType != Eip8141Receipt:
    return rec.logs.len
  var count = 0
  for frame in rec.frameReceipts:
    count += frame.logs.len
  count

func txLogsBloom*(rec: StoredReceipt): Bloom =
  if rec.receiptType != Eip8141Receipt:
    return calcLogsBloom(rec.logs)
  var bloom: Bloom
  for frame in rec.frameReceipts:
    bloom.accumLogsBloom(frame.logs)
  bloom

proc appendTrieReceipt(w: var RlpBufWriter, r: StoredReceipt, bloom: Bloom) =
  ## The value that the receipt trie holds for a receipt with the given
  ## bloom, borrowing the stored receipt's logs instead of copying them
  if r.receiptType in {Eip2930Receipt, Eip1559Receipt, Eip4844Receipt, Eip7702Receipt}:
    w.appendRawBytes([r.receiptType.uint8])

  w.withListLen(ww):
    if r.isHash:
      ww.append(r.hash)
    else:
      ww.append(r.status.uint8)
    ww.append(r.cumulativeGasUsed)
    ww.append(bloom)
    ww.append(r.logs)

type
  TrieReceipt = object
    rec: ptr StoredReceipt
    bloom: ptr Bloom
      ## nil when the bloom is to be computed from the logs
    root: Root40 ## `hash_tree_root` of a frame transaction's receipt

proc append(w: var RlpBufWriter, item: TrieReceipt) =
  if item.rec[].receiptType == Eip8141Receipt:
    w.appendFrameTrieValue(item.root)
  elif item.bloom.isNil:
    w.appendTrieReceipt(item.rec[], calcLogsBloom(item.rec[].logs))
  else:
    w.appendTrieReceipt(item.rec[], item.bloom[])

func initTrieReceipt(rec: ptr StoredReceipt, bloom: ptr Bloom): TrieReceipt =
  # The trie encodes each of its values twice, so hash the receipts of the
  # frame transactions ahead of it.
  var item = TrieReceipt(rec: rec, bloom: bloom)
  if rec[].receiptType == Eip8141Receipt:
    item.root = computeFrameReceiptRoot(rec[])
  item

func calcReceiptsRoot*(receipts: openArray[StoredReceipt]): Root =
  if receipts.len == 0:
    return EMPTY_ROOT_HASH
  var items = newSeq[TrieReceipt](receipts.len)
  for i in 0 ..< receipts.len:
    items[i] = initTrieReceipt(addr receipts[i], nil)
  orderedTrieRoot(items)

func calcReceiptsRoot*(
    receipts: openArray[StoredReceipt], blooms: openArray[Bloom]): Root =
  doAssert receipts.len == blooms.len
  if receipts.len == 0:
    return EMPTY_ROOT_HASH
  var items = newSeq[TrieReceipt](receipts.len)
  for i in 0 ..< receipts.len:
    items[i] = initTrieReceipt(addr receipts[i], addr blooms[i])
  orderedTrieRoot(items)

type
  TrieNetworkReceipt = object
    rec: ptr Receipt
    root: Root40 ## `hash_tree_root` of a frame transaction's receipt

proc append(w: var RlpBufWriter, item: TrieNetworkReceipt) =
  if item.rec[].receiptType == Eip8141Receipt:
    w.appendFrameTrieValue(item.root)
  else:
    w.append(item.rec[])

func calcReceiptsRoot*(receipts: openArray[Receipt]): Root =
  var items = newSeq[TrieNetworkReceipt](receipts.len)
  for i in 0 ..< receipts.len:
    items[i].rec = addr receipts[i]
    if receipts[i].receiptType == Eip8141Receipt:
      items[i].root = computeFrameReceiptRoot(receipts[i])
  orderedTrieRoot(items)

func calcRequestsHash*(requests: varargs[tuple[reqType: byte, data: seq[byte]]]): Hash32 =
  func calcHash(reqType: byte, data: openArray[byte]): Hash32 =
    var ctx: sha256
    ctx.init()
    ctx.update([reqType]) # request type
    ctx.update data
    ctx.finish(result.data)
    ctx.clear()

  var ctx: sha256
  ctx.init()
  for req in requests:
    if req.data.len > 0:
      ctx.update(calcHash(req.reqType, req.data).data)
  ctx.finish(result.data)
  ctx.clear()

func calcRequestsHash*(requests: openArray[seq[byte]]): Hash32 =
  var ctx: sha256
  ctx.init()
  for req in requests:
    if req.len > 0:
      ctx.update(sha256.digest(req).data)
  ctx.finish(result.data)
  ctx.clear()

func calcRequestsHash*(reqs: Opt[seq[seq[byte]]]): Opt[Hash32] =
  if reqs.isNone:
    Opt.none(Hash32)
  else:
    Opt.some(calcRequestsHash(reqs.get))

func sumHash*(hashes: varargs[Hash32]): Hash32 =
  var ctx: sha256
  ctx.init()
  for hash in hashes:
    ctx.update hash.data
  ctx.finish result.data
  ctx.clear()

proc sumHash*(body: BlockBody): Hash32 =
  let txRoot = calcTxRoot(body.transactions)
  let ommersHash = keccak256(rlp.encode(body.uncles))
  let wdRoot = if body.withdrawals.isSome:
                 calcWithdrawalsRoot(body.withdrawals.get)
               else: EMPTY_ROOT_HASH
  sumHash(txRoot, ommersHash, wdRoot)

proc sumHash*(header: Header): Hash32 =
  let wdRoot = header.withdrawalsRoot.get(EMPTY_ROOT_HASH)
  sumHash(header.txRoot, header.ommersHash, wdRoot)

func hasBody*(h: Header): bool =
  h.txRoot != EMPTY_ROOT_HASH or
    h.ommersHash != EMPTY_UNCLE_HASH or
    h.withdrawalsRoot.get(EMPTY_ROOT_HASH) != EMPTY_ROOT_HASH

func generateAddress*(address: Address, nonce: AccountNonce): Address =
  result.data[0..19] = keccak256(rlp.encodeList(address, nonce)).data.toOpenArray(12, 31)

func clampToGasInt*(price: UInt256): GasInt =
  ## Saturating conversion of a fee to `GasInt`, for 64-bit fee suggestions
  if price > high(GasInt).u256: high(GasInt)
  else: price.truncate(GasInt)

const ZERO_CONTRACTSALT* = default(Bytes32)

func generateSafeAddress*(address: Address, salt: Bytes32,
                          dataHash: Hash32): Address =
  const prefix = [0xff.byte]
  let
    hashResult = withKeccak256:
      h.update(prefix)
      h.update(address.data)
      h.update(salt.data)
      h.update(dataHash.data)

  hashResult.to(Address)

func generateSafeAddress*(address: Address, salt: Bytes32,
                          data: openArray[byte]): Address =
  generateSafeAddress(address, salt, keccak256(data))

proc crc32*(crc: uint32, buf: openArray[byte]): uint32 =
  const kcrc32 = [ 0'u32, 0x1db71064, 0x3b6e20c8, 0x26d930ac, 0x76dc4190,
    0x6b6b51f4, 0x4db26158, 0x5005713c, 0xedb88320'u32, 0xf00f9344'u32, 0xd6d6a3e8'u32,
    0xcb61b38c'u32, 0x9b64c2b0'u32, 0x86d3d2d4'u32, 0xa00ae278'u32, 0xbdbdf21c'u32]

  var crcu32 = not crc
  for b in buf:
    crcu32 = (crcu32 shr 4) xor kcrc32[int((crcu32 and 0xF) xor (uint32(b) and 0xF'u32))]
    crcu32 = (crcu32 shr 4) xor kcrc32[int((crcu32 and 0xF) xor (uint32(b) shr 4'u32))]

  result = not crcu32

proc short*(h: Hash32): string =
  var bytes: array[6, byte]
  assign(bytes, h.data.toOpenArray(0, 5))
  bytes.toHex

proc short*(h: Bytes32): string =
  var bytes: array[6, byte]
  bytes[0..2] = h.data[0..2]
  bytes[^3..^1] = h.data[^3..^1]
  bytes.toHex

proc decompose*(rlp: var Rlp,
                header: var Header,
                body: var BlockBody) {.gcsafe, raises: [RlpError].} =
  var blk = rlp.read(Block)
  header = system.move(blk.header)
  body.transactions = system.move(blk.txs)
  body.uncles = system.move(blk.uncles)
  body.withdrawals = system.move(blk.withdrawals)

proc decompose*(rlpBytes: openArray[byte],
                header: var Header,
                body: var BlockBody) {.gcsafe, raises: [RlpError].} =
  var rlp = rlpFromBytes(rlpBytes)
  rlp.decompose(header, body)

func gwei*(n: uint64): GasInt =
  GasInt(n * (10'u64 ^ 9'u64))

# Helper types to convert gwei into wei more easily
func weiAmount*(w: Withdrawal): UInt256 =
  w.amount.u256 * (10'u64 ^ 9'u64).u256

func isGenesis*(header: Header): bool =
  header.number == 0'u64 and
    header.parentHash == GENESIS_PARENT_HASH
