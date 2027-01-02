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
  std/[os, tempfiles],
  unittest2,
  results,
  eth/common,
  ../../execution_chain/db/[core_db, opts],
  ../../execution_chain/db/core_db/persistent,
  ../../execution_chain/db/aristo/aristo_init/rocks_db/rdb_desc,
  ../../execution_chain/db/core_db/backend/[aristo_rocksdb, rocksdb_desc]

suite "Aristo legacy vertex column family":
  test "A database with the legacy vertex column family is used as is":
    let
      path = createTempDir("nimbus-legacy-vtx-", "")
      opts = DbOptions.init()
      accPath = keccak256([byte 1])
      account = CoreDbAccount(nonce: 1, balance: 2.u256, codeHash: EMPTY_CODE_HASH)
    defer:
      removeDir(path)

    openInstance(path, opts, true, [LegacyVtxCF]).expect("open").close()

    var db = AristoDbRocks.newCoreDbRef(path, opts)
    let tx = db.txFrameBegin()
    check tx.mergeAccount(accPath, account, false).isOk()
    let root = tx.getStateRoot().expect("state root")
    tx.checkpoint(BlockNumber(1))
    db.persist(tx)
    db.close()

    db = AristoDbRocks.newCoreDbRef(path, opts)
    let cfs = path.columnFamilies().expect("column families")
    check:
      db.baseTxFrame().fetchAccount(accPath).expect("account") == account
      db.baseTxFrame().getStateRoot().expect("state root") == root
      $LegacyVtxCF in cfs
      $VtxCF notin cfs
    db.close()
