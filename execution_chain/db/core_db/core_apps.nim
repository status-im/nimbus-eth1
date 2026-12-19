# Nimbus
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## Rewrite of `core_apps.nim` using the new `CoreDb` API. The original
## `core_apps.nim` was renamed `core_apps_legacy.nim`.

{.push gcsafe, raises: [].}

import
  std/[sequtils],
  chronicles,
  eth/[common, rlp],
  stew/[assign2, byteutils, endians2],
  results,
  ../../[constants],
  ../../stateless/witness_types,
  ../[aristo, storage_types],
  ../kvt/[kvt_desc, kvt_utils],
  ./base

logScope:
  topics = "core_db"

type
  TransactionKey* = object
    blockNumber*: BlockNumber
    index*: uint

# ------------------------------------------------------------------------------
# Private helpers
# ------------------------------------------------------------------------------

template isRlpObject*(_: type TransactionKey): bool =
  true

template wrapRlpException(info: static[string]; code: untyped) =
  try:
    code
  except RlpError as e:
    return err(info & ": " & e.msg)

template get(db: CoreDbTxRef, key: DbKey): CoreDbRc[seq[byte]] =
  db.get(key.toOpenArray())

template get(kvt: CoreDbTxRef, key: DbKey, onData: KvpDataProc): CoreDbRc[void] =
  db.get(key.toOpenArray(), onData)

template getOrEmpty*(kvt: CoreDbTxRef, key: DbKey): CoreDbRc[seq[byte]] =
  db.getOrEmpty(key.toOpenArray())

template put(db: CoreDbTxRef, key: DbKey, value: openArray[byte]): CoreDbRc[void] =
  db.put(key.toOpenArray(), value)

template put(db: CoreDbTxRef, key: DbKey, value: ArrayBuf): CoreDbRc[void] =
  db.put(key, value.data())

# ------------------------------------------------------------------------------
# Public iterators
# ------------------------------------------------------------------------------

iterator getBlockTransactionData*(
    db: CoreDbTxRef;
    txRoot: Hash32;
      ): seq[byte] =
  block body:
    if txRoot == EMPTY_ROOT_HASH:
      break body

    for idx in 0'u16..<uint16.high:
      let key = hashIndexKey(txRoot, idx)
      let txData = db.getOrEmpty(key).valueOr:
        warn "getBlockTransactionData", txRoot, key, error=($$error)
        break body
      if txData.len == 0:
        break body
      yield txData

iterator getBlockTransactions*(
    db: CoreDbTxRef;
    header: Header;
      ): Transaction =
  for encodedTx in db.getBlockTransactionData(header.txRoot):
    try:
      yield rlp.decode(encodedTx, Transaction)
    except RlpError as e:
      warn "getBlockTransactions(): Cannot decode tx",
        data = toHex(encodedTx), err=e.msg, errName=e.name

iterator getWithdrawals*(
    db: CoreDbTxRef;
    T: type;
    withdrawalsRoot: Hash32;
      ): T {.raises: [RlpError].} =
  block body:
    if withdrawalsRoot == EMPTY_ROOT_HASH:
      break body

    for idx in 0'u16..<uint16.high:
      let key = hashIndexKey(withdrawalsRoot, idx)
      let data = db.getOrEmpty(key).valueOr:
        warn "getWithdrawals", withdrawalsRoot, key, error=($$error)
        break body
      if data.len == 0:
        break body
      yield rlp.decode(data, T)

iterator getReceipts*(
    db: CoreDbTxRef;
    receiptsRoot: Hash32;
      ): StoredReceipt
      {.gcsafe, raises: [RlpError].} =
  block body:
    if receiptsRoot == EMPTY_ROOT_HASH:
      break body

    for idx in 0'u16..<uint16.high:
      let key = hashIndexKey(receiptsRoot, idx)
      let data = db.getOrEmpty(key).valueOr:
        warn "getReceipts", receiptsRoot, key, error=($$error)
        break body
      if data.len == 0:
        break body
      yield rlp.decode(data, StoredReceipt)

# ------------------------------------------------------------------------------
# Public functions
# ------------------------------------------------------------------------------

proc getSavedStateBlockNumber*(
    db: CoreDbTxRef;
      ): BlockNumber =
  ## Returns the block number registered when the database was last time
  ## updated, or `BlockNumber(0)` if there was no update found.
  ##
  db.stateBlockNumber()

proc getHash(
    db: CoreDbTxRef;
    key: DbKey;
      ): Result[Hash32, string] =
  const info = "getHash()"
  let data = db.get(key).valueOr:
    if error.error != KvtNotFound:
      warn info, key, error=($$error)
    return err($$error)

  wrapRlpException info:
    return ok(rlp.decode(data, Hash32))

proc getBlockHash*(
    db: CoreDbTxRef;
    n: BlockNumber;
      ): Result[Hash32, string] =
  ## Return the block hash for the given block number.
  const info = "getBlockHash()"
  if not db.blockHashFn.isNil:
    let hash = db.blockHashFn(n)
    if hash.isSome:
      return ok(hash.get)

  let key = blockNumberToHashKey(n)

  when compileOption("threads"):
    let
      keyHash = db.kvt.blockHashes.toKeyHash(n)

    db.kvt.blockHashes.withGetByHash(keyHash, n, cached):
      return ok(cached)

  let data = db.kvt.getBe(key.toOpenArray).valueOr:
    let dbError =
      if error == GetNotFound:
        error.toError("", KvtNotFound)
      else:
        error.toError("")
    if error != GetNotFound:
      warn info, key, error=($$dbError)
    return err($$dbError)

  wrapRlpException info:
    let blockHash = rlp.decode(data, Hash32)
    when compileOption("threads"):
      db.kvt.blockHashes.putByHash(keyHash, n, blockHash)
    return ok(blockHash)

proc getBlockHeader*(
    db: CoreDbTxRef;
    blockHash: Hash32;
      ): Result[Header, string] =
  const info = "getBlockHeader()"
  let data = db.get(genericHashKey(blockHash)).valueOr:
    if error.error != KvtNotFound:
      warn info, blockHash, error=($$error)
    return err("No block with hash " & $blockHash)

  wrapRlpException info:
    return ok(rlp.decode(data, Header))

proc getBlockHeader*(
    db: CoreDbTxRef;
    n: BlockNumber;
      ): Result[Header, string] =
  ## Returns the block header with the given number in the canonical chain.
  let blockHash = ?db.getBlockHash(n)
  db.getBlockHeader(blockHash)

proc getCanonicalHeaderHash*(db: CoreDbTxRef): Result[Hash32, string] =
  db.getHash(canonicalHeadHashKey())

proc getCanonicalHead*(
    db: CoreDbTxRef;
      ): Result[Header, string] =
  let headHash = ?db.getCanonicalHeaderHash()
  db.getBlockHeader(headHash)

proc getFirstBlockHash*(db: CoreDbTxRef): Result[Hash32, string] =
  db.getHash(firstBlockHashKey())

proc getFirstBlockHeader*(db: CoreDbTxRef): Result[Header, string] =
  ## Returnes the header where history starts if the database history was
  ## curbed. This first header returned is an ancestor of Genesis.
  db.getBlockHeader(?db.getFirstBlockHash())

proc getScore*(
    db: CoreDbTxRef;
    blockHash: Hash32;
      ): Opt[UInt256] =
  const info = "getScore()"
  let data = db.get(blockHashToScoreKey(blockHash)).valueOr:
    if error.error != KvtNotFound:
      warn info, blockHash, error=($$error)
    return Opt.none(UInt256)
  try:
    Opt.some(rlp.decode(data, UInt256))
  except RlpError as exc:
    warn info, data = data.toHex(), error=exc.msg
    Opt.none(UInt256)

proc headTotalDifficulty*(
    db: CoreDbTxRef;
      ): UInt256 =
  let blockHash = db.getCanonicalHeaderHash().valueOr:
    return 0.u256

  db.getScore(blockHash).valueOr(0.u256)

proc getAncestorsHashes*(
    db: CoreDbTxRef;
    limit: BlockNumber;
    header: Header;
      ): Result[seq[Hash32], string] =
  var
    ancestorCount = min(header.number, limit)
    h = header
    res = newSeq[Hash32](ancestorCount)
  while ancestorCount > 0:
    h = ?db.getBlockHeader(h.parentHash)
    res[ancestorCount - 1] = h.computeBlockHash()
    dec ancestorCount
  ok(res)

proc addBlockNumberToHashLookup*(
    db: CoreDbTxRef; blockNumber: BlockNumber, blockHash: Hash32) =
  let blockNumberKey = blockNumberToHashKey(blockNumber)
  let encodedHash = RlpBuf.encode(blockHash)
  db.put(blockNumberKey, encodedHash).isOkOr:
    warn "addBlockNumberToHashLookup", blockNumberKey, error=($$error)
    return
  when compileOption("threads"):
    db.kvt.blockHashes.put(blockNumber, blockHash)

proc persistTransactions*(
    db: CoreDbTxRef;
    blockNumber: BlockNumber;
    txRoot: Hash32;
    transactions: openArray[Transaction];
    txHashToBlock = true;
      ): seq[Hash32] {.discardable.} =
  const
    info = "persistTransactions()"

  var txHashes = newSeqOfCap[Hash32](transactions.len)

  for idx, tx in transactions:
    let
      encodedTx = RlpBuf.encode(tx)
      txHash =
        if tx.txType == TxEip8141: computeTxHash(tx)
        else: keccak256(encodedTx)
      key = hashIndexKey(txRoot, idx.uint16)

    txHashes.add txHash

    db.put(key, encodedTx).isOkOr:
      raiseAssert info & ": " & $$error

    if txHashToBlock:
      let
        blockKey = transactionHashToBlockKey(txHash)
        txKey = TransactionKey(blockNumber: blockNumber, index: idx.uint)
        encodedTxKey = RlpBuf.encode(txKey)
      db.put(blockKey, encodedTxKey).isOkOr:
        raiseAssert info & ": " & $$error

  move(txHashes)

proc getTransactionByIndex*(
    db: CoreDbTxRef;
    txRoot: Hash32;
    txIndex: uint16;
      ): Result[Transaction, string] =
  const
    info = "getTransaction()"

  let key = hashIndexKey(txRoot, txIndex)
  let txData = db.getOrEmpty(key).valueOr:
    return err($$error)
  if txData.len == 0:
    return err("tx data is empty for root=" & $txRoot & " and index=" & $txIndex)

  wrapRlpException info:
    return ok(rlp.decode(txData, Transaction))

proc getUncles*(
    db: CoreDbTxRef;
    ommersHash: Hash32;
      ): Result[seq[Header], string] =
  const info = "getUncles()"
  if ommersHash == EMPTY_UNCLE_HASH:
    return ok(default(seq[Header]))

  wrapRlpException info:
    let  encodedUncles = block:
      let key = genericHashKey(ommersHash)
      db.get(key).valueOr:
        if error.error != KvtNotFound:
          warn info, ommersHash, error=($$error)
        return ok(default(seq[Header]))
    return ok(rlp.decode(encodedUncles, seq[Header]))

proc persistWithdrawals*(
    db: CoreDbTxRef;
    withdrawalsRoot: Hash32;
    withdrawals: openArray[Withdrawal];
      ) =
  const info = "persistWithdrawals()"
  if withdrawals.len == 0:
    return

  let encodedWds = RlpBuf.encode(withdrawals)
  db.put(withdrawalsKey(withdrawalsRoot), encodedWds).isOkOr:
    warn info, error=($$error)
    return

  when false:
    # Ol withdrawals format
    # Obsolete. Keep it for reference
    for idx, wd in withdrawals:
      let key = hashIndexKey(withdrawalsRoot, idx.uint16)
      db.put(key, rlp.encode(wd)).isOkOr:
        warn info, idx, error=($$error)
        return

proc getWithdrawals*(
    db: CoreDbTxRef;
    withdrawalsRoot: Hash32
      ): Result[seq[Withdrawal], string] =
  const info = "getWithdrawals()"

  wrapRlpException "getWithdrawals":
    var list: seq[Withdrawal]
    let res = db.get(withdrawalsKey(withdrawalsRoot))

    if res.isErr:
      if res.error.error != KvtNotFound:
        warn info, withdrawalsRoot, error=($$res.error)
      else:
        # Fallback to old withdrawals format
        for wd in db.getWithdrawals(Withdrawal, withdrawalsRoot):
          list.add(wd)
    else:
      list = rlp.decode(res.value, seq[Withdrawal])

    return ok(move(list))

proc getTransactions*(
    db: CoreDbTxRef;
    txRoot: Hash32
      ): Result[seq[Transaction], string] =
  wrapRlpException "getTransactions":
    var res: seq[Transaction]
    for encodedTx in db.getBlockTransactionData(txRoot):
      res.add(rlp.decode(encodedTx, Transaction))

    # Txs not there in db - Happens during era1/era import, when we don't store txs and receipts
    if (res.len == 0 and txRoot != emptyRoot):
      return err("No transactions found in db for txRoot " & $txRoot)

    return ok(move(res))

proc persistBlockAccessList*(
    db: CoreDbTxRef, blockHash: Hash32, bal: BlockAccessListRef) =
  var encodedBal = bal[].encode()
  db.put(blockHashToBlockAccessListKey(blockHash), encodedBal)
    .expect("persistBlockAccessList should succeed")

proc getBlockAccessList*(
    db: CoreDbTxRef, blockHash: Hash32): Result[Opt[BlockAccessListRef], string] =
  let balBytes = db.getOrEmpty(blockHashToBlockAccessListKey(blockHash)).valueOr:
    return err("getBlockAccessList: " & $$error)

  if balBytes == EmptyBlob:
    return ok(Opt.none(BlockAccessListRef))

  let bal: BlockAccessListRef = new BlockAccessList
  bal[] = BlockAccessList.decode(balBytes).valueOr:
    return err("getBlockAccessList: " & $error)

  ok(Opt.some(bal))

proc getBlockAccessLists*(
    db: CoreDbTxRef,
    blockHashes: openArray[Hash32],
    balValues: var openArray[Opt[seq[byte]]]
      ): Result[void, string] =
  var balKeys = newSeq[seq[byte]](blockHashes.len())

  for i, blockHash in blockHashes:
    balKeys[i] = @(blockHashToBlockAccessListKey(blockHash).toOpenArray())

  db.multiGet(balKeys, balValues).isOkOr:
    return err("getBlockAccessLists: " & $error)

  ok()

proc getBlockAccessLists*(
    db: CoreDbTxRef,
    blockHashes: openArray[Hash32],
    bals: var openArray[Opt[BlockAccessListRef]]
      ): Result[void, string] =
  var balValues = newSeq[Opt[seq[byte]]](blockHashes.len())

  ?db.getBlockAccessLists(blockHashes, balValues)

  for i, balBytes in balValues:
    if balBytes.isSome():
      let bal = new BlockAccessList
      bal[] = BlockAccessList.decode(balBytes.get()).valueOr:
        return err("getBlockAccessList: " & $error)
      bals[i] = Opt.some(bal)
    else:
      bals[i] = Opt.none(BlockAccessListRef)

  ok()

proc getBlockBody*(
    db: CoreDbTxRef;
    header: Header;
      ): Result[BlockBody, string] =
  wrapRlpException "getBlockBody":
    var body: BlockBody
    body.transactions = ?db.getTransactions(header.txRoot)
    body.uncles = ?db.getUncles(header.ommersHash)

    if header.withdrawalsRoot.isSome:
      let wds = ?db.getWithdrawals(header.withdrawalsRoot.get)
      body.withdrawals = Opt.some(wds)

    return ok(move(body))

proc getBlockBody*(
    db: CoreDbTxRef;
    blockHash: Hash32;
      ): Result[BlockBody, string] =
  let header = ?db.getBlockHeader(blockHash)
  db.getBlockBody(header)

proc getEthBlock*(
    db: CoreDbTxRef;
    hash: Hash32;
      ): Result[EthBlock, string] =
  var
    header = ?db.getBlockHeader(hash)
    blockBody = ?db.getBlockBody(header)
  ok(EthBlock.init(move(header), move(blockBody)))

proc getEthBlock*(
    db: CoreDbTxRef;
    blockNumber: BlockNumber;
      ): Result[EthBlock, string] =
  var
    header = ?db.getBlockHeader(blockNumber)
    blockBody = ?db.getBlockBody(header)
  ok(EthBlock.init(move(header), move(blockBody)))

proc getUncleHashes*(
    db: CoreDbTxRef;
    blockHashes: openArray[Hash32];
      ): Result[seq[Hash32], string] =
  var res: seq[Hash32]
  for blockHash in blockHashes:
    let header = ?db.getBlockHeader(blockHash)
    let uncles = ?db.getUncles(header.ommersHash)

    res &= uncles.mapIt(it.computeBlockHash())
  ok(res)

proc getUncleHashes*(
    db: CoreDbTxRef;
    header: Header;
      ): Result[seq[Hash32], string] =
  if header.ommersHash != EMPTY_UNCLE_HASH:
    return ok(default(seq[Hash32]))

  wrapRlpException "getUncleHashes":
    let
      key = genericHashKey(header.ommersHash)
      encodedUncles = db.get(key).valueOr:
        if error.error != KvtNotFound:
          warn "getUncleHashes()", ommersHash=header.ommersHash, error=($$error)
        return ok(default(seq[Hash32]))
    return ok(rlp.decode(encodedUncles, seq[Header]).mapIt(it.computeBlockHash()))

proc getTransactionKey*(
    db: CoreDbTxRef;
    transactionHash: Hash32;
      ): Result[TransactionKey, string] =
  wrapRlpException "getTransactionKey":
    let
      txKey = transactionHashToBlockKey(transactionHash)
      tx = db.get(txKey).valueOr:
        if error.error != KvtNotFound:
          warn "getTransactionKey()", transactionHash, error=($$error)
        return ok(default(TransactionKey))
    return ok(rlp.decode(tx, TransactionKey))

proc headerExists(db: CoreDbTxRef; blockHash: Hash32): bool =
  ## Returns True if the header with the given block hash is in our DB.
  db.hasKeyRc(genericHashKey(blockHash).toOpenArray).valueOr:
    if error.error != KvtNotFound:
      warn "headerExists()", blockHash, error=($$error)
    return false
  # => true/false

proc setHead*(
    db: CoreDbTxRef;
    blockHash: Hash32;
      ): Result[void, string] =
  let canonicalHeadHash = canonicalHeadHashKey()
  let encodedHash = RlpBuf.encode(blockHash)
  db.put(canonicalHeadHash, encodedHash.data()).isOkOr:
    return err($$error)
  ok()

proc setHead*(
    db: CoreDbTxRef;
    header: Header;
    headerHash: Hash32;
      ): Result[void, string] =
  let encodedHeader = RlpBuf.encode(header)
  db.put(genericHashKey(headerHash), encodedHeader).isOkOr:
    return err($$error)
  let canonicalHeadHash = canonicalHeadHashKey()
  let encodedHash = RlpBuf.encode(headerHash)
  db.put(canonicalHeadHash, encodedHash).isOkOr:
    return err($$error)
  ok()

proc setFirstBlockHash*(
    db: CoreDbTxRef;
    firstHash: Hash32;
      ): Result[void, string] =
  ## Stores the block hash of the header on the database where history starts
  ## if it was curbed. If the argument `firstHash` referres to Genesis, an
  ## error will be returned.
  if firstHash == ?db.getBlockHash(BlockNumber 0):
    return err("Genesis hash not accepted as first hash")
  let encodedHash = RlpBuf.encode(firstHash)
  db.put(firstBlockHashKey(), encodedHash).isOkOr:
    return err($$error)
  ok()

proc persistReceipts*(
    db: CoreDbTxRef;
    receiptsRoot: Hash32;
    receipts: openArray[StoredReceipt];
      ) =
  const info = "persistReceipts()"
  if receipts.len == 0:
    return

  for idx, rec in receipts:
    let key = hashIndexKey(receiptsRoot, idx.uint16)
    let encodedRec = RlpBuf.encode(rec)
    db.put(key, encodedRec).isOkOr:
      warn info, idx, error=($$error)

proc getReceipts*(
    db: CoreDbTxRef;
    receiptsRoot: Hash32;
      ): Result[seq[StoredReceipt], string] =
  wrapRlpException "getReceipts":
    var receipts = newSeq[StoredReceipt]()
    for r in db.getReceipts(receiptsRoot):
      receipts.add(r)
    return ok(move(receipts))

proc getReceiptByIndex*(
    db: CoreDbTxRef;
    receiptsRoot: Hash32;
    index: uint16;
      ): Result[StoredReceipt, string] =
  const
    info = "getReceiptByIndex()"

  let key = hashIndexKey(receiptsRoot, index)
  let data = db.getOrEmpty(key).valueOr:
    return err($$error)
  if data.len == 0:
    return err("receipt data is empty for root=" & $receiptsRoot & " and index=" & $index)

  wrapRlpException info:
    return ok(rlp.decode(data, StoredReceipt))

proc persistScore(
    db: CoreDbTxRef;
    blockHash: Hash32;
    score: UInt256
      ): Result[void, string] =
  const
    info = "persistScore"
  let
    scoreKey = blockHashToScoreKey(blockHash)
  let encodedScore = RlpBuf.encode(score)
  db.put(scoreKey, encodedScore).isOkOr:
    return err(info & ": " & $$error)
  ok()

proc persistHeader*(
    db: CoreDbTxRef;
    blockHash: Hash32;
    header: Header;
    startOfHistory = GENESIS_PARENT_HASH;
    numberToHash = true;
      ): Result[void, string] =
  const
    info = "persistHeader"
  let
    isStartOfHistory = header.parentHash == startOfHistory

  if not isStartOfHistory and not db.headerExists(header.parentHash):
    return err(info & ": parent header missing number " & $header.number)

  let encodedHeader = RlpBuf.encode(header)
  db.put(genericHashKey(blockHash), encodedHeader).isOkOr:
    return err(info & ": " & $$error)

  let
    parentScore = if isStartOfHistory:
      0.u256
    else:
      db.getScore(header.parentHash).valueOr:
        # TODO it's slightly wrong to fail here and leave the block in the db,
        #      but this code is going away soon enough
        return err(info & ": cannot get score")

    score = parentScore + header.difficulty
  # After EIP-3675, difficulty is set to 0 but we still save the score for
  # each block to simplify totalDifficulty reporting
  # TODO get rid of this and store a single value
  ?db.persistScore(blockHash, score)
  if numberToHash:
    db.addBlockNumberToHashLookup(header.number, blockHash)
  ok()

proc persistHeaderAndSetHead*(
    db: CoreDbTxRef;
    blockHash: Hash32;
    header: Header;
    startOfHistory = GENESIS_PARENT_HASH;
      ): Result[void, string] =
  ?db.persistHeader(blockHash, header, startOfHistory)

  if header.parentHash != startOfHistory:
    let
      canonicalHash = ?db.getCanonicalHeaderHash()
      canonScore = db.getScore(canonicalHash).valueOr:
        return err("cannot load canon score")
      # TODO no need to load score from database _really_, but this code is
      #      hopefully going away soon
      score = db.getScore(blockHash).valueOr:
        return err("cannot load score")
    if score <= canonScore:
      return ok()

  db.setHead(blockHash)

proc persistHeaderAndSetHead*(
    db: CoreDbTxRef;
    header: Header;
    startOfHistory = GENESIS_PARENT_HASH;
      ): Result[void, string] =
  let
    blockHash = header.computeBlockHash
  db.persistHeaderAndSetHead(blockHash, header, startOfHistory)

proc persistUncles*(db: CoreDbTxRef, ommersHash: Hash32, uncles: openArray[Header]) =
  ## Persists the list of uncles to the database.
  ## Returns the uncles hash.
  let enc = RlpBuf.encode(uncles)
  db.put(genericHashKey(ommersHash), enc).isOkOr:
    warn "persistUncles()", ommersHash, error=($$error)

proc persistWitness*(
    db: CoreDbTxRef;
    blockHash: Hash32;
    witness: Witness;
      ): Result[void, string] =
  var encodedWitness = witness.encode()
  db.put(blockHashToWitnessKey(blockHash), encodedWitness).isOkOr:
    return err("persistWitness: " & $$error)
  ok()

proc getWitness*(
    db: CoreDbTxRef;
    blockHash: Hash32;
      ): Result[Witness, string] =
  let witnessBytes = db.get(blockHashToWitnessKey(blockHash)).valueOr:
    return err("getWitness: " & $$error)

  Witness.decode(witnessBytes)

const
  codeOnlyRecord = 0'u8
  codeWithJumpdestsRecord = 1'u8

func recordCodeLen(data: openArray[byte]): int =
  let payloadLen = data.len - 1
  if data[0] == codeWithJumpdestsRecord:
    payloadLen * 8 div 9
  else:
    payloadLen

func encodeCodeRecord*(value: var seq[byte], code, jumpdests: openArray[byte]) =
  doAssert jumpdests.len == 0 or jumpdests.len == (code.len + 7) div 8
  value.setLen(1 + code.len + jumpdests.len)
  value[0] = if jumpdests.len == 0: codeOnlyRecord else: codeWithJumpdestsRecord
  assign(value.toOpenArray(1, code.len), code)
  assign(value.toOpenArray(1 + code.len, value.high), jumpdests)

proc persistCodeByHash*(
    db: CoreDbTxRef, codeHash: Hash32, code, jumpdests: openArray[byte]
): Result[void, string] =
  if code.len == 0:
    return err("persistCodeByHash: empty code")

  var value: seq[byte]
  value.encodeCodeRecord(code, jumpdests)
  db.put(contractCodeKey(codeHash), value).isOkOr:
    return err("persistCodeByHash: " & $$error)

  ok()

proc persistCodeByHash*(
    db: CoreDbTxRef, codeHash: Hash32, code: openArray[byte]
): Result[void, string] =
  db.persistCodeByHash(codeHash, code, EmptyBlob)

proc getStoredCode(
    db: CoreDbTxRef,
    codeHash: Hash32,
    withJumpdests: static bool,
    jumpdests: var seq[byte],
): Result[seq[byte], string] =
  var
    code {.threadvar.}: seq[byte]
    bitmap {.threadvar.}: seq[byte]
  let onData = proc(data: openArray[byte]) {.nimcall.} =
    let codeLen = recordCodeLen(data)
    code = @(data.toOpenArray(1, codeLen))
    when withJumpdests:
      bitmap = @(data.toOpenArray(1 + codeLen, data.high))

  let found = db.get(contractCodeKey(codeHash), onData)
  if found.isOk:
    jumpdests = move(bitmap)
    ok(move(code))
  else:
    jumpdests.setLen(0)
    var rc = db.get(legacyContractHashKey(codeHash))
    if rc.isErr:
      err("getCodeByHash: " & $$rc.error)
    else:
      ok(move(rc.value))

type CodeDataProc* = proc(code, jumpdests: openArray[byte]) {.nimcall, gcsafe, raises: [].}

proc getCodeRecord*(db: CoreDbTxRef, codeHash: Hash32, onCode: CodeDataProc): bool =
  var cb {.threadvar.}: CodeDataProc
  cb = onCode
  let onData = proc(data: openArray[byte]) {.nimcall.} =
    let codeLen = recordCodeLen(data)
    cb(data.toOpenArray(1, codeLen), data.toOpenArray(1 + codeLen, data.high))
  db.get(contractCodeKey(codeHash).toOpenArray, onData).isOk

proc getCodeByHash*(
    db: CoreDbTxRef, codeHash: Hash32, jumpdests: var seq[byte]
): Result[seq[byte], string] =
  db.getStoredCode(codeHash, withJumpdests = true, jumpdests)

proc getCodeByHash*(db: CoreDbTxRef, codeHash: Hash32): Result[seq[byte], string] =
  var jumpdests: seq[byte]
  db.getStoredCode(codeHash, withJumpdests = false, jumpdests)

proc getCodeLenByHash*(db: CoreDbTxRef, codeHash: Hash32): Result[int, string] =
  var codeLen {.threadvar.}: int
  let onData = proc(data: openArray[byte]) {.nimcall.} =
    codeLen = recordCodeLen(data)

  let found = db.get(contractCodeKey(codeHash), onData)
  if found.isOk:
    return ok(codeLen)

  let len = db.len(legacyContractHashKey(codeHash).toOpenArray).valueOr:
    return err("getCodeLenByHash: " & $$error)

  ok(len)

proc setChainTail*(
    db: CoreDbTxRef;
    blockNumber: BlockNumber;
      ) =
  const info = "setChainTail()"
  let value = blockNumber.toBytesLE()
  db.put(tailIdKey(), value).isOkOr:
    warn info, blockNumber, error=($$error)

proc getChainTail*(
    db: CoreDbTxRef;
      ): BlockNumber =
  let
    key = tailIdKey()
    blkNum = db.get(key.toOpenArray).valueOr:
      return BlockNumber(0)

  BlockNumber(uint64.fromBytesLE(blkNum))

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
