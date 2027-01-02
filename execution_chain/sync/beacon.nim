# Nimbus
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

{.push raises: [].}

import
  pkg/[chronicles, chronos, results],
  pkg/stew/[interval_set, sorted_set],
  ../core/chain,
  ../networking/p2p,
  ./beacon/worker/headers/headers_target,
  ./beacon/[beacon_desc, worker],
  ./beacon/worker/[classify, start_stop, update],
  ./[sync_sched, wire_protocol]

export
  beacon_desc, ResetLingerError

type TriggerRunError* = enum
  Notused = 0
  NotInStandByMode
  NotInIdleMode

logScope:
  topics = "beacon sync"

# ------------------------------------------------------------------------------
# Private helper
# ------------------------------------------------------------------------------

proc addBeaconSyncProtocol(desc: BeaconSyncRef; PROTO: type) =
  ## Add protocol and call back filter & init functions for ethXX
  proc acceptPeer(peer: Peer): bool =
    peer.state(PROTO).initialized

  proc initWorker(worker: SyncPeerRef[BeaconCtxData,BeaconPeerData]) =
    when PROTO is eth69:
      worker.only.pivotHash = worker.peer.state(PROTO).latestHash
    elif PROTO is eth70:
      worker.only.pivotHash = worker.peer.state(PROTO).latestHash
    elif PROTO is eth71:
      worker.only.pivotHash = worker.peer.state(PROTO).latestHash
      worker.only.supportsBal = true
    else:
      {.error: "Unsupported eth/?? version".}

  desc.addSyncProtocol(PROTO, acceptPeer, initWorker)

# ------------------------------------------------------------------------------
# Virtual methods/interface, `mixin` functions
# ------------------------------------------------------------------------------

proc runSetup(ctx: BeaconCtxRef): bool =
  worker.setup(ctx, "Setup")

proc runRelease(ctx: BeaconCtxRef) =
  worker.release(ctx, "Release")

template runDaemon(ctx: BeaconCtxRef): Duration =
  worker.runDaemon(ctx, "Daemon")

proc runTicker(ctx: BeaconCtxRef) =
  worker.runTicker(ctx, "Ticker")

proc runStart(buddy: BeaconPeerRef): bool =
  worker.start(buddy, "Start")

proc runStop(buddy: BeaconPeerRef) =
  worker.stop(buddy, "Stop")

proc runPool(buddy: BeaconPeerRef; last: bool; laps: int): bool =
  worker.runPool(buddy, last, laps, "SyncMode")

template runPeer(buddy: BeaconPeerRef): Duration =
  let rank = buddy.classifyForFetching()
  worker.runPeer(buddy, rank, "Peer")

# ------------------------------------------------------------------------------
# Public functions
# ------------------------------------------------------------------------------

proc init*(
    T: type BeaconSyncRef;
    configCB = BeaconSyncConfigHook(nil);
      ): T =
  ## Constructor
  ##
  ## The `configCB` allows to specify a final configuration task to be run at
  ## the end of the `config()` function.
  ##
  T(lazyConfigHook: configCB)

proc config*(
    desc: BeaconSyncRef;
    ethNode: EthereumNode;
    chain: ForkedChainRef;
    maxPeers: int;
    standBy = false;
      ) =
  ## Complete `BeaconSyncRef` descriptor initialisation.
  ##
  ## If the `snap` protocol is used as well, the argument `latestOnly` must be
  ## set `true`. There can only be one active `eth` protocol version assuming
  ## that the number of messages differ with the `eth` versions. Due to tight
  ## packaging of message IDs, different `eth` protocol lengths lead to varying
  ## `snap` message IDs depending on the `eth` version. To handle this is
  ## currently unsupported.
  ##
  ## Note that the `init()` constructor might have specified a configuration
  ## task to be run at the end of the `config()` function.
  ##
  doAssert desc.ctx.isNil # This can only run once
  desc.initSync(ethNode, maxPeers)

  # The registration order for protocols is largely irrelevant, yet the first
  # will always be compared with the activated protocol which is likely to be
  # expected the latest version of the `eth` protocol family.
  desc.addBeaconSyncProtocol(eth71)
  desc.addBeaconSyncProtocol(eth70)
  desc.addBeaconSyncProtocol(eth69)

  desc.ctx.pool.chain = chain
  desc.ctx.pool.standByMode = if standBy: BeaconServerMode.standBy
                              else: BeaconServerMode.none

  if not desc.lazyConfigHook.isNil:
    desc.lazyConfigHook(desc)
    desc.lazyConfigHook = nil

proc configTarget*(desc: BeaconSyncRef; head: Hash32; isFinal: bool) =
  ## Set up inital target sprint (if any, mainly for debugging)
  doAssert not desc.ctx.isNil
  desc.ctx.headersTargetRequest(head, isFinal, "init")

proc configTarget*(desc: BeaconSyncRef; hex: string; isFinal: bool): bool =
  ## Set up inital target sprint (if any, mainly for debugging)
  doAssert not desc.ctx.isNil
  try:
    desc.ctx.headersTargetRequest(Hash32.fromHex(hex), isFinal, "init")
    return true
  except ValueError:
    discard
  # false

proc configTicker*(desc: BeaconSyncRef, enable: bool) =
  doAssert not desc.ctx.isNil
  desc.ctx.pool.syncTickerOk = enable

proc configLoopInterval*(desc: BeaconSyncRef, interval: Duration) =
  ## Replace the daemon and worker idle waits by the argument `interval`
  ## (mainly for testing.)
  doAssert not desc.ctx.isNil
  desc.ctx.pool.loopInterval = Opt.some(interval)

# -----------------

proc start*(desc: BeaconSyncRef): bool =
  doAssert not desc.ctx.isNil
  if not desc.isRunning():
    return desc.startSync(desc.ctx.pool.standByMode == BeaconServerMode.standBy)
  # false

proc singleRun*(
    desc: BeaconSyncRef;
    baseHeader: Header;
    notify = BeaconNotifier(nil);
      ): Result[void,TriggerRunError] =
  ## In stand by mode, trigger synchronising a single header chain starting
  ## with the argument `header` as parent, up until the latest CL finalised
  ## header. Then stop and wait.
  ##
  ## This function realises some slave mode for the beacon syncer.
  ##
  doAssert not desc.ctx.isNil
  if desc.ctx.pool.standByMode == BeaconServerMode.standBy and
     desc.startSync(standBy = false):               # change scheduler run state
    desc.ctx.singleRunStart(baseHeader, notify).isOkOr:
      discard desc.startSync(standBy = true)
      return err(NotInIdleMode)                     # oops, something went wrong
    return ok()
  err(NotInStandByMode)

proc singleReset*(desc: BeaconSyncRef):  Result[void,ResetLingerError] =
  ## This function tries to reset the syncer to stand-by mode.If it succeeds,
  ## the value `true` is returned, and `false` otherwise. In the latter case
  ## This function should be called again after some delay.
  ##
  doAssert not desc.ctx.isNil
  if desc.ctx.pool.standByMode notin
       {BeaconServerMode.singleRun, BeaconServerMode.singleRunFinished}:
    return err(NotApplicable)
  desc.ctx.resetSingleRun().isOkOr:
    return err(error)
  discard desc.startSync(standBy = true)            # enter stand-by mode again
  ok()

proc stop*(desc: BeaconSyncRef) {.async.} =
  doAssert not desc.ctx.isNil
  if desc.isRunning:
    await desc.stopSync()
    desc.ctx.pool.reset # also clears stand-by mode

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
