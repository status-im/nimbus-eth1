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
  ./eest_execution_api

const
  baseFolder = "vendor/execution-apis"
  suiteName = "Execution API Test"
  eestType = "tests"

const skipFiles = [
  # not implemented
  "eth_simulateV1",
  "txpool_status",
  "txpool_contentFrom",
  "txpool_content",
  "testing_commitBlockV1",
  "eth_getHeaderByNumber",
  "eth_getHeaderByHash",
  "eth_capabilities",
  "debug_traceTransaction",
  "debug_traceCall",
  "debug_traceBlockByNumber",
  "debug_traceBlockByHash",
  "debug_getRawTransaction",
  "debug_getRawReceipts",
  "debug_getRawHeader",
  "debug_getRawBlock",

  # not activated
  "net_version",
  "net_peerCount",
  "net_listening",

  # bugs
  "build-block-from-mempool.io",
  "estimate-with-eip4844.io",
  "estimate-with-eip7702.io",
  "get-current-tip.io",
  "get-block-london-fork.io",
  "get-genesis.io",
  "get-safe.io",
  "get-block-by-hash.io",
  "get-current-gas-price.io",
  "fee-history.io",
  "estimate-eip7623-calldata-floor.io",
  "estimate-successful-call.io",
  "create-al-abi-revert.io",
  "create-al-contract-eip1559.io",
  "create-al-contract.io",
  "commit-block-empty-transactions.io",
  "commit-block-invalid-transaction.io",
  "commit-block-with-extra-data.io",
  "commit-block-with-transactions.io",
  "commit-block-z-from-mempool.io",
]

let env = setupEnv(baseFolder / eestType)

if env.isNil.not:
  runEESTSuite(
    [""],
    skipFiles,
    baseFolder,
    suiteName,
    eestType
  )
  env.close()
