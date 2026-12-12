# Nimbus
# Copyright (c) 2025-2026 Status Research & Development GmbH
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

from ./eest_shared_releases import eestReleases

const
  baseFolder = "tests/fixtures"
  suiteName = "Engine Tests"
  eestType = "blockchain_tests_engine"

const skipFiles = [
  "CALLBlake2f_MaxRounds.json", # Doesn't work in github CI
  # The leanSPHINCS signature is not verified yet
  "protocol_verifier_claims.json",
  "proof_frame_ignores_code_at_verifier.json",
]

runEESTSuite(
  eestReleases,
  skipFiles,
  baseFolder,
  suiteName,
  eestType,
  parallelEnabled = true
)
