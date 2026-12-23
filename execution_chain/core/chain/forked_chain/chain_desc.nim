# Nimbus
# Copyright (c) 2024-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.push raises: [].}

import
  std/[tables, deques],
  chronos,
  metrics,
  minilru,
  ../../../common,
  ../../../db/[core_db, fcu_db],
  ../../../evm/types,
  ../../../portal/portal,
  ./block_quarantine,
  ./chain_branch

declareGauge nec_finalized_block_number, "" &
  "Block number of the latest known finalized block (fork-choice finality)"

from ../../../block_access_list/bal_builder import BlockAccessListRef

export tables, minilru

type
  ImportOutcome* = enum
    ## Successful classification of a block handed to `importBlock`.
    Valid           ## newly validated and linked into the `FC`
    AlreadyObserved ## block already present by hash (content arrived earlier)

  ImportErrorKind* = enum
    Invalid         ## genuine validation/`processBlock` failure
    Orphaned        ## branch already pruned below the live head - drop forward
    MissingParent   ## parent absent above the live head - quarantined, retry

  ImportError* = object
    kind*: ImportErrorKind
    msg*:  string

  PendingForkChoice* = object
    ## Fork choice update whose head block is not imported yet. `head` is
    ## zero when there is none.
    head*, safe*, finalized*: Hash32

  ForkedChainRef* = ref object
    com*: CommonRef
    hashToBlock* : Table[Hash32, BlockRef]
      # A map of block hash to a block.

    base*        : BlockRef
      # The last block whose Aristo state is persisted. Newer state frames
      # stay in memory; headers and bodies are already in shared KVT.

    baseQueue*   : Deque[BlockRef]
      # Queue of blocks that will become base.
      # This queue will be filled by `importBlock` or `forkChoice`.
      # Then consumed by the `processQueue` async worker.
    baseLoop*: Future[void].Raising([])
      # Async worker that consumes the `baseQueue` and updates the base block.

    lastBaseLogTime*: Moment
    lastBaseDur*: Duration

    lastImportYield*: Moment
      # Time of the last event-loop yield during block import. Used to yield
      # per batch of work (not per block) so that import stays fast while still
      # giving the network a chance to run.

    lastFcuTime*: EthTime
      # Time of the latest forkchoice update request from the `CL`, zero if
      # none was received yet. Only used for status logging.

    persistedCount*: uint
      # Count how many blocks persisted when `baseQueue`
      # consumed.

    latest*      : BlockRef
      # Every time a new block added,
      # that block automatically become the latest block.

    heads*       : seq[BlockRef]
      # Candidate heads of candidate chains

    quarantine*  : Quarantine

    baseTxFrame* : CoreDbTxRef
      # Frame that skips all in-memory state that ForkedChain holds - used to
      # lookup items straight from the database

    baseDistance*: uint64
      # Minimum number of blocks and its state stored in memory.
      # User can query for block state while it is still in memory.
      # Any state older than base block are purged.

    eagerStateRoot*: bool

    pendingFCU*  : Hash32
      # When we know finalizedHash from CL but has yet to resolve
      # the hash into a `latestFinalized` hash/number pair

    pendingForkChoice*: PendingForkChoice
      # Applied when its head block is imported, e.g. once the sync it
      # started gets there.

    latestFinalized*: FcuHashAndNumber
      # When our latest imported block is far away from
      # latestFinalizedBlockNumber, we can move the base
      # forward when importing block

    persistBatchSize*: uint64
      # When move forward, this is the minimum distance
      # to move the base. And the bulk writing can works
      # efficiently.

    dynamicBatchSize*: bool
      # Enable adjusting the persistBatchSize dynamically based on the
      # time it takes to update base.

    portal*: HistoryExpiryRef
      # History Expiry tracker and portal access entry point

    fcuHead*: FcuHashAndNumber
    fcuSafe*: FcuHashAndNumber
    fcuFinalized*: FcuHashAndNumber
      # Tracking current head and safe block of FC serialization.

    importLock*: AsyncLock
      # Block import lock used to queue block import requests and prevent
      # concurrent imports from messing up the FC state.

    badBlocks*: LruCache[Hash32, (Block, Opt[BlockAccessListRef])]
      # Recent blocks that failed validation for any reason,
      # indexed by block hash and containing a tuple of the block
      # and the generated block access list.

    vmState*: BaseVMState
      # Cached from the last successfully processed block so that the ledger
      # caches stay warm across linear imports. nil when no reusable state
      # exists (startup, or the previous block failed).

    vmStateBlockHash*: Hash32
      # Hash of the last block executed by cached vmState.

# ------------------------------------------------------------------------------
# These functions are private to ForkedChainRef
# ------------------------------------------------------------------------------

proc tryUpdatePendingFCU*(c: ForkedChainRef, finHash: Hash32, number: uint64): bool =
  c.pendingFCU = zeroHash32
  # The CL may also move finality back to an earlier block
  if finHash != c.latestFinalized.hash:
    c.latestFinalized = FcuHashAndNumber(number: number, hash: finHash)
    nec_finalized_block_number.set(number.int64)

    return true
  # false

# End
