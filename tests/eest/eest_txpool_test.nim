# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

import
  std/os,
  unittest2,
  ./eest_runner,
  ./eest_txpool

from ./eest_shared_releases import eestReleases

const
  baseFolder = "tests/fixtures"
  suiteName = "Transaction Pool Test"
  eestType = "blockchain_tests"

const skipFiles = [
  # This is a case where the parent block have excess blob gas
  # greater than expected. Not a bug anywhere, but part of the txpool
  # algorithm is calculating the next block excess blob gas from
  # the parent, so there is no way this test intended for block execution
  # will pass when executed by txpool. It's already amazing we only need
  # to skip one fixture file.
  "test_correct_decreasing_blob_gas_costs.json",

  "for_bogotatobpodecreaseattime15k",
  "for_bogotatobpoincreaseattime15k",
  "for_bogotabpodecrease",
  "for_bogotabpoincrease",

  # need to remove the XP_SKIP_* flags from txpool and feed directly to
  # tx packer
  # https://github.com/status-im/nimbus-eth1/issues/5235
  "frame_position.json",
  "gas_limit_cap_counts_keyed_nonce_access.json",
  "legacy_approval_increments_live_nonce.json",
  "legacy_nonce_exhaustion_halts_approval.json",
  "legacy_nonce_exhaustion_halts_nested_approval.json",
  "gas_limit_cap_exempts_state_gas.json",
  "gas_limit_cap_from_frame_gas.json",
  "approve_creates_sender.json",
  "approve_inside_staticcall.json",
  "approve_payment_inside_staticcall.json",
  "call_revert_above_approve_discards_the_approval.json",
  "frame_revert_discards_the_approval_it_granted.json",
  "body_revert_drops_scheduled_deletion.json",
  "body_revert_restores_prefix_state_charge.json",
  "failed_assertion_keeps_prefix_deployment.json",
  "failed_assertion_keeps_prefix_state_gas.json",
  "failed_assertion_keeps_prefix_storage_change.json",
  "frames_before_payment_approval_survive_failed_assertion.json",
]

runEESTSuite(
  eestReleases,
  skipFiles,
  baseFolder,
  suiteName,
  eestType,
  parallelEnabled = true
)
