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
  pkg/chronicles,
  pkg/chronos,
  pkg/unittest2,
  testutils,
  std/[heapqueue, os, sets, strutils, tempfiles],
  eth/common/blocks_rlp,
  eth/rlp,
  ../execution_chain/common,
  ../execution_chain/conf,
  ../execution_chain/utils/utils,
  ../execution_chain/core/chain/forked_chain,
  ../execution_chain/core/block_import,
  ../execution_chain/core/tx_pool,
  ../execution_chain/core/tx_hash,
  ./transaction/tx_sender,
  ../execution_chain/core/chain/forked_chain/chain_desc,
  ../execution_chain/core/chain/forked_chain/chain_serialize,
  ../execution_chain/core/chain/forked_chain/chain_branch,
  ../execution_chain/db/ledger,
  ../execution_chain/db/storage_types,
  ../execution_chain/db/tx_frame_db,
  ../execution_chain/evm/[state, types],
  ../execution_chain/db/core_db/memory_only,
  ../execution_chain/db/core_db/persistent,
  ../execution_chain/db/opts,
  ../execution_chain/history/db/ere_db,
  ../execution_chain/db/fcu_db,
  ../execution_chain/rpc/rpc_utils,
  ./test_forked_chain/chain_debug

from web3/eth_api_types import blockId

const
  genesisFile = "tests/customgenesis/cancun123.json"
  senderAddr  = address"73cf19657412508833f618a15e8251306b3e6ee5"
  sourcePath  = currentSourcePath.rsplit({DirSep, AltSep}, 1)[0]

type
  TestEnv = object
    config: ExecutionClientConf
    params: NetworkParams

proc setupEnv(): TestEnv =
  let
    config = makeConfig(@[
      "--network:" & genesisFile
    ])
    params = config.computeNetworkParams()

  TestEnv(config: config, params: params)

proc newCom(env: TestEnv): CommonRef =
  CommonRef.new(
      newCoreDbRef DefaultDbMemory,
      env.params,
    )

proc newCom(env: TestEnv, db: CoreDbRef): CommonRef =
  CommonRef.new(
      db,
      env.params
    )

proc makeBlk(txFrame: CoreDbTxRef, number: BlockNumber, parentBlk: Block): Block =
  template parent(): Header =
    parentBlk.header

  var wds = newSeqOfCap[Withdrawal](number.int)
  for i in 0..<number:
    wds.add Withdrawal(
      index: i,
      validatorIndex: 1,
      address: senderAddr,
      amount: 1,
    )

  let ledger = LedgerRef.init(txFrame)
  defer: ledger.dispose()
  for wd in wds:
    ledger.addBalance(wd.address, wd.weiAmount, checkEmptyAccount = false)

  ledger.persist(clearEmptyAccounts = false)

  let wdRoot = calcWithdrawalsRoot(wds)
  let body = BlockBody(
    withdrawals: Opt.some(move(wds))
  )

  let header = Header(
    number     : number,
    parentHash : parent.computeBlockHash,
    difficulty : 0.u256,
    timestamp  : parent.timestamp + 1,
    gasLimit   : parent.gasLimit,
    stateRoot  : ledger.getStateRoot(),
    transactionsRoot     : parent.txRoot,
    baseFeePerGas  : parent.baseFeePerGas,
    receiptsRoot   : parent.receiptsRoot,
    ommersHash     : parent.ommersHash,
    withdrawalsRoot: Opt.some(wdRoot),
    blobGasUsed    : parent.blobGasUsed,
    excessBlobGas  : parent.excessBlobGas,
    parentBeaconBlockRoot: parent.parentBeaconBlockRoot,
  )

  Block.init(header, body)

proc makeBlk(txFrame: CoreDbTxRef, number: BlockNumber, parentBlk: Block, extraData: byte): Block =
  var blk = txFrame.makeBlk(number, parentBlk)
  blk.header.extraData = toExtraData([extraData])
  blk

template checkHeadHash(chain: ForkedChainRef, hashParam: Hash32) =
  # The head is FC state, the canonical head on disk is the base
  let headHash = hashParam
  check chain.fcuHead.hash == headHash
  check chain.headerByHash(headHash).isOk
  let res = chain.baseTxFrame.getCanonicalHeaderHash()
  check res.isOk
  if res.isErr:
    debugEcho "Canonical head hash should exists: ", res.error
  else:
    check res.get == chain.baseHash

func blockHash(x: Block): Hash32 =
  x.header.computeBlockHash

proc wdWritten(c: ForkedChainRef, blk: Block): int =
  if blk.header.withdrawalsRoot.isSome:
    let txFrame = c.txFrame(blk.blockHash)
    txFrame.getWithdrawals(blk.header.withdrawalsRoot.get).
      expect("withdrawals exists").len
  else:
    0

proc patchParentIndex(txFrame: CoreDbTxRef, numBlocks: int, badIndex: uint): bool =
  ## Rewrite the first serialized block index entry that has a parent so that
  ## its parent slot points out of range -- mimics a corrupted FC state on
  ## disk. Mirrors the private `blockIndexKey` template of chain_serialize.
  for i in 0..<numBlocks:
    let
      key = fcStateKey((i+1).uint)
      data = txFrame.get(key.toOpenArray).valueOr:
        continue
    var
      header: Header
      blockHash: Hash32
      parentIndex: uint
    try:
      var r = rlpFromBytes(data)
      r.tryEnterList()
      r.read(header)
      r.read(blockHash)
      r.read(parentIndex)
    except RlpError as exc:
      debugEcho "PATCH PARENT INDEX FAIL: ", exc.msg
      return false

    if parentIndex == 0:
      # The base block, it has no parent to corrupt
      continue

    return txFrame.put(
      key.toOpenArray, RlpBuf.encode((header, blockHash, badIndex)).data()
    ).isOk

  false

proc snapshotRejected(com: CommonRef, chain: ForkedChainRef): bool =
  ## Save `chain` as it is, then check that a restart refuses the snapshot
  ## and stays at base
  if chain.serialize(chain.baseTxFrame).isErr:
    return false
  let fc = ForkedChainRef.init(com)
  fc.deserialize().isErr and fc.hashToBlock.len == 1 and fc.latest == fc.base

func frameInMemory(c: ForkedChainRef, blk: Block): bool =
  let b = c.hashToBlock.getOrDefault(blk.blockHash)
  not b.isNil and b.txFrame.hasSnapshot

proc hasFrameBlob(c: ForkedChainRef, blk: Block): bool =
  c.baseTxFrame.hasKey(txFrameKey(blk.blockHash).toOpenArray)

proc stateRootOf(c: ForkedChainRef, blk: Block): Hash32 =
  c.txFrame(blk.blockHash).getStateRoot().expect("state root")

func checkFinalizedMarkers(fc: ForkedChainRef, finalizedHash: Hash32): bool =
  let finBlk =
    try:
      fc.hashToBlock[finalizedHash]
    except KeyError:
      return false

  var expected: HashSet[Hash32]
  for it in ancestors(finBlk):
    expected.incl it.hash

  for h, b in fc.hashToBlock:
    let expectedFinalized = h in expected
    if b.isFinalized != expectedFinalized:
      debugEcho "finalized marker mismatch: block ", b.number,
        " isFinalized=", b.isFinalized, " expected=", expectedFinalized
      return false

  true

template checkImportBlock(chain, blk) =
  let res = waitFor chain.importBlock(blk)
  check res.isOk
  if res.isErr:
    debugEcho "IMPORT BLOCK FAIL: ", res.error.msg
    debugEcho "Block Number: ", blk.header.number

template checkImportBlockErr(chain, blk) =
  let res = waitFor chain.importBlock(blk)
  check res.isErr
  if res.isOk:
    debugEcho "IMPORT BLOCK SHOULD FAIL"
    debugEcho "Block Number: ", blk.header.number

template checkVerdict(chain, blk, expected) =
  ## Import `blk` and assert the `FC` classified it as `expected` (the ok-side
  ## verdict the block syncer relies on: `Valid` / `AlreadyObserved`).
  let res = waitFor chain.importBlock(blk)
  check res.isOk
  if res.isOk:
    check res.value == expected
    if res.value != expected:
      debugEcho "VERDICT mismatch blk#", blk.header.number,
        " expected ok(", expected, ") got ok(", res.value, ")"
  else:
    debugEcho "VERDICT mismatch blk#", blk.header.number,
      " expected ok(", expected, ") got err(", res.error.kind, "): ", res.error.msg

template checkVerdictErr(chain, blk, expected) =
  ## Import `blk` and assert the `FC` classified the failure as `expected` (the
  ## err-side verdict the syncer branches on: `Orphaned` / `MissingParent` =
  ## benign re-anchor, `Invalid` = bad block / zombie peer).
  let res = waitFor chain.importBlock(blk)
  check res.isErr
  if res.isErr:
    check res.error.kind == expected
    if res.error.kind != expected:
      debugEcho "VERDICT mismatch blk#", blk.header.number,
        " expected err(", expected, ") got err(", res.error.kind, "): ", res.error.msg
  else:
    debugEcho "VERDICT mismatch blk#", blk.header.number,
      " expected err(", expected, ") got ok(", res.value, ")"

template checkForkChoice(chain, a, b) =
  let bHash = when typeof(b) is Hash32: b
              else: b.blockHash
  let res = chain.forkChoice(a.blockHash, bHash)
  check res.isOk
  waitFor chain.flushBaseLoop()
  if res.isErr:
    debugEcho "FORK CHOICE FAIL: ", res.error
    when typeof(b) is Hash32:
      debugEcho "Block Number: ", a.header.number, ", ", bHash
    else:
      debugEcho "Block Number: ", a.header.number, ", ", b.header.number

template checkForkChoiceErr(chain, a, b) =
  let res = chain.forkChoice(a.blockHash, b.blockHash)
  waitFor chain.flushBaseLoop()
  check res.isErr
  if res.isOk:
    debugEcho "FORK CHOICE SHOULD FAIL"
    debugEcho "Block Number: ", a.header.number, " ", b.header.number

template checkPersisted(chain, blk) =
  let res = chain.baseTxFrame.getBlockHeader(blk.blockHash)
  check res.isOk
  if res.isErr:
    debugEcho "CHECK FINALIZED FAIL: ", res.error
    debugEcho "Block Number: ", blk.header.number

suite "ForkedChainRef tests":
  var env = setupEnv()
  let
    cc = env.newCom
    genesisHash = cc.genesisHeader.computeBlockHash
    genesis = Block.init(cc.genesisHeader, BlockBody())
    baseTxFrame = cc.db.baseTxFrame()
    txFrame = baseTxFrame.txFrameBegin
  let
    blk1 = txFrame.makeBlk(1, genesis)
    blk2 = txFrame.makeBlk(2, blk1)
    blk3 = txFrame.makeBlk(3, blk2)
    dbTx = txFrame.txFrameBegin
    blk4 = dbTx.makeBlk(4, blk3)
    blk5 = dbTx.makeBlk(5, blk4)
    blk6 = dbTx.makeBlk(6, blk5)
    blk7 = dbTx.makeBlk(7, blk6)
    blk8 = dbTx.makeBlk(8, blk7)
    blk9 = dbTx.makeBlk(9, blk8)
  dbTx.dispose()
  let
    B4 = txFrame.makeBlk(4, blk3, 1.byte)
    dbTx2 = txFrame.txFrameBegin
    B5 = dbTx2.makeBlk(5, B4)
    B6 = dbTx2.makeBlk(6, B5)
    B7 = dbTx2.makeBlk(7, B6)
  dbTx2.dispose()
  let
    C5 = txFrame.makeBlk(5, blk4, 1.byte)
    C6 = txFrame.makeBlk(6, C5)
    # `txFrame` state == sum(1..6) here, so `Fk7` (a sibling of `blk7`, i.e. a
    # fork branching at `blk6`) gets a consistent post-state on import.
    fkTx = txFrame.txFrameBegin
    Fk7 = fkTx.makeBlk(7, blk6, 3.byte)
    C7 = txFrame.makeBlk(7, C6)
    F8 = txFrame.makeBlk(8, blk7, 2.byte) # height 8 blk8 branch/sibling

  fkTx.dispose()
  txFrame.dispose()

  test "newBase == oldBase":
    const info = "newBase == oldBase"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com)
    # same header twice
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    check chain.validate info & " (1)"
    # no parent
    checkImportBlockErr(chain, blk5)
    checkHeadHash chain, genesisHash
    check chain.latestHash == blk3.blockHash
    check chain.validate info & " (2)"
    # finalized > head -> error
    checkForkChoiceErr(chain, blk1, blk3)
    check chain.validate info & " (3)"
    # blk4 is not part of chain
    checkForkChoiceErr(chain, blk4, blk2)
    # finalized > head -> error
    checkForkChoiceErr(chain, blk1, blk2)
    # blk4 is not part of chain
    checkForkChoiceErr(chain, blk2, blk4)
    # finalized < head -> ok
    checkForkChoice(chain, blk2, blk1)
    checkHeadHash chain, blk2.blockHash
    check chain.latestHash == blk3.blockHash
    check chain.validate info & " (7)"
    # finalized == head -> ok
    checkForkChoice(chain, blk2, blk2)
    checkHeadHash chain, blk2.blockHash
    check chain.latestHash == blk3.blockHash
    check chain.baseNumber == 0'u64
    check chain.validate info & " (8)"
    # baggage written
    check chain.wdWritten(blk1) == 1
    check chain.wdWritten(blk2) == 2
    check chain.validate info & " (9)"

  test "eagerStateRoot checks the state root of finalized blocks":
    var badBlk = blk1
    badBlk.header.stateRoot = blk2.header.stateRoot
    let
      eager = ForkedChainRef.init(env.newCom(), eagerStateRoot = true)
      lazy = ForkedChainRef.init(env.newCom())
    defer: waitFor eager.flushBaseLoop()
    defer: waitFor lazy.flushBaseLoop()
    check (waitFor eager.importBlock(badBlk, finalized = true)).isErr
    check (waitFor lazy.importBlock(badBlk, finalized = true)).isOk

  # --------------------------------------------------------------------------
  # Re-org handling: these exercise the per-block verdicts the devp2p block
  # syncer relies on when a re-org arrives mid-sync. The syncer hands every
  # fetched block to the `FC` and reacts to the classification rather than
  # second-guessing it by block number, so a legitimate fork must not be
  # mistaken for a duplicate, and a duplicate must not be re-executed.
  # --------------------------------------------------------------------------

  test "reorg: duplicate block is AlreadyObserved":
    const info = "reorg AlreadyObserved"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    checkVerdict(chain, blk1, ImportOutcome.Valid)
    checkVerdict(chain, blk2, ImportOutcome.Valid)
    checkVerdict(chain, blk3, ImportOutcome.Valid)
    # Re-feeding a block already present (by hash) is recognised and not
    # re-imported - the syncer advances `topNum` without re-execution.
    checkVerdict(chain, blk1, ImportOutcome.AlreadyObserved)
    checkVerdict(chain, blk3, ImportOutcome.AlreadyObserved)
    check chain.latestHash == blk3.blockHash
    check chain.validate info

  test "reorg: sibling fork above base is Valid (new branch)":
    const info = "reorg sibling Valid"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com)
    checkVerdict(chain, blk1, ImportOutcome.Valid)
    checkVerdict(chain, blk2, ImportOutcome.Valid)
    checkVerdict(chain, blk3, ImportOutcome.Valid)
    checkVerdict(chain, blk4, ImportOutcome.Valid)
    check chain.heads.len == 1
    # A re-org arrives: B4 is a sibling of blk4 (both children of blk3) with a
    # different hash. Its parent blk3 is the in-memory common ancestor, so it is
    # accepted onto a NEW branch - not mistaken for a duplicate of blk4.
    checkVerdict(chain, B4, ImportOutcome.Valid)
    check chain.heads.len == 2
    checkVerdict(chain, B5, ImportOutcome.Valid)
    checkVerdict(chain, B6, ImportOutcome.Valid)
    checkVerdict(chain, B7, ImportOutcome.Valid)
    # The CL fork-choice can now promote the re-orged branch to the head.
    checkForkChoice(chain, B7, blk3)
    checkHeadHash chain, B7.blockHash
    check chain.latestHash == B7.blockHash
    check chain.validate info

  test "reorg: gap above finalized is MissingParent (retry, not dead)":
    const info = "reorg MissingParent"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    checkVerdict(chain, blk1, ImportOutcome.Valid)
    checkVerdict(chain, blk2, ImportOutcome.Valid)
    # blk5's parent (blk4) is absent and blk5.number is above the finalized
    # point, so it is quarantined for retry - NOT declared a dead branch. The
    # syncer treats this as a benign re-anchor (no peer penalty).
    checkVerdictErr(chain, blk5, ImportErrorKind.MissingParent)
    check chain.latestHash == blk2.blockHash
    check chain.validate info

  test "reorg: block on a finality-pruned branch is Orphaned":
    const info = "reorg Orphaned"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    checkVerdict(chain, blk1, ImportOutcome.Valid)
    checkVerdict(chain, blk2, ImportOutcome.Valid)
    checkVerdict(chain, blk3, ImportOutcome.Valid)
    checkVerdict(chain, blk4, ImportOutcome.Valid)
    checkVerdict(chain, blk5, ImportOutcome.Valid)
    checkVerdict(chain, blk6, ImportOutcome.Valid)
    checkVerdict(chain, blk7, ImportOutcome.Valid)
    # B4 is a sibling branch off blk3.
    checkVerdict(chain, B4, ImportOutcome.Valid)
    check chain.heads.len == 2
    # Finalize blk6: the B branch is not reachable from the finalized lineage
    # and is pruned from memory.
    checkForkChoice(chain, blk7, blk6)
    check chain.heads.len == 1
    # B4 is gone; its child B5 (number 5 <= finalized 6) can never link. The FC
    # declares the whole forward branch dead instead of quarantining it, so the
    # syncer drops the rest of that branch.
    checkVerdictErr(chain, B5, ImportErrorKind.Orphaned)
    check chain.validate info

  test "reorg: canonical block pruned below base is AlreadyObserved":
    const info = "reorg below-base AlreadyObserved"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    defer: waitFor chain.flushBaseLoop()
    checkVerdict(chain, blk1, ImportOutcome.Valid)
    checkVerdict(chain, blk2, ImportOutcome.Valid)
    checkVerdict(chain, blk3, ImportOutcome.Valid)
    checkVerdict(chain, blk4, ImportOutcome.Valid)
    checkVerdict(chain, blk5, ImportOutcome.Valid)
    checkVerdict(chain, blk6, ImportOutcome.Valid)
    checkVerdict(chain, blk7, ImportOutcome.Valid)
    checkVerdict(chain, blk8, ImportOutcome.Valid)
    checkVerdict(chain, blk9, ImportOutcome.Valid)
    # Finalize blk8: `base` advances and blocks below it are pruned from memory.
    # This emulates a concurrent importer (e.g. `el_sync`) finalizing the chain
    # past a stale sync target.
    checkForkChoice(chain, blk9, blk8)
    check chain.baseNumber == 6'u64
    # blk4/blk5 are canonical but no longer in memory (their parent was pruned by
    # finality). Re-importing them must not be mistaken for a dead fork: the FC
    # matches the persisted canonical marker and reports `AlreadyObserved`, so an
    # importer/syncer recognises the block as done rather than `Orphaned`.
    check blk5.header.number <= chain.baseNumber
    checkVerdict(chain, blk4, ImportOutcome.AlreadyObserved)
    checkVerdict(chain, blk5, ImportOutcome.AlreadyObserved)
    # A sibling (non-canonical) block below base still hashes differently from the
    # marker, so it is correctly rejected as Orphaned.
    checkVerdictErr(chain, B5, ImportErrorKind.Orphaned)
    check chain.validate info

  test "reorg: full branch switch keeps pre-reorg blocks observable":
    const info = "reorg full switch"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    # The lineage the syncer imported before the re-org.
    checkVerdict(chain, blk1, ImportOutcome.Valid)
    checkVerdict(chain, blk2, ImportOutcome.Valid)
    checkVerdict(chain, blk3, ImportOutcome.Valid)
    checkVerdict(chain, blk4, ImportOutcome.Valid)
    checkVerdict(chain, blk5, ImportOutcome.Valid)
    check chain.latestHash == blk5.blockHash
    # The re-org lands: it shares blk1..blk4 and diverges at C5 (sibling of
    # blk5). Each new-branch block links to its in-memory parent -> Valid.
    checkVerdict(chain, C5, ImportOutcome.Valid)
    checkVerdict(chain, C6, ImportOutcome.Valid)
    checkVerdict(chain, C7, ImportOutcome.Valid)
    check chain.heads.len == 2
    # The CL promotes the C branch.
    checkForkChoice(chain, C7, blk4)
    checkHeadHash chain, C7.blockHash
    check chain.latestHash == C7.blockHash
    # The pre-reorg blocks are still in memory (above the finalized point), so
    # re-feeding them is a no-op rather than a re-execution or an error.
    checkVerdict(chain, blk4, ImportOutcome.AlreadyObserved)
    checkVerdict(chain, blk5, ImportOutcome.AlreadyObserved)
    check chain.validate info

  test "newBase on activeBranch":
    const info = "newBase on activeBranch"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, blk4)
    check chain.validate info & " (1)"
    # newbase == head
    checkForkChoice(chain, blk7, blk6)
    check chain.validate info & " (2)"
    checkHeadHash chain, blk7.blockHash
    check chain.latestHash == blk7.blockHash
    check chain.heads.len == 1
    check chain.wdWritten(blk7) == 7
    # head - baseDistance must been persisted
    checkPersisted(chain, blk3)

    # Finalized is FC state, carried by the blocks' finalized markers
    check checkFinalizedMarkers(chain, blk6.blockHash)

    # make sure aristo not wipe out baggage
    check chain.wdWritten(blk3) == 3
    check chain.validate info & " (9)"

  test "newBase between oldBase and head":
    const info = "newBase between oldBase and head"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    check chain.validate info & " (1)"
    checkForkChoice(chain, blk7, blk6)
    check chain.validate info & " (2)"
    checkHeadHash chain, blk7.blockHash
    check chain.latestHash == blk7.blockHash
    check chain.heads.len == 1
    check chain.wdWritten(blk6) == 6
    check chain.wdWritten(blk7) == 7
    # head - baseDistance must been persisted
    checkPersisted(chain, blk3)
    # make sure aristo not wipe out baggage
    check chain.wdWritten(blk3) == 3
    check chain.validate info & " (9)"

  test "newBase == oldBase, fork and stay on that fork":
    const info = "newBase == oldBase, fork .."
    let com = env.newCom()
    let chain = ForkedChainRef.init(com)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, B5)
    checkImportBlock(chain, B6)
    checkImportBlock(chain, B7)
    check chain.validate info & " (1)"
    checkForkChoice(chain, B7, B5)
    checkHeadHash chain, B7.blockHash
    check chain.latestHash == B7.blockHash
    check chain.baseNumber == 0'u64
    check chain.heads.len == 1 # B become canonical
    check chain.hashToBlock.len == 8 # 0,1,2,3,B4,B5,B6,B7
    check chain.validate info & " (9)"

  test "newBase move forward, fork and stay on that fork":
    const info = "newBase move forward, fork .."
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, B5)
    checkImportBlock(chain, B6)
    checkImportBlock(chain, B7)
    checkImportBlock(chain, B4)
    check chain.validate info & " (1)"
    checkForkChoice(chain, B6, B4)
    check chain.validate info & " (2)"
    checkHeadHash chain, B6.blockHash
    check chain.latestHash == B7.blockHash
    check chain.baseNumber == 3'u64
    check chain.heads.len == 1
    check chain.validate info & " (9)"

  test "newBase on shorter canonical arc, remove oldBase branches":
    const info = "newBase on shorter canonical, remove oldBase branches"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, B5)
    checkImportBlock(chain, B6)
    checkImportBlock(chain, B7)
    check chain.validate info & " (1)"
    checkForkChoice(chain, B7, B6)
    check chain.validate info & " (2)"
    checkHeadHash chain, B7.blockHash
    check chain.latestHash == B7.blockHash
    check chain.baseNumber == 4'u64
    check chain.heads.len == 1
    check chain.validate info & " (9)"

  test "newBase on curbed non-canonical arc":
    const info = "newBase on curbed non-canonical .."
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 5, persistBatchSize = 1)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, B5)
    checkImportBlock(chain, B6)
    checkImportBlock(chain, B7)
    check chain.validate info & " (1)"
    checkForkChoice(chain, B7, B5)
    check chain.validate info & " (2)"
    checkHeadHash chain, B7.blockHash
    check chain.latestHash == B7.blockHash
    check chain.baseNumber > 0
    check chain.baseNumber < B4.header.number
    check chain.heads.len == 1
    check chain.validate info & " (9)"

  test "base auto-forward below a higher finalized marker keeps a valid latest":
    # Regression: auto-forward `updateFinalized` must not prune `c.latest` when
    # `base` lands below a finalized marker planted by an earlier `forkChoice`.
    # Previously this aborted with `candidate.isNil.not` at
    # forked_chain.nim:updateFinalized (see the base auto-forward branch of
    # `validateBlock`).
    const info = "base auto-forward below higher finalized marker"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 5, persistBatchSize = 1)
    defer: waitFor chain.flushBaseLoop()
    # Canonical chain blk1..blk7
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    # Fork branching at blk6 (sibling of blk7) -> a second head survives pruning.
    checkImportBlock(chain, Fk7)
    check chain.heads.len == 2

    # Finalize blk6 (within baseDistance of the head): plants finalized markers
    # up to blk6 while base only moves to blk2, so blk3..blk6 markers sit above
    # base. Both heads stay reachable from blk6.
    checkForkChoice(chain, blk7, blk6)
    check chain.validate info & " (1)"
    check chain.baseNumber == 2'u64
    check chain.heads.len == 2

    # Announce blk9 as finalized before it is imported: sets `pendingFCU` so a
    # later fresh import of blk9 raises `latestFinalized` and arms auto-forward.
    checkForkChoiceErr(chain, blk7, blk9)

    checkImportBlock(chain, blk8)
    # Importing blk9 resolves pendingFCU (latestFinalized = 9) and triggers the
    # base auto-forward path with base == blk4, which is below the blk6 marker.
    checkImportBlock(chain, blk9)

    check chain.validate info & " (2)"
    check chain.latestHash == blk9.blockHash
    check chain.baseNumber > 0
    check chain.validate info & " (9)"

  test "newBase == oldBase, fork and return to old chain":
    const info = "newBase == oldBase, fork .."
    let com = env.newCom()
    let chain = ForkedChainRef.init(com)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, B5)
    checkImportBlock(chain, B6)
    checkImportBlock(chain, B7)
    check chain.validate info & " (1)"
    checkForkChoice(chain, blk7, blk5)
    check chain.validate info & " (2)"
    checkHeadHash chain, blk7.blockHash
    check chain.latestHash == blk7.blockHash
    check chain.baseNumber == 0'u64
    check chain.heads.len == 1
    check chain.validate info & " (9)"

  test "newBase on activeBranch, fork and return to old chain":
    const info = "newBase on activeBranch, fork .."
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, B5)
    checkImportBlock(chain, B6)
    checkImportBlock(chain, B7)
    checkImportBlock(chain, blk4)
    check chain.validate info & " (1)"
    checkForkChoice(chain, blk7, blk6)
    check chain.validate info & " (2)"
    checkHeadHash chain, blk7.blockHash
    check chain.latestHash == blk7.blockHash
    check chain.heads.len == 1
    check chain.base.number == 4
    check chain.validate info & " (9)"

  test "newBase on shorter canonical arc, discard arc with oldBase" &
       " (ign dup block)":
    const info = "newBase on shorter canonical .."
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, B5)
    checkImportBlock(chain, B6)
    checkImportBlock(chain, B7)
    checkImportBlock(chain, blk4)
    check chain.validate info & " (1)"
    checkForkChoice(chain, B7, B5)
    check chain.validate info & " (2)"
    checkHeadHash chain, B7.blockHash
    check chain.latestHash == B7.blockHash
    check chain.baseNumber == 4'u64
    check chain.heads.len == 1
    check chain.validate info & " (9)"

  test "newBase on longer canonical arc, discard new branch":
    const info = "newBase on longer canonical .."
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, B5)
    checkImportBlock(chain, B6)
    checkImportBlock(chain, B7)
    check chain.validate info & " (1)"
    checkForkChoice(chain, blk7, blk5)
    check chain.validate info & " (2)"
    checkHeadHash chain, blk7.blockHash
    check chain.latestHash == blk7.blockHash
    check chain.baseNumber > 0
    check chain.baseNumber < blk5.header.number
    check chain.heads.len == 1
    check chain.validate info & " (9)"

  test "headerByNumber":
    const info = "headerByNumber"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, B5)
    checkImportBlock(chain, B6)
    checkImportBlock(chain, B7)
    check chain.validate info & " (1)"
    checkForkChoice(chain, blk7, blk5)
    check chain.validate info & " (2)"
    # cursor
    check chain.headerByNumber(8).isErr
    check chain.headerByNumber(7).expect("OK").number == 7
    check chain.headerByNumber(7).expect("OK").computeBlockHash == blk7.blockHash
    # from db
    check chain.headerByNumber(3).expect("OK").number == 3
    check chain.headerByNumber(3).expect("OK").computeBlockHash == blk3.blockHash
    # base
    check chain.headerByNumber(4).expect("OK").number == 4
    check chain.headerByNumber(4).expect("OK").computeBlockHash == blk4.blockHash
    # from cache
    check chain.headerByNumber(5).expect("OK").number == 5
    check chain.headerByNumber(5).expect("OK").computeBlockHash == blk5.blockHash
    check chain.validate info & " (9)"

  test "3 branches, alternating imports":
    const info = "3 branches, alternating imports"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, B5)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, C5)
    checkImportBlock(chain, B6)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, C6)
    checkImportBlock(chain, B7)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, C7)
    check chain.validate info & " (1)"
    check chain.latestHash == C7.blockHash
    check chain.latestNumber == 7'u64
    check chain.heads.len == 3
    checkForkChoice(chain, B7, blk3)
    check chain.validate info & " (2)"
    check chain.heads.len == 3
    checkForkChoice(chain, B7, B6)
    check chain.validate info & " (2)"
    check chain.heads.len == 1

  test "importing blocks with new CommonRef and FC instance, 3 blocks":
    const info = "importing blocks with new CommonRef and FC instance, 3 blocks"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 0, persistBatchSize = 1)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkForkChoice(chain, blk3, blk3)
    check chain.validate info & " (1)"
    let cc = env.newCom(com.db)
    let fc = ForkedChainRef.init(cc, baseDistance = 0, persistBatchSize = 1)
    checkHeadHash fc, blk3.blockHash
    checkImportBlock(fc, blk4)
    checkForkChoice(fc, blk4, blk4)
    check chain.validate info & " (2)"

  test "importing blocks with new CommonRef and FC instance, 1 block":
    const info = "importing blocks with new CommonRef and FC instance, 1 block"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 0, persistBatchSize = 1)
    checkImportBlock(chain, blk1)
    checkForkChoice(chain, blk1, blk1)
    check chain.validate info & " (1)"
    let cc = env.newCom(com.db)
    let fc = ForkedChainRef.init(cc, baseDistance = 0, persistBatchSize = 1)
    checkHeadHash fc, blk1.blockHash
    checkImportBlock(fc, blk2)
    checkForkChoice(fc, blk2, blk2)
    check chain.validate info & " (2)"

  test "latestBlock returns err when the block body is not in the db":
    # An `Era1`/`Era` import stores headers and state but no transaction bodies,
    # see `persistBlocks()` without `PersistTransactions`. Loading such a block
    # as `base`/`latest` must surface an error, not take the node down.
    const info = "latestBlock without body"
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com, baseDistance = 0, persistBatchSize = 1)
    checkImportBlock(chain, blk1)
    checkForkChoice(chain, blk1, blk1)
    check chain.validate info & " (1)"

    # Write a header that claims transactions but store none of them, and make
    # it the saved state block -- exactly what an `Era` import leaves behind.
    var header = blk1.header
    header.number = 2
    header.parentHash = blk1.blockHash
    header.timestamp = blk1.header.timestamp + 1
    header.transactionsRoot =
      hash32"0x38abf3ae5e933b7856447028d7fe8928f1a51b57fa657079203d31a217b81e9b"

    let
      txFrame = com.db.baseTxFrame()
      headerHash = header.computeBlockHash
    check txFrame.persistHeaderAndSetHead(headerHash, header).isOk
    txFrame.checkpoint(header.number, skipSnapshot = true)
    com.db.persist(txFrame)

    let fc = ForkedChainRef.init(env.newCom(com.db),
      baseDistance = 0, persistBatchSize = 1)
    check fc.latestNumber == 2
    check fc.latestHash == headerHash

    # Before the fix these raised a `ResultDefect`, killing the process.
    check fc.latestBlock.isErr
    check fc.blockFromTag(blockId("latest")).isErr

  test "newBase move forward, greater than persistBatchSize":
    const info = "newBase move forward, greater than persistBatchSize"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 2)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)

    check chain.validate info & " (1)"
    checkForkChoice(chain, blk7, blk4)
    check chain.validate info & " (2)"

    checkHeadHash chain, blk7.blockHash
    check chain.latestHash == blk7.blockHash

    check chain.baseNumber == 4'u64
    check chain.heads.len == 1
    check chain.validate info & " (9)"

  test "newBase move forward, equal persistBatchSize":
    const info = "newBase move forward, equal persistBatchSize"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 2)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)

    check chain.validate info & " (1)"
    checkForkChoice(chain, blk7, blk2)
    check chain.validate info & " (2)"

    checkHeadHash chain, blk7.blockHash
    check chain.latestHash == blk7.blockHash

    check chain.baseNumber == 2'u64
    check chain.heads.len == 1
    check chain.validate info & " (9)"

  test "newBase move forward, lower than persistBatchSize":
    const info = "newBase move forward, lower than persistBatchSize"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 2)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)

    check chain.validate info & " (1)"
    checkForkChoice(chain, blk7, blk1)
    check chain.validate info & " (2)"

    checkHeadHash chain, blk7.blockHash
    check chain.latestHash == blk7.blockHash

    check chain.baseNumber == 0'u64
    check chain.heads.len == 1
    check chain.validate info & " (9)"

  test "forkChoice moves finality back to an earlier block":
    const info = "finality moves back"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)

    # As `resolveFinHash` does for a finalized hash already in memory
    check chain.tryUpdatePendingFCU(blk6.blockHash, blk6.header.number)
    checkForkChoice(chain, blk7, blk6)
    check chain.finalizedHeader.number == 6'u64

    check chain.tryUpdatePendingFCU(blk1.blockHash, blk1.header.number)
    checkForkChoice(chain, blk7, blk1)
    check chain.finalizedHeader.number == 1'u64
    check chain.validate info & " (1)"

  test "an RLP import sets the head to the last imported block":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
      blocks = RlpBuf.encode(blk1) & RlpBuf.encode(blk2) & RlpBuf.encode(blk3)
    defer: waitFor chain.flushBaseLoop()
    check (waitFor importRlpBlocks(blocks, chain, finalize = false)).isOk
    checkHeadHash(chain, blk3.blockHash)

  test "an RLP import that fails part way sets the head to the last imported block":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
      # `blk3` is missing, so `blk4` does not import.
      blocks = RlpBuf.encode(blk1) & RlpBuf.encode(blk2) & RlpBuf.encode(blk4)
    defer: waitFor chain.flushBaseLoop()
    check (waitFor importRlpBlocks(blocks, chain, finalize = false)).isErr
    checkHeadHash(chain, blk2.blockHash)

  test "a fork choice update is applied when its head block is imported":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    chain.setPendingForkChoice(blk3.blockHash, blk2.blockHash, blk2.blockHash)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkHeadHash(chain, genesisHash)

    checkImportBlock(chain, blk3)
    checkHeadHash(chain, blk3.blockHash)
    check:
      chain.fcuSafe.hash == blk2.blockHash
      chain.fcuFinalized.hash == blk2.blockHash

  test "a fork choice update to an imported head replaces a pending one":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    chain.setPendingForkChoice(blk3.blockHash, zeroHash32, zeroHash32)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    check chain.forkChoice(blk2.blockHash, zeroHash32).isOk

    checkImportBlock(chain, blk3)
    checkHeadHash(chain, blk2.blockHash)

  test "newBase move forward, auto mode":
    const info = "newBase move forward, auto mode"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 2)
    check chain.forkChoice(blk7.blockHash, blk6.blockHash).isErr
    check chain.tryUpdatePendingFCU(blk6.blockHash, blk6.header.number)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    waitFor chain.flushBaseLoop()

    check chain.validate info & " (1)"

    checkHeadHash chain, blk4.blockHash
    check chain.latestHash == blk7.blockHash

    check chain.baseNumber == 4'u64
    check chain.heads.len == 1
    check chain.validate info & " (2)"

  test "newBase move forward, auto mode no forkChoice":
    const info = "newBase move forward, auto mode no forkChoice"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 2)
    defer: waitFor chain.flushBaseLoop()

    check chain.tryUpdatePendingFCU(blk5.blockHash, blk5.header.number)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)

    check chain.validate info & " (1)"

    checkHeadHash chain, genesisHash
    check chain.latestHash == blk7.blockHash

    check chain.baseNumber == 0'u64
    check chain.heads.len == 1
    check chain.validate info & " (2)"

  test "newBase move forward, auto mode, base finalized marker needed":
    const info = "newBase move forward, auto mode, base finalized marker needed"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com,
      baseDistance = 2,
      persistBatchSize = 1,
      dynamicBatchSize = false)
    check chain.forkChoice(blk8.blockHash, blk8.blockHash).isErr
    check chain.tryUpdatePendingFCU(blk8.blockHash, blk8.header.number)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, B5)
    checkImportBlock(chain, C5)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, blk8)
    waitFor chain.flushBaseLoop()

    check chain.validate info & " (1)"

    checkHeadHash chain, blk6.blockHash
    check chain.latestHash == blk8.blockHash

    check chain.baseNumber == 6'u64
    check chain.heads.len == 1
    check chain.validate info & " (2)"

  test "serialize roundtrip":
    const info = "serialize roundtrip"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com, baseDistance = 3)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, B5)
    checkImportBlock(chain, B6)
    checkImportBlock(chain, B7)
    checkImportBlock(chain, blk4)
    check chain.validate info & " (1)"
    checkForkChoice(chain, blk7, blk5)
    check chain.validate info & " (2)"
    checkHeadHash chain, blk7.blockHash
    check chain.baseNumber == 4'u64
    check chain.latestHash == blk7.blockHash
    check chain.validate info & " (3)"

    let txFrame = chain.baseTxFrame
    let src = chain.serialize(txFrame)
    if src.isErr:
      echo "FAILED TO SERIALIZE: ", src.error
    check src.isOk
    com.db.persist(txFrame)

    let fc = ForkedChainRef.init(com, baseDistance = 3)
    let rc = fc.deserialize()
    if rc.isErr:
      echo "FAILED TO DESERIALIZE: ", rc.error
    check rc.isOk

    check fc.heads.len == chain.heads.len
    check fc.hashToBlock.len == chain.hashToBlock.len

    checkHeadHash fc, blk7.blockHash
    check fc.latestHash == chain.latestHash
    check fc.validate info & " (4)"

  test "deserialize restores finalized markers":
    const info = "deserialize finalized markers"
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com, baseDistance = 3)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, blk8)
    checkImportBlock(chain, F8)
    check chain.validate info & " (1)"
    check chain.heads.len == 2

    # blk8 and F8: two non-finalized heads descended from the finalized block
    checkForkChoice(chain, blk8, blk7)
    check chain.tryUpdatePendingFCU(blk7.blockHash, 7'u64)
    check chain.validate info & " (2)"
    check chain.baseNumber == 5'u64
    check chain.heads.len == 2
    check chain.resolvedFinNumber == 7'u64
    check checkFinalizedMarkers(chain, blk7.blockHash)

    check chain.serialize(chain.baseTxFrame).isOk
    check checkFinalizedMarkers(chain, blk7.blockHash)
    com.db.persist(chain.baseTxFrame)

    let fc = ForkedChainRef.init(com, baseDistance = 3)
    check fc.deserialize().isOk

    check fc.heads.len == 2
    check fc.hashToBlock.len == chain.hashToBlock.len
    check fc.resolvedFinNumber == 7'u64
    check checkFinalizedMarkers(fc, blk7.blockHash)
    check fc.validate info & " (3)"

  test "deserialize rejects out-of-range parent index":
    const info = "deserialize out-of-range parent index"
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com, baseDistance = 3)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkForkChoice(chain, blk5, blk3)
    check chain.validate info & " (1)"

    let numBlocks = chain.hashToBlock.len
    check chain.serialize(chain.baseTxFrame).isOk
    com.db.persist(chain.baseTxFrame)

    # Simulate the on-disk corruption seen in the wild: a block index entry
    # whose parent slot points beyond the number of serialized blocks.
    check patchParentIndex(chain.baseTxFrame, numBlocks, (numBlocks + 50).uint)
    com.db.persist(chain.baseTxFrame)

    let fc = ForkedChainRef.init(com, baseDistance = 3)
    let rc = fc.deserialize()
    check rc.isErr
    if rc.isOk:
      debugEcho "DESERIALIZE SHOULD FAIL"

    # The FC must fall back to the persisted base instead of crashing
    check fc.hashToBlock.len == 1
    check fc.base == fc.latest
    check fc.heads.len == 1
    check fc.validate info & " (2)"

  test "deserialize rejects duplicate heads":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    chain.heads.add chain.heads[0]
    check snapshotRejected(com, chain)

  test "deserialize rejects a head that has a child":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    chain.heads.add chain.hashToBlock.getOrDefault(blk1.blockHash)
    check snapshotRejected(com, chain)

  test "deserialize rejects a finalized number that is not its block's":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    # Outside the tree it is valid: the finalized block can be known
    # before it is imported
    chain.latestFinalized = FcuHashAndNumber(hash: blk4.blockHash, number: 4)
    check chain.serialize(chain.baseTxFrame).isOk
    check ForkedChainRef.init(com).deserialize().isOk

    chain.latestFinalized = FcuHashAndNumber(hash: blk2.blockHash, number: 3)
    check snapshotRejected(com, chain)

  test "deserialize rejects a head or safe number that is not its block's":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkForkChoice(chain, blk2, blk1)
    chain.fcuHead = FcuHashAndNumber(hash: blk2.blockHash, number: 1)
    check snapshotRejected(com, chain)

    chain.fcuHead = FcuHashAndNumber(hash: blk2.blockHash, number: 2)
    chain.fcuSafe = FcuHashAndNumber(hash: blk1.blockHash, number: 2)
    check snapshotRejected(com, chain)

  test "startup drops the snapshot, imports never look for it":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
      db = chain.baseTxFrame
      backendDel = db.kvt.delKvpFn
    defer: waitFor chain.flushBaseLoop()
    var invalidations = 0
    db.kvt.delKvpFn = proc(key: openArray[byte]): Result[void, KvtError] =
      if key == fcStateKey(0).toOpenArray:
        inc invalidations
      backendDel(key)
    defer: db.kvt.delKvpFn = backendDel

    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    check chain.serialize(db).isOk

    # Startup as `basicServices` does it: load the snapshot, then drop it
    let restored = ForkedChainRef.init(com, baseDistance = 0, persistBatchSize = 1)
    require restored.deserialize().isOk
    check db.invalidateFcSnapshot(keepFrames = true).isOk
    check not db.hasKey(fcStateKey(0).toOpenArray)
    check not db.hasKey(fcStateKey(1).toOpenArray)

    # Import, finalize and move base without touching the snapshot keys
    let invalidationsAfterStartup = invalidations
    checkImportBlock(restored, blk3)
    checkImportBlock(restored, blk4)
    checkForkChoice(restored, blk4, blk3)
    check restored.baseNumber == 3'u64
    check invalidations == invalidationsAfterStartup

  test "snapshot invalidation failures can be retried":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
      db = chain.baseTxFrame
      backendGet = db.kvt.getKvpFn
      backendDel = db.kvt.delKvpFn
    defer: waitFor chain.flushBaseLoop()
    checkImportBlock(chain, blk1)
    check chain.serialize(db).isOk
    defer:
      db.kvt.getKvpFn = backendGet
      db.kvt.delKvpFn = backendDel

    db.kvt.getKvpFn = proc(key: openArray[byte]): Result[seq[byte], KvtError] =
      err(RdbBeDriverGetError)
    check db.invalidateFcSnapshot(keepFrames = false).isErr
    # The manifest is gone, the block entries are left for the retry
    check backendGet(fcStateKey(1).toOpenArray).isOk
    db.kvt.getKvpFn = backendGet

    db.kvt.delKvpFn = proc(key: openArray[byte]): Result[void, KvtError] =
      err(RdbBeDriverDelError)
    check db.invalidateFcSnapshot(keepFrames = false).isErr
    check db.get(fcStateKey(1).toOpenArray).isOk
    check chain.serialize(db).isErr
    db.kvt.delKvpFn = backendDel

    check db.invalidateFcSnapshot(keepFrames = false).isOk
    check db.get(fcStateKey(0).toOpenArray).isErr
    check db.get(fcStateKey(1).toOpenArray).isErr

  test "a loaded snapshot keeps the frame blobs of its blocks":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
      db = chain.baseTxFrame
    defer: waitFor chain.flushBaseLoop()
    for blk in [blk1, blk2, blk3, B4]:
      checkImportBlock(chain, blk)
    check chain.serialize(db).isOk

    let fc = ForkedChainRef.init(com)
    defer: waitFor fc.flushBaseLoop()
    require fc.deserialize().isOk
    check db.invalidateFcSnapshot(keepFrames = true).isOk
    check not db.hasKey(fcStateKey(0).toOpenArray)
    for blk in [blk1, blk2, blk3, B4]:
      check db.hasKey(txFrameKey(blk.blockHash).toOpenArray)
    checkImportBlock(fc, blk4)
    check fc.stateRootOf(blk3) == blk3.header.stateRoot

  test "a rejected snapshot drops the frame blobs of its blocks":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
      db = chain.baseTxFrame
    defer: waitFor chain.flushBaseLoop()
    for blk in [blk1, blk2, blk3, B4]:
      checkImportBlock(chain, blk)
    check chain.serialize(db).isOk
    for blk in [blk1, blk2, blk3, B4]:
      check db.hasKey(txFrameKey(blk.blockHash).toOpenArray)

    # A snapshot from an older build: the manifest does not decode
    check db.put(fcStateKey(0).toOpenArray, [1'u8]).isOk
    check ForkedChainRef.init(com).deserialize().isErr

    # Startup as `basicServices` does it. A block that is never imported
    # again (B4) must not keep its blob
    check db.invalidateFcSnapshot(keepFrames = false).isOk
    for blk in [blk1, blk2, blk3, B4]:
      check not db.hasKey(txFrameKey(blk.blockHash).toOpenArray)

  test "an interrupted snapshot invalidation is finished by the next one":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
      db = chain.baseTxFrame
      backendDel = db.kvt.delKvpFn
    defer: waitFor chain.flushBaseLoop()
    defer: db.kvt.delKvpFn = backendDel
    for blk in [blk1, blk2, blk3]:
      checkImportBlock(chain, blk)
    check chain.serialize(db).isOk
    # The base and three blocks
    check db.hasKey(fcStateKey(4).toOpenArray)

    # Stop midway, as a crash would
    db.kvt.delKvpFn = proc(key: openArray[byte]): Result[void, KvtError] =
      if key == fcStateKey(3).toOpenArray:
        return err(RdbBeDriverDelError)
      backendDel(key)
    check db.invalidateFcSnapshot(keepFrames = false).isErr
    db.kvt.delKvpFn = backendDel

    check db.invalidateFcSnapshot(keepFrames = false).isOk
    for i in 0'u64 .. 4'u64:
      check not db.hasKey(fcStateKey(i).toOpenArray)
    for blk in [blk1, blk2, blk3]:
      check not db.hasKey(txFrameKey(blk.blockHash).toOpenArray)

  test "failed serialization does not publish a partial snapshot":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
      db = chain.baseTxFrame
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkForkChoice(chain, blk2, blk1)
    check chain.serialize(db).isOk
    let backendPut = db.kvt.putKvpFn
    db.kvt.putKvpFn = proc(key, value: openArray[byte]): Result[void, KvtError] =
      if key == fcStateKey(2).toOpenArray:
        return err(DataInvalid)
      backendPut(key, value)
    check chain.serialize(db).isErr
    db.kvt.putKvpFn = backendPut
    check not db.hasKey(fcStateKey(0).toOpenArray)
    check checkFinalizedMarkers(chain, blk1.blockHash)
    check chain.serialize(db).isOk
    let restored = ForkedChainRef.init(com)
    check restored.deserialize().isOk
    check restored.latestHash == blk2.blockHash

  test "failed frame restore preserves snapshot for retry":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    check chain.serialize(chain.baseTxFrame).isOk
    let key = txFrameKey(blk2.blockHash)
    let saved = chain.baseTxFrame.get(key.toOpenArray).expect("saved frame")
    check chain.baseTxFrame.del(key.toOpenArray).isOk

    let fc = ForkedChainRef.init(com)
    check fc.deserialize().isErr
    check fc.hashToBlock.len == 1
    check fc.latest == fc.base
    check fc.baseTxFrame.hasKey(txFrameKey(blk1.blockHash).toOpenArray)
    check fc.baseTxFrame.hasKey(txFrameKey(blk3.blockHash).toOpenArray)
    check fc.baseTxFrame.put(key.toOpenArray, saved).isOk
    check fc.deserialize().isOk
    check fc.latestHash == blk3.blockHash
    check fc.wdWritten(blk3) == 3

  test "finalization removes dead block records and preserves shared payloads":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
      db = chain.baseTxFrame
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, B4)
    # Simulate an interrupted import after ownership registration but before
    # the header/body writes. Retrying must not register the same owner twice.
    let backendPut = db.kvt.putKvpFn
    let failedKey = genericHashKey(B5.blockHash)
    db.kvt.putKvpFn = proc(key, value: openArray[byte]): Result[void, KvtError] =
      if key == failedKey.toOpenArray:
        return err(DataInvalid)
      backendPut(key, value)
    check (waitFor chain.importBlock(B5)).isErr
    db.kvt.putKvpFn = backendPut
    checkImportBlock(chain, B5)
    checkImportBlock(chain, B6)
    # Exercise cleanup of a saved fork as well as its body and auxiliary data.
    check chain.serialize(db).isOk
    for b in [B4, B5, B6]:
      check db.put(blockHashToWitnessKey(b.blockHash).toOpenArray, [1'u8]).isOk
      check db.put(blockHashToBlockAccessListKey(b.blockHash).toOpenArray, [1'u8]).isOk
    # Make the fork the head before finality prunes it
    checkForkChoice(chain, B6, blk3)
    check db.getBlockHash(4).isErr # above base, looked up in memory

    checkForkChoice(chain, blk4, blk4)
    check chain.heads.len == 1
    for b in [B4, B5, B6]:
      check not chain.isInMemory(b.blockHash)
      for key in [genericHashKey(b.blockHash), blockHashToScoreKey(b.blockHash),
                  blockHashToWitnessKey(b.blockHash),
                  blockHashToBlockAccessListKey(b.blockHash), txFrameKey(b.blockHash)]:
        check not db.hasKey(key.toOpenArray)
    check not db.hasKey(withdrawalsKey(B5.header.withdrawalsRoot.get).toOpenArray)
    check not db.hasKey(withdrawalsKey(B6.header.withdrawalsRoot.get).toOpenArray)
    check chain.headerByNumber(4).expect("canonical block").computeBlockHash ==
      blk4.blockHash
    check db.getBlockHash(4).isErr
    check db.getBlockHash(5).isErr
    check db.getBlockHash(6).isErr
    check chain.wdWritten(blk4) == 4 # B4 used exactly the same withdrawals
    check db.getBlockHeader(blk1.blockHash).isOk

    check chain.serialize(db).isOk
    let restored = ForkedChainRef.init(com)
    check restored.deserialize().isOk
    check restored.hashToBlock.len == chain.hashToBlock.len
    check restored.wdWritten(blk4) == 4

  test "RocksDB restart restores forks and can prune a dead branch":
    let path = createTempDir("nimbus-fc-restart-", "")
    defer: removeDir(path)
    block:
      let
        db = AristoDbRocks.newCoreDbRef(path, DbOptions.init())
        com = env.newCom(db)
        chain = ForkedChainRef.init(com)
      defer: db.close()
      defer: waitFor chain.flushBaseLoop()
      for b in [blk1, blk2, blk3, blk4, B4, B5]:
        checkImportBlock(chain, b)
      check chain.serialize(chain.baseTxFrame).isOk
      db.persist(chain.baseTxFrame)
    block:
      let
        db = AristoDbRocks.newCoreDbRef(path, DbOptions.init())
        com = env.newCom(db)
        chain = ForkedChainRef.init(com)
      defer: db.close()
      require chain.deserialize().isOk
      check chain.heads.len == 2
      check chain.wdWritten(B5) == 5
      checkForkChoice(chain, blk4, blk4)
      check chain.baseTxFrame.getBlockHeader(B4.blockHash).isErr
      check not chain.baseTxFrame.hasKey(
        withdrawalsKey(B5.header.withdrawalsRoot.get).toOpenArray)
      check chain.wdWritten(blk4) == 4
      check chain.serialize(chain.baseTxFrame).isOk
      db.persist(chain.baseTxFrame)
    block:
      let
        db = AristoDbRocks.newCoreDbRef(path, DbOptions.init())
        com = env.newCom(db)
        chain = ForkedChainRef.init(com)
      defer: db.close()
      defer: waitFor chain.flushBaseLoop()
      require chain.deserialize().isOk
      check chain.heads.len == 1
      check chain.latestHash == blk4.blockHash
      check chain.wdWritten(blk4) == 4
      checkImportBlock(chain, blk5)

  test "isCanonicalAndFinalizedAncestor":
    const info = "isCanonicalAndFinalizedAncestor"
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com, baseDistance = 3)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, blk7)
    checkImportBlock(chain, blk8)
    checkImportBlock(chain, F8)
    check chain.validate info & " (1)"
    check chain.heads.len == 2

    # blk8 and F8: two non-finalized heads descended from the finalized block
    checkForkChoice(chain, blk8, blk7)

    let finalizedBlockHash = blk7.blockHash
    check chain.tryUpdatePendingFCU(finalizedBlockHash, 7'u64)
    check chain.validate info & " (2)"
    check chain.baseNumber == 5'u64
    check chain.heads.len == 2
    check chain.resolvedFinNumber == 7'u64
    check checkFinalizedMarkers(chain, finalizedBlockHash)

    # head below base
    check chain.isCanonicalAndFinalizedAncestor(blk4.header.number, blk4.blockHash, finalizedBlockHash) == true
    # finalizedBlockHash is unknown, use latest known finalized
    check chain.isCanonicalAndFinalizedAncestor(blk4.header.number, blk4.blockHash, C7.blockHash) == true
    # finalized ancestor
    check chain.isCanonicalAndFinalizedAncestor(blk6.header.number, blk6.blockHash, finalizedBlockHash) == true
    # head == finalized block
    check chain.isCanonicalAndFinalizedAncestor(blk7.header.number, blk7.blockHash, finalizedBlockHash) == false
    # non finalized
    check chain.isCanonicalAndFinalizedAncestor(blk8.header.number, blk8.blockHash, finalizedBlockHash) == false
    # non finalized sidechain
    check chain.isCanonicalAndFinalizedAncestor(F8.header.number, F8.blockHash, finalizedBlockHash) == false
    # head == incoming finalized block
    check chain.isCanonicalAndFinalizedAncestor(blk8.header.number, blk8.blockHash, blk8.blockHash) == false
    # head below incoming finalized block
    check chain.isCanonicalAndFinalizedAncestor(blk7.header.number, blk7.blockHash, blk8.blockHash) == true

  test "vmState cache: linear reuse, fork switch and failed import":
    const info = "vmState cache"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()

    # Linear imports keep a reusable vmState tracking the last processed block
    check chain.vmState.isNil
    checkImportBlock(chain, blk1)
    check chain.vmState.isNil.not
    check chain.vmStateBlockHash == blk1.blockHash
    checkImportBlock(chain, blk2)
    check chain.vmState.isNil.not
    check chain.vmStateBlockHash == blk2.blockHash
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    check chain.vmStateBlockHash == blk4.blockHash

    # Fork switch: B4 also builds on blk3, taking the fresh vmState path,
    # then the new branch continues linearly
    checkImportBlock(chain, B4)
    check chain.vmState.isNil.not
    check chain.vmStateBlockHash == B4.blockHash
    checkImportBlock(chain, B5)
    check chain.vmStateBlockHash == B5.blockHash

    # Alternate between branches
    checkImportBlock(chain, C5)
    check chain.vmStateBlockHash == C5.blockHash
    checkImportBlock(chain, B6)
    check chain.vmStateBlockHash == B6.blockHash
    check chain.validate info & " (1)"

    # A failed import drops the cached vmState so a half-executed ledger is
    # never reused; the next valid block recovers via the fresh path
    var badBlk = B7
    badBlk.header.stateRoot = blk1.header.stateRoot
    checkImportBlockErr(chain, badBlk)
    check chain.vmState.isNil
    checkImportBlock(chain, B7)
    check chain.vmState.isNil.not
    check chain.vmStateBlockHash == B7.blockHash
    check chain.validate info & " (2)"

  test "setHead: rewind, prune branches and re-import":
    const info = "setHead"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, blk5)
    checkImportBlock(chain, blk6)
    checkImportBlock(chain, B4)
    checkImportBlock(chain, B5)
    check chain.heads.len == 2

    # A block that was never imported cannot become the head
    check chain.setHead(blk8.blockHash).isErr

    # Rewind within the canonical branch: blocks above blk4 and the whole
    # B branch are discarded
    check chain.setHead(blk4.blockHash).isOk
    checkHeadHash chain, blk4.blockHash
    check chain.latestHash == blk4.blockHash
    check chain.heads.len == 1
    check chain.hashToBlock.len == 5 # genesis .. blk4
    check chain.validate info & " (1)"

    # Discarded blocks can be imported again - they are gone, not duplicates
    checkVerdict(chain, blk5, ImportOutcome.Valid)
    checkVerdict(chain, B4, ImportOutcome.Valid)
    check chain.heads.len == 2
    check chain.latestHash == B4.blockHash
    check chain.validate info & " (2)"

    # Moving the head to a sibling branch prunes the previously canonical one
    check chain.setHead(B4.blockHash).isOk
    checkHeadHash chain, B4.blockHash
    check chain.latestHash == B4.blockHash
    check chain.heads.len == 1
    check chain.hashToBlock.len == 5 # genesis .. blk3, B4
    check chain.validate info & " (3)"

  test "setHead: cannot move below the latest finalized block":
    const info = "setHead finalized"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com)
    checkImportBlock(chain, blk1)
    checkImportBlock(chain, blk2)
    checkImportBlock(chain, blk3)
    checkImportBlock(chain, blk4)
    checkImportBlock(chain, B4)
    checkForkChoice(chain, blk4, blk3)
    check chain.validate info & " (1)"

    # blk2 is an ancestor of the finalized block blk3
    check chain.setHead(blk2.blockHash).isErr

    # The finalized block itself and descendants of it (also on a sibling
    # branch, like B4) remain valid targets
    check chain.setHead(B4.blockHash).isOk
    checkHeadHash chain, B4.blockHash
    check chain.heads.len == 1
    check chain.validate info & " (2)"

  test "snapshot invalidation keeps tx data that shares the fcState kind byte":
    # `hashIndexKey` has no kind prefix, its first byte is the root's
    let db = env.newCom().db.baseTxFrame()
    var root: Hash32
    root.data[0] = byte ord(DBKeyKind.fcState)
    check db.put(hashIndexKey(root, 0), [1'u8]).isOk
    check db.put(fcStateKey(0).toOpenArray, [1'u8]).isOk
    check db.put(fcStateKey(1).toOpenArray, [1'u8]).isOk
    check db.invalidateFcSnapshot(keepFrames = false).isOk
    check not db.hasKey(fcStateKey(0).toOpenArray)
    check not db.hasKey(fcStateKey(1).toOpenArray)
    check db.hasKey(hashIndexKey(root, 0))

  test "head markers are FC state, a restart without a snapshot starts at base":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7]:
      checkImportBlock(chain, blk)
    check chain.forkChoice(
      blk7.blockHash, blk5.blockHash, blk6.blockHash).isOk
    waitFor chain.flushBaseLoop()
    check chain.baseHash == blk4.blockHash
    check chain.fcuHead.hash == blk7.blockHash
    check chain.fcuSafe.hash == blk6.blockHash
    # The canonical head on disk follows base, the head lives in memory
    check chain.baseTxFrame.getCanonicalHeaderHash().expect("on disk") ==
      blk4.blockHash

    # Restart without a snapshot, as after a crash
    let restarted = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    check restarted.baseHash == blk4.blockHash
    check restarted.fcuHead.hash == blk4.blockHash
    check restarted.fcuSafe.hash == blk4.blockHash

  test "a restart without a snapshot does not serve blocks imported above base":
    # Import writes block data to disk right away, so after a crash the disk
    # holds blocks above base that the restarted FC does not track. A CL
    # forkchoiceUpdated to such a head must start a sync, not fail.
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com, baseDistance = 0, persistBatchSize = 1)
    for blk in [blk1, blk2, blk3, blk4, blk5, C5]:
      checkImportBlock(chain, blk)
    checkForkChoice(chain, blk5, blk3)
    check chain.baseHash == blk3.blockHash

    # Restart without a snapshot, as after a crash
    let restarted = ForkedChainRef.init(com, baseDistance = 0, persistBatchSize = 1)
    check restarted.baseHash == blk3.blockHash
    for blk in [blk4, blk5, C5]:
      check restarted.headerByHash(blk.blockHash).isErr
      check restarted.blockByHash(blk.blockHash).isErr
      check restarted.blockBodyByHash(blk.blockHash).isErr
      check restarted.payloadBodyV1ByHash(blk.blockHash).isErr
      check restarted.receiptsByBlockHash(blk.blockHash).isErr
    # Base and the canonical blocks below it are on disk
    check restarted.headerByHash(blk3.blockHash).isOk
    check restarted.headerByHash(blk2.blockHash).isOk
    check restarted.blockByHash(blk2.blockHash).isOk

    # Base moves past the untracked fork block `C5`, it is still not part of
    # the chain
    checkImportBlock(restarted, blk4)
    checkImportBlock(restarted, blk5)
    checkForkChoice(restarted, blk5, blk5)
    check restarted.baseHash == blk5.blockHash
    check restarted.headerByHash(blk5.blockHash).isOk
    check restarted.headerByHash(C5.blockHash).isErr
    check restarted.blockByHash(C5.blockHash).isErr

  test "fcu with empty fin":
    const info = "setHead finalized"
    let com = env.newCom()
    let chain = ForkedChainRef.init(com)
    checkImportBlock(chain, blk1)
    checkForkChoice(chain, genesis, default(Hash32))
    check chain.validate info & " (1)"
    check chain.latestHash == blk1.blockHash
    check chain.fcuHead.number == 0

  test "BaseVMState.reinit with per-block BAL tracker flags":
    let
      com = env.newCom()
      txFrame1 = com.db.baseTxFrame().txFrameBegin()
      vmState = BaseVMState()
    vmState.init(genesis.header, blk1.header, com, txFrame1,
      enableBalTracker = true)
    check vmState.balTracker.isNil.not

    # The ledger is clean, so reinit succeeds and rebuilds the tracker from
    # the explicit per-block flags
    let txFrame2 = txFrame1.txFrameBegin()
    check vmState.reinit(blk1.header, blk2.header, txFrame2,
      enableBalTracker = false)
    check vmState.balTracker.isNil
    check vmState.ledger.txFrame == txFrame2

    let txFrame3 = txFrame2.txFrameBegin()
    check vmState.reinit(blk2.header, blk3.header, txFrame3,
      enableBalTracker = true)
    check vmState.balTracker.isNil.not
    check vmState.ledger.txFrame == txFrame3

    vmState.dispose()

  test "only the latest block keeps its frame in memory":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7]:
      checkImportBlock(chain, blk)
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6]:
      check not chain.frameInMemory(blk)
    check chain.frameInMemory(blk7)
    # A frame drops its diffs at import, the snapshot is all it keeps
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7]:
      let tx = chain.hashToBlock[blk.blockHash].txFrame.aTx
      check tx.sTab.len + tx.kMap.len + tx.accLeaves.len + tx.stoLeaves.len == 0

  test "the state of a block without a frame in memory is rebuilt":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7]:
      checkImportBlock(chain, blk)
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7]:
      check chain.stateRootOf(blk) == blk.header.stateRoot

  test "import on a parent without a frame in memory":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7]:
      checkImportBlock(chain, blk)
    for blk in [B4, B5, B6, B7, Fk7, blk8]:
      checkImportBlock(chain, blk)
      check chain.latestHash == blk.blockHash
      check chain.latestTxFrame.getStateRoot().expect("state root") ==
        blk.header.stateRoot
    for blk in [B7, Fk7, blk8]:
      check chain.frameInMemory(blk)
    check not chain.frameInMemory(blk7)

  test "base moves over blocks without a frame in memory":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    defer: waitFor chain.flushBaseLoop()
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7]:
      checkImportBlock(chain, blk)
    checkForkChoice(chain, blk7, blk5)
    check chain.baseHash == blk4.blockHash
    for blk in [blk1, blk2, blk3, blk4]:
      checkPersisted(chain, blk)
      check not chain.hasFrameBlob(blk)
    for blk in [blk5, blk6, blk7]:
      check chain.hasFrameBlob(blk)
      check chain.stateRootOf(blk) == blk.header.stateRoot
    checkImportBlock(chain, blk8)

  test "a restart rebuilds only the latest frame":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    for blk in [blk1, blk2, blk3, blk4, B4, B5]:
      checkImportBlock(chain, blk)
    check chain.serialize(chain.baseTxFrame).isOk

    let fc = ForkedChainRef.init(com)
    defer: waitFor fc.flushBaseLoop()
    check fc.deserialize().isOk
    check fc.latestHash == B5.blockHash
    check fc.frameInMemory(B5)
    for blk in [blk1, blk2, blk3, blk4, B4]:
      check not fc.frameInMemory(blk)
      check fc.hasFrameBlob(blk)
    checkImportBlock(fc, blk5)
    checkImportBlock(fc, B6)
    check fc.stateRootOf(blk5) == blk5.header.stateRoot

  test "every fork head keeps its frame in memory":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    for blk in [blk1, blk2, blk3, B4, blk4, B5, blk5, C5, B6, blk6, C6, B7, blk7, C7]:
      checkImportBlock(chain, blk)
    check chain.heads.len == 3
    for blk in [B7, blk7, C7]:
      check chain.frameInMemory(blk)
    for blk in [blk1, blk2, blk3, B4, blk4, B5, blk5, C5, B6, blk6, C6]:
      check not chain.frameInMemory(blk)
    checkImportBlock(chain, blk8)
    check chain.frameInMemory(blk8)
    check not chain.frameInMemory(blk7)
    for blk in [B7, C7, blk8]:
      check chain.stateRootOf(blk) == blk.header.stateRoot

  test "a state read on a block without a snapshot counts against the limit":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    com.db.mpt.maxSnapshots = 3
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7, B4]:
      checkImportBlock(chain, blk)
    check com.db.mpt.snapshots.len == 2
    check chain.stateRootOf(blk5) == blk5.header.stateRoot
    check com.db.mpt.snapshots.len == 3
    for blk in [blk3, blk2]:
      check chain.stateRootOf(blk) == blk.header.stateRoot
      check com.db.mpt.snapshots.len == 3
    # A head whose snapshot was evicted replays when it is extended
    for blk in [B5, blk8]:
      checkImportBlock(chain, blk)
      check chain.stateRootOf(blk) == blk.header.stateRoot

  test "a state read loads the snapshot into the block's own frame":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7]:
      checkImportBlock(chain, blk)
    check not chain.frameInMemory(blk6)
    let frame = chain.txFrame(blk6.blockHash)
    check frame.getStateRoot().expect("state root") == blk6.header.stateRoot
    check chain.frameInMemory(blk6)
    # The next read finds it there, nothing is replayed
    check chain.txFrame(blk6.blockHash) == frame
    checkImportBlock(chain, Fk7)
    check chain.stateRootOf(Fk7) == Fk7.header.stateRoot

  test "a new latest without a snapshot gets its state on first use":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7]:
      checkImportBlock(chain, blk)
    check chain.setHead(blk4.blockHash).isOk
    check chain.latestHash == blk4.blockHash
    check not chain.frameInMemory(blk4)
    check chain.stateRootOf(blk4) == blk4.header.stateRoot
    check chain.frameInMemory(blk4)
    checkImportBlock(chain, blk5)
    check chain.stateRootOf(blk5) == blk5.header.stateRoot

  test "pruned fork heads free their snapshots":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com)
    defer: waitFor chain.flushBaseLoop()
    com.db.mpt.maxSnapshots = 3
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7, B4, C5]:
      checkImportBlock(chain, blk)
    check com.db.mpt.snapshots.len == 3
    checkForkChoice(chain, blk7, blk5)
    check chain.heads.len == 1
    check com.db.mpt.snapshots.len == 1
    for blk in [Fk7, F8]:
      checkImportBlock(chain, blk)
    check com.db.mpt.snapshots.len == 2
    check chain.frameInMemory(Fk7)
    check chain.frameInMemory(F8)

  test "base moves under several fork heads":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    defer: waitFor chain.flushBaseLoop()
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7, Fk7, F8, blk8]:
      checkImportBlock(chain, blk)
    check chain.heads.len == 3
    checkForkChoice(chain, blk8, blk5)
    check chain.baseHash == blk5.blockHash
    for blk in [Fk7, F8, blk8]:
      check chain.frameInMemory(blk)
      check chain.stateRootOf(blk) == blk.header.stateRoot
    checkImportBlock(chain, blk9)
    check chain.stateRootOf(blk9) == blk9.header.stateRoot

  test "fcuFinalized test":
    let
      com = env.newCom()
      chain = ForkedChainRef.init(com, baseDistance = 3, persistBatchSize = 1)
    defer: waitFor chain.flushBaseLoop()

    # fcuFinalized still at genesis(base)
    check com.genesisHash == chain.finalizedHeader().computeBlockHash()
    check com.genesisHash == chain.fcuFinalized.hash

    chain.latestFinalized = FcuHashAndNumber(hash: blk8.blockHash, number: blk8.header.number)
    for blk in [blk1, blk2, blk3, blk4, blk5, blk6, blk7, blk8]:
      checkImportBlock(chain, blk)
    check chain.heads.len == 1

    # finalized moved to block 5, 3 blocks behind head(baseDistance)
    check blk5.blockHash == chain.finalizedHeader().computeBlockHash()
    check blk5.header.number == chain.finalizedHeader().number
    check blk5.header.number == chain.fcuFinalized.number

procSuite "ForkedChain mainnet replay":
  # A short mainnet replay test to check that the first few hundred blocks can
  # be imported using a typical importBlock / fcu sequence - this does not
  # test any transactions since these blocks are practically empty, but thanks
  # to block rewards the state db keeps changing anyway providing a simple
  # smoke test
  setup:
    let
      era0 = EreDB.new(sourcePath / "replay", "mainnet", 15537394'u64).expect("Ere files present")
      com = CommonRef.new(AristoDbMemory.newCoreDbRef())
      fc {.used.}= ForkedChainRef.init(com)

  teardown:
    waitFor fc.flushBaseLoop()

  asyncTest "Replay mainnet era, single FCU":
    var blk: EthBlock
    for i in 1..<fc.baseDistance * 10:
      era0.getEthBlock(i.BlockNumber, blk).expect("block in test database")
      check (await fc.importBlock(blk)).isOk()

    check fc.forkChoice(blk.blockHash, blk.blockHash).isOk()

  asyncTest "Replay mainnet era, multiple FCU":
    # Simulates the typical case where fcu comes after the block
    var blk: EthBlock
    era0.getEthBlock(0.BlockNumber, blk).expect("block in test database")

    var blocks = [blk.blockHash, blk.blockHash]

    for i in 1..<fc.baseDistance * 10:
      era0.getEthBlock(i.BlockNumber, blk).expect("block in test database")
      check (await fc.importBlock(blk)).isOk()

      let hash = blk.blockHash
      check fc.forkChoice(hash, blocks[0]).isOk()
      if i mod 32 == 0:
        # in reality, finalized typically lags a bit more than this, but
        # for the purpose of the test, this should be good enough
        blocks[0] = blocks[1]
        blocks[1] = hash

  asyncTest "Replay mainnet era, multiple FCU - stateroot check enabled & custom persist batch size":
    let fc = ForkedChainRef.init(com, eagerStateRoot = true, persistBatchSize = 10)

    var blk: EthBlock
    era0.getEthBlock(0.BlockNumber, blk).expect("block in test database")

    var blocks = [blk.blockHash, blk.blockHash]

    for i in 1..<fc.baseDistance * 2:
      era0.getEthBlock(i.BlockNumber, blk).expect("block in test database")
      check (await fc.importBlock(blk)).isOk()

      let hash = blk.blockHash
      check fc.forkChoice(hash, blocks[0]).isOk()
      if i mod 32 == 0:
        # in reality, finalized typically lags a bit more than this, but
        # for the purpose of the test, this should be good enough
        blocks[0] = blocks[1]
        blocks[1] = hash

    await fc.flushBaseLoop()

  asyncTest "Replay mainnet era, invalid blocks":
    var
      blk1: EthBlock
      invalidBlk: EthBlock
      blk2: EthBlock
      blk3: EthBlock

    era0.getEthBlock(1.BlockNumber, blk1).expect("block in test database")
    era0.getEthBlock(2.BlockNumber, invalidBlk).expect("block in test database")
    invalidBlk.header.stateRoot = blk2.header.transactionsRoot
    era0.getEthBlock(2.BlockNumber, blk2).expect("block in test database")
    era0.getEthBlock(3.BlockNumber, blk3).expect("block in test database")

    check (await fc.importBlock(blk1)).isOk()
    for i in 1..10:
      check (await fc.importBlock(invalidBlk)).isErr()
    check (await fc.importBlock(blk2)).isOk()
    check (await fc.importBlock(blk3)).isOk()

  asyncTest "Concurrent block imports - stateroot check enabled":
    let fc = ForkedChainRef.init(com, eagerStateRoot = true)

    var
      blk1: EthBlock
      invalidBlk: EthBlock
      blk2: EthBlock

    era0.getEthBlock(1.BlockNumber, blk1).expect("block in test database")
    era0.getEthBlock(2.BlockNumber, invalidBlk).expect("block in test database")
    invalidBlk.header.coinbase = blk1.header.coinbase
    era0.getEthBlock(2.BlockNumber, blk2).expect("block in test database")

    check (await fc.importBlock(blk1)).isOk()

    var futs: seq[Future[Result[ImportOutcome, ImportError]]]
    for i in 1..10:
      futs.add fc.importBlock(invalidBlk)

    let finishedFuts = await allFinished(futs)
    for f in finishedFuts:
      check (await f).isErr()

    check (await fc.importBlock(blk2)).isOk()
    await fc.flushBaseLoop()

type
  FcTxEnv = object
    com  : CommonRef
    chain: ForkedChainRef
    xp   : TxPoolRef
    mx   : TxSender

proc setupFcTxEnv(baseDistance = 128'u64, persistBatchSize = 4'u64): FcTxEnv =
  ## `ForkedChain` + a real tx pool, so assembled blocks carry real txs.
  ## The defaults are the ones of `ForkedChainRef.init`.
  let
    params = setupEnv().params
    mx     = TxSender.new(params, 5)   # funds its accounts in `params` - first!
    com    = CommonRef.new(newCoreDbRef DefaultDbMemory, params)
    chain  = ForkedChainRef.init(com,
      baseDistance = baseDistance, persistBatchSize = persistBatchSize)
    xp     = TxPoolRef.new(chain)

  xp.feeRecipient = address"0000000000000000000000000000000000000212"
  FcTxEnv(com: com, chain: chain, xp: xp, mx: mx)

proc close(env: FcTxEnv) =
  env.xp.dispose()
  waitFor env.chain.flushBaseLoop()

proc assemble(env: FcTxEnv, parent: Hash32, ts: uint64): Block =
  env.xp.timestamp = EthTime(ts)
  let bundle = env.xp.assembleBlock(parent).expect("assembleBlock OK")
  bundle.blk

proc addTx(env: FcTxEnv, accIdx: int): Hash32 =
  let
    acc = env.mx.getAccount(accIdx)
    ptx = env.mx.makeTx(BaseTx(
      gasLimit : 75_000,
      recipient: Opt.some(acc.address),
      amount   : 1.u256,
    ), acc, 0)
  doAssert env.xp.addTx(ptx).isOk
  computeTxHash(ptx.tx)

suite "ForkedChain transactions shared between branches":
  # The same tx can sit in blocks on two competing branches. Pruning one branch
  # must not make it unreachable on the branch that survives.
  test "pruned branch must not evict the tx of a surviving sibling":
    let
      env   = setupFcTxEnv()
      chain = env.chain
      xp    = env.xp
    defer: env.close()

    template assemble(parent: Hash32, ts: uint64): Block =
      env.assemble(parent, ts)
    template addTx(accIdx: int): Hash32 =
      env.addTx(accIdx)

    # genesis - blk1 -+- A2(tx) - A3
    #                 |
    #                 +- B2(tx) - B3
    let blk1 = assemble(chain.latestHash, 1)
    checkImportBlock(chain, blk1)

    # `shared` goes into both siblings, `bOnly` into B only.
    let shared = addTx(3)
    let A2 = assemble(blk1.blockHash, 2)
    checkImportBlock(chain, A2)

    let bOnly = addTx(4)
    let B2 = assemble(blk1.blockHash, 3)   # `shared` is still pooled
    checkImportBlock(chain, B2)
    xp.removeNewBlockTxs(B2)

    check A2.transactions.len == 1
    check B2.transactions.len == 2
    check A2.blockHash != B2.blockHash

    let A3 = assemble(A2.blockHash, 4)
    checkImportBlock(chain, A3)
    let B3 = assemble(B2.blockHash, 5)
    checkImportBlock(chain, B3)
    check chain.heads.len == 2

    template checkTxIn(txHash: Hash32, blk: Block) =
      ## Must point at `blk`, at an index that really holds `txHash`.
      let res = chain.txDetailsByTxHash(txHash)
      check res.isOk
      if res.isOk:
        check res.value[0] == blk.blockHash
        let tx = chain.txByBlockHashAndIndex(res.value[0], res.value[1])
        check tx.isOk
        if tx.isOk:
          check computeTxHash(tx.value) == txHash
      else:
        debugEcho "TX NOT FOUND: ", res.error

    # No fork choice yet: the head is genesis, no imported block is canonical.
    check chain.txDetailsByTxHash(shared).isErr

    # The head is B3, so `shared` resolves on the B lineage. A2's copy of it
    # does not shadow B2's.
    checkForkChoice(chain, B3, zeroHash32)
    block:
      checkTxIn(shared, B2)
    check chain.memoryTxHashesForBlock(A2.blockHash) == Opt.some(@[shared])

    # Moving the head to A3 moves the lookup, though B3 was imported last.
    checkForkChoice(chain, A3, zeroHash32)
    check chain.latestHash == B3.blockHash
    block:
      checkTxIn(shared, A2)
    check chain.txDetailsByTxHash(bOnly).isErr

    # Finalizing A2 prunes the B branch: `shared` survives in A2, `bOnly` goes.
    checkForkChoice(chain, A3, A2)
    check chain.heads.len == 1

    block:
      checkTxIn(shared, A2)
    check chain.txDetailsByTxHash(bOnly).isErr

  test "tx index of an in-memory block survives a serialize round trip":
    # The tx hashes of in-memory blocks are recomputed from their bodies
    let
      env   = setupFcTxEnv()
      chain = env.chain
    defer: env.close()

    let blk1 = env.assemble(chain.latestHash, 1)
    checkImportBlock(chain, blk1)

    let txHash = env.addTx(3)
    let blk2 = env.assemble(blk1.blockHash, 2)
    checkImportBlock(chain, blk2)
    check blk2.transactions.len == 1
    checkForkChoice(chain, blk2, zeroHash32)

    check chain.serialize(chain.baseTxFrame).isOk
    env.com.db.persist(chain.baseTxFrame)

    let fc = ForkedChainRef.init(env.com)
    check fc.deserialize().isOk
    check fc.latestHash == blk2.blockHash

    let res = fc.txDetailsByTxHash(txHash)
    check res.isOk
    if res.isOk:
      check res.value[0] == blk2.blockHash
      check res.value[1] == 0'u64
    else:
      debugEcho "TX NOT FOUND AFTER RESTART: ", res.error

    check fc.memoryTxHashesForBlock(blk2.blockHash) == Opt.some(@[txHash])

  test "disk number and tx indexes cover only base and below":
    # Blocks above base are looked up in memory. Fork choice must not write
    # their number or tx lookups to disk, moving the base writes them once.
    let
      env   = setupFcTxEnv(baseDistance = 1, persistBatchSize = 1)
      chain = env.chain
    defer: env.close()

    template diskHash(n: uint64): Result[Hash32, string] =
      # A fresh frame has no branch resolver, it reads the disk index only
      env.com.db.baseTxFrame().getBlockHash(BlockNumber n)
    template diskTxNumber(txHash: Hash32): BlockNumber =
      env.com.db.baseTxFrame().getTransactionKey(txHash).
        expect("tx lookup").blockNumber

    # genesis - blk1 -+- A2(shared) - A3
    #                 |
    #                 +- B2(shared, bOnly) - B3
    let blk1 = env.assemble(chain.latestHash, 1)
    checkImportBlock(chain, blk1)
    let shared = env.addTx(3)
    let A2 = env.assemble(blk1.blockHash, 2)
    checkImportBlock(chain, A2)
    let bOnly = env.addTx(4)
    let B2 = env.assemble(blk1.blockHash, 3)
    checkImportBlock(chain, B2)
    env.xp.removeNewBlockTxs(B2)
    let A3 = env.assemble(A2.blockHash, 4)
    checkImportBlock(chain, A3)
    let B3 = env.assemble(B2.blockHash, 5)
    checkImportBlock(chain, B3)
    check B2.transactions.len == 2

    # Head on B, base moves to blk1
    checkForkChoice(chain, B3, blk1)
    check chain.baseNumber == 1
    check diskHash(1).expect("base on disk") == blk1.blockHash
    check diskHash(2).isErr
    check diskHash(3).isErr
    check diskTxNumber(shared) == 0
    check diskTxNumber(bOnly) == 0
    check chain.headerByNumber(2).expect("in memory").computeBlockHash == B2.blockHash
    check chain.txDetailsByTxHash(bOnly).expect("in memory")[0] == B2.blockHash

    # Head and finality on A prune B, base moves to A2
    checkForkChoice(chain, A3, A2)
    check chain.baseNumber == 2
    check diskHash(2).expect("base on disk") == A2.blockHash
    check diskHash(3).isErr
    check diskTxNumber(shared) == 2
    check diskTxNumber(bOnly) == 0
    check chain.txDetailsByTxHash(shared).expect("on disk")[0] == A2.blockHash
    check chain.txDetailsByTxHash(bOnly).isErr
