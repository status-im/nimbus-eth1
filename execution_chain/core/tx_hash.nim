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
  eth/rlp/hash_writer,
  eth/rlp/length_writer,
  eth/rlp/writer,
  eth/common/[transactions_rlp, hashes],
  ./pooled_txs

proc computeTxHash*(tx: Transaction): Hash32 =
  mixin append

  withTracker(tx):
    var writer = initHashWriter(tracker)
    writer.append(tx)
    return writer.finish()

proc computeTxHash*(tx: PooledTransaction): Hash32 =
  computeTxHash(tx.tx)
