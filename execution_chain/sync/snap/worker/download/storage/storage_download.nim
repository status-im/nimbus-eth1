# Nimbus
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

## Storage Sub-MPT Downloads
## -------------------------
##
## See `README.md` in the same folder as this source file.
##

{.push raises: [].}

import
  std/sequtils,
  pkg/[chronicles, chronos, metrics, stew/interval_set],
  ../../[helpers, cache_db, mpt_build, worker_desc],
  ./storage_fetch

const
  emptyProof = seq[ProofNode].default

type
  StoStateDesc = object
    sharedDownload: bool                            # missing ranges on `ctx`
    reqRng: ItemKeyRange                            # download request
    stoRoot: StoreRoot
    state: WalkStoMissingIntvData                   # download state

declareGauge nec_snap_storage_coverage, "" &
  "Factor of accumulated storage slots ranges"

proc storageDownloadMetricsUpdate*(ctx: SnapCtxRef, info: static[string])

# ------------------------------------------------------------------------------
# Private helpers
# ------------------------------------------------------------------------------

template accPath(w: StoStateDesc): untyped =
  # Getter, shortcut
  w.state.accPath

template ranges(w: StoStateDesc): untyped =
  # Getter, shortcut
  doAssert not w.sharedDownload
  w.state.data.ranges

proc getSharedStoStateDesc(
    buddy: SnapPeerRef;
    info: static[string];
      ): Result[StoStateDesc,ErrorType] =
  # All available ranges might be in progress. Check for it.
  let ctx = buddy.ctx
  if ctx.pool.sharedDownload.stoAccount.isSome():
    ctx.pool.sharedDownload.stoUnproc.fetchLeast(unprocStorageRangeMax).isErrOr:
      let
        accPath = ctx.pool.sharedDownload.stoAccount.unsafeGet()
        accData = ctx.pool.cacheDB.getFlatAcc(accPath, info).valueOr:
          error info & ": Missing storage account", peer=buddy.peer,
            accPath=accPath.toStr, syncState=($buddy.syncState)
          return err(ECacheError)                   # cannot do much, here
      doAssert ctx.pool.sharedDownload.stoUnproc.borrowed.chunks() != 0
      var it = StoStateDesc(
        sharedDownload: true,
        stoRoot:        StoreRoot(accData.account.storageRoot),
        reqRng:         value)
      it.accPath = accPath
      it.state.data.ranges = ItemKeyRangeSet(nil)   # is default value anyway
      return ok(move it)
  err(ENoDataAvailable)

# ------------------------------------------------------------------------------
# Private helpers for `downloadImpl()`
# ------------------------------------------------------------------------------

proc storeValidatedSlots(
    buddy: SnapPeerRef;                             # Snap peer
    stoStatQ: var seq[StoStateDesc];                # to be modified
    qStart: int;                                    # first root/queue item
    data: StorageRangesData;                        # fetch result
    info: static[string];                           # Log message prefix
      ): Result[int,ErrorType] =
  ## Process a storage slots reply message data from the fetch utility.
  ##
  ## On success, the function returns the number of saved slots
  ##
  let
    ctx = buddy.ctx
    adb = ctx.pool.cacheDB
    peer {.inject,used.} = $buddy.peer              # logging only
  var
    nSlots {.inject.} = 0                           # return code

  # Validate and store sub-MPT data without proof records (i.e. full sub-MPTs)
  for n in 0 ..< data.slots.len:
    let
      slots = data.slots[n]
      stoRoot = stoStatQ[qStart + n].stoRoot
      accPath = stoStatQ[qStart + n].accPath
      ivReq = stoStatQ[qStart + n].reqRng

    nSlots += slots.len                             # return code info

    # Validate full sub-MPT.
    stoRoot.validate(low(ItemKey), slots, emptyProof).isOkOr:
      buddy.ctrl.zombie = true                      # peer not useful
      debug info & ": Storage full sub-MPT validation failed", peer,
        accPath=accPath.toStr, nth=n, stoRoot=stoRoot.toStr, nSlots=slots.len,
        syncState=($buddy.syncState)
      # Stop here. Inevitably, the sub-MPT entries following will be lost.
      return err(EValidationError)

    # Store validated full sub-MPT slot entries.
    for w in data.slots[n]:
      adb.putFlatSlot(accPath, w.slotHash, w.slotData, info).isOkOr:
        return err(ECacheError)

    # Mark the current sub-MPT complete in the local batch/cache.
    stoStatQ[qStart + n].ranges.clear()             # set MPT complete

  # Validate single last partial sub-MPT data with non-empty proof. The
  # entry `data.partial[]` is separate from the list `data.slots[[]]`.
  if 0 < data.proof.len:
    #
    # If there is a `proof[]` list, it was either because there was a
    # partial sub-MPT request in which case
    # * stoStatQ.len == 1
    # * data.slots.len == 0,
    #
    # or the last entry of a fetch response was delivered as a partial result
    # in which case
    # * data.slots.len + 1 <= stoStatQ.len.
    #
    # Note that the latter case includes the former.
    let
      topInx = data.slots.len
      stoRoot = stoStatQ[qStart + topInx].stoRoot
      accPath = stoStatQ[qStart + topInx].accPath
      ivReq = stoStatQ[qStart + topInx].reqRng

    nSlots += data.partial.len                      # return code info

    # Validate slots, some partial sub-MPT for this storage sub-MPT
    let mpt = stoRoot.validate(ivReq.minPt, data.partial, data.proof).valueOr:
      buddy.ctrl.zombie = true                      # peer not useful
      debug info & ": Storage partial sub-MPT validation failed", peer,
        accPath=accPath.toStr, stoRoot=stoRoot.toStr, nSlots,
          nProof=data.proof.len, syncState=($buddy.syncState)
      return err(EValidationError)

    # Store probably partial sub-MPT
    for w in data.partial:
      adb.putFlatSlot(accPath, w.slotHash, w.slotData, info).isOkOr:
        return err(ECacheError)

    # Handle shared download registered ranges first
    if stoStatQ[qStart + topInx].sharedDownload:
      doAssert ctx.pool.sharedDownload.stoUnproc.borrowed.chunks() != 0
      let limit = if mpt.rightMost: high(ItemKey)
                  else: min(data.partial[^1].slotHash.to(ItemKey), ivReq.maxPt)
      # Update missing intervals registry
      if limit < ivReq.maxPt:
        ctx.pool.sharedDownload.stoUnproc.commit(ivReq, limit+1, ivReq.maxPt)
      else:
        debug info & ": Shared storage sub-MPT commit", peer, ivReq=ivReq.flStr
        ctx.pool.sharedDownload.stoUnproc.commit(ivReq)

      # Check whether this registry is exhaused. If so, disable the registry.
      if ctx.pool.sharedDownload.stoUnproc.chunks() == 0:
        ctx.pool.sharedDownload.stoAccount = Opt.none(Hash32)
        debug info & ": Shared storage sub-MPT completed", peer,
          accPath=accPath.toStr, stoRoot=stoRoot.toStr, stoMptCov="100%",
          nProof=data.proof.len, syncState=($buddy.syncState)
      else:
        debug info & ": Shared storage sub-MPT updated", peer,
          accPath=accPath.toStr, stoRoot=stoRoot.toStr,
          stoMptCov=(1.0 - ctx.pool.sharedDownload.stoUnproc.totalRatio).pcStr,
          nProof=data.proof.len, syncState=($buddy.syncState)

    else:
      # Handle non shared ranges
      let rngRef = stoStatQ[qStart + topInx].ranges
      if mpt.rightMost():                            # no more right leafs
        rngRef.clear()                               # set MPT complete
      else:
        discard rngRef.reduce(ivReq.minPt,data.partial[^1].slotHash.to(ItemKey))

  ok(nSlots)

# ------------------------------------------------------------------------------
# Private helpers for `queueAndDownload()`
# ------------------------------------------------------------------------------

proc fetchAndLockStoList(
    buddy: SnapPeerRef;
    stateRoot: StateRoot;                           # for logging only
    info: static[string];                           # Log message prefix
      ): Result[seq[StoStateDesc],ErrorType] =
  ## Collect storage sub-MPT missing slot intervals records from the cache
  ## DB and remove these records. So the current peer is guaranteed unique
  ## access to these records.
  ##
  ## Unless error, the functions returns a non-empty list of eiter all
  ## partially or all fully missing sub-MPT records.
  ##
  ## Partially missing sub-MPTs have priority over fully missing ones. If
  ## a partially missing sub-MPT is returned. the list will have exactly
  ## one entry.
  ##
  ## The intended effect is, that peers workin in quasi-parallel will clean
  ## up/complete these kind of missing sub-MPTs first.
  ##
  let
    ctx = buddy.ctx
    adb = ctx.pool.cacheDB
  var
    stoFullQ = newSeqOfCap[StoStateDesc](fetchStorageBatchMax)
    stoPartQ = newSeqOfCap[StoStateDesc](1)

  # Check whether the a storage sub-MPT is available. If so, use it.
  let rc = buddy.getSharedStoStateDesc(info)
  if rc.isOk:
    debug info & ": Shared storage sub-MPT registry will be used",
      peer=buddy.peer, accPath=rc.value.accPath.toStr,
      stoMptCov=(1.0 - ctx.pool.sharedDownload.stoUnproc.totalRatio).pcStr
    stoPartQ.add rc.value
    debug info & ": Shared storage sub-MPT range request", peer=buddy.peer,
      accPath=rc.value.accPath.toStr, ivReq=rc.value.reqRng.flStr,
      syncState=($buddy.syncState)
    return ok(stoPartQ)
  elif rc.error != ENoDataAvailable:
    return err(rc.error)

  # Collect as full and partial storage sub-MPTs in different queues.
  for w in adb.walkStoMissingIntv:
    if 0 < w.error.len:
      error info & ": Error walking missing storage list", `error`=w.error
      return err(ECacheError)

    # Check whether the storage sub-MPT for this account was cached at a
    # previous session and the corresponding data record for this account
    # has not been updated, yet.
    if buddy.ctx.pool.sharedDownload.accUnproc.covered w.accPath.to(ItemKey):
      continue                                      # come back later

    # Check if one can register this sub-MPT on the shared download
    # register. Doing it here potentially avoids an extra cache DB
    # lookup.
    if ctx.pool.sharedDownload.stoAccount.isNone() and
       not w.data.ranges.isFullRange():
      # Set up a new shared download register
      ctx.pool.sharedDownload.stoAccount = Opt.some(w.accPath)
      ctx.pool.sharedDownload.stoUnproc.init w.data.ranges
      let it = buddy.getSharedStoStateDesc(info).valueOr:
        raiseAssert "Empty shared range unexpected" &
          ", peer=" & $buddy.peer &
          ", root=" & stateRoot.toStr &
          ", pivot=" & $buddy.ctx.pool.pivotNum &
          ", error=" & $error
      debug info & ": Shared storage sub-MPT created", peer=buddy.peer,
        accPath=w.accPath.toStr, ivReq=it.reqRng.flStr,
        syncState=($buddy.syncState)
      stoPartQ.add it
      break                                         # proceed with locking

    let acc = adb.getFlatAcc(w.accPath, info).valueOr:
      error info & ": Missing storage account", peer=buddy.peer,
        accPath=w.accPath.toStr, syncState=($buddy.syncState)
      return err(ECacheError)                       # cannot do much, here

    if w.data.ranges.isFullRange():
      stoFullQ.add StoStateDesc(
        sharedDownload: false,
        reqRng:  ItemKeyRangeMax,
        stoRoot: StoreRoot(acc.account.storageRoot),
        state:   w)
      if fetchStorageBatchMax <= stoFullQ.len:      # add item unless seq-max
        break
    else:                                           # => partial MPT
      # Ignore busy shared download sub-MPT
      if w.accPath == ctx.pool.sharedDownload.stoAccount.get(zeroHash32):
        debug info & ": Shared storage sub-MPT is busy", peer=buddy.peer,
          accPath=w.accPath.toStr, syncState=($buddy.syncState)
        continue
      let reqRng = w.data.ranges.ge().valueOr:      # download partial sub-MPT
        raiseAssert "Empty range unexpected" &
          ", peer=" & $buddy.peer &
          ", root=" & stateRoot.toStr &
          ", pivot=" & $buddy.ctx.pool.pivotNum
      stoPartQ.add StoStateDesc(
        sharedDownload: false,
        reqRng:  reqRng,
        stoRoot: StoreRoot(acc.account.storageRoot),
        state:   w)
      break                                         # only a single item queue

    # End `for walkStoMissingIntv`

  # Remove storage items from cache DB. So there is unique access for
  # this peer. To work savely, this needs to be done outside the above
  # iterator over `walkStoMissingIntv()`.
  if 0 < stoPartQ.len:
    let accPath = stoPartQ[0].accPath
    adb.putStoLock(accPath, info).isOkOr:           # mark sub-MPT in-use
      return err(ECacheError)                       # cannot do much, here
    adb.delStoMissingIntv(accPath, info).isOkOr:    # remove sub-MPT record
      return err(ECacheError)                       # cannot do much, here
    return ok(stoPartQ)

  if stoFullQ.len == 0:                             # empty batch
    return err(ECompleted)                          # done so far

  # Same as for `stoPartQ[]`.
  for w in stoFullQ:
    adb.putStoLock(w.accPath, info).isOkOr:         # mark sub-MPT in-use
      return err(ECacheError)                       # cannot do much, here
    adb.delStoMissingIntv(w.accPath, info).isOkOr:
      return err(ECacheError)                       # cannot do much, here

  ok(stoFullQ)

proc saveStoUpdates(
    buddy: SnapPeerRef;
    stoStatQ: openArray[StoStateDesc];
    info: static[string];                           # Log message prefix
      ): Result[int,ErrorType] =
  ## Post process updated storage sub-MPT. The corresponding accounting data
  ## are updated on the cache DB.
  ##
  ## On success, the function returns the number of partial sub-MPTs
  ## updated.
  ##
  let
    ctx = buddy.ctx
    adb = ctx.pool.cacheDB
  var (nPartial, nErrors) = (0,0)
  for w in stoStatQ:
    if w.sharedDownload:
      # Do not rempve lock record until shared register is set inactive
      if ctx.pool.sharedDownload.stoAccount.isSome():
        continue
      debug info & ": Shared storage sub-MPT done with",
        peer=buddy.peer, accPath=w.accPath.toStr
    elif 0 < w.ranges.chunks():
      # Save back incomplete sub-MPT. Store updated interval of missing slots.
      # The corresounding accounts record needs not to be updated.
      nPartial.inc
      adb.putStoMissingIntv(w.accPath, w.state.data, info).isOkOr:
        nErrors.inc                                 # cannot do much, here

    adb.delStoLock(w.accPath, info).isOkOr:         # clear sub-MPT lock
      nErrors.inc                                   # cannot do much, here
    # End `for ..`

  if 0 < nErrors:
    return err(ECacheError)
  ok(nPartial)

# ------------------------------------------------------------------------------
# Private functions
# ------------------------------------------------------------------------------

template downloadImpl(
    buddy: SnapPeerRef;                             # Snap peer
    stateRoot: StateRoot;
    stoStatQ: var seq[StoStateDesc];                # to be modified
    info: static[string];                           # Log message prefix
      ): auto =
  ## Async/template
  ##
  ## On success, the function returns the number of slots cached on DB.
  ##
  var bodyRc = Result[int,ErrorType].err(EGeneric)
  block body:
    let
      accKeys = stoStatQ.mapIt(it.accPath.to(ItemKey))

      # If the first entry is a full missing sub-MPT, then all queue entries
      # are the same. If the first entry is a partial sub-MPT, then the
      # `stoStatQ[]` is a single entry list.
      ivReq = stoStatQ[0].reqRng

    # Fetch storage slots from list `accKeys[]`
    var
      start = 0
      nSlots = 0
    while start < accKeys.len:
      let accKeysLeft = accKeys[start .. ^1]

      # Fetch from network
      let data = buddy.fetchStorage(stateRoot, accKeysLeft, ivReq).valueOr:
        if 0 < start:
          break
        bodyRc = typeof(bodyRc).err(error)
        break body                                  # error => return

      # Store and validate data
      let n = buddy.storeValidatedSlots(stoStatQ, start, data, info).valueOr:
        bodyRc = typeof(bodyRc).err(error)
        break body                                  # exit => error
      nSlots += n                                   # update counter

      # Prepare next cycle
      start += data.slots.len + (0 < data.proof.len).ord

      if buddy.ctrl.stopped:
        break
      # End `while` accounts left

    bodyRc = typeof(bodyRc).ok(nSlots)
    # End `body`

  bodyRc                                            # return code

template queueAndDownload(
    buddy: SnapPeerRef;                             # Snap peer
    stateRoot: StateRoot;
    info: static[string];                           # Log message prefix
      ): auto =
  ## Async/template
  ##
  var bodyRc = Result[void,ErrorType].err(EGeneric)
  block body:
    let
      peer {.inject,used.} = $buddy.peer            # logging only
      root {.inject,used.} = stateRoot.toStr        # logging only
      pivot {.inject,used.} = buddy.ctx.pool.pivotNum

    # Collect some missing storage intervals from cache. If the function
    # `fetchAndLockStoList()` succeeds, it will return a non-empty list.
    var stoStatQ = buddy.fetchAndLockStoList(stateRoot, info).valueOr:
      bodyRc = typeof(bodyRc).err(error)            # maybe completed, already
      break body

    # Download a list of full sub-MPTs, or a single one with a sub-range.
    # The `downloadImpl()` directive below will store any success in the
    # `stoStatQ[]` list.
    let nSlots {.inject.} = buddy.downloadImpl(stateRoot,stoStatQ,info).valueOr:
      buddy.saveStoUpdates(stoStatQ, info).isOkOr:  # restore by `stoStatQ[]`
        bodyRc = typeof(bodyRc).err(ECacheError)
        break body                                  # oops, serious error
      bodyRc = typeof(bodyRc).err(error)
      break body

    # Save rest if there is any (i.e. partially completes storage tries)
    let nPartial {.inject,used.} = buddy.saveStoUpdates(stoStatQ, info).valueOr:
      trace info & ": Storage processing failed", peer, root, pivot,
        nSlots, syncState=($buddy.syncState), `error`=bodyRc.error
      bodyRc = typeof(bodyRc).err(error)
      break body

    debug info & ": Storage sub-MPTs saved", peer, root,
      pivot, nComplete=(stoStatQ.len - nPartial), nPartial,
      nSlots, syncState=($buddy.syncState)

    ctx.storageDownloadMetricsUpdate(info)          # update metrics

    bodyRc = typeof(bodyRc).ok()
    # End `block body`

  bodyRc                                            # visual alignment

# ------------------------------------------------------------------------------
# Public function
# ------------------------------------------------------------------------------

proc storageDownloadMetricsReset*(ctx: SnapCtxRef) =
  metrics.set(nec_snap_storage_coverage, 0)

proc storageDownloadMetricsUpdate*(ctx: SnapCtxRef, info: static[string]) =
  let start = Moment.now()
  var
    q: seq[float]
    n: int
  let
    sharedAcc = ctx.pool.sharedDownload.stoAccount.get(otherwise=zeroHash32)
  for w in ctx.pool.cacheDB.walkStoMissingIntv():
    # The `sharedAcc` register is never a full range on disk
    if w.data.ranges.isFullRange:
      n.inc
    elif sharedAcc == w.accPath:
      q.add ctx.pool.sharedDownload.stoUnproc.totalRatio()
    else:
      q.add w.data.ranges.totalRatio()
  let
    d = n + q.len
    r = if 0 < d: (n.float + q.foldl(a+b, 0.0)) / d.float else: 0.0
  metrics.set(nec_snap_storage_coverage, 1.0 - r)
  if 0 < n or 0 < q.len:
    trace info & ": strorage metrics", n, q, r, nSnapPeers=ctx.nSyncPeers(),
      ela=(Moment.now()-start).toStr

template storageDownloadCommit*(
    ctx: SnapCtxRef;
    timer: TimerDataRef;
    info: static[string];
      ): auto =
  ## Async template
  ##
  ## Get ready for state forward procedure using BAL.
  ##
  ## In particular, for partial storage sub-MPTs the account must be re-fetched
  ## so that the storage root can be updated. This is needed for completing the
  ## storage tree from the updated state.
  ##
  var bodyRc = Result[void,ErrorType].err(EGeneric)
  block body:
    if not ctx.pool.sharedDownload.accUnproc.synced():
      error info & ": Cannot commit while unsynced accounts ranges"
      bodyRc = typeof(bodyRc).err(EAccountUnsynced)
      break body
    # Check for clean accounts registry.
    if ctx.pool.sharedDownload.accUnproc.borrowed.chunks != 0:
      error info & ": Cannot update while processing account ranges",
        nLockedAccountRanges=ctx.pool.sharedDownload.accUnproc.borrowed.chunks
      bodyRc = typeof(bodyRc).err(EAccountLock)
      break body                                    # failed

    let
      adb = ctx.pool.cacheDB
      nStoLock {.inject.} = adb.nStoLock()
    if 0 < nStoLock:
      error info & ": Cannot update while processing storage ranges", nStoLock
      bodyRc = typeof(bodyRc).err(EStorageLock)
      break body                                    # failed

    # Process paths for partial sub-MPTs.
    var nPartMpt {.inject,used.} = 0
    for w in adb.walkStoMissingIntv():
      if 0 < w.error.len:
        error info & ": Error walking missing storage list", `error`=w.error
        bodyRc = typeof(bodyRc).err(ECacheError)
        break body
      # Mark account deleted while leaving the record in the database.
      discard ctx.pool.sharedDownload.accUnproc.unprocessed.merge(
                                                     w.accPath.to(ItemKey))
      nPartMpt.inc
      timer.yieldThread()

    if 0 < nPartMpt:
      debug info & ": Updated storage accounts for re-fetch", nPartMpt

    bodyRc = typeof(bodyRc).ok()
    # End `block body`

  bodyRc

template storageDownload*(
    buddy: SnapPeerRef;                             # Snap peer
    stateRoot: StateRoot;
    info: static[string];                           # Log message prefix
      ): auto =
  ## Async/template
  ##
  ## Download storage dara.
  ##
  ## Unless a serious error occurs, it stops with error `ECompleted` if the
  ## storade batch wss exhaused, and with `ok()` if the peer has stopped.
  ##
  var bodyRc = Result[void,ErrorType].err(EGeneric)
  block body:

    while not buddy.ctrl.stopped:
      buddy.queueAndDownload(stateRoot, info).isOkOr:
        bodyRc = typeof(bodyRc).err(error)
        break body                                  # return error

    bodyRc = typeof(bodyRc).ok()
    # End `block body`

  bodyRc

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
