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
  rocksdb,
  rocksdb/lib/librocksdb,
  ./opts,
  ./core_db/backend/[aristo_rocksdb, rocksdb_desc],
  ./aristo/aristo_init/rocks_db/rdb_desc

logScope:
  topics = "vertex-order-migration"

const
  batchLimit = 64 * 1024 * 1024
  compactLimit = 4 * 1024 * 1024 * 1024
  progressInterval = seconds(10)

proc dropColFamily(baseDb: RocksDbInstanceRef, name: string): Result[void, string] =
  let handle = ?baseDb.db.getColFamilyHandle(name)
  var errors: cstring
  rocksdb_drop_column_family(baseDb.db.cPtr, handle.cPtr, cast[cstringArray](errors.addr))
  if not errors.isNil:
    let error = $errors
    rocksdb_free(errors)
    return err(error)
  ok()

proc isEmpty(baseDb: RocksDbInstanceRef, name: string): Result[bool, string] =
  let
    cf = ?baseDb.db.getColFamily(name)
    iter = ?cf.openIterator()
  defer:
    iter.close()
  iter.seekToFirst()
  if iter.isValid():
    return ok(false)
  ?iter.status()
  ok(true)

proc moveRecord(
    batch: WriteBatchRef, src: ColFamilyReadWrite, key, value: openArray[byte]
): Result[int, string] =
  ?batch.put(key, value)
  ?batch.delete(key, src.handle)
  ok(key.len + value.len)

proc moveVertices(
    baseDb: RocksDbInstanceRef, running: proc(): bool {.gcsafe, raises: [].}
): Result[bool, string] =
  let
    src = ?baseDb.db.getColFamily($LegacyVtxCF)
    dst = ?baseDb.db.getColFamily($VtxCF)
    batch = createWriteBatch(dst.handle)
    start = Moment.now()
  var
    iter = ?src.openIterator()
    lastProgress = start
    records, pending, sinceCompact = 0
  defer:
    iter.close()
    batch.close()
  iter.seekToFirst()

  info "Moving vertices to the sibling-ordered column family, this may take a while"

  while iter.isValid():
    let moved =
      ?batch.moveRecord(src, iter.key(asOpenArray = true), iter.value(asOpenArray = true))
    records += 1
    pending += moved
    sinceCompact += moved

    if pending >= batchLimit:
      ?baseDb.db.write(batch)
      batch.clear()
      pending = 0

      if running != nil and not running():
        info "Vertex order migration stopped, it resumes at the next start", records
        return ok(false)

      let now = Moment.now()
      if now - lastProgress >= progressInterval:
        lastProgress = now
        info "Moving vertices", records, elapsed = now - start

      if sinceCompact >= compactLimit:
        let key = iter.key()
        iter.close()
        ?src.compactRange([], key)
        iter = ?src.openIterator()
        iter.seekToKey(key)
        sinceCompact = 0
        continue

    iter.next()

  ?iter.status()
  ?baseDb.db.write(batch)
  ?baseDb.db.flush(dst.handle)

  info "Vertex order migration completed", records, elapsed = Moment.now() - start
  ok(true)

proc migrateVertexOrder*(
    basePath: string,
    opts: DbOptions,
    enabled: bool,
    running: proc(): bool {.gcsafe, raises: [].} = nil,
): Result[bool, string] =
  let cfs = basePath.columnFamilies().valueOr:
    return ok(true)
  if $LegacyVtxCF notin cfs:
    return ok(true)
  if not enabled and $VtxCF notin cfs:
    return ok(true)

  let baseDb = ?openInstance(basePath, opts, false, [VtxCF, LegacyVtxCF])
  defer:
    baseDb.close()
  if not enabled and ?baseDb.isEmpty($VtxCF):
    info "Dropping the empty sibling-ordered column family"
    ?baseDb.dropColFamily($VtxCF)
    return ok(true)
  if not ?baseDb.moveVertices(running):
    return ok(false)
  ?baseDb.dropColFamily($LegacyVtxCF)
  ok(true)
