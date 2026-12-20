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

const
  baseFolder = "tests/fixtures"
  suiteName = "Engine Reorg Tests"
  eestType = "blockchain_tests_engine_reorg"
  # The devnet fixtures' peer_sync_reorg tests use step kinds the runner does
  # not support (`servePeer`, `awaitHead`).
  eestReleases = [
    "eest_mainnet",
  ]

const skipFiles = [
  "txpool_reinjection_after_reorg.json",
  "pool_tx_reorged_out_of_built_payload.json",
  
  # FCU update head to pruned branch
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
