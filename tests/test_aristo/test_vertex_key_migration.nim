# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

{.used.}

import
  std/[algorithm, os],
  unittest2,
  results,
  tempfile,
  rocksdb,
  stew/byteutils,
  eth/common/hashes,
  ../../execution_chain/db/opts,
  ../../execution_chain/db/vertex_key_migration,
  ../../execution_chain/db/aristo/[
    aristo_blobify,
    aristo_compute,
    aristo_desc,
    aristo_fetch,
    aristo_merge,
    aristo_tx_frame,
    aristo_init/init_common,
    aristo_init/memory_only,
    aristo_init/rocks_db,
    aristo_init/rocks_db/rdb_desc,
  ],
  ../../execution_chain/db/core_db/backend/[aristo_rocksdb, rocksdb_desc]

template path(i: int, salt: byte): Hash32 =
  keccak256([byte(i shr 8), byte(i and 0xff), salt])

template account(i: int): AristoAccount =
  AristoAccount(nonce: uint64(i), balance: i.u256, codeHash: EMPTY_CODE_HASH)

const
  numAccounts = 300
  numSlots = 4

proc dbOpts(): DbOptions =
  DbOptions.init(
    maxOpenFiles = 64, writeBufferSize = 1024 * 1024, rowCacheSize = 0,
    blockCacheSize = 4 * 1024 * 1024, rdbVtxCacheSize = 1024 * 1024,
    rdbKeyCacheSize = 1024 * 1024, rdbBranchCacheSize = 1024 * 1024,
    maxSnapshots = 2, parallelStateRootComputation = false, threadSafeCaches = false)

proc openBase(dir: string, wipe: bool): RocksDbInstanceRef =
  let
    opts = dbOpts()
    cache = cacheCreateLRU(opts.blockCacheSize, autoClose = true)
  RocksDbInstanceRef
    .open(dir, opts.toDbOpts(), @[($VtxCF, opts.toCfOpts(cache, true))], wipe)
    .expect("open")

proc openAristo(dir: string, wipe: bool): AristoDbRef =
  let db = rocksDbBackend(dbOpts(), openBase(dir, wipe))
  db.initInstance(
    2, false, threadSafeCaches = false,
    accLeavesLruSize = 16, stoLeavesLruSize = 16).expect("aristo db")
  db

proc counts(base: RocksDbInstanceRef): tuple[legacy, flagged, hashes: int] =
  let cf = base.db.getColFamily($VtxCF).expect("cf")
  for key, value in cf.openIterator().expect("iterator").pairs():
    if key.len > 0:
      if key[0] < VtxKeyFlag: inc result.legacy else: inc result.flagged
      if value.deblobify(HashKey).isSome(): inc result.hashes

proc buildState(db: AristoDbRef, n: int): AristoTxRef =
  let tx = db.txFrameBegin(db.txRef)
  for i in 0 ..< n:
    check tx.mergeAccount(path(i, 0), account(i), false).isOk()
    for j in 0 ..< numSlots:
      check tx.mergeSlot(path(i, 0), path(j, 1), u256(i * numSlots + j + 1)).isOk()
  tx

proc persistState(dir: string, n: int, blockNumber: uint64, wipe, withHashes: bool) =
  let
    db = openAristo(dir, wipe)
    tx = db.buildState(n)
  if withHashes:
    discard tx.computeStateRoot().expect("root")
  tx.checkpoint(blockNumber, skipSnapshot = true)
  let batch = db.putBegFn()[]
  db.persist(batch, tx)
  check db.putEndFn(batch).isOk()
  db.close()

proc toLegacyLayout(base: RocksDbInstanceRef) =
  let
    cf = base.db.getColFamily($VtxCF).expect("cf")
    batch = cf.openWriteBatch()
  defer: batch.close()
  for key, value in cf.openIterator().expect("iterator").pairs():
    if key.len == 0:
      continue
    let rvid = deblobifyVtxKey(key).expect("new layout key")
    check:
      batch.put(rvid.blobify().data(), value).isOk()
      batch.delete(key).isOk()
  check base.db.write(batch).isOk()

proc checkState(dir: string, n: int) =
  let db = openAristo(dir, wipe = false)
  defer: db.close()
  check:
    db.txRef.computeStateRoot().expect("root") ==
      AristoDbRef.init().buildState(n).computeStateRoot().expect("root")
  for i in 0 ..< n:
    check db.txRef.fetchAccount(path(i, 0)).expect("account") == account(i)
    for j in 0 ..< numSlots:
      check db.txRef.fetchSlot(path(i, 0), path(j, 1)).expect("slot") == u256(i * numSlots + j + 1)

suite "Aristo vertex key migration":
  test "vertex keys keep siblings adjacent and never collide with legacy keys":
    for (root, vid) in [(1'u64, 1'u64), (1, 0x011112), (0x1234_5678, 0x0301_1112), (high(uint64) shr 1, 77)]:
      let rvid = (VertexID(root), VertexID(vid))
      check:
        deblobifyVtxKey(rvid.blobifyVtxKey().data()).expect("key") == rvid
        deblobifyVtxKey(rvid.blobify().data()).expect("key") == rvid
        rvid.blobifyVtxKey().data()[0] >= VtxKeyFlag
        rvid.blobify().data()[0] < VtxKeyFlag

    var keys: seq[string]
    for vid in [0x011112'u64, 0x011113, 0x011114, 0x0111_1200, 0x0111_1201]:
      keys.add (VertexID(1), VertexID(vid)).blobifyVtxKey().data().toHex()
    check keys.isSorted()

  for withHashes in [true, false]:
    test "a legacy database is used as is and migrated on request, hashes stored: " & $withHashes:
      let dir = mkdtemp(prefix = "vtx_key_migration_", dir = getAppDir())
      defer:
        try: removeDir(dir) except CatchableError: discard

      persistState(dir, numAccounts, 1, wipe = true, withHashes)
      block:
        let base = openBase(dir, wipe = false)
        check:
          (base.counts().hashes > 0) == withHashes
          base.counts().legacy == 0
        base.toLegacyLayout()
        base.close()

      checkState(dir, numAccounts)
      persistState(dir, numAccounts + 1, 2, wipe = false, withHashes = false)
      checkState(dir, numAccounts + 1)

      block:
        let
          base = openBase(dir, wipe = false)
          before = base.counts()
        check:
          before.legacy > 1000
          before.flagged == 0
          base.migrateVertexKeys(enabled = false).expect("migrate")
          base.counts() == before

        var calls = 0
        proc running(): bool =
          inc calls
          calls <= 500
        check:
          not base.migrateVertexKeys(true, running, batchBytes = 512).expect("migrate")
          base.counts().legacy > 0
          base.counts().flagged > 0
          base.migrateVertexKeys(false, batchBytes = 512, compactBytes = 4096).expect("migrate")
          base.counts() == (0, before.legacy, before.hashes)
        base.close()

      checkState(dir, numAccounts + 1)
