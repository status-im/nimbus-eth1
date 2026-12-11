# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

{.push raises: [].}

import
  chronicles,
  chronos/timer,
  stew/byteutils,
  ./core_db,
  ./kvt/kvt_init/rocks_db,
  ./aristo/aristo_blobify,
  ./aristo/aristo_init/rocks_db/rdb_desc

logScope:
  topics = "vertex-key-migration"

const
  batchLimit = 64 * 1024 * 1024
  compactLimit = 4 * 1024 * 1024 * 1024
  progressInterval = seconds(10)
  legacyStart = [1'u8]

proc migrateRecord(batch: WriteBatchRef, key, value: openArray[byte]): Result[int, string] =
  let rvid = deblobify(key, RootedVertexID).valueOr:
    return err("invalid vertex key " & key.toHex())
  ?batch.put(rvid.blobifyVtxKey().data(), value)
  ?batch.delete(key)
  ok(key.len + value.len)

proc migrateVertexKeys*(
    baseDb: RocksDbInstanceRef,
    enabled: bool,
    running: proc(): bool {.gcsafe, raises: [].} = nil,
    batchBytes = batchLimit,
    compactBytes = compactLimit,
): Result[bool, string] =
  let cf = ?baseDb.db.getColFamily($VtxCF)
  if not cf.hasVtxKeys(legacy = true) or not (enabled or cf.hasVtxKeys(legacy = false)):
    return ok(true)

  let
    batch = cf.openWriteBatch()
    start = Moment.now()
  var
    iter = ?cf.openIterator()
    lastProgress = start
    records, pending, sinceCompact = 0
  defer:
    iter.close()
    batch.close()
  iter.seekToKey(legacyStart)

  info "Migrating vertex keys to the sibling-ordered layout, this may take a while"

  while iter.isValid() and iter.key(asOpenArray = true)[0] < VtxKeyFlag:
    if running != nil and not running():
      ?baseDb.db.write(batch)
      info "Vertex key migration stopped, it resumes at the next start", records
      return ok(false)

    let written =
      ?batch.migrateRecord(iter.key(asOpenArray = true), iter.value(asOpenArray = true))
    records += 1
    pending += written
    sinceCompact += written

    let now = Moment.now()
    if now - lastProgress >= progressInterval:
      lastProgress = now
      info "Migrating vertex keys", records, elapsed = now - start

    if pending >= batchBytes:
      ?baseDb.db.write(batch)
      batch.clear()
      pending = 0
      if sinceCompact >= compactBytes:
        let key = iter.key()
        iter.close()
        ?cf.compactRange(legacyStart, key)
        iter = ?cf.openIterator()
        iter.seekToKey(key)
        sinceCompact = 0
        continue

    iter.next()

  ?iter.status()
  ?baseDb.db.write(batch)
  ?cf.compactRange(legacyStart, [VtxKeyFlag])
  baseDb.legacyVtxKeys = false

  info "Vertex key migration completed", records, elapsed = Moment.now() - start
  ok(true)

proc migrateVertexKeys*(
    db: CoreDbRef, enabled: bool, running: proc(): bool {.gcsafe, raises: [].} = nil
): Result[bool, string] =
  let be = db.kvtBackend()
  if not (be of RdbBackendRef):
    return ok(true)
  RdbBackendRef(be).getBaseDb().migrateVertexKeys(enabled, running)
