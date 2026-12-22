# Nimbus
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except according to those terms.

{.warning[UnusedImport]: off.}

import
  ./[
    test_aristo,
    test_concurrency,
    test_configuration,
    test_coredb,
    test_delegation_indicator,
    test_difficulty,
    test_engine_api,
    test_eip8483_system_call,
    test_evm_support,
    test_evm_errors,
    test_eip7851,
    test_async_evm,
    test_filters,
    test_forked_chain,
    test_forked_chain_blockhash,
    test_forkid,
    test_frame_default_code,
    test_frame_tx_hash,
    test_genesis,
    test_getproof_json,
    test_aristo_proof,
    test_aristo_subtries_json,
    test_jwt_auth,
    test_kvt,
    test_lean_sphincs,
    test_ledger,
    test_stateroot_mismatch,
    test_op_arith,
    test_op_bit,
    test_op_custom,
    test_op_env,
    test_op_memory,
    test_op_misc,
    test_optimistic_prefetch,
    test_precompiles,
    test_protocol_verifiers,
    test_rpc,
    test_sender_recovery_cache,
    test_trace_rpc,
    test_snap,
    test_transactions_receipts_storage,
    test_txpool,
    test_tx_frame_blobify,
    test_networking,
    test_pooled_tx,
    test_stateless,
    test_block_access_list,
    test_pruner,
    test_bal_pruner,
  ],
  ./blockproofs/all_blockproofs_tests
