# Nimbus
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed and distributed under either of
#   * MIT license (license terms in the root directory or at
#     https://opensource.org/licenses/MIT).
#   * Apache v2 license (license terms in the root directory or at
#     https://www.apache.org/licenses/LICENSE-2.0).
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

## Header Chain Cache for Collecting Headers for Syncing Apps
## ==========================================================
##
## The header cache is organised as a reverse stack of headers
## ::
##     <header> <- <header> <- <header> .. <- <header>
##       ^                                     ^
##       |                                     |
##     antecedent                             head
##
## where the top header is called `head` and following headers are chained by
## `parentHash` links (indicated above by `<-`.) The stack bottom entry (or
## oldest ancestor of `head`) is called `antecedent` (i.e. most senior header.)
##
## Note that there can be only one header cache active at a time. This will
## not be checked when initialising the system.
##
## Setup operation:
##
## * After initialisation, the `start()` function is called which will cause
##   this module to listen to fork-choice update request from the `CL`.
##
## * If the fork-choice update request from the `CL` was useful, a new session
##   is proposed with the parameters sent from the `CL`. The client app that
##   was invoking `start()` must have pass a notifier call back function for
##   an event driven approach to get informed about a new session proposal.
##
## * After notification, the client app must `accept()` the new session so it
##   can go ahead. Along with this notification/accept handshake, the client
##   up must resolve the finaliser hash passed with the notification and use
##   the resolved header as argument into `accept()`.
##
## Client API available:
##
## * Headers can be appended to the cache at the stack bottom away from `head`
##   (i.e. on the left end of the above diagram before `antecedent`.) There
##   can be no gaps on the cached header chain.
##
## * Cached headers can be looked up for by block number.
##
## * While appending headers, the current `antecedent` is tested whether it has
##   a parent on the `FC` module. If this is tha case, then any attempt to add
##   more headers will be silently ignored.
##
## * After headers have been collected and the `antecedent` has a parent on
##   the `FC` module, the header append process must be finished by a dedicated
##   commit statement `commit()`.
##

{.push raises:[].}

import
  std/sequtils,
  pkg/[chronicles, chronos, metrics, stew/endians2],
  pkg/eth/[common, rlp],
  ../../common,
  ../../db/[core_db, kvt, kvt_cf, storage_types],
  ../../db/kvt/[kvt_utils],
  ../../utils/simple_eta,
  ./forked_chain,
  ./forked_chain/[chain_branch, chain_desc, block_quarantine]

logScope:
  topics = "hc-cache"

declareGauge nec_sync_dangling, "" &
  "Least block number for header chain already fetched"

declareGauge nec_sync_consensus_head, "" &
  "Block number of latest consensus head"

declareGauge nec_sync_consensus_finalised, "" &
  "Block number of latest finalsed header if part of chain"

declareGauge nec_sync_distance_to_sync, "" &
  "Distance from execution head to consensus head"

declareGauge nec_sync_headers_eta_secs, "" &
  "Estimated seconds until headers download has finished"

type
  HccDbInfo = object
    ## For database table storage and clean up
    least, last: BlockNumber

  HccSession = object
    ## Header cache state record
    mode: HeaderChainMode       # header chain state
    stopNum: Opt[BlockNumber]   # syncing against a fixed base header
    stopHash: Hash32            # ditto
    finNum: Opt[BlockNumber]    # block number of finalised header from request
    ante: Header                # antecedent, bottom of header chain
    head: Header                # top end of header chain, highest block number
    headHash: Hash32
    etaData: EtaSpline          # ETA data collector
    etaDownloadSize: float      # for mapping headers chain length to 0.0..1.0

  # -----------------

  HeaderChainMode* = enum
    ## Current state of the header chain.
    ## ::
    ##   FSA:
    ##
    ##   <start> ..                                       <terminal>
    ##
    ##   closed -> notified -> collecting -+--+--> ready -> locked
    ##                             ^       |  |
    ##                             |       |  +-----------> orphan
    ##                             +-------+
    ##
    closed = 0                  # no session
    collecting                  # may append session headers
    ready                       # `ante` has a parent on the `FC` module
    orphan                      # no way to link into `FC` module
    locked                      # done with session headers, read-only state

  HeaderChainNotifyCB* = proc() {.gcsafe, raises: [].}
    ## Call back function telling a client app that a new session was
    ## initialised and has started.

  HeaderChainRef* = ref object
    ## Module descriptor
    chain: ForkedChainRef       # descriptor will resolve into that in future
    session: HccSession         # additional session variables
    consHead: Header            # for logging, metrics etc.
    finHash: Hash32             # for logging, metrics etc.
    notify: HeaderChainNotifyCB # client app notification
    kvt: KvtDbRef               # metadata and temporary headers storage with
                                # it's own column family
                                # isolated from ordinary headers storage.
const
  MsgPfx = "Header Cache: "
    ## Message prefix used when logging or raising an exception

  EtaDisplayStartHeadersMin = 250_000
    ## This constant states a number of headers for large chains that should
    ## be collected before ETA display metrics are available in order to avoid
    ## displaying early spikes. The number of headers will be mapped to a
    ## factor between 0.0..1.0 so that it can be used with the ETA utility.

  EtaDisplayStartFactorMax = 0.02
    ## For small header chains, display starts after this factor has has been
    ## reached.

  HccDbInfoKey = 0.beaconHeaderKey

  MinBnKey = beaconHeaderKey(low BlockNumber)
  MaxBnKey = beaconHeaderKey(high BlockNumber)
    ## Used for deleteing the full key range

  MinHashKey = genericHashKey(zeroHash32)
  MaxHashKey = genericHashKey(Hash32.copyFrom 0xffu8.repeat(32))
    ## Ditto

# ------------------------------------------------------------------------------
# Private debugging and print functions
# ------------------------------------------------------------------------------

func toStr(hc: HeaderChainRef): string =
  result = "("
  result &= $hc.session.mode
  result &= ", " & $hc.session.ante.number
  if hc.session.ante != hc.session.head:
    result &= ".." & $hc.session.head.number
  result &= "," & $hc.consHead.number
  result &= ")"

# ------------------------------------------------------------------------------
# Private cache helpers: RLP related
# ------------------------------------------------------------------------------

func encodePayload[T](arg: T): seq[byte] =
  rlp.encode(arg)

func decodePayload(data: seq[byte]; T: type): T =
  try:
    result = rlp.decode(data, T)
  except RlpError as e:
    raiseAssert MsgPfx & "rlp.decode(" & $T & ") failed:" &
      " name=" & $e.name & " error=" & e.msg

# ------------------------------------------------------------------------------
# Private cache helpers: database related
# ------------------------------------------------------------------------------

proc putInfo(hc: HeaderChainRef, state: HccDbInfo) =
  var data = encodePayload(state)
  hc.kvt.put(HccDbInfoKey.toOpenArray, data).isOkOr:
    raiseAssert MsgPfx & "put(info) failed: " & $error

proc getInfo(hc: HeaderChainRef): Opt[HccDbInfo] =
  let data = hc.kvt.get(HccDbInfoKey.toOpenArray).valueOr:
    return err()
  # Ignore state decode error, might be from an earlier state version release
  try:
    return ok rlp.decode(data, HccDbInfo) # catch/accept rlp error
  except RlpError:
    discard
  err()

proc putHeader(hc: HeaderChainRef, h: Header) =
  ## Store the argument `header` indexed by block number, and the hash lookup
  ## of the parent header.
  var data = encodePayload(h)
  hc.kvt.put(beaconHeaderKey(h.number).toOpenArray, data).isOkOr:
    raiseAssert MsgPfx & "put(header) failed: " & $error

  let parNumData = (h.number-1).toBytesBE
  hc.kvt.put(genericHashKey(h.parentHash).toOpenArray, parNumData).isOkOr:
    raiseAssert MsgPfx & "put(number-1) failed: " & $error


proc getNumber(hc: HeaderChainRef, hash: Hash32): Opt[BlockNumber] =
  let number = hc.kvt.get(genericHashKey(hash).toOpenArray).valueOr:
    return err()
  ok(uint64.fromBytesBE(number))

proc getHeader(hc: HeaderChainRef, bn: BlockNumber): Opt[Header] =
  ## Retrieve some header from cache
  let data = hc.kvt.get(beaconHeaderKey(bn).toOpenArray).valueOr:
    return err()
  ok decodePayload(data, Header)

proc getHeader(hc: HeaderChainRef, hash: Hash32): Opt[Header] =
  ## Variant of `getHeader()`
  hc.getHeader ?hc.getNumber(hash)

# ----------------------

proc persistInfo(hc: HeaderChainRef) =
  ## Persist info record
  hc.putInfo HccDbInfo(
    least: hc.session.ante.number,
    last:  hc.session.head.number)

proc persistClear(hc: HeaderChainRef) =
  ## Clear persistent cache database
  hc.getInfo.isErrOr:
    # This also clears the info record stored at `MinBnKey`
    hc.kvt.delRangeBe(MinBnKey.toOpenArray, MaxBnKey.toOpenArray).isOkOr:
      info "Error cleaning up cached block numbers", `error`=error
    hc.kvt.delRangeBe(MinHashKey.toOpenArray, MaxHashKey.toOpenArray).isOkOr:
      info "Error cleaning up cached hashes", `error`=error

# ------------------------------------------------------------------------------
# Private functions
# ------------------------------------------------------------------------------

proc metricsDistToSync(hc: HeaderChainRef, top: BlockNumber) =
  if hc.chain.com.emptyStateDb:
    return                                          # no functional FC module
  let latestNumber = hc.chain.latestNumber()
  if latestNumber <= top:
    metrics.set(nec_sync_distance_to_sync, (top - latestNumber).float64)


proc etaInit(hc: HeaderChainRef, downloadSize: uint64) =
  # Wait for display until this many headers (as a factor) have been collected
  let
    chainMax = downloadSize.float
    displayAfter = min(EtaDisplayStartFactorMax,
                       EtaDisplayStartHeadersMin.float / chainMax)
  hc.session.etaData.init displayAfter
  hc.session.etaData.apply 0f
  hc.session.etaDownloadSize = chainMax

proc etaUpdate(hc: HeaderChainRef) =
  let current = 1 + hc.session.head.number - hc.session.ante.number
  hc.session.etaData.apply(current.float / hc.session.etaDownloadSize)
  hc.session.etaData.eta().isErrOr:
    metrics.set(nec_sync_headers_eta_secs, value.seconds)


func expectingMode(
    hc: HeaderChainRef;
    mode: HeaderChainMode;
      ): Result[void,string] =
  if hc.session.mode == mode:
    return ok()
  err("HeaderChain session in wrong state: got=" &
    $hc.session.mode & " expected=" & $mode)

# ------------

proc tryFcParent(hc: HeaderChainRef; hdr: Header): HeaderChainMode =
  ## The function checks whether the `hdr` argument has a parent on the `FC`
  ## module, or if the `hdr` is on a branch that never can end up with such
  ## a parent.
  ##
  ## The return code is the state that describes the finding which might
  ## also be inconclusive:
  ## * `ready`      -- parent found on `FC` module
  ## * `orphan`     -- on the wrong branch, or beyond reach
  ## * `collecting` -- inconclusive
  ##
  # Check whether the `hdr` has a parent on the `FC` module right away
  if hc.chain.hashToBlock.hasKey(hdr.parentHash):
    return ready                               # parent found on `FC` module

  # Ignore `hdr` unless its block number equals the one of the base (note
  # that this function is called with decreasing block numbers.)
  let baseNum = hc.chain.baseNumber()
  if baseNum + 1 < hdr.number:
    return collecting                               # inconclusive

  return orphan                                     # maybe on the wrong branch

# ------------------------------------------------------------------------------
# Private fork choice call back function
# ------------------------------------------------------------------------------

proc resolveFinHash(hc: HeaderChainRef, f: Hash32) =
  proc toNumber(v: auto): BlockNumber =
    v.number

  let number = (
    hc.chain.quarantine.getHeader(f).map(toNumber) or hc.getNumber(f) or
    hc.chain.headerByHash(f).map(toNumber)
  ).valueOr:
    hc.chain.pendingFCU = f
    return

  if hc.chain.tryUpdatePendingFCU(f, number):
    debug MsgPfx & "pendingFCU resolved to block number",
      hash = f.short,
      number

proc headUpdateFromCL(hc: HeaderChainRef; h: Header; f: Hash32) =
  ## Call back function to register new/prevously-unknown FC updates.
  ##
  ## This function prepares a new session and notifies some registered
  ## client app.
  ##
  ## Note that this handler is not called, any more when the system catches
  ## up with importing blocks into the FC database.
  ##
  ## Before the chain has finalised, the `CL` sends a zero finalised hash `f`.
  ## A session is started the same, only the finalised hash bookkeeping is
  ## skipped.
  ##
  if hc.chain.baseNumber() + 1 < h.number and       # otherwise useless
     hc.session.mode == closed:
    # Set new session environment
    hc.session = HccSession(                        # start new session
      mode:     collecting,
      ante:     h,
      head:     h,
      headHash: h.computeBlockHash())

    hc.putHeader(h)
    metrics.set(nec_sync_dangling, h.number.float64)

    # Update `FC` module
    if f != zeroHash32:                             # finalised hash is set
      hc.chain.pendingFCU = f
      if f == hc.session.headHash:
        hc.session.finNum = Opt.some(h.number)      # needed by snap sync
        # Note that `tryUpdatePendingFCU()` will reset `pendingFCU`.
        discard hc.chain.tryUpdatePendingFCU(f, h.number)

    # Initialise ETA
    hc.etaInit(h.number - hc.chain.baseNumber())

    # Inform client app about that a new session has started.
    hc.notify()

  # The next settings support logging, metrics, or manual trigger via
  # `headTargetUpdate()` (as used with snap sync.)
  hc.consHead = h
  hc.finHash = f

  # In case this handler stays idle, the `nec_sync_consensus_head` metrics
  # will just keep its latest value unless manually updated by
  # `updateMetrics()`.
  metrics.set(nec_sync_consensus_head, h.number.float64)
  hc.metricsDistToSync h.number

# ------------------------------------------------------------------------------
# Public constructor/destructor et al.
# ------------------------------------------------------------------------------

func state*(hc: HeaderChainRef): HeaderChainMode =
  ## Getter: Current run state
  ##
  ## Requested system state for running function:
  ## ::
  ##    closed         -- *internal*
  ##    collecting     -- put()
  ##    ready          -- complete()
  ##    orphan         -- n/a
  ##    locked         -- can importBlock() from FC module (or something else)
  ##
  hc.session.mode


proc clear*(hc: HeaderChainRef) =
  ## Clear and flush current header chain cache session. This applies to an
  ## accepted session (via `accept()`) or a mere notified session (via `notify`
  ## call back argument from `start()`.)
  ##
  hc.session.reset                        # clear session state object
  hc.persistClear()                       # clear database
  metrics.set(nec_sync_dangling, 0)       # ditto
  metrics.set(nec_sync_headers_eta_secs, 0)

proc stop*(hc: HeaderChainRef) =
  ## Stop updating the client cache. Will automatically be called by the
  ## destructor `destroy()`.
  ##
  metrics.set(nec_sync_dangling, 0)
  metrics.set(nec_sync_headers_eta_secs, 0)
  hc.chain.com.headerChainUpdate = HeaderChainUpdateCB(nil)
  hc.chain.com.resolveFinHash = ResolveFinHashCB(nil)
  hc.notify = HeaderChainNotifyCB(nil)

proc start*(hc: HeaderChainRef; notify: HeaderChainNotifyCB) =
  ## Initalise the chain so can be filled once a chain head is available.
  ##
  ## If so, the peer app that invokes `start()` is informed via the call back
  ## argument function `notify()` that the header cache was initialised.
  ##
  ## The block number of the new chain `head` is always larger than the
  ## current base value of the `FC` module, in particular the statement
  ## `base.number + 1 < head.number` holds.
  ##
  doAssert not notify.isNil
  hc.notify = notify
  hc.chain.com.headerChainUpdate = proc(h: Header; f: Hash32) =
    hc.headUpdateFromCL(h, f)

  hc.chain.com.resolveFinHash = proc(f: Hash32) =
    hc.resolveFinHash(f)

# ------------------

proc init*(T: type HeaderChainRef; c: ForkedChainRef): T =
  ## Constructor, for initialising a new header chain cache. In order to start
  ## using the cache, `start()` needs to be called so that the client app gets
  ## informed when and how the API is fully functional.
  ##
  let hc = T(chain: c, kvt: c.com.db.kvtBackend().synchronizerKvt())
  hc.persistClear()                  # clear database
  hc

proc destroy*(hc: HeaderChainRef) =
  ## Destructor
  hc.stop()
  hc.clear()
  hc[].reset

# ------------------------------------------------------------------------------
# Public heacher cache production API
# ------------------------------------------------------------------------------

proc getHash*(hc: HeaderChainRef; bn: BlockNumber): Opt[Hash32] =
  ## Convenience function, retrieve hash of block header
  if hc.session.head.number <= bn+1:
    if bn == hc.session.head.number:
      return ok(hc.session.headHash)
    elif bn+1 == hc.session.head.number:
      return ok(hc.session.head.parentHash)
    else:
      return err()
  # Use parent hash of child entry
  let hdr = hc.getHeader(bn+1).valueOr:
    return err()
  ok(hdr.parentHash)

proc get*(hc: HeaderChainRef; bn: BlockNumber): Opt[Header] =
  ## Retrieve some stashed header.
  var hdr = hc.getHeader(bn).valueOr:
    return err()
  ok(move hdr)

proc get*(hc: HeaderChainRef; hash: Hash32): Opt[Header] =
  ## Retrieve some stashed header.
  var hdr = hc.getHeader(hash).valueOr:
    if hash == hc.session.headHash:
      return ok(hc.session.head)
    return err()
  ok(move hdr)

iterator incrFrom*(hc: HeaderChainRef, start = BlockNumber(0)): Header =
  ## Read out stored headers with increasing block numbers, opionally
  ## starting at `start`.
  var bn = max(start, hc.session.ante.number)
  while true:
    let header = hc.get(bn).valueOr:
      break
    bn.inc
    yield header

proc put*(
    hc: HeaderChainRef;
    rev: openArray[Header];
      ): Result[void,string] =
  ## This function will store argument headers to the persistent header chain.
  ##
  ## Required system state for running this function is `collecting`, `ready`,
  ## or `orphan` where only `collecting` implies some action (described below.)
  ## When in the other two states, the function returns with OK immediately.
  ##
  ## The `rev[]` arguments contain the headers in reverse order as
  ## ::
  ##   rev[0]: number = lastNumber,   parentHash = rev[1].hash
  ##   rev[1]: number = lastNumber-1, parentHash = rev[2].hash
  ##   rev[2]: number = lastNumber-2, parentHash = rev[3].hash
  ##   ..
  ##
  ## If `rev[]` overlaps with the existing headers chain, only the headers
  ## from `rev[]` that do not overlap will be checked and appended to the
  ## header chain. The function returns an error if the check fails.
  ##
  ## There are three outcomes regarding the antecedent (most senior header).
  ##
  ## * If it has a parent on the `FC` module. In that case the function
  ##   stops appending headers and sets the system to state `ready`
  ##
  ## * If it transpires that linking into the `FC` module becomes impossible,
  ##   then the function stops appending headers and the system state will be
  ##   changed to `orphan`.
  ##
  ## * Otherwise, the function continues appending headers.
  ##
  ## In either of the three cases, OK is returned.
  ##
  if hc.state in {ready,orphan}:
    return ok() # nothing to do

  ?hc.expectingMode(collecting)

  if rev.len == 0:
    return ok()                                    # nothing to do

  debug MsgPfx & "updated",
    minNum=rev[^1].number,
    maxNum=rev[0].number,
    numHeaders=rev.len

  # Check whether argument list closes up to headers chain
  let lastNumber = rev[0].number
  if lastNumber + 1 < hc.session.ante.number:
    return err("Gap between rev[] and headers chain antecedent " &
      $hc.session.ante.number)

  # Must not overwrite or exceed the top end of headers chain
  if hc.session.head.number <= lastNumber:
    return err("Argument rev[] exceeds chain head " &
      $hc.session.head.number)

  if hc.session.stopNum.isNone():
    # Check whether the `FC` module has changed and the current antecedent
    # already is the end of it.
    let newMode = hc.tryFcParent(hc.session.ante)
    if newMode in {ready,orphan}:
      hc.session.mode = newMode
      if newMode == orphan:
        debug "wrong branch => orphan", ante=hc.session.ante.number
      return ok()
  elif hc.session.ante.number <= hc.session.stopNum.unsafeGet():
    # Oops, not allowed
    hc.session.mode = orphan
    debug "block number mismatch => orphan", ante=hc.session.ante.number,
      stopNum=hc.session.stopNum.unsafeGet()
    return ok()

  # Start at the entry that is parent to `ante` (if any)
  let offset = ((lastNumber + 1) - hc.session.ante.number).int
  if offset < rev.len:
    #
    # Verify headers. The loop runs top down starting at header with highest
    # block number `lastNumber`. Serialised blocks from `rev[]` are registered
    # between indices `offset` and `revTopInx` stored if they turn out
    # consistent.
    #
    var revTopInx = rev.len - 1
    for n in offset .. revTopInx:
      let
        hdr = rev[n]
        bn = lastNumber - n.uint64

      # Check block number
      if bn != hdr.number:
        # There is no need to clean up as nothing was store on the DB
        return err("Block number mismatch for rev[" & $n & "].number=" &
                   $hdr.number & " expected=" & $bn)

      # Verify that `hdr` is parent of `rev[n-1]` or `ante`
      let
        hash = hdr.computeBlockHash()
        expHash = if offset < n: rev[n-1].parentHash
                  else: hc.session.ante.parentHash
      if expHash != hash:
        # There is no need to clean up as nothing was store on the DB
        return err("Parent hash mismatch for rev[" & $n & "].number=" & $bn)

      if hash == hc.chain.pendingFCU:
        hc.session.finNum = Opt.some(hdr.number)    # needed by snap sync
        metrics.set(nec_sync_consensus_finalised, hdr.number.float64)
        if hc.chain.tryUpdatePendingFCU(hash, hdr.number):
          debug "PendingFCU resolved to block number",
            hash=hash.short,
            number=hdr.number

      # Check whether `hdr` has a parent on the `FC` module.
      if hc.session.stopNum.isNone():
        let newMode = hc.tryFcParent(hdr)
        if newMode in {ready,orphan}:
          hc.session.mode = newMode
          revTopInx = n                            # chaining headers stops here
          break
      elif hdr.number == 1 + hc.session.stopNum.unsafeGet():
        hc.session.mode =
          (if hdr.parentHash == hc.session.stopHash: ready else: orphan)
        if hc.session.mode == orphan:
          error "parent mismatch => orphan", hdr=hdr.number, hash=hash.short,
            parentHash=hdr.parentHash.short, expected=hc.session.stopHash.short
          return err("Stop node hash mismatch for" &
            " rev[" & $n & "].number=" & $bn)
        revTopInx = n
        break

    # Store on database
    for n in offset .. revTopInx:
      hc.putHeader(rev[n])

    # Set new antecedent `ante` and save to disk (if any)
    hc.session.ante = rev[revTopInx]
    metrics.set(nec_sync_dangling, hc.session.ante.number.float64)

    # Update ETA
    hc.etaUpdate()

    # Save updates. persist to DB
    hc.persistInfo()

  ok()


proc commit*(hc: HeaderChainRef): Result[void,string] =
  ## This function finishes appending headers (aka `put()`) by declaring it
  ## read-only (if successful.)
  ##
  ## Required system state for running this function is `ready`.
  ##
  ## It will be double checked whether the `FC` module is still in a state
  ## where it can provide a parent to the header chain. If necessary, the
  ## antecenent will be adjusted.
  ##
  ?hc.expectingMode(ready)

  # Check for a blind stop
  if hc.session.stopNum.isSome():
    let stopNum = hc.session.stopNum.unsafeGet()
    if hc.session.ante.number == 1 + stopNum and
       hc.session.ante.parentHash == hc.session.stopHash:
      hc.session.mode = locked                        # update internal state
      return ok()
    hc.session.mode = orphan
    return err("Blind stop does not match" &
      ", ante=" & $hc.session.ante.number &
      ", stop=" & $stopNum)

  # The benign case: verify that `ante` has still parent on the `FC` module
  if hc.chain.hashToBlock.hasKey(hc.session.ante.parentHash):
    hc.session.mode = locked                          # update internal state
    return ok()

  if hc.chain.pendingFCU != zeroHash32:
    hc.resolveFinHash(hc.chain.pendingFCU)
  let finNum = hc.chain.latestFinalized.number

  # Use `finalised` only if it is on the header chain as well
  if hc.chain.baseNumber() < finNum:
    let finHash = hc.chain.latestFinalized.hash
    hc.session.ante =
      if hc.session.head.number <= finNum: hc.session.head
      else: hc.getHeader(finHash).expect "valid header"
    hc.session.mode = locked                          # update internal state
    metrics.set(nec_sync_dangling, hc.session.ante.number.float64)
    return ok()

  hc.session.mode = orphan
  err("Parent on FC module has been lost: obsolete branch segment")


proc updateBlindStop*(hc: HeaderChainRef, stop: Header): bool =
  ## Accumulate the top down header chain against a fixed stop header
  ## parent, rather than stop the FC module. This function re-initialises
  ## the `ETA` calculation. So a new ETA metrics session is started from
  ## now.
  ##
  ## The function returns `false` unless the `antecedent` is large enough.
  ## If blind mode is needed, this function should be called immediately
  ## after notification that a new session has started before any headers
  ## are `put()` on the chain cache.
  ##
  if 1 + stop.number < hc.session.ante.number:
    hc.session.stopNum = Opt.some(stop.number)
    hc.session.stopHash = stop.computeBlockHash()
    hc.etaInit(hc.session.head.number - stop.number)
    return true
  # false

# --------------------

func head*(hc: HeaderChainRef): Header =
  ## Getter: head of header chain. In case there is no header chain
  ## initialised, the return value is `Header()` (i.e. the block number
  ## of the result is zero.).
  ##
  if collecting <= hc.state:
    return hc.session.head

func headHash*(hc: HeaderChainRef): Hash32 =
  ## Getter: hash of `head()`
  ##
  if collecting <= hc.state:
    return hc.session.headHash
  # zeroHash32

func antecedent*(hc: HeaderChainRef): Header =
  ## Getter: bottom of header chain. In case there is no header chain
  ## initialised, the return value is `Header()` (i.e. the block number
  ## of the result is zero.).
  ##
  if collecting <= hc.state:
    return hc.session.ante
  # Header()

func finNum*(hc: HeaderChainRef): Opt[BlockNumber] =
  ## Block number of finalised FCU hash if it could be resolved by chaining
  ## headers using the `put()` directive.
  ##
  hc.session.finNum

proc finHeader*(hc: HeaderChainRef): Opt[Header] =
  ## Header of finalised FCU hash if it could be resolved by chaining headers
  ## using the `put()` directive.
  ##
  if hc.session.finNum.isSome():
    return hc.get(hc.session.finNum.unsafeGet())
  err()

# --------------------

func latestConsHead*(hc: HeaderChainRef): Header =
  ## Getter: header of last `CL` head update (aka forkchoice update).
  ##
  ## This getter is for metrics purposes. The returned header hash a block
  ## number which is typically larger than `head()` and will increase over
  ## time while `head()` remains constant (for the current session.)
  ##
  hc.consHead

func latestConsHeadNumber*(hc: HeaderChainRef): BlockNumber =
  ## Getter: block number of last `CL` head update (aka forkchoice update).
  hc.consHead.number

func latestFinHash*(hc: HeaderChainRef): Hash32 =
  ## Getter: hash of last `CL` head update (aka forkchoice update).
  hc.finHash

func getEta*(hc: HeaderChainRef): Opt[Duration] =
  ## ETA for the current session (if any.) The function is intended
  ## for logging.
  case hc.session.mode:
  of collecting:
    hc.session.etaData.eta().isErrOr:
      return ok(value)
  of ready, closed:
    return ok(ZeroDuration)
  else:
    discard
  err()

proc updateMetrics*(hc: HeaderChainRef) =
  ## Update/adjust some metrics, i.p. `nec_sync_distance_to_sync`. If there
  ## is no session and the latest execution head exceeds the `consHead.number`
  ## from the last active session, the `nec_sync_consensus_head` will be set
  ## to the the latest execution head number.
  ##
  hc.metricsDistToSync hc.consHead.number
  if hc.session.mode == HeaderChainMode(0) and
     hc.consHead.number <= hc.chain.latestNumber:
    metrics.set(nec_sync_consensus_head, hc.chain.latestNumber.float64)
    metrics.set(nec_sync_distance_to_sync, 0)
    metrics.set(nec_sync_headers_eta_secs, 0)

proc headTargetUpdate*(hc: HeaderChainRef; h: Header; f: Hash32) =
  ## Emulate request from `CL` (mainly for fringe action purposes)
  if not hc.notify.isNil:
    hc.headUpdateFromCL(h, f)

# ------------------------------------------------------------------------------
# Public debugging helpers
# ------------------------------------------------------------------------------

proc verify*(hc: HeaderChainRef): Result[void,string] =
  ## Verify that the descriptor range is on the database as well
  if 0 < hc.session.head.number:
    for bn in hc.session.ante.number .. hc.session.head.number:
      discard hc.get(bn).valueOr:
        return err("Missing db entry " & $bn & " for hc=" & hc.toStr)
  ok()

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
