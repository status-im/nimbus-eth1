# Nimbus
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed and distributed under either of
#   * MIT license (license terms in the root directory or at
#     https://opensource.org/licenses/MIT).
#   * Apache v2 license (license terms in the root directory or at
#     https://www.apache.org/licenses/LICENSE-2.0).
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

{.push raises:[].}

import
  std/sets,
  pkg/[chronicles, chronos, metrics],
  pkg/eth/common,
  ./blocks/blocks_unproc,
  ./update/[update_eta, update_metrics],
  ./[headers, worker_desc]

export
  update_eta, update_metrics

logScope:
  topics = "beacon sync"

declareGauge nec_sync_last_block_imported, "" &
  "last block successfully imported/executed by FC module"

declareGauge nec_sync_head, "" &
  "Current sync target block number (if any)"

type ResetLingerError* = enum
  NotApplicable = 0
  DownloadCancelled                                 # retry when finished
  AboutFinishing                                    # retry when finished

# ------------------------------------------------------------------------------
# Private functions, state handler helpers
# ------------------------------------------------------------------------------

proc updateSuspendSyncer(ctx: BeaconCtxRef) =
  ## Clean up sync target buckets, stop syncer activity, and and get ready
  ## for awaiting a new request from the `CL`.
  ##
  let lastHeadHash = ctx.hdrCache.headHash
  ctx.hdrCache.clear()
  ctx.pool.failedPeers.clear()
  ctx.pool.seenData = false
  ctx.subState.cancelRequest.reset

  ctx.hibernate = true

  # Update metrics
  ctx.blocksEtaInit()
  metrics.set(nec_sync_last_block_imported, 0)
  metrics.set(nec_sync_head, 0)

  info "Suspending syncer", base=ctx.chain.baseNumber,
    head=ctx.chain.latestNumber, nSyncPeers=ctx.nSyncPeers()

  # Done for stand-by/server mode
  if ctx.pool.standByMode != BeaconServerMode.none:
    return

  # A `CL` head update that arrived while the session was still open was
  # ignored by the header chain cache. Replay the latest one if it still
  # needs a sync, i.e. neither the head nor its parent is known to the `FC`
  # module (as on the forkchoice path), and it is not the head of the session
  # just ended (e.g. cancelled after an invalid block.)
  let consHead = ctx.hdrCache.latestConsHead()
  if 0 < consHead.number:
    let consHash = consHead.computeBlockHash()
    if consHash != lastHeadHash and
       ctx.chain.headerByHash(consHash).isErr and
       ctx.chain.headerByHash(consHead.parentHash).isErr:
      ctx.hdrCache.headTargetUpdate(consHead, ctx.hdrCache.latestFinHash())

proc commitCollectHeaders(ctx: BeaconCtxRef; info: static[string]): bool =
  ## Link header chain into `FC` module. Gets ready for block import.
  ##
  # This function does the job linking into `FC` module proper
  ctx.hdrCache.commit().isOkOr:
    trace info & ": cannot finalise header chain",
      B=ctx.chain.baseNumber, L=ctx.chain.latestNumber,
      D=ctx.hdrCache.antecedent.number, H=ctx.hdrCache.head.number,
      `error`=error
    return false

  true

proc setupProcessingBlocks(ctx: BeaconCtxRef; info: static[string]) =
  ## Prepare for blocks processing
  ##
  # Reset for useles block download detection (to avoid deadlock)
  ctx.pool.failedPeers.clear()
  ctx.pool.seenData = false

  # Re-initialise sub-state variables
  ctx.subState.topNum = ctx.hdrCache.antecedent.number - 1
  ctx.subState.headNum = ctx.hdrCache.head.number
  ctx.subState.headHash = ctx.hdrCache.headHash

  metrics.set(nec_sync_last_block_imported, ctx.subState.topNum.int64)
  metrics.set(nec_sync_head, ctx.subState.headNum.int64)

  # Update list of block numbers to process
  ctx.blocksUnprocSet(ctx.subState.topNum + 1, ctx.subState.headNum)

# ------------------------------------------------------------------------------
# Private state transition handlers
# ------------------------------------------------------------------------------

func idleNext(ctx: BeaconCtxRef; info: static[string]): BeaconState =
  ## State transition handler
  if ctx.subState.cancelRequest and                 # failed activation..
     ctx.pool.stopBase.isSome():                    # ..in single run mode
    return BeaconState.linger                       # => wait for terminate

  # The header chain cache must be checked after checking for a failed
  # start of a single run. The reason is that the header chain cache might
  # semi-autonomously start a new session to be accepted (or rejected) by
  # the beacon syncer.
  if ctx.hdrCache.state == collecting:
    return BeaconState.headers

  idle

proc headersNext(ctx: BeaconCtxRef; info: static[string]): BeaconState =
  ## State transition handler
  if not ctx.pool.seenData and                      # cul-de-sac syncing?
     nFetchHeadersFailedInitialPeersThreshold < ctx.pool.failedPeers.len:
    debug info & ": too many failed header peers",
      failedPeers=ctx.pool.failedPeers.len,
      limit=nFetchHeadersFailedInitialPeersThreshold
    return headersCancel

  if ctx.subState.cancelRequest:
    return headersCancel

  if ctx.hdrCache.state == collecting:
    return BeaconState.headers

  if ctx.hdrCache.state == ready:
    return headersFinish

  headersCancel

func headersCancelNext(ctx: BeaconCtxRef; info: static[string]): BeaconState =
  ## State transition handler
  if ctx.poolMode:                                  # wait for peers to sync
    return headersCancel

  if ctx.pool.stopBase.isSome():                    # single run mode stop?
    return BeaconState.linger                       # stay until further notice

  idle                                              # will continue hibernating

proc headersFinishNext(ctx: BeaconCtxRef; info: static[string]): BeaconState =
  ## State transition handler
  if ctx.poolMode:                                  # wait for peers to sync
    return headersFinish

  if ctx.hdrCache.state == ready and
     ctx.commitCollectHeaders(info):                # commit downloading headers

    if ctx.pool.stopBase.isSome():                  # single run mode stop?
      return BeaconState.linger                     # stay until further notice

    ctx.setupProcessingBlocks info                  # init blocks processing
    return BeaconState.blocks                       # to blocks processing

  idle                                              # will continue hibernating

proc lingerNext(ctx: BeaconCtxRef; info: static[string]): BeaconState =
  ## State transition handler
  let state = case ctx.hdrCache.state:              # get termination state
              of locked: BeaconNotifierState.ok     # .. for notifier, et al.
              of orphan: BeaconNotifierState.reset
              else: BeaconNotifierState.failed

  if not ctx.pool.stopNotifier.isNil:               # notify success/failure
    ctx.pool.stopNotifier(state)
    ctx.pool.stopNotifier = BeaconNotifier(nil)     # run only once

  if state == BeaconNotifierState.reset:
    ctx.subState.cancelRequest = true

  if ctx.subState.cancelRequest:                    # req by `stopNotifier()`
    return BeaconState.idle                         # .. via `resetSingleRun()`

  BeaconState.linger

proc blocksNext(ctx: BeaconCtxRef; info: static[string]): BeaconState =
  ## State transition handler
  if not ctx.pool.seenData and         # checks for cul-de-sac syncing
     nFetchBodiesFailedInitialPeersThreshold < ctx.pool.failedPeers.len:
    debug info & ": too many failed block peers",
      failedPeers=ctx.pool.failedPeers.len,
      limit=nFetchBodiesFailedInitialPeersThreshold
    return blocksCancel

  if ctx.subState.cancelRequest:
    return blocksCancel

  if ctx.subState.headNum <= ctx.subState.topNum:
    return blocksFinish

  BeaconState.blocks

func blocksCancelNext(ctx: BeaconCtxRef; info: static[string]): BeaconState =
  ## State transition handler
  if ctx.poolMode:                                  # wait for peers to sync
    return blocksCancel
  idle                                              # will continue hibernating

func blocksFinishNext(ctx: BeaconCtxRef; info: static[string]): BeaconState =
  ## State transition handler
  if ctx.poolMode:                                  # wait for peers to sync
    return blocksCancel
  idle                                              # will continue hibernating

# ------------------------------------------------------------------------------
# Public functions
# ------------------------------------------------------------------------------

proc singleRunStart*(
    ctx: BeaconCtxRef;
    baseHeader: Header;
    notify: BeaconNotifier;
      ): Opt[void] =
  if ctx.pool.syncState != idle or
     ctx.pool.standByMode != BeaconServerMode.standBy:
    return err()

  # The header cache notifier event is triggered once, and then it blocks
  # (aka edge trigger event.) The header cache needs to be cleared as it
  # continuously collects FCU data and may even have started a shadow
  # session (with no effect.)
  ctx.pool.standByMode = BeaconServerMode.singleRun # leave stand-by mode
  ctx.pool.stopBase = Opt.some(baseHeader)          # set stop header
  ctx.pool.stopNotifier = notify                    # register notifier

  # Trigger a new session from last cached FCU update. It is up to the
  # caller to decide how to handle a zero finalised hash. Typically, the
  # `latestFinHash()` is monitored and `singleRunStart()` called when deemed
  # appropriate.
  ctx.hdrCache.clear()                              # ready for a new session
  ctx.hdrCache.headTargetUpdate(                    # start a new session
    ctx.hdrCache.latestConsHead(),
    ctx.hdrCache.latestFinHash())

  ok()

proc resetSingleRun*(ctx: BeaconCtxRef): Result[void,ResetLingerError] =
  ## Reset state machine in single run mode to `idle` if possible, or request
  ## cancellation of the current download. In the latter case, This function
  ## has to be called again. If the system could be set to `idle` the function
  ## returns `ok()`, otherwise `err()`.
  ##
  if ctx.pool.stopBase.isNone():
    return err(NotApplicable)

  case ctx.pool.syncState:
  of idle:
    # Immediately reset to  stand-by mode. So there is no need to wait
    # for the start of the next idle cycle to see that flag.
    ctx.pool.standByMode = BeaconServerMode.standBy
  of BeaconState.headers:
    ctx.subState.cancelRequest = true               # will reset to stand-by
    return err(DownloadCancelled)
  of headersCancel:
    return err(DownloadCancelled)
  of headersFinish:
    return err(AboutFinishing)
  of linger:
    ctx.subState.cancelRequest = true               # will reset to stand-by
  else:
    return err(NotApplicable)

  # Reset notifier and stand-by mode
  ctx.pool.stopBase = Opt.none(Header)
  ctx.pool.stopNotifier = BeaconNotifier(nil)
  ok()

proc updateBeaconState*(ctx: BeaconCtxRef; info: static[string]) =
  ## Update internal state when needed
  ##
  # State machine
  # ::
  #        .-- idle <--------------------------.
  #        |    |                              |
  #        |    v                              |
  #        |   headers ----> headersCancel --> +
  #        |    |                 |            |
  #        |    v                 v            |
  #        |   headersFinish -> linger ------> +
  #        |    |                 ^            |
  #        |    |                 |            |
  #        `----|-----------------'            |
  #             v                              |
  #            blocks -> blocksCancel -------> +
  #             |                              |
  #             v                              |
  #            blocksFinish -------------------'
  #
  let newState =
    case ctx.pool.syncState:
    of idle:
      ctx.idleNext info

    of BeaconState.headers:
      ctx.headersNext info

    of headersCancel:
      ctx.headersCancelNext info

    of headersFinish:
      ctx.headersFinishNext info

    of linger:
      ctx.lingerNext info

    of BeaconState.blocks:
      ctx.blocksNext info

    of blocksCancel:
      ctx.blocksCancelNext info

    of blocksFinish:
      ctx.blocksFinishNext info

  if ctx.pool.syncState == newState:
    return

  let prevState = ctx.pool.syncState
  ctx.pool.syncState = newState

  case newState:
  of idle:
    if ctx.pool.standByMode != BeaconServerMode.none:
      ctx.pool.standByMode = BeaconServerMode.standBy

    info "State changed", prevState, newState,
      base=ctx.chain.baseNumber, head=ctx.chain.latestNumber,
      nSyncPeers=ctx.nSyncPeers()

    # Final sync state reached or inconsistent/impossible state
    ctx.updateSuspendSyncer()

  of BeaconState.headers, BeaconState.blocks:
    ctx.pool.lastSyncUpdLog = Moment.now() # reset logging control
    info "State changed", prevState, newState,
      base=ctx.chain.baseNumber, head=ctx.chain.latestNumber,
      target=ctx.subState.headNum, targetHash=ctx.subState.headHash.short

  of BeaconState.linger:
    ctx.pool.standByMode = singleRunFinished

    info "State change, waiting for reset", prevState, newState,
      nSyncPeers=ctx.nSyncPeers()

  of headersCancel, headersFinish, blocksCancel, blocksFinish:
    # These states require synchronisation via `poolMode`
    ctx.poolMode = true                             # might be set already
    info "State change, waiting for sync", prevState, newState,
      nSyncPeers=ctx.nSyncPeers()

proc updateLastBlockImported*(ctx: BeaconCtxRef; bn: BlockNumber) =
  ctx.subState.topNum = bn
  metrics.set(nec_sync_last_block_imported, bn.int64)
  ctx.blocksEtaUpdate()                             # update ETA

# ------------------------------------------------------------------------------
# Public functions, call-back handlers
# ------------------------------------------------------------------------------

proc updateActivateSyncer*(ctx: BeaconCtxRef) =
  ## If in hibernate mode, accept a cache session and activate syncer
  ##
  if ctx.pool.standByMode == BeaconServerMode.standBy: # waiting for clear
    return

  if ctx.hibernate and                              # only in idle mode
     ctx.pool.minInitBuddies <= ctx.nSyncPeers() and
     ctx.pool.initTarget.isNone():                  # otherwise manual setup

    # Initialise header chain
    let (b, t) =
      if ctx.pool.stopBase.isNone():                # standard mode
        (ctx.chain.baseNumber, ctx.hdrCache.head.number)
      else:
        let stopBase = ctx.pool.stopBase.unsafeGet  # single run was triggered
        if not ctx.hdrCache.updateBlindStop(stopBase):
          debug "Syncer single run rejected", stopBase=stopBase.number,
            head=ctx.chain.latestNumber
          ctx.subState.cancelRequest = true         # => change to `linger`
          ctx.hibernate = false                     # wake up for state change
          return
        (stopBase.number, ctx.hdrCache.head.number)

    # Exclude the case of a single header chain which would be `T` only
    if b+1 < t:
      ctx.pool.minInitBuddies = 0                   # reset
      ctx.pool.syncState = BeaconState.headers      # state transition
      ctx.hibernate = false                         # wake up

      # Update range
      ctx.headersUnprocSet(b+1, t-1)
      ctx.subState.headNum = t
      ctx.subState.headHash = ctx.hdrCache.headHash

      # Update metrics
      metrics.set(nec_sync_head, ctx.subState.headNum.int64)

      info "Activating syncer", base=b, head=ctx.chain.latestNumber,
        target=t, targetHash=ctx.subState.headHash.short,
        distance=(int64(t) - int64(ctx.chain.latestNumber)),
        nSyncPeers=ctx.nSyncPeers()
      return

  if 0 < ctx.pool.minInitBuddies:
    debug "Syncer activation rejected", base=ctx.chain.baseNumber,
      head=ctx.chain.latestNumber, target=ctx.hdrCache.head.number,
      manualTarget=(if ctx.pool.initTarget.isNone(): "n/a"
                    else: ctx.pool.initTarget.get.hash.short),
      nSyncPeersMin=ctx.pool.minInitBuddies, nSyncPeers=ctx.nSyncPeers()
  else:
    block noiseCotrol:
      if ctx.nSyncPeers() < 1 and
         ctx.pool.initTarget.isSome():
        # Avoid burst logging every some seconds at the rate of FCU requests
        # from the CL. This runs in competition with the *No sync peers yet"
        # messages. As the latter tests the `lastNoPeersLog` at a lower rate,
        # the syncer message has probabilistic priority.
        let now = Moment.now()
        if now < ctx.pool.lastNoPeersLog + noPeersLogWaitInterval:
          break noiseCotrol
        ctx.pool.lastNoPeersLog = now

      debug "Syncer activation rejected", base=ctx.chain.baseNumber,
        head=ctx.chain.latestNumber, target=ctx.hdrCache.head.number,
        manualTarget=ctx.pool.initTarget.isSome(), nSyncPeers=ctx.nSyncPeers()

  # Failed somewhere on the way
  ctx.hdrCache.clear()

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
