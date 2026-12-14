# Nimbus
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

## Variety of cache DB wrappers with `Opt[]` return codes and error
## logging.

{.push raises: [].}

import
  pkg/[chronicles, eth/common, stew/interval_set],
  ../[helpers, worker_desc],
  ./[db_desc, db_flat]

logScope:
  topics = "snap sync"

# ------------------------------------------------------------------------------
# Private helpers
# ------------------------------------------------------------------------------

template failedToFetch(info, what: static[string]): auto =
  info & ": Failed to fetch " & what & " from cache"

template failedUpdating(info, what: static[string]): auto =
  info & ": Failed updaing " & what & " on cache"

template failedDeleting(info, what: static[string]): auto =
  info & ": Failed deleting " & what & " on cache"

template failedClearing(info, what: static[string]): auto =
  info & ": Failed deleting " & what & " on cache"

template failedRangeUpd(info, what: static[string]): auto =
  info & ": Failed updaing " & what & " ranges"

# ------------------------------------------------------------------------------
# Public cache DB wrappers
# ------------------------------------------------------------------------------

const AccMissingIntvInfo = "missing account ranges"

proc hasAccMissingIntv*(
    db: CacheDbRef;
    info: static[string];
      ): Opt[bool] =
  ## Returns `true` if there is an `AccMissingIntv` record, and `false` if
  ## there is none (absent an error.)
  var data = db.hasAccMissingIntv.valueOr:
    error info.failedToFetch AccMissingIntvInfo, `error`=error
    return err()
  ok(move data)

proc getAccMissingIntv*(
    db: CacheDbRef;
    info: static[string];
      ): Opt[CacheAccMissingIntvData] =
  var data = db.getAccMissingIntv.valueOr:
    error info.failedToFetch AccMissingIntvInfo, `error`=error
    return err()
  if data.isNone():
    # This record must always exist
    error info & ": " & AccMissingIntvInfo & " not on cache DB"
    return err()
  move data

proc putAccMissingIntv*(
    db: CacheDbRef;
    number: BlockNumber;
    cycle: uint;
    ranges: ItemKeyRangeSet;
    info: static[string];
      ): Opt[void] =
  db.putAccMissingIntv(number, cycle, ranges).isOkOr:
    error info.failedRangeUpd AccMissingIntvInfo, `error`=error
    return err()
  ok()

proc putAccMissingIntv*(
    db: CacheDbRef;
    data: CacheAccMissingIntvData;
    info: static[string];
      ): Opt[void] =
  db.putAccMissingIntv(data.number, data.cycle, data.ranges).isOkOr:
    error info.failedRangeUpd AccMissingIntvInfo, `error`=error
    return err()
  ok()

# -------------

const AccountInfo = "account"

proc hasFlatAcc*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[bool] =
  var data = db.hasFlatAcc(accPath).valueOr:
    error info.failedToFetch "any " & AccountInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok(move data)

proc getFlatAcc*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[CacheFlatAccData] =
  db.getFlatAcc(accPath).valueOr:
    error info.failedToFetch AccountInfo, accPath=accPath.toStr, `error`=error
    return err()

proc putFlatAcc*(
    db: CacheDbRef;
    accPath: Hash32;
    data: CacheFlatAccData;
    info: static[string];
      ): Opt[void] =
  db.putFlatAcc(accPath, data).isOkOr:
    error info.failedUpdating AccountInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok()

proc putFlatAcc*(
    db: CacheDbRef;
    accPath: Hash32;
    acc: Account;
    info: static[string];
      ): Opt[void] =
  var accData: CacheFlatAccData
  accData.account = acc
  db.putFlatAcc(accPath, accData).isOkOr:
    error info.failedUpdating AccountInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok()

proc delFlatAcc*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[void] =
  db.delFlatAcc(accPath).isOkOr:
    error info.failedDeleting AccountInfo, accPath=accPath.toStr, `error`=error
    return err()
  ok()

proc clearFlatAcc*(
    db: CacheDbRef;
    accRange: ItemKeyRange;
    info: static[string];
      ): Opt[void] =
  db.clearFlatAcc(accRange).isOkOr:
    error info.failedDeleting AccountInfo, accRange=accRange.flStr,
      `error`=error
    return err()
  ok()

# -------------

const StoMissingIntvInfo = "missing storage slots ranges"

proc hasStoMissingIntv*(
    db: CacheDbRef;
    info: static[string];
      ): Opt[bool] =
  var data = db.hasStoMissingIntv().valueOr:
    error info.failedToFetch StoMissingIntvInfo, `error`=error
    return err()
  ok(move data)

proc hasStoMissingIntv*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[bool] =
  var data = db.hasStoMissingIntv(accPath).valueOr:
    error info.failedToFetch StoMissingIntvInfo,
      accPath=accPath.toStr, `error`=error
    return err()
  ok(move data)

proc getStoMissingIntv*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[Opt[CacheStoMissingIntvData]] =
  var data = db.getStoMissingIntv(accPath).valueOr:
    error info.failedToFetch StoMissingIntvInfo,
      accPath=accPath.toStr, `error`=error
    return err()
  if data.isNone():
    # Storage slots missing intv records need not exixts. This differs from
    # requirement of missing intv record for accounts (which must exisit.)
    return Opt.some(Opt.none(CacheStoMissingIntvData))
  Opt.some(move data)

proc putStoMissingIntv*(
    db: CacheDbRef;
    accPath: Hash32;
    data: CacheStoMissingIntvData;
    info: static[string];
      ): Opt[void] =
  db.putStoMissingIntv(accPath, data.ranges).isOkOr:
    error info.failedRangeUpd StoMissingIntvInfo,
      accPath=accPath.toStr, `error`=error
    return err()
  ok()

proc delStoMissingIntv*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[void] =
  db.delStoMissingIntv(accPath).isOkOr:
    error info.failedDeleting StoMissingIntvInfo,
      accPath=accPath.toStr, `error`=error
    return err()
  ok()

proc clearStoMissingIntv*(
    db: CacheDbRef;
    accRange: ItemKeyRange;
    info: static[string];
      ): Opt[void] =
  db.clearStoMissingIntv(accRange).isOkOr:
    error info.failedDeleting StoMissingIntvInfo,
      accRange=accRange.flStr, `error`=error
    return err()
  ok()

# -------------

const StoLockInfo = "locked storage sub-Mpt"

proc hasStoLock*(
    db: CacheDbRef;
    info: static[string];
      ): Opt[bool] =
  var data = db.hasStoLock().valueOr:
    error info.failedToFetch StoLockInfo, `error`=error
    return err()
  ok(move data)

proc hasStoLock*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[bool] =
  var data = db.hasStoLock(accPath).valueOr:
    error info.failedToFetch StoLockInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok(move data)

proc putStoLock*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[void] =
  db.putStoLock(accPath).isOkOr:
    error info.failedUpdating StoLockInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok()

proc delStoLock*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[void] =
  db.delStoLock(accPath).isOkOr:
    error info.failedDeleting StoLockInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok()

proc clearStoLock*(
    db: CacheDbRef;
    accRange: ItemKeyRange;
    info: static[string];
      ): Opt[void] =
  db.clearStoLock(accRange).isOkOr:
    error info.failedDeleting StoLockInfo, accRange=accRange.flStr,
      `error`=error
    return err()
  ok()

proc nStoLock*(
    db: CacheDbRef;
    info: static[string];
      ): Opt[uint] =
  var n = 0u
  for _ in db.walkStoLock():
    n.inc
  ok(move n)

# -------------

const FlatSlotInfo = "storage slot"

proc hasFlatSlot*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[bool] =
  var data = db.hasFlatSlot(accPath).valueOr:
    error info.failedToFetch "any " & FlatSlotInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok(move data)

proc getFlatSlot*(
    db: CacheDbRef;
    accPath: Hash32;
    slotKey: Hash32;
    info: static[string];
      ): Opt[UInt256] =
  db.getFlatSlot(accPath, slotKey).valueOr:
    error info.failedToFetch FlatSlotInfo, accPath=accPath.toStr,
      stoKey=slotKey.toStr, `error`=error
    return err()

proc putFlatSlot*(
    db: CacheDbRef;
    accPath: Hash32;
    slotKey: Hash32;
    data: UInt256;
    info: static[string];
      ): Opt[void] =
  db.putFlatSlot(accPath, slotKey, data).isOkOr:
    error info.failedUpdating FlatSlotInfo, accPath=accPath.toStr,
      slotKey=slotKey.toStr, stoValue=data.flStr, `error`=error
    return err()
  ok()

proc putFlatSlot*(
    db: CacheDbRef;
    accPath: Hash32;
    slotKey: Hash32;
    payload: openArray[byte];
    info: static[string];
      ): Opt[void] =
  db.putFlatSlot(accPath, slotKey, payload).isOkOr:
    error info.failedUpdating FlatSlotInfo, accPath=accPath.toStr,
      slotKey=slotKey.toStr, payloadLen=payload.len, `error`=error
    return err()
  ok()

proc delFlatSlot*(
    db: CacheDbRef;
    accPath: Hash32;
    slotKey: Hash32;
    info: static[string];
      ): Opt[void] =
  db.delFlatSlot(accPath, slotKey).isOkOr:
    error info.failedDeleting FlatSlotInfo, accPath=accPath.toStr,
      stoKey=slotKey.toStr, `error`=error
    return err()
  ok()

proc delFlatSlot*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[void] =
  db.delFlatSlot(accPath).isOkOr:
    error info.failedDeleting FlatSlotInfo & " sub-MPT", accPath=accPath.toStr,
      `error`=error
    return err()
  ok()

proc clearFlatSlot*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[void] =
  db.clearFlatSlot(accPath).isOkOr:
    error info.failedClearing FlatSlotInfo & " sub-MPT", accPath=accPath.toStr,
      `error`=error
    return err()
  ok()

proc clearFlatSlot*(
    db: CacheDbRef;
    accRange: ItemKeyRange;
    info: static[string];
      ): Opt[void] =
  db.clearFlatSlot(accRange).isOkOr:
    error info.failedClearing FlatSlotInfo & " sub-MPTs",
      accRange=accRange.flStr, `error`=error
    return err()
  ok()

# -------------

const CodeMissingInfo = "missing contract code"

proc hasMissingBlob*(
    db: CacheDbRef;
    info: static[string];
      ): Opt[bool] =
  var data = db.hasMissingBlob().valueOr:
    error info.failedToFetch CodeMissingInfo, `error`=error
    return err()
  ok(move data)

proc hasMissingBlob*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[bool] =
  var data = db.hasMissingBlob(accPath).valueOr:
    error info.failedToFetch CodeMissingInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok(move data)

proc putMissingBlob*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[void] =
  db.putMissingBlob(accPath).isOkOr:
    error info.failedUpdating CodeMissingInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok()

proc delMissingBlob*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[void] =
  db.delMissingBlob(accPath).isOkOr:
    error info.failedDeleting CodeMissingInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok()

proc clearMissingBlob*(
    db: CacheDbRef;
    accRange: ItemKeyRange;
    info: static[string];
      ): Opt[void] =
  db.clearMissingBlob(accRange).isOkOr:
    error info.failedDeleting CodeMissingInfo, accRange=accRange.flStr,
      `error`=error
    return err()
  ok()

proc nMissingBlob*(
    db: CacheDbRef;
    info: static[string];
      ): Opt[uint] =
  var nCodes = 0u
  for _ in db.walkMissingBlob():
    nCodes.inc
  ok(move nCodes)

# -------------

const CodeLockInfo = "locked contract code"

proc hasCodeLock*(
    db: CacheDbRef;
    info: static[string];
      ): Opt[bool] =
  var data = db.hasCodeLock().valueOr:
    error info.failedToFetch CodeLockInfo, `error`=error
    return err()
  ok(move data)

proc hasCodeLock*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[bool] =
  var data = db.hasCodeLock(accPath).valueOr:
    error info.failedToFetch CodeLockInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok(move data)

proc putCodeLock*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[void] =
  db.putCodeLock(accPath).isOkOr:
    error info.failedUpdating CodeLockInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok()

proc delCodeLock*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[void] =
  db.delCodeLock(accPath).isOkOr:
    error info.failedDeleting CodeLockInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok()

proc clearCodeLock*(
    db: CacheDbRef;
    accRange: ItemKeyRange;
    info: static[string];
      ): Opt[void] =
  db.clearCodeLock(accRange).isOkOr:
    error info.failedDeleting CodeLockInfo, accRange=accRange.flStr,
      `error`=error
    return err()
  ok()

proc nCodeLock*(
    db: CacheDbRef;
    info: static[string];
      ): Opt[uint] =
  var n = 0u
  for _ in db.walkCodeLock():
    n.inc
  ok(move n)

# -------------

const FlatCodeInfo = "contract code"

proc hasFlatCode*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[bool] =
  var data = db.hasFlatCode(accPath).valueOr:
    error info.failedToFetch FlatCodeInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok(move data)

proc getFlatCode*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[seq[byte]] =
  var data = db.getFlatCode(accPath).valueOr:
    error info.failedToFetch FlatCodeInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok(move data)

proc putFlatCode*(
    db: CacheDbRef;
    accPath: Hash32;
    data: openArray[byte];
    info: static[string];
      ): Opt[void] =
  db.putFlatCode(accPath, data).isOkOr:
    error info.failedUpdating FlatCodeInfo, accPath=accPath.toStr,
      nCode=data.len, `error`=error
    return err()
  ok()

proc delFlatCode*(
    db: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[void] =
  db.delFlatCode(accPath).isOkOr:
    error info.failedDeleting FlatCodeInfo, accPath=accPath.toStr,
      `error`=error
    return err()
  ok()

proc clearFlatCode*(
    db: CacheDbRef;
    accRange: ItemKeyRange;
    info: static[string];
      ): Opt[void] =
  db.clearFlatCode(accRange).isOkOr:
    error info.failedDeleting FlatCodeInfo, accRange=accRange.flStr,
      `error`=error
    return err()
  ok()

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
