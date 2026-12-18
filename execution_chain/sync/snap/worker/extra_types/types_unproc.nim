# Nimbus
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed and distributed under either of
#   * MIT license (license terms in the root directory or at
#     https://opensource.org/licenses/MIT).
#   * Apache v2 license (license terms in the root directory or at
#     https://www.apache.org/licenses/LICENSE-2.0).
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

{.push raises:[].}

import
  pkg/[stint, stew/interval_set],
  ./types_range

type
  UnprocItemKeys* = object
    unprocessed*: ItemKeyRangeSet    # `ItemKey` processing requested
    borrowed*: ItemKeyRangeSet       # In-process/locked ranges
    syncedOk: bool                   # no need to re-init accounts registry

# ------------------------------------------------------------------------------
# Public constructor & friends
# ------------------------------------------------------------------------------

proc init*(udb: var UnprocItemKeys) =
  udb.unprocessed = ItemKeyRangeSet.init()
  udb.borrowed = ItemKeyRangeSet.init()
  udb.syncedOk = false

proc init*(udb: var UnprocItemKeys; initRngSet: ItemKeyRangeSet) =
  udb.unprocessed = initRngSet
  udb.borrowed = ItemKeyRangeSet.init()
  udb.syncedOk = false

proc init*(udb: var UnprocItemKeys; initRange: ItemKeyRange) =
  udb.init()
  discard udb.unprocessed.merge initRange

proc clear*(udb: var UnprocItemKeys) =
  ## Reset argument range sets qnd clears sync flag.
  udb.unprocessed.clear()
  udb.borrowed.clear()
  udb.syncedOk = false

proc synced*(udb: UnprocItemKeys): bool =
  ## Getter
  udb.syncedOk

proc `synced=`*(udb: var UnprocItemKeys, value: bool) =
  # Setter
  udb.syncedOk = value

# ------------------------------------------------------------------------------
# Public functions
# ------------------------------------------------------------------------------

proc fetchLeast*(udb: UnprocItemKeys; maxLen: UInt256): Opt[ItemKeyRange] =
  ## Fetch the least/leftmost interval from `ItemKey` ranges with maximal size
  ## `maxLen`, where `0` is interpreted as `2^256`.
  ##
  let
    # Fetch bottom/left interval with least block numbers
    jv = udb.unprocessed.ge().valueOr:
      return err()

    # Curb interval to maximal length (note `0` => `2^256`)
    iv = block:
      if maxLen.isZero or (jv.len.isZero.not and jv.len <= maxLen):
        jv
      else:
        # Curb interval `jv` to length `maxLen`
        #
        # Note that either (fringe case):
        #   (`jv.len`==0)  => (`jv`==`[0,high()]`) => `jv.maxPt`==`high()`
        # or (in the non-fringe case)
        #   (`maxLen` < `jv.len`) => (`jv.minPt` + `maxLen` - 1 < `jv.maxPt`)
        #
        ItemKeyRange.new(jv.minPt, jv.minPt + (maxLen - 1.u256))

  doAssert udb.unprocessed.reduce(iv) == iv.len
  doAssert udb.borrowed.merge(iv) == iv.len
  ok(iv)


proc commit*(
    udb: UnprocItemKeys;
    iv: ItemKeyRange;                               # from `fetchLeast()`
      ) =
  ## Commit back all of processed range, i.e. remove it from the borrowed set
  ##
  let reduced = udb.borrowed.reduce(iv)
  if reduced == iv.len:
    return
  raiseAssert "commit problem" &
    ", reduced=" & $reduced &
    ", iv.len=" & $iv.len &
    ", delta=" & $(iv.len - reduced)
  #doAssert udb.borrowed.reduce(iv) == iv.len

proc commit*(
    udb: UnprocItemKeys;
    iv: ItemKeyRange;                               # from `fetchLeast()`
    unproc: ItemKeyRange;                           # unprocessed sub-interval
      ) =
  ## Variant of `commit()` which merges back some unprocessed range `unproc`
  ##
  doAssert udb.borrowed.reduce(iv) == iv.len
  doAssert udb.unprocessed.merge(unproc) == unproc.len

proc commit*(
    udb: UnprocItemKeys;
    iv: ItemKeyRange;                               # from `fetchLeast()`
    minKey: ItemKey;                                # unprocessed intv. start
    maxKey: ItemKey;                                # unprocessed intv. last
      ) =
  ## Variant of `commit()` which merges back some unprocessed
  ## range `[minKey,maxKey]`
  ##
  doAssert udb.borrowed.reduce(iv) == iv.len
  if minKey <= maxKey:
    # Otherwise `maxKey` would be internally adjusted to `max(minKey,maxKey)`
    doAssert udb.unprocessed.merge(minKey, maxKey) == maxKey - minKey + 1

proc covered*(udb: UnprocItemKeys, pt: ItemKey): bool =
  ## Check whether the argument `pt` is on the database.
  udb.unprocessed.covered(pt) or udb.borrowed.covered(pt)

func avail*(udb: UnprocItemKeys): Opt[UInt256] =
  ## Returns the number of `ItemKey` entries that can be fetched (maybe split
  ## across several intervals.)
  ##
  ## Due to residue class arithmetic and limitations of the number range
  ## `UInt256`, the maximum value `1+2^256` is returned as `ok(0)`, while the
  ## least value `0` is returned as `err()`.
  ##
  if udb.unprocessed.chunks() == 0:
    err()                                           # representing zero items
  else:
    ok udb.unprocessed.total()

func availBottom*(udb: UnprocItemKeys): ItemKey =
  ## Returns the least `ItemKey` entity from the `unprocessed` ranges set. It
  ## will default to `high(ItemKey)` if the range set is empty.
  ##
  let iv = udb.unprocessed.ge().valueOr:
    return high(ItemKey)
  iv.minPt

func availTop*(udb: UnprocItemKeys): ItemKey =
  ## Returns the largest`ItemKey` entity from the `unprocessed` ranges set. It
  ## will default to `0` if the range set is empty.
  ##
  let iv = udb.unprocessed.le().valueOr:
    return low(ItemKey)                             # aka 0 representing `2^256`
  iv.maxPt


func total*(udb: UnprocItemKeys): Opt[UInt256] =
  ## Returns the sum of `borrowed` and `unprocessed` range sizes.
  ##
  ## Due to residue class arithmetic and limitations of the number range
  ## `UInt256`, the maximum value `2^256` is returned as `ok(0)`, while the
  ## least value `0` (i.e. nothing left) is returned as `err()`.
  ##
  if udb.borrowed.chunks() == 0:
    udb.avail()
  else:
    let b = udb.borrowed.total()
    if udb.unprocessed.chunks() == 0:
      ok(b)                                         # 0 represents `2^256`
    else:
      let ub = udb.unprocessed.total() + (b - 1)    # avoid `sum==2^256`
      if ub == high(UInt256):                       # which is `2^256-1`
        ok(low UInt256)                             # aka 0 representing `2^256`
      else:
        ok(ub+1)


func totalBottom*(udb: UnprocItemKeys): ItemKey =
  ## Returns the least `ItemKey` entity from `borrowed` and `unprocessed`
  ## ranges merged together. It will return `high(ItemKey)` if both range
  ## sets are empty.
  ##
  let
    uMin = block:
      let rc = udb.unprocessed.ge()
      if rc.isOk:
        rc.value.minPt
      else:
        high(ItemKey)
    bMin = block:
      let rc = udb.borrowed.ge()
      if rc.isOk:
        rc.value.minPt
      else:
        high(ItemKey)
  min(uMin, bMin)

func totalTop*(udb: UnprocItemKeys): ItemKey =
  ## Returns the largest `ItemKey` entity from `borrowed` and `unprocessed`
  ## ranges merged together. It will return `low(ItemKey)` (aka 0) if both
  ## range sets are empty.
  ##
  let
    uMax = block:
      let rc = udb.unprocessed.le()
      if rc.isOk:
        rc.value.maxPt
      else:
        low(ItemKey)
    bMax = block:
      let rc = udb.borrowed.le()
      if rc.isOk:
        rc.value.maxPt
      else:
        low(ItemKey)
  max(uMax, bMax)

func chunks*(udb: UnprocItemKeys): int =
  ## Total of chunks from `unprocessed` and `borrowed` range set.
  udb.unprocessed.chunks + udb.borrowed.chunks

func totalRatio*(udb: UnprocItemKeys): float =
  ## The function returns the factor of how much more data are to be processed
  ## (i.e. `total()/2^256`.) This calculation considers borrowed ranges as
  ## unprocessed.
  ##
  ## This function returns an approximation only of the real factor due to
  ## lossy conversion from `UInt256` values to `float`.
  ##
  udb.total().per256()

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
