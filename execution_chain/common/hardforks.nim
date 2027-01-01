# Nimbus
# Copyright (c) 2022-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  std/strutils,
  eth/common/[base, headers],
  stew/endians2,
  stew/shims/macros,
  json_serialization,
  ../utils/utils,
  ./evmforks

export base

type
  HardFork* = enum
    Frontier
    Homestead
    DAOFork
    Tangerine       # a.k.a. EIP150
    Spurious        # a.k.a. EIP158
    Byzantium
    Constantinople
    Petersburg      # a.k.a. ConstantinopleFix
    Istanbul
    MuirGlacier
    Berlin
    London
    ArrowGlacier
    GrayGlacier
    MergeFork       # a.k.a. Paris
    Shanghai
    Cancun
    Prague
    Osaka
    Bpo1
    Bpo2
    # TODO: rework BPO handling. A BPO's position here also fixes its EVM rules
    # (`ToEVMFork`), so each BPO must sit directly after the named fork it
    # extends: Bpo3 = Amsterdam, Bpo4 = Bogota, Bpo5 = Bogota2. These slots only
    # serve the EEST `<Fork>BPOIncrease/Decrease` scenarios. Derive the EVM fork
    # from the latest active named fork and use BPOs for the blob schedule only.
    Amsterdam
    Bpo3
    Bogota          # EIP-8483 on top of Amsterdam, EEST still calls it Heze
    Bpo4
    # Note: Bogota2 is a placeholder name for the frame transactions and the
    # rest of Hegota, until that fork gets its own name.
    Bogota2
    Bpo5

const lastPurelyBlockNumberBasedFork* = GrayGlacier
# MergeFork is special because of TTD.
const firstTimeBasedFork* = Shanghai


type
  MergeForkTransitionThreshold* = object
    number*: Opt[BlockNumber]
      ## Block at which the PoS transition happened, when it is known without
      ## having to evaluate the TTD.
    ttd*: Opt[DifficultyInt]

  ForkTransitionTable* = object
    blockNumberThresholds*: array[Frontier..GrayGlacier, Opt[BlockNumber]]
    mergeForkTransitionThreshold*: MergeForkTransitionThreshold
    mergeNetsplitBlock*: Opt[BlockNumber]
      ## The post-merge netsplit safety block, used solely for the ForkId calculation
    timeThresholds*: array[Shanghai..HardFork.high, Opt[EthTime]]

  # Starting with Shanghai, forking is based on timestamp
  # rather than block number.
  #
  # I'm not sure what to call this type, but we used to pass
  # just the block number into various places that need to
  # determine which fork we're on, and now we need to pass
  # around both block number and also time. And the config
  # info for each individual fork will be either a block
  # number or a time.
  #
  # Note that time and TD are optional. TD being optional
  # is because it's perfectly fine, if mergeForkBlock is
  # set, to not bother with TTD anymore. But I'm not sure
  # it makes sense to allow time to be optional. See the
  # comment below on forkDeterminationInfo.
  ForkDeterminationInfo* = object
    number*: BlockNumber
    time*: Opt[EthTime]
    td*: Opt[DifficultyInt]

func forkDeterminationInfo*(n: BlockNumber, t: EthTime): ForkDeterminationInfo =
  ForkDeterminationInfo(
    number: n, time: Opt.some(t), td: Opt.none(DifficultyInt))

func forkDeterminationInfo*(header: Header): ForkDeterminationInfo =
  # FIXME-Adam-mightAlsoNeedTTD?
  forkDeterminationInfo(header.number, header.timestamp)

func adjustForNextBlock*(n: BlockNumber): BlockNumber =
  n + 1

func adjustForNextBlock*(t: EthTime): EthTime =
  # FIXME-Adam: what's the right thing to do here?
  # How do we calculate "the timestamp for the block
  # after this one"?
  #
  # If this makes no sense, what should the callers
  # do instead?
  t + 12

func adjustForNextBlock*(f: ForkDeterminationInfo): ForkDeterminationInfo =
  ForkDeterminationInfo(
    number: adjustForNextBlock(f.number),
    time: f.time.map(adjustForNextBlock),
    td: f.td
  )

# This function is awkward because there are various different ways now of
# doing a hard-fork transition (block number, ttd, time, block number *or*
# time). We used to have a simple array called forkToBlock that mapped each
# HardFork to a BlockNumber; now we have this ForkTransitionTable, which
# contains a couple of arrays and also special cases for MergeBlock and
# Shanghai.
func isGTETransitionThreshold*(map: ForkTransitionTable, forkDeterminer: ForkDeterminationInfo, fork: HardFork): bool =
  if fork <= lastPurelyBlockNumberBasedFork:
    map.blockNumberThresholds[fork].isSome and forkDeterminer.number >= map.blockNumberThresholds[fork].get
  elif fork == MergeFork:
    # MergeFork is a special case that can use either block number or ttd;
    # block number > ttd takes precedence.
    let t = map.mergeForkTransitionThreshold
    if t.number.isSome:
      forkDeterminer.number >= t.number.get
    elif t.ttd.isSome and forkDeterminer.td.isSome:
      forkDeterminer.td.get >= t.ttd.get
    else:
      false
  elif fork <= HardFork.high:
    map.timeThresholds[fork].isSome and forkDeterminer.time.isSome and forkDeterminer.time.get >= map.timeThresholds[fork].get
  else:
    raise newException(Defect, "Why is this hard fork not in one of the above categories?")

type
  BlobSchedule* = object
    target*: uint64
    max*   : uint64
    baseFeeUpdateFraction*: uint64

  ChainConfig* = ref object
    chainId*            : ChainId
    homesteadBlock*     : Opt[BlockNumber]
    daoForkBlock*       : Opt[BlockNumber]
    daoForkSupport*     : bool
    eip150Block*        : Opt[BlockNumber]
    eip150Hash*         : Hash32
    eip155Block*        : Opt[BlockNumber]
    eip158Block*        : Opt[BlockNumber]
    byzantiumBlock*     : Opt[BlockNumber]
    constantinopleBlock*: Opt[BlockNumber]
    petersburgBlock*    : Opt[BlockNumber]
    istanbulBlock*      : Opt[BlockNumber]
    muirGlacierBlock*   : Opt[BlockNumber]
    berlinBlock*        : Opt[BlockNumber]
    londonBlock*        : Opt[BlockNumber]
    arrowGlacierBlock*  : Opt[BlockNumber]
    grayGlacierBlock*   : Opt[BlockNumber]

    # posBlock does not participate in ForkId
    # calculation, and in config file
    # specially crafted for network depends
    # solely on TTD  for transition to PoS
    # e.g. MainNet, but now has pass the transition
    posBlock*
      {.dontSerialize.} : Opt[BlockNumber]

    mergeNetsplitBlock* : Opt[BlockNumber]

    shanghaiTime*       : Opt[EthTime]
    cancunTime*         : Opt[EthTime]
    pragueTime*         : Opt[EthTime]
    osakaTime*          : Opt[EthTime]
    bpo1Time*           : Opt[EthTime]
    bpo2Time*           : Opt[EthTime]
    amsterdamTime*      : Opt[EthTime]
    bpo3Time*           : Opt[EthTime]
    bogotaTime*         : Opt[EthTime]
    bpo4Time*           : Opt[EthTime]
    bogota2Time*        : Opt[EthTime]
    bpo5Time*           : Opt[EthTime]

    terminalTotalDifficulty*: Opt[UInt256]
    depositContractAddress*: Opt[Address]
    blobSchedule*       : array[Cancun..HardFork.high, Opt[BlobSchedule]]

  # These are used for checking that the values of the fields
  # are in a valid order.
  BlockNumberBasedForkOptional* = object
    name*: string
    number*: Opt[BlockNumber]
  TimeBasedForkOptional* = object
    name*: string
    time*: Opt[EthTime]

func collectFields(suffix: string): seq[string] {.compileTime.} =
  var names: seq[string]
  for field in recordFields(ChainConfig):
    let name = field.name.identName
    if name.endsWith(suffix):
      names.add name
  names

const
  # this table is used for generate
  # code at compile time to check
  # the order of blok number in ChainConfig
  forkBlockField* = collectFields("Block")
  forkTimeField* = collectFields("Time")


func mergeForkTransitionThreshold*(conf: ChainConfig): MergeForkTransitionThreshold =
  MergeForkTransitionThreshold(
    # `posBlock` only overrides `mergeNetsplitBlock` when both are set, so
    # MainNet (no `mergeNetsplitBlock`) keeps resolving the merge via the TTD.
    number:
      if conf.posBlock.isSome and conf.mergeNetsplitBlock.isSome: conf.posBlock
      else: conf.mergeNetsplitBlock,
    ttd: conf.terminalTotalDifficulty,
  )

func toForkTransitionTable*(conf: ChainConfig): ForkTransitionTable =
  # We used to auto-generate this code from a list of
  # field names, but it doesn't seem worthwhile anymore
  # (now that there's irregularity due to block-based vs
  # timestamp-based forking).
  result.blockNumberThresholds[Frontier      ] = Opt.some(0.BlockNumber)
  result.blockNumberThresholds[Homestead     ] = conf.homesteadBlock
  result.blockNumberThresholds[DAOFork       ] = conf.daoForkBlock
  result.blockNumberThresholds[Tangerine     ] = conf.eip150Block
  result.blockNumberThresholds[Spurious      ] = conf.eip158Block
  result.blockNumberThresholds[Byzantium     ] = conf.byzantiumBlock
  result.blockNumberThresholds[Constantinople] = conf.constantinopleBlock
  result.blockNumberThresholds[Petersburg    ] = conf.petersburgBlock
  result.blockNumberThresholds[Istanbul      ] = conf.istanbulBlock
  result.blockNumberThresholds[MuirGlacier   ] = conf.muirGlacierBlock
  result.blockNumberThresholds[Berlin        ] = conf.berlinBlock
  result.blockNumberThresholds[London        ] = conf.londonBlock
  result.blockNumberThresholds[ArrowGlacier  ] = conf.arrowGlacierBlock
  result.blockNumberThresholds[GrayGlacier   ] = conf.grayGlacierBlock
  result.mergeForkTransitionThreshold          = conf.mergeForkTransitionThreshold
  result.mergeNetsplitBlock                    = conf.mergeNetsplitBlock
  result.timeThresholds[Shanghai] = conf.shanghaiTime
  result.timeThresholds[Cancun] = conf.cancunTime
  result.timeThresholds[Prague] = conf.pragueTime
  result.timeThresholds[Osaka] = conf.osakaTime
  result.timeThresholds[Bpo1] = conf.bpo1Time
  result.timeThresholds[Bpo2] = conf.bpo2Time
  result.timeThresholds[Amsterdam] = conf.amsterdamTime
  result.timeThresholds[Bpo3] = conf.bpo3Time
  result.timeThresholds[Bpo4] = conf.bpo4Time
  result.timeThresholds[Bogota] = conf.bogotaTime
  result.timeThresholds[Bogota2] = conf.bogota2Time
  result.timeThresholds[Bpo5] = conf.bpo5Time

func populateFromForkTransitionTable*(conf: ChainConfig, t: ForkTransitionTable) =
  conf.homesteadBlock      = t.blockNumberThresholds[HardFork.Homestead]
  conf.daoForkBlock        = t.blockNumberThresholds[HardFork.DAOFork]
  conf.eip150Block         = t.blockNumberThresholds[HardFork.Tangerine]
  conf.eip155Block         = t.blockNumberThresholds[HardFork.Spurious]
  conf.eip158Block         = t.blockNumberThresholds[HardFork.Spurious]
  conf.byzantiumBlock      = t.blockNumberThresholds[HardFork.Byzantium]
  conf.constantinopleBlock = t.blockNumberThresholds[HardFork.Constantinople]
  conf.petersburgBlock     = t.blockNumberThresholds[HardFork.Petersburg]
  conf.istanbulBlock       = t.blockNumberThresholds[HardFork.Istanbul]
  conf.muirGlacierBlock    = t.blockNumberThresholds[HardFork.MuirGlacier]
  conf.berlinBlock         = t.blockNumberThresholds[HardFork.Berlin]
  conf.londonBlock         = t.blockNumberThresholds[HardFork.London]
  conf.arrowGlacierBlock   = t.blockNumberThresholds[HardFork.ArrowGlacier]
  conf.grayGlacierBlock    = t.blockNumberThresholds[HardFork.GrayGlacier]

  conf.mergeNetsplitBlock      = t.mergeNetsplitBlock
  conf.terminalTotalDifficulty = t.mergeForkTransitionThreshold.ttd

  conf.shanghaiTime        = t.timeThresholds[HardFork.Shanghai]
  conf.cancunTime          = t.timeThresholds[HardFork.Cancun]
  conf.pragueTime          = t.timeThresholds[HardFork.Prague]
  conf.osakaTime           = t.timeThresholds[HardFork.Osaka]
  conf.bpo1Time            = t.timeThresholds[HardFork.Bpo1]
  conf.bpo2Time            = t.timeThresholds[HardFork.Bpo2]
  conf.amsterdamTime       = t.timeThresholds[HardFork.Amsterdam]
  conf.bpo3Time            = t.timeThresholds[HardFork.Bpo3]
  conf.bpo4Time            = t.timeThresholds[HardFork.Bpo4]
  conf.bogotaTime          = t.timeThresholds[HardFork.Bogota]
  conf.bogota2Time         = t.timeThresholds[HardFork.Bogota2]
  conf.bpo5Time            = t.timeThresholds[HardFork.Bpo5]

# ------------------------------------------------------------------------------
# Map HardFork to EVM Fork
# ------------------------------------------------------------------------------

const
  ToEVMFork*: array[HardFork, EVMFork] = [
    FkFrontier,       # Frontier
    FkHomestead,      # Homestead
    FkHomestead,      # DAOFork
    FkTangerine,      # Tangerine
    FkSpurious,       # Spurious
    FkByzantium,      # Byzantium
    FkConstantinople, # Constantinople
    FkPetersburg,     # Petersburg
    FkIstanbul,       # Istanbul
    FkIstanbul,       # MuirGlacier
    FkBerlin,         # Berlin
    FkLondon,         # London
    FkLondon,         # ArrowGlacier
    FkLondon,         # GrayGlacier
    FkParis,          # MergeFork
    FkShanghai,       # Shanghai
    FkCancun,         # Cancun
    FkPrague,         # Prague
    FkOsaka,          # Osaka
    FkOsaka,          # Bpo1
    FkOsaka,          # Bpo2
    FkAmsterdam,      # Amsterdam
    FkAmsterdam,      # Bpo3
    FkBogota,         # Bogota
    FkBogota,         # Bpo4
    FkBogota2,        # Bogota2
    FkBogota2,        # Bpo5
  ]

# ------------------------------------------------------------------------------
# Fork ID helpers
# ------------------------------------------------------------------------------
type
  ForkIdCalculator* = object
    byBlock: seq[uint64]
    byTime: seq[uint64]
    genesisCRC: uint32
    forkHistory: seq[ForkId]

func calculateForkId*(calc: ForkIdCalculator, head, time: uint64): ForkId =
  ## Create a fork ID for a specific block height and timestamp
  var crc = calc.genesisCRC
  for fork in calc.byBlock:
    if fork <= head:
      # Fork already passed, checksum the previous crc and the fork number
      crc = crc32(crc, fork.toBytesBE)
      continue
    return ForkId(hash: crc.to(Bytes4), next: fork)

  for fork in calc.byTime:
    if fork <= time:
      # Fork already passed, checksum the previous crc and fork timestamp
      crc = crc32(crc, fork.toBytesBE)
      continue
    return ForkId(hash: crc.to(Bytes4), next: fork)

  ForkId(hash: crc.to(Bytes4), next: 0'u64)

func compatible*(calc: ForkIdCalculator, forkId: ForkId, number: uint64, time: uint64): bool =
  ## Check forkId compatibility at a specific head position according to EIP-2124 / EIP-6122.
  ## The number and time represent the local chain state at which compatibility needs to be checked
  ## In regular use this should be the current header block number and timestamp, but for testing
  ## arbitrary points in history can be used.

  # Calculate our current local fork ID at the given head position (= block and/or time)
  let localId = calc.calculateForkId(number, time)

  # Calculate position of local fork ID in history
  var localForkPos = -1
  for i, historicalId in calc.forkHistory:
    if localId.hash == historicalId.hash:
      localForkPos = i
      break

  # Based on position of local fork ID, determine if the head is block or time based.
  # Without any time based forks, the head past the last block fork stays block based.
  let head =
    if localForkPos >= calc.byBlock.len() and calc.byTime.len() > 0:
      time
    else:
      number

  # 1: local and remote FORK_HASH matches
  if forkId.hash == localId.hash:
    if forkId.next != 0: # announced fork
      if head >= forkId.next:
        # 1a - next fork already passed locally
        return false
      else:
        # 1b - next fork not yet passed locally
        return true

    else:
      # 1b - no next fork announced
      return true

  # 2 + 3: FORK_HASH is subset or superset of local past forks
  for i, historicalId in calc.forkHistory:
    if forkId.hash == historicalId.hash:
      # Need to know if remote (=forkId) is ahead or behind localId
      if i > localForkPos:
        # 3: Remote is at a future fork we also know about
        # (local is syncing)
        return true
        # TODO: Should we still check its next fork?
      if forkId.next == historicalId.next:
        # 2: Remote is at a past fork we also know about and its next fork matches the one for that past fork
        # (remote is syncing)
        return true
      else:
        # 4: Remote is at a past fork we also know about but its next fork doesn't match
        return false

  # 4: incompatible
  false

func init*(
    _: type ForkIdCalculator,
    map: ForkTransitionTable,
    genesisCRC: uint32,
    genesisTime: uint64,
): ForkIdCalculator =
  ## Build ForkIdCalculator from the chain's fork configuration

  # Extract the fork rule block number aggregate it
  var forksByBlock: seq[uint64]
  for fork, val in map.blockNumberThresholds:
    if val.isNone:
      continue
    let val64 = val.get
    if forksByBlock.len == 0:
      forksByBlock.add val64
    elif forksByBlock[^1] != val64:
      # Deduplicate fork identifiers applying multiple forks
      forksByBlock.add val64

  # Note that this must be the `mergeNetsplitBlock` and not the PoS transition
  # block. These might be the same (PoS-from-genesis networks) or there might be
  # no `mergeNetsplitBlock` (e.g. mainnet).
  if map.mergeNetsplitBlock.isSome:
    let val64 = map.mergeNetsplitBlock.get
    if forksByBlock.len == 0:
      forksByBlock.add val64
    elif forksByBlock[^1] != val64:
      # Deduplicate fork identifiers applying multiple forks
      forksByBlock.add val64

  # Skip any forks in block 0, that's the genesis ruleset
  if forksByBlock.len > 0 and forksByBlock[0] == 0:
    forksByBlock.delete(0)

  # Extract the fork rule timestamp number aggregate it
  var forksByTime: seq[uint64]
  for fork, val in map.timeThresholds:
    if val.isNone:
      continue
    let val64 = val.get.uint64
    if forksByTime.len == 0:
      forksByTime.add val64
    elif forksByTime[^1] != val64:
      forksByTime.add val64

  # Skip any forks before genesis.
  while forksByTime.len > 0 and forksByTime[0] <= genesisTime:
    forksByTime.delete(0)

  # Calculate the fork ids for the full fork history
  var forkHistory = newSeqOfCap[ForkId](forksByBlock.len + forksByTime.len + 1)
  var crc = genesisCRC

  # Each entry is (crc before fork, fork number)
  for fork in forksByBlock:
    forkHistory.add(ForkId(hash: crc.to(Bytes4), next: fork))
    crc = crc32(crc, fork.toBytesBE)

  for fork in forksByTime:
    forkHistory.add(ForkId(hash: crc.to(Bytes4), next: fork))
    crc = crc32(crc, fork.toBytesBE)

  # Add last fork ID (after all forks, next=0)
  forkHistory.add(ForkId(hash: crc.to(Bytes4), next: 0'u64))

  ForkIdCalculator(
    genesisCRC: genesisCRC,
    byBlock: system.move(forksByBlock),
    byTime: system.move(forksByTime),
    forkHistory: system.move(forkHistory),
  )

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
