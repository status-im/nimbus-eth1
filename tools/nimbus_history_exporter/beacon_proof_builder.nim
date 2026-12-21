# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

##
## Builds post-merge block proofs (BlockProofHistoricalRoots,
## BlockProofHistoricalSummaries, BlockProofHistoricalSummariesDeneb)
## using beacon chain era files as the data source.
##

{.push raises: [], gcsafe.}

import
  std/[os, times],
  chronos,
  results,
  ssz_serialization,
  beacon_chain/era_db,
  beacon_chain/networking/[network_metadata, network_metadata_downloads],
  beacon_chain/spec/[forks, eth2_ssz_serialization],
  beacon_chain/beacon_clock,
  ../../execution_chain/history/block_proofs/block_proof_historical_roots,
  ../../execution_chain/history/block_proofs/block_proof_historical_summaries

from ../../execution_chain/history/e2store_formats/ere import Proof, init

export results, era_db, network_metadata

type BeaconProofBuilder* = ref object
  db: EraDB
  cfg: RuntimeConfig
  clock: BeaconClock
  historicalRoots: seq[Eth2Digest]
  historicalSummaries: seq[HistoricalSummary]
  # Single-entry state cache: loading a full BeaconState is expensive so we
  # keep the most-recently-used beacon era's state in memory.
  cachedBeaconEra: uint64
  cachedState: ForkedHashedBeaconState
  hasCachedState: bool

proc ensureStateLoaded(b: BeaconProofBuilder, beaconEra: uint64): Result[void, string] =
  if b.hasCachedState and b.cachedBeaconEra == beaconEra:
    return ok()

  let stateSlot = Slot((beaconEra + 1) * SLOTS_PER_HISTORICAL_ROOT)
  b.db.getState(b.historicalRoots, b.historicalSummaries, stateSlot, b.cachedState).isOkOr:
    return err(
      "Cannot load beacon state for era " & $beaconEra & " (slot " & $stateSlot & "): " &
        error
    )
  b.cachedBeaconEra = beaconEra
  b.hasCachedState = true
  ok()

proc hasEraFiles(eraDir: string): bool =
  ## Whether `eraDir` holds any `*.era` file, regardless of whether it follows
  ## the naming convention of the configured network.
  try:
    for _ in walkFiles(eraDir / "*.era"):
      return true
  except OSError:
    discard
  false

proc loadHistoricalDataFromEraDir*(
    cfg: RuntimeConfig, eraDir: string
): Result[(HistoricalRoots, HistoricalSummaries), string] =
  ## Loads `historical_roots` and `historical_summaries` from the latest era
  ## file in `eraDir`.
  let
    (latestEra, latestPath) = EraFile.latest(cfg, eraDir).valueOr:
      # Era files are only picked up when their name starts with the network
      # name of the runtime config, so a network mismatch looks like an empty
      # directory.
      if hasEraFiles(eraDir):
        return err("Era files in " & eraDir & " do not match network " & cfg.name())
      else:
        return err("No era files found in " & eraDir)
    latestSlot = start_slot(latestEra)
    eraFile = EraFile.open(latestPath, latestEra).valueOr:
      return err("Cannot open latest era file " & latestPath & ": " & error)

  var bytes: seq[byte]
  ?eraFile.getStateSSZ(latestSlot, bytes)

  if bytes.len() == 0:
    return err("State not found in era file")

  let state =
    try:
      newClone(readSszForkedHashedBeaconState(cfg, latestSlot, bytes))
    except SerializationError as exc:
      return err("Cannot deserialize state: " & exc.msg)

  withState(state[]):
    when consensusFork >= ConsensusFork.Capella:
      ok((forkyState.data.historical_roots, forkyState.data.historical_summaries))
    else:
      # No historical summaries yet before Capella
      ok((forkyState.data.historical_roots, HistoricalSummaries()))

proc init*(
    _: type BeaconProofBuilder, eraDir: string, networkName: string
): Result[BeaconProofBuilder, string] =
  ## Init a BeaconProofBuilder backed by the era files in `eraDir`.
  ## `historical_roots` and `historical_summaries` are bootstrapped from the
  ## latest era file.
  let
    metadata = getMetadataForNetwork(networkName)
    cfg = metadata.cfg

    (genesisValidatorsRoot, genesisTime) =
      if metadata.genesis.kind == GenesisMetadataKind.BakedIn:
        # Get genesis_validators_root and genesis_time from the baked-in metadata.
        const numHeaderBytes = fixedPortionSize(BeaconStateHeader)
        let genesisHeader =
          try:
            SSZ.decode(
              metadata.genesis.bakedBytes.toOpenArray(0, numHeaderBytes - 1),
              BeaconStateHeader,
            )
          except SerializationError as exc:
            return err("Cannot decode genesis state header: " & exc.msg)
        (genesisHeader.genesis_validators_root, genesisHeader.genesis_time)
      else:
        # For networks where genesis is not baked in (e.g. hoodi), download it.
        let genesisState =
          try:
            waitFor fetchGenesisState(metadata)
          except CatchableError as exc:
            return err("Failed to fetch genesis state: " & exc.msg)
        withState(genesisState[]):
          (forkyState.data.genesis_validators_root, forkyState.data.genesis_time)

    clock = BeaconClock.init(cfg.timeParams, genesisTime).valueOr:
      return err("Invalid genesis time in genesis state")
    (roots, summaries) = ?loadHistoricalDataFromEraDir(cfg, eraDir)
    db = EraDB.new(cfg, eraDir, genesisValidatorsRoot)

  ok(
    BeaconProofBuilder(
      db: db,
      cfg: cfg,
      clock: clock,
      historicalRoots: roots.asSeq(),
      historicalSummaries: summaries.asSeq(),
    )
  )

proc gloasProof(
    b: BeaconProofBuilder, slot: Slot, blockHash: Eth2Digest
): Result[Proof, string] =
  ## Build the proof for the execution block with `blockHash`, whose payload was
  ## committed to at `slot`. It is built from the first beacon block after
  ## `slot`, as that is the block that confirms the payload.
  # Nothing bounds the number of consecutive empty slots, but a gap of a full
  # era means the chain is not producing blocks at all, so rather than scanning
  # on indefinitely, give up there.
  for confirmingSlot in (slot + 1) .. (slot + SLOTS_PER_HISTORICAL_ROOT):
    var bytes: seq[byte]
    ?b.db.getBlockSSZ(b.historicalRoots, b.historicalSummaries, confirmingSlot, bytes)

    if bytes.len() == 0: # Empty slot
      continue

    let blck =
      try:
        readSszForkedSignedBeaconBlock(b.cfg, bytes)
      except SerializationError as exc:
        return err(
          "Cannot deserialize beacon block at slot " & $confirmingSlot & ": " & exc.msg
        )

    # The confirming block can be in the era after the one committing the payload
    ?b.ensureStateLoaded(confirmingSlot.uint64 div SLOTS_PER_HISTORICAL_ROOT)

    withBlck(blck):
      when consensusFork >= ConsensusFork.Gloas:
        let bid = forkyBlck.message.body.signed_execution_payload_bid.message
        if bid.parent_block_hash != blockHash:
          # The payload was never revealed, so it never became canonical
          return err(
            "Beacon block at slot " & $confirmingSlot &
              " does not confirm execution block " & $blockHash
          )

        let proof = ?block_proof_historical_summaries.buildProof(
          b.cachedState.block_roots.data, forkyBlck.message
        )

        return ok(Proof.init(proof))
      else:
        return err("Beacon block at slot " & $confirmingSlot & " is pre-Gloas")

  err(
    "No beacon block found after slot " & $slot &
      ", the era files may not reach far enough yet"
  )

proc buildProof*(
    b: BeaconProofBuilder, timestamp: uint64, blockHash: Eth2Digest
): Result[Proof, string] =
  ## Build a post-merge block proof for the EL block with the given timestamp
  ## and block hash.
  ## Returns a Proof with the proof type set and SSZ-encoded proof data.
  let (afterGenesis, tsSlot) = b.clock.toSlot(times.fromUnix(timestamp.int64))

  # On PoS only networks (e.g. hoodi), GENESIS_DELAY > 0 means the EL
  # genesis block's timestamp predates the CL genesis time. The genesis beacon
  # block at slot 0 holds the genesis EL payload, so we use slot 0.
  let slot =
    if afterGenesis:
      tsSlot
    else:
      Slot(0)

  let beaconEra = slot.uint64 div SLOTS_PER_HISTORICAL_ROOT
  ?b.ensureStateLoaded(beaconEra)

  let epoch = slot.epoch()

  template summariesProof(T: type): Proof =
    let
      blck = b.db.getBlock(
        b.historicalRoots, b.historicalSummaries, slot, Opt.none(Eth2Digest), T
      ).valueOr:
        return err("No beacon block found at slot " & $slot)
      proof = block_proof_historical_summaries.buildProof(
        b.cachedState.block_roots.data, blck.message
      ).valueOr:
        return err(error)

    Proof.init(proof)

  case b.cfg.consensusForkAtEpoch(epoch)
  of ConsensusFork.Phase0, ConsensusFork.Altair:
    err(
      "Slot " & $slot & " in epoch " & $epoch & " is pre-Bellatrix, no execution payload"
    )
  of ConsensusFork.Bellatrix:
    let
      blck = b.db.getBlock(
        b.historicalRoots,
        b.historicalSummaries,
        slot,
        Opt.none(Eth2Digest),
        bellatrix.TrustedSignedBeaconBlock,
      ).valueOr:
        return err("No beacon block found at slot " & $slot)

      batch = HistoricalBatch(
        block_roots: b.cachedState.block_roots.data,
        state_roots: b.cachedState.state_roots.data,
      )
      proof = ?block_proof_historical_roots.buildProof(batch, blck.message)

    ok(Proof.init(proof))
  of ConsensusFork.Capella:
    ok(summariesProof(capella.TrustedSignedBeaconBlock))
  of ConsensusFork.Deneb:
    ok(summariesProof(deneb.TrustedSignedBeaconBlock))
  of ConsensusFork.Electra:
    ok(summariesProof(electra.TrustedSignedBeaconBlock))
  of ConsensusFork.Fulu:
    ok(summariesProof(fulu.TrustedSignedBeaconBlock))
  of ConsensusFork.Gloas, ConsensusFork.Heze, ConsensusFork.Izar:
    b.gloasProof(slot, blockHash)
