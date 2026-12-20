# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  std/[algorithm, monotimes, sequtils, strutils],
  unittest2

from std/times import inNanoseconds

type
  BlockTiming* = object
    gasUsed*: uint64
    seconds*: float64

  TestBlockTiming* = object
    test*: string
    timing*: BlockTiming

  BlockTimingsRef* = ref object
    last*: BlockTiming
    tests*: seq[TestBlockTiming]

  SlowTestsFormatter* = ref object of OutputFormatter
    timings*: BlockTimingsRef
    threshold*: float64

template timeBlock*(
    timings: BlockTimingsRef, blockGasUsed: uint64, imported, body: untyped
): untyped =
  let start = getMonoTime()
  var res = body
  let elapsed = getMonoTime() - start
  if imported(res):
    timings.last =
      BlockTiming(gasUsed: blockGasUsed, seconds: elapsed.inNanoseconds.float64 / 1e9)
  move(res)

template endTest*(timings: BlockTimingsRef, testName: string, passed: bool) =
  if passed:
    timings.tests.add TestBlockTiming(test: testName, timing: timings.last)
  timings.last.reset()

template mgasPerSec(t: BlockTiming): float64 =
  if t.seconds > 0: t.gasUsed.float64 / t.seconds / 1_000_000 else: 0.0

method testRunEnded*(formatter: SlowTestsFormatter) =
  template tests(): untyped =
    formatter.timings.tests

  let slow = tests
    .filterIt(it.timing.gasUsed > 0 and it.timing.mgasPerSec < formatter.threshold)
    .sortedByIt(it.timing.mgasPerSec)

  echo ""
  echo $slow.len, " of ", tests.len, " tests below ",
    formatFloat(formatter.threshold, ffDecimal, 1),
    " MGas/s, timed on the last valid block of each test"
  if slow.len == 0:
    return
  echo "MGas/s".align(8), "MGas".align(8), "ms".align(10), "  test"
  for t in slow:
    let m = t.timing
    echo formatFloat(m.mgasPerSec, ffDecimal, 1).align(8),
      formatFloat(m.gasUsed.float64 / 1_000_000, ffDecimal, 1).align(8),
      formatFloat(m.seconds * 1000, ffDecimal, 1).align(10), "  ", t.test
