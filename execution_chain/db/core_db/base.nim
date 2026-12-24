# Nimbus
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.push raises: [].}

import
  std/typetraits,
  chronicles,
  eth/common/[accounts, addresses, base, hashes],
  ../../constants,
  ../[kvt, aristo],
  ../kvt/kvt_init/init_common,
  ../kvt/kvt_desc/desc_error,
  ./base_desc

# Persist performance metrics are disabled on bare metal
when not defined(`any`) and not defined(standalone):
  import chronos/timer

export
  CoreDbAccount,
  CoreDbErrorCode,
  CoreDbError,
  CoreDbPersistentTypes,
  CoreDbRc,
  CoreDbRef,
  CoreDbTxRef,
  CoreDbType,
  KvtError

import
  ../aristo/[
    aristo_delete, aristo_desc, aristo_fetch, aristo_merge, aristo_proof,
    aristo_tx_frame],
  ../kvt/[kvt_desc, kvt_utils]

func toError*(e: KvtError; s: string; error = Unspecified): CoreDbError =
  CoreDbError(
    error:    error,
    ctx:      s,
    isAristo: false,
    kErr:     e)

# ---------------

func toError*(e: AristoError; s: string; error = Unspecified): CoreDbError =
  CoreDbError(
    error:    error,
    ctx:      s,
    isAristo: true,
    aErr:     e)

template computeAccPath*(address: Address): Hash32 =
  keccak256(address.data)

template computeSlotKey*(slot: UInt256): Hash32 =
  keccak256(slot.toBytesBE())

template computeSlotKey*(slot: Bytes32): Hash32 =
  keccak256(slot.data)

# ------------------------------------------------------------------------------
# Public context constructors and administration
# ------------------------------------------------------------------------------

proc baseTxFrame*(db: CoreDbRef): CoreDbTxRef =
  ## The base tx frame is a staging are for reading and writing "almost"
  ## directly from/to the database without using any pending frames - when a
  ## transaction created using `beginTxFrame` is committed, it ultimately ends
  ## up in the base txframe before being persisted to the database with a
  ## persist call.

  CoreDbTxRef(
    aTx: db.mpt.baseTxFrame(),
    kvt: db.kvt)

proc kvtBackend*(db: CoreDbRef): TypedBackendRef =
  ## Get KVT backend
  db.kvt.getBackendFn()

# ------------------------------------------------------------------------------
# Public base descriptor methods
# ------------------------------------------------------------------------------

proc close*(db: CoreDbRef; wipe = false) =
  ## Database destructor. If the argument `wipe` is set `false`, the
  ## database is left as-is and only the in-memory handlers are cleaned up.
  ##
  ## Otherwise the destructor is allowed to remove the database. This feature
  ## depends on the backend database. Currently, only the `AristoDbRocks` type
  ## backend removes the database on `true`.
  if not db.kvt.isNil:
    db.kvt.close(wipe)
    db.mpt.close(wipe)
    db[].reset

proc `$$`*(e: CoreDbError): string =
  ## Pretty print error symbol

  result = $e.error & "("
  result &= (if e.isAristo: "Aristo" else: "Kvt")
  result &= ", ctx=" & $e.ctx & ", error="
  result &= (if e.isAristo: $e.aErr else: $e.kErr)
  result &= ")"

proc persist*(db: CoreDbRef, txFrame: CoreDbTxRef) =
  ## This function persists changes up to and including the given frame to the
  ## database.

  let
    mptBatch = db.mpt.putBegFn()

  if mptBatch.isOk():
    # TODO the `persist` api stages changes but does not actually persist - a
    #      separate "actually-write" api is needed so the changes from both
    #      kvt and ari can be staged and then written together - for this to
    #      happen, we need to expose the shared nature of the write batch
    #      to here and perform a single atomic write.
    #      Because there is nothing in place to handle partial failures (ie
    #      kvt changes written to memory but not to disk because of an aristo
    #      error), we have to panic instead.

    when not defined(`any`) and not defined(standalone):
      let mptTick = Moment.now()
      db.mpt.persist(mptBatch[], txFrame.aTx)

      let endTick = Moment.now()
      db.mpt.putEndFn(mptBatch[]).isOkOr:
        raiseAssert $error

      debug "Core DB persisted",
        mptDur = endTick - mptTick,
        endDur = Moment.now() - endTick
    else:
      db.mpt.persist(mptBatch[], txFrame.aTx)
      db.mpt.putEndFn(mptBatch[]).isOkOr:
        raiseAssert $error

      debug "Core DB persisted"
  else:
    discard mptBatch.expect("should always be able to create batch")

proc stateBlockNumber*(db: CoreDbTxRef): BlockNumber =
  ## This function returns the block number stored with the latest `persist()`
  ## directive.
  ##
  let rc = db.aTx.fetchLastCheckpoint().valueOr:
    return 0u64

  rc.BlockNumber

# ------------------------------------------------------------------------------
# Public key-value table methods
# ------------------------------------------------------------------------------

# ----------- KVT ---------------

proc get*(kvt: CoreDbTxRef; key: openArray[byte]): CoreDbRc[seq[byte]] =
  ## This function always returns a non-empty `seq[byte]` or an error code.
  var rc = kvt.kvt.get(key)
  if rc.isOk:
    ok(move(rc.value))
  elif rc.error == GetNotFound:
    err(rc.error.toError("", KvtNotFound))
  else:
    err(rc.error.toError(""))

proc get*(kvt: CoreDbTxRef; key: openArray[byte]; onData: KvpDataProc): CoreDbRc[void] =
  let rc = kvt.kvt.get(key, onData)
  if rc.isOk:
    ok()
  elif rc.error == GetNotFound:
    err(rc.error.toError("", KvtNotFound))
  else:
    err(rc.error.toError(""))

proc getOrEmpty*(kvt: CoreDbTxRef; key: openArray[byte]): CoreDbRc[seq[byte]] =
  ## Variant of `get()` returning an empty `seq[byte]` if the key is not found
  ## on the database.
  ##
  var rc = kvt.kvt.get(key)
  if rc.isOk:
    ok(move(rc.value))
  elif rc.error == GetNotFound:
    CoreDbRc[seq[byte]].ok(EmptyBlob)
  else:
    err(rc.error.toError(""))

proc len*(kvt: CoreDbTxRef; key: openArray[byte]): CoreDbRc[int] =
  ## This function returns the size of the value associated with `key`.
  let rc = kvt.kvt.len(key)
  if rc.isOk:
    ok(rc.value)
  elif rc.error == GetNotFound:
    err(rc.error.toError("", KvtNotFound))
  else:
    err(rc.error.toError(""))

proc multiGet*(
    kvt: CoreDbTxRef,
    keys: openArray[seq[byte]],
    values: var openArray[Opt[seq[byte]]],
    sortedInput = false
      ): CoreDbRc[void] =
  ## Fetch a batch of values having the given keys. Returned values are copied into
  ## the values array. The values array should be pre-allocated and have the same
  ## size as the keys array.
  kvt.kvt.multiGet(keys, values, sortedInput).isOkOr:
    return err(error.toError(""))

  ok()

proc del*(kvt: CoreDbTxRef; key: openArray[byte]): CoreDbRc[void] =
  kvt.kvt.del(key).isOkOr:
    return err(error.toError(""))

  ok()

proc put*(
    kvt: CoreDbTxRef;
    key: openArray[byte];
    val: openArray[byte];
      ): CoreDbRc[void] =
  kvt.kvt.put(key, val).isOkOr:
    return err(error.toError(""))

  ok()

proc hasKeyRc*(kvt: CoreDbTxRef; key: openArray[byte]): CoreDbRc[bool] =
  ## For the argument `key` return `true` if `get()` returned a value on
  ## that argument, `false` if it returned `GetNotFound`, and an error
  ## otherwise.
  ##
  let rc = kvt.kvt.hasKeyRc(key).valueOr:
    return err(error.toError(""))

  ok(rc)

proc hasKey*(kvt: CoreDbTxRef; key: openArray[byte]): bool =
  ## Simplified version of `hasKeyRc` where `false` is returned instead of
  ## an error.
  ##
  ## This function prototype is in line with the `hasKey` function for
  ## `Tables`.
  ##
  kvt.kvt.hasKeyRc(key).valueOr(false)

# ------------------------------------------------------------------------------
# Public methods for accounts
# ------------------------------------------------------------------------------

# ----------- accounts ---------------

proc fetchAccount*(
    acc: CoreDbTxRef;
    accPath: Hash32;
      ): CoreDbRc[CoreDbAccount] =
  ## Fetch the account data record for the particular account indexed by
  ## the key `accPath`.
  ##
  let rc = acc.aTx.fetchAccount(accPath)
  if rc.isOk:
    ok(rc.value)
  elif rc.error == FetchPathNotFound:
    err(rc.error.toError("", AccNotFound))
  else:
    err(rc.error.toError(""))

proc deleteAccount*(
    acc: CoreDbTxRef;
    accPath: Hash32;
      ): CoreDbRc[void] =
  ## Delete the particular account indexed by the key `accPath`. This
  ## will also clear the associated storage area.
  ##
  acc.aTx.deleteAccount(accPath).isOkOr:
    return err(error.toError(""))

  ok()

proc mergeAccount*(
    acc: CoreDbTxRef;
    accPath: Hash32;
    accRec: CoreDbAccount;
    clearStorage: bool;
      ): CoreDbRc[void] =
  ## Add or update the argument account data record `account`. Note that the
  ## `account` argument uniquely idendifies the particular account address.
  ##
  ## With `clearStorage == true`, any existing storage trie will be deleted.
  ##
  acc.aTx.mergeAccount(accPath, accRec, clearStorage).isOkOr:
    return err(error.toError(""))

  ok()

proc hasAccount*(
    acc: CoreDbTxRef;
    accPath: Hash32;
      ): CoreDbRc[bool] =
  ## Would be named `contains` if it returned `bool` rather than `Result[]`.
  ##
  let rc = acc.aTx.hasAccount(accPath).valueOr:
    return err(error.toError(""))

  ok(rc)

proc fetchStorageRoot*(
    acc: CoreDbTxRef;
    accPath: Hash32;
      ): CoreDbRc[Hash32] =
  ## This function retrieves the Merkle state hash of the storage data
  ## column (if available) related to the account  indexed by the key
  ## `accPath`.`.
  ##
  let rc = acc.aTx.fetchStorageRoot(accPath).valueOr:
    return err(error.toError(""))

  ok(rc)

proc hasStorage*(
    acc: CoreDbTxRef;
    accPath: Hash32;
      ): CoreDbRc[bool] =
  ## This function returns `true` if the storage root of the given account equals
  ## EMPTY_ROOT, ie the account has no storage.
  ##
  let rc = acc.aTx.hasStorage(accPath).valueOr:
    return err(error.toError(""))

  ok(rc)

proc getStateRoot*(acc: CoreDbTxRef): CoreDbRc[Hash32] =
  ## This function retrieves the Merkle state hash of the accounts
  ## column (if available.)
  let rc = acc.aTx.fetchStateRoot().valueOr:
    return err(error.toError(""))

  ok(rc)

proc proof*(
    acc: CoreDbTxRef;
    accPath: Hash32;
      ): CoreDbRc[(seq[seq[byte]],bool)] =
  ## On the accounts MPT, collect the nodes along the `accPath` interpreted as
  ## path. Return these path nodes as a chain of rlp-encoded blobs followed
  ## by a bool value which is `true` if the `key` path exists in the database,
  ## and `false` otherwise. In the latter case, the chain of rlp-encoded blobs
  ## are the nodes proving that the `key` path does not exist.
  ##
  let rc = acc.aTx.makeAccountProof(accPath).valueOr:
    return err(error.toError("", ProofCreate))

  ok(rc)

proc multiProof*(
    acc: CoreDbTxRef;
    paths: Table[Hash32, seq[Hash32]];
    topNodes: openArray[RootedVertexID];
    multiProof: var seq[seq[byte]]
      ): CoreDbRc[void] =
  ## Returns a multiproof for every account and storage path specified
  ## in the paths table, plus the top node of each of the `topNodes`
  ## vertices. All rlp-encoded trie nodes are returned in a single list.

  acc.aTx.makeMultiProof(paths, topNodes, multiProof).isOkOr:
    return err(error.toError("", ProofCreate))

  ok()

proc getCollapsedSiblings*(acc: CoreDbTxRef): seq[RootedVertexID] =
  ## Top nodes the witness needs because a deletion collapsed their branch
  acc.aTx.getCollapsedSiblings()

proc clearCollapsedSiblings*(acc: CoreDbTxRef) =
  acc.aTx.collapsedSiblings.setLen(0)

proc hasUnprovenCollapse*(acc: CoreDbTxRef): bool =
  ## Stateless only: true if the trie still has a branch that collapsed onto a
  ## child absent from the witness.
  acc.aTx.hasUnprovenCollapse()

proc `collectWitness=`*(acc: CoreDbTxRef, collect: bool) =
  acc.aTx.collectWitness = collect

# ------------ storage ---------------

proc slotProofs*(
    acc: CoreDbTxRef;
    accPath: Hash32;
    stoPaths: openArray[Hash32];
      ): CoreDbRc[seq[seq[seq[byte]]]] =
  ## On the storage MPT related to the argument account `acPath`, collect the
  ## nodes along the `stoPath` interpreted as path. Return these path nodes as
  ## a chain of rlp-encoded blobs followed by a bool value which is `true` if
  ## the `key` path exists in the database, and `false` otherwise. In the
  ## latter case, the chain of rlp-encoded blobs are the nodes proving that
  ## the `key` path does not exist.
  ##
  ## Note that the function always returns an error unless the `accPath` is
  ## valid.
  ##
  let rc = acc.aTx.makeStorageProofs(accPath, stoPaths).valueOr:
    return err(error.toError("", ProofCreate))

  ok(rc)

proc fetchSlot*(
    acc: CoreDbTxRef;
    accPath: Hash32;
    stoPath: Hash32;
      ):  CoreDbRc[UInt256] =
  ## Like `fetch()` but with cascaded index `(accPath,slot)`.
  let res = acc.aTx.fetchSlot(accPath, stoPath).valueOr:
    return err(error.toError(""))
  ok res

template warmAccountPath*(acc: CoreDbTxRef; accPath: Hash32; warmForStateRoot: bool) =
  acc.aTx.warmAccountPath(accPath, warmForStateRoot)

proc warmStorageID*(acc: CoreDbTxRef; accPath: Hash32): Opt[VertexID] =
  let stoID = acc.aTx.fetchStorageID(accPath).valueOr:
    return Opt.none(VertexID)
  if stoID.isValid:
    Opt.some(stoID)
  else:
    Opt.none(VertexID)

template warmSlotPath*(
    acc: CoreDbTxRef; stoID: VertexID; stoPath: Hash32; warmForStateRoot: bool) =
  acc.aTx.warmSlotPath(stoID, stoPath, warmForStateRoot)

proc mergeSlots*(
    acc: CoreDbTxRef,
    accPath: Hash32,
    slots: varargs[(Hash32, UInt256)]
      ): CoreDbRc[void] =
  ## Update the given storage slots - 0 removes the slot from the trie
  acc.aTx.mergeSlots(accPath, slots).isOkOr:
    return err(error.toError(""))

  ok()

proc mergeSlot*(
    acc: CoreDbTxRef;
    accPath: Hash32;
    stoPath: Hash32;
    stoData: UInt256;
      ): CoreDbRc[void] =
  ## Update the given storage slot - 0 removes the slot from the trie
  acc.aTx.mergeSlot(accPath, stoPath, stoData).isOkOr:
    return err(error.toError(""))

  ok()

iterator slotPairs*(acc: CoreDbTxRef; accPath: Hash32): (Hash32, UInt256) =
  for a in acc.aTx.rightPairsStorage accPath:
    yield a

# ------------- other ----------------

proc recast*(
    acc: CoreDbTxRef;
    accPath: Hash32;
    accRec: CoreDbAccount;
      ): CoreDbRc[Account] =
  ## Complete the argument `accRec` to the portable Ethereum representation
  ## of an account statement. This conversion may fail if the storage colState
  ## hash (see `fetchStorageRoot()` above) is currently unavailable.
  ##
  let rc = acc.aTx.fetchStorageRoot(accPath).valueOr:
    return err(error.toError(""))

  ok Account(
    nonce:       accRec.nonce,
    balance:     accRec.balance,
    codeHash:    accRec.codeHash,
    storageRoot: rc)

proc putSubtrie*(
    acc: CoreDbTxRef;
    stateRoot: Hash32,
    nodes: Table[Hash32, seq[byte]]): CoreDbRc[void] =
  ## Loads a subtrie of trie nodes into the database (both account and linked
  ## storage subtries). It does this by walking down the account trie starting
  ## from the state root and then eventually walking down each storage trie.
  ## The implementation doesn't handle merging with any existing trie/s in the
  ## database so this should only be used on an empty database.

  acc.aTx.putSubtrie(stateRoot, nodes).isOkOr:
    return err(error.toError(""))

  ok()

# ------------------------------------------------------------------------------
# Public transaction related methods
# ------------------------------------------------------------------------------

proc txFrameBegin*(db: CoreDbRef): CoreDbTxRef =
  ## Constructor
  ##
  let
    aTx = db.mpt.txFrameBegin(nil, false)

  CoreDbTxRef(kvt: db.kvt, aTx: aTx)

proc txFrameBegin*(
    parent: CoreDbTxRef,
    moveParentKeys = false
  ): CoreDbTxRef =
  ## Constructor
  ##
  let
    aTx = parent.aTx.db.txFrameBegin(parent.aTx, moveParentKeys)

  CoreDbTxRef(kvt: parent.kvt, aTx: aTx, blockHashFn: parent.blockHashFn)

proc parent*(tx: CoreDbTxRef): CoreDbTxRef =
  assert not tx.kvt.isNil()
  assert not tx.aTx.parent.isNil()
  CoreDbTxRef(kvt: tx.kvt, aTx: tx.aTx.parent, blockHashFn: tx.blockHashFn)

proc isChildOf*(tx, parent: CoreDbTxRef): bool =
  tx.aTx.parent == parent.aTx

proc checkpoint*(tx: CoreDbTxRef, blockNumber: BlockNumber, skipSnapshot = false) =
  tx.aTx.checkpoint(blockNumber, skipSnapshot)

proc clearSnapshot*(tx: CoreDbTxRef) =
  tx.aTx.clearSnapshot()

proc dispose*(tx: CoreDbTxRef) =
  tx.aTx.dispose()
  tx[].reset()

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
