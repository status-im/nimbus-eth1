# nimbus-execution-client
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
  ./eest_reorg

from ./eest_shared_releases import eestReleases

const
  baseFolder = "tests/fixtures"
  suiteName = "Engine Reorg Tests"
  eestType = "blockchain_tests_engine_reorg"

const skipFiles = [
  # FCU update head to pruned branch, nimbus does not
  # keep side chain with fork junction lower than finalized.
  # So nimbus simply return with status = SYNCING
  # rather than expected status = INVALID
  "forkchoice_state_unchanged_on_invalid_state.json",
  "inconsistent_forkchoice_state.json",
  "safe_finalized_labels_follow_fcu.json",
]

runEESTSuite(
  eestReleases,
  skipFiles,
  baseFolder,
  suiteName,
  eestType,
  parallelEnabled = true
)
