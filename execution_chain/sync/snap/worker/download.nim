# Nimbus
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

{.push raises: [].}

import
  std/bitops,
  pkg/[chronicles, chronos, stew/interval_set],
  ./download/[account, bals, code, header, storage],
  ./[helpers, cache_db, worker_desc]

logScope:
  topics = "snap sync"

export
  account, header, storage

type
  DownloadInfo = tuple
    accDone: bool
    stoDone: bool
    codeDone: bool

# ------------------------------------------------------------------------------
# Private helpers
# ------------------------------------------------------------------------------

proc clearAccounts(
    adb: CacheDbRef;
    accRange: ItemKeyRange;
    info: static[string];
      ): Opt[void] =
  ?adb.clearFlatAcc(accRange, info)
  ?adb.clearStoMissingIntv(accRange, info)
  ?adb.clearStoLock(accRange, info)
  ?adb.clearMissingBlob(accRange, info)
  ?adb.clearCodeLock(accRange, info)
  ?adb.clearFlatCode(accRange, info)
  ?adb.clearFlatSlot(accRange, info)
  ok()

proc delAccount(
    adb: CacheDbRef;
    accPath: Hash32;
    info: static[string];
      ): Opt[void] =
  ?adb.delFlatAcc(accPath, info)
  ?adb.delStoMissingIntv(accPath, info)
  ?adb.delStoLock(accPath, info)
  ?adb.delMissingBlob(accPath, info)
  ?adb.delCodeLock(accPath, info)
  ?adb.delFlatCode(accPath, info)
  ?adb.clearFlatSlot(accPath, info)
  ok()

proc getStateRoot(
    buddy: SnapPeerRef;
    info: static[string];
      ): Opt[(StateRoot,BlockNumber)] =
  let
    adb = buddy.ctx.pool.cacheDB
    accState = ?adb.getAccMissingIntv(info)
    stateHdr = ?adb.getHeader(accState.number, info)
  ok((StateRoot stateHdr.stateRoot, accState.number))

proc getLastBalNum(ctx: SnapCtxRef): BlockNumber =
  ## Return `BlockNumber(0)` unless found. No error logging here.
  let maybe = ctx.pool.cacheDB.lastBalNumber().valueOr:
    return BlockNumber(0)
  if maybe.isSome():
    return maybe.unsafeGet()
  # BlockNumber(0)

proc downloadReady(
    ctx: SnapCtxRef;
    info: static[string];
      ): Opt[DownloadInfo] =
  let adb = ctx.pool.cacheDB
  var w: DownloadInfo
  w.accDone = ctx.pool.sharedDownload.accUnproc.synced() and ctx.pool.sharedDownload.accUnproc.chunks() == 0
  w.stoDone = not ?adb.hasStoMissingIntv(info) and not ?adb.hasStoLock(info)
  w.codeDone = not ?adb.hasMissingBlob(info) and not ?adb.hasCodeLock(info)
  ok(w)

# ------------------------------------------------------------------------------
# Private function
# ------------------------------------------------------------------------------

template flushRecentState(
    ctx: SnapCtxRef;
    accState: CacheAccMissingIntvData;
    info: static[string];
      ): auto =
  ## Async template
  ##
  ## Use the stored value of `AccMissingIntv` state record for purging
  ## the current state, so that the data recors match the state record.
  ##
  var bodyRc = Opt[void].err()
  block body:
    let adb = ctx.pool.cacheDB

    var timer = TimerDataRef(time: Moment.now())
    debug info & ": Cleaning up partial state download cycle",
      cycle=accState.cycle
    # Loop over to be missing accounts intervals.
    for iv in accState.ranges.increasing:
      adb.clearAccounts(iv, info).isOkOr:
        break body
      timer.yieldThread()

    # Collect paths for partial storage sub-MPTs
    var accPaths: seq[Hash32]
    for w in adb.walkStoMissingIntv:
      if 0 < w.error.len:
        error info & ": Error walking missing storage list",
          cycle=accState.cycle, `error`=w.error
        break body                                  # failed
      accPaths.add w.accPath
      timer.yieldThread()

    # Add lock paths from a hard crash
    for w in adb.walkStoLock:
      accPaths.add w
    for w in adb.walkCodeLock:
      accPaths.add w

    # Delete all accounts for partial sub-MPTs. They cannot be reliably
    # BAL forwarded as it is not clear whether they were introduced in a
    # previous cycle, in which case they could stay.
    for accPath in accPaths:
      discard accState.ranges.merge(accPath.to(ItemKey))
      adb.delAccount(accPath, info).isOkOr:
        break body
      timer.yieldThread()

    bodyRc = typeof(bodyRc).ok()
    # End `block body`

  bodyRc

proc getFirstPivotFromFinNumber(
    ctx: SnapCtxRef;
    info: static[string];
      ): Opt[BlockNumber] =
  ## Opportunistically fetch the pivot number from an ongoing first sync
  ## and use it to set the pivot.
  if ctx.pool.pivotNum == 0 and                     # => forwardNum == 0
     ctx.pool.headerSync == HeaderGenSyncing:       # downloading first headers?
    ctx.hdrCache.finHeader().isErrOr:
      if ctx.chain.com.isAmsterdamOrLater(value.timestamp):
        # Store header. So the pivot has a target on the DB. Note that this
        # same header might also be stored independently by the header
        # downloader.
        ctx.pool.cacheDB.putHeader(value, info).isErrOr:
          debug info & ": Opportunistically accept pivot", pivot=value.number
          ctx.pool.balSupported = true              # so state download ok, now
          return Opt.some(value.number)
  Opt.none(BlockNumber)

proc verifyAmsterdamOrLater(
    ctx: SnapCtxRef;
    info: static[string];
      ): Opt[void] =
  if ctx.pool.balSupported:
    return ok()

  ctx.pool.cacheDB.lastHeader().isErrOr:
    if value.isSome():
      let lastHdr = value.unsafeGet()
      if ctx.chain.com.isAmsterdamOrLater(lastHdr.timestamp):
        ctx.pool.balSupported = true
        return ok()
      # Not logging until the first headers batch was downloaded
      if lastHdr.number == BlockNumber(0):
        return err()
    else:
      # Not logging until the first headers batch was downloaded
      return err()

  ctx.pool.lastNoBalSupport.logCtrl(noBalSupportLogWaitInterval):
    chronicles.info info & ": No BAL support yet (needs Amsterdam or later)"
  err()

# ------------------------------------------------------------------------------
# Public function(s)
# ------------------------------------------------------------------------------

proc downloadInit*(
    ctx: SnapCtxRef;
    info: static[string];
      ): Opt[void] =
  ## Initialise download. If successful, the accounts register
  ## `.sharedDownload.accUnproc` is marked `synced` and the `pivot`
  ## is non-zero.
  ##
  if not ctx.pool.sharedDownload.accUnproc.synced():
    # Update state number that can be advanced to
    ctx.pool.forwardNum = ctx.getLastBalNum()       # can forward to that state

    let adb = ctx.pool.cacheDB
    if ?adb.hasAccMissingIntv(info):                # have an account state?
      let accState = ?adb.getAccMissingIntv(info)
      if accState.number == 0:                      # should not happen
        ctx.pool.sharedDownload.accUnproc.clear()
        return err()
      # Initialise. Copy persistentent reference from cache DB
      ctx.pool.sharedDownload.accUnproc.unprocessed = accState.ranges
      ctx.pool.pivotNum = accState.number           # set pivot
      ctx.pool.sharedDownload.accUnproc.synced = true
      if (accState.cycle and 1u) == 0:
        info info & ": Continue downloading pivot state data",
          pivot=ctx.pool.pivotNum, forward=ctx.pool.forwardNum,
          cycle=(1 + accState.cycle)
      else:
        # This one comes in with resuming a session
        info info & ": Continue forwarding pivot state",
          pivot=ctx.pool.pivotNum, forward=ctx.pool.forwardNum,
          cycle=accState.cycle
    else:                                           # no account state yet
      let firstPivot = ctx.getFirstPivotFromFinNumber(info)
      ?ctx.verifyAmsterdamOrLater(info)

      let number = if firstPivot.isSome(): firstPivot.unsafeGet()
                   else: ?adb.lastHeaderNumber(info)  # => err() unless headers
      if number == 0:
        return err()
      var accRng = ItemKeyRangeSet.init ItemKeyRangeMax
      ?adb.putAccMissingIntv(number, 0u, accRng, info)  # new state
      accRng = ItemKeyRangeSet(nil)                 # clear memory
      ctx.pool.sharedDownload.accUnproc.init ItemKeyRangeMax
      ctx.pool.sharedDownload.accUnproc.synced = true
      ctx.pool.pivotNum = number                    # set pivot
      info info & ": Start downloading pivot state data",
        pivot=ctx.pool.pivotNum, forward=ctx.pool.forwardNum, cycle=1

  elif ctx.pool.pivotNum == 0:                      # should not happen
    ctx.pool.sharedDownload.accUnproc.clear()
    return err()

  ctx.accountDownloadMetricsUpdate()
  ctx.storageDownloadMetricsUpdate(info)
  ok()

template downloadCommit*(
    ctx: SnapCtxRef;
    info: static[string];
      ): auto =
  ## Async template
  ##
  ## Finish downloading.
  ##
  # This directive should come last after storing state data when all peers
  # are idle (i.e. synchronised.) It will update the tables and delete partial
  # MPTs.
  var bodyRc = Result[void,ErrorType].ok()
  block body:
    var timer = TimerDataRef(time: Moment.now())

    ctx.storageDownloadCommit(timer, info).isOkOr:
      bodyRc = typeof(bodyRc).err(error)
      break body

    ctx.codeDownloadCommit(timer, info).isOkOr:
      bodyRc = typeof(bodyRc).err(error)
      break body

    ctx.accountDownloadCommit(info).isOkOr:
      bodyRc = typeof(bodyRc).err(error)
      break body

    chronicles.info info & ": Ready for forwarding pivot state"
    # End `block body`

  bodyRc

template downloadRollback*(
    ctx: SnapCtxRef;
    info: static[string];
      ): auto =
  ## Async template
  ##
  ## Clear current state
  ##
  var bodyRc = Opt[void].err()
  block body:
    if not ctx.pool.sharedDownload.accUnproc.synced():
      error info & ": Cannot rollback when accounts are unsynced"
      break body
    let adb = ctx.pool.cacheDB
    var accState = adb.getAccMissingIntv(info).valueOr:
      break body

    # Rollback state
    ctx.flushRecentState(accState, info).isOkOr:
      break body

    # Discard accounted ranges from the descriptor and set it back to the
    # cached reference state. The cached `cycle` number stays the same.
    # This can be used for discerning `commit` (odd cycle) from
    # `rollback` (even cycle.)
    ctx.pool.sharedDownload.accUnproc.clear()       # reset account accounting
    # Re-initialise. Copy persistent reference from cache DB
    ctx.pool.sharedDownload.accUnproc.unprocessed = accState.ranges
    ctx.pool.sharedDownload.accUnproc.synced = true
    accState.ranges = ItemKeyRangeSet(nil)          # no more needed (see GC)

    warn info & ": Rolled back downloaded state"

    bodyRc = typeof(bodyRc).ok()
    # End `block body`

  bodyRc

template downloadState*(
    buddy: SnapPeerRef;
    info: static[string];
      ): auto =
  ## Async/template
  ##
  ## Fetch and stash account, storage, and code ranges for available state
  ## roots, the order of which is determined by the following criteria with
  ## decreaning priority
  ##
  ## * the state that has already the most accounts downloaded
  ## * the pivot state for this `peer`
  ## * other states with decreasing block number (i.e. most recent first)
  ##   + not older than the first two states (if any),
  ##   + and no more than `nWorkingStateRoots`
  ##
  var bodyRc = Result[void,ErrorType].ok()
  block body:
    let
      ctx = buddy.ctx

      (stateRoot, number {.inject.}) = buddy.getStateRoot(info).valueOr:
        trace info & ": Not ready yet for downloading", peer,
          syncState=($buddy.syncState), nSyncPeers=ctx.nSyncPeers()
        bodyRc = typeof(bodyRc).err(EGeneric)
        break body

      peer {.inject,used.} = $buddy.peer            # logging only
      root {.inject,used.} = stateRoot.toStr        # logging only

    # Run through different download entities as long as they are available.
    # Non-availability might also mean tat they are temporarily blocked and
    # might be available later.
    #
    # bitmask doEntity:
    # * bit 0: do accounts
    # * bit 1: do storages
    # * bit 2: do contract codes
    #
    var
      didSomething = false                          # logging only
      doEntity = toMask[int](0..2)
      nRefreshSeq = 0
    while buddy.ctrl.running and doEntity != 0:

      if doEntity.testBit(0):
        let rc = buddy.accountDownload(stateRoot, number, info)
        if rc.isOk:
          didSomething = true                       # logging only

          if rc.value:                              # refresh only?
            # The storage downloader will not be called until several
            # accounts are refreshed consecutively in refresh-only mode.
            nRefreshSeq.inc                         # consec. refresh requests
            if nRefreshSeq < nConsecutiveAccountRefreshMax:
              continue
          nRefreshSeq = 0                           # reset request seq count

          doEntity.setBit(1)                        # re-activate storage & code
          doEntity.setBit(2)
        elif rc.error == ECompleted:
          doEntity.clearBit(0)                      # done with accounts
        else:
          bodyRc = typeof(bodyRc).err(rc.error)
          break

      if doEntity.testBit(1):
        if buddy.ctrl.stopped:
          break
        let rc = buddy.storageDownload(stateRoot, number, info)
        if rc.isOk:
          didSomething = true                       # logging only
        elif rc.error == ECompleted:
          doEntity.clearBit(1)                      # done with storage so far
        else:
          bodyRc = typeof(bodyRc).err(rc.error)
          break

      if doEntity.testBit(2):
        if buddy.ctrl.stopped:
          break
        let rc = buddy.codeDownload(stateRoot, number, info)
        if rc.isOk:
          didSomething = true                       # logging only
        elif rc.error == ECompleted:
          doEntity.clearBit(2)                      # done with code so far
        else:
          bodyRc = typeof(bodyRc).err(rc.error)
          break
      # End `while ..`

    let data {.used.} = ctx.downloadReady(info).valueOr:
      trace info & ": Error reading cache DB", peer,
        syncState=($buddy.syncState), nSyncPeers=ctx.nSyncPeers()
      break body

    if didSomething:
      chronicles.info info & ": Downloaded pivot state data", peer,
        pivot=ctx.pool.pivotNum,
        accCoverage=(1.0 - ctx.pool.sharedDownload.accUnproc.totalRatio).pcStr,
        accountsDone=data.accDone, storageDone=data.stoDone,
        codeDone=data.codeDone, nSyncPeers=ctx.nSyncPeers()
      discard

    # End `block body`

  bodyRc                                            # return value

template downloadBals*(
    buddy: SnapPeerRef;
    info: static[string];
      ): auto =
  var bodyRc = Result[void,ErrorType].err(EGeneric)
  block body:
    let
      ctx = buddy.ctx
      peer {.inject,used.} = $buddy.peer            # logging only

    if not ctx.pool.balsLocked.isNil:               # already downloading?
      bodyRc = typeof(bodyRc).err(EPeerLock)
      break body

    ctx.pool.balsLocked = buddy                     # unique access
    let rc = buddy.balsDownloadAppend(info)
    ctx.pool.balsLocked = SnapPeerRef(nil)

    if rc.isErr:
      bodyRc = typeof(bodyRc).err(rc.error)
      break body

    ctx.pool.forwardNum = ctx.getLastBalNum()
    bodyRc = typeof(bodyRc).ok()

    chronicles.info info & ": Downloaded BALs", pivot=ctx.pool.pivotNum,
      forward=ctx.pool.forwardNum, nBALs=rc.value,
      balsDone=(ctx.pool.forwardNum <= ctx.pool.pivotNum)

  bodyRc

template downloadResume*(
    ctx: SnapCtxRef;
    info: static[string];
      ): auto =
  ## Async template
  ##
  ## Attempt to resume an interrupted download session. In case of success,
  ## it always leaves an odd cycle number stored with the `AccMissingIntv`
  ## cache DB table record.
  ##
  ## The function returns an error, if the cache DB is not fit for
  ## session resuming. The DB has to be reset in that case.
  ##
  ## Otherwise the return code is `false`, if there is no session to
  ## resume, and `true`, otherwise.
  ##
  var bodyRc = Opt[bool].err()
  block body:
    let adb = ctx.pool.cacheDB

    # Reset unless there is at least one completed download cycle.
    let maybe = adb.getAccMissingIntv().valueOr:
      # This is a DB error, so reported as error.
      error info & ": Error accessing missing account ranges", `error`=error
      break body                                    # reset required
    var accState = maybe.valueOr:
      bodyRc = typeof(bodyRc).ok(false)             # no session yet
      break body
    let cycle {.inject.} = accState.cycle
    if accState.cycle == 0:
      chronicles.info info & ": Rejecting previous session", cycle
      break body                                    # reset required

    # When resuming a partial state download cycle, all accounts that were
    # added in this cycle must be deleted. The reason for that is, that one
    # cannot expect to resume state downloading for the same pivot. So the
    # partial state must be removed. Then a BAL forward can be applied to the
    # next usable state.
    if (accState.cycle and 1u) == 0:                # even cycle number
      ctx.flushRecentState(accState, info).isOkOr:
        break body                                  # reset required

      # Save changes. The cycle number is incremented to become odd. So it
      # this indicates to have commited an empty state download, followed by
      # BAL forward.
      accState.cycle.inc
      adb.putAccMissingIntv(accState, info).isOkOr:
        break body                                  # reset required

    else:                                           # odd cycle number
      let
        nStoLock {.inject.} = adb.nStoLock()
        nCodeLock {.inject.} = adb.nCodeLock()
      # Cannot have lock entries outside the last download state
      if 0 < nStoLock or 0 < nCodeLock:
        debug info & ": Rejecting session with stray lock records",
          cycle, nStoLock, nCodeLock
        break body                                  # reset required

    bodyRc = typeof(bodyRc).ok(true)                # can resume
    # End `block body`

  bodyRc

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
