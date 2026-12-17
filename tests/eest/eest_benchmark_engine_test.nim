# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [], gcsafe.}

import
  std/os,
  unittest2,
  ./eest_runner,
  ./eest_engine

const
  baseFolder = "tests/fixtures"
  suiteName = "Benchmark Engine Test"
  eestType = "blockchain_tests_engine"
  eestReleases = [
    "eest_benchmark",
    "eest_benchmark_amsterdam",
  ]

const skipFiles = [
  "",
]

runEESTSuite(
  eestReleases,
  skipFiles,
  baseFolder,
  suiteName,
  eestType,
  testFilter = "*_at_0150M*",
  parallelEnabled = true,
  slowMGasThreshold = 60.0
)
