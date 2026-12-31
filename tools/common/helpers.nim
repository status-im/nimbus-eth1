# Nimbus
# Copyright (c) 2022-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.push raises: [].}

import
  results,
  ../../execution_chain/common/common,
  ./types

export
  types,
  results

const
  BlockNumberZero = 0.BlockNumber
  TimeZero = EthTime(0)

proc createForkTransitionTable(transitionFork: HardFork,
                               b: Opt[BlockNumber],
                               t: Opt[EthTime],
                               ttd: Opt[DifficultyInt],
                               excludes: openArray[HardFork] = []): ForkTransitionTable =

  proc blockNumberToUse(f: HardFork): Opt[BlockNumber] =
    if f < transitionFork:
      Opt.some(BlockNumberZero)
    elif f == transitionFork:
      b
    else:
      Opt.none(BlockNumber)

  proc timeToUse(f: HardFork): Opt[EthTime] =
    if f < transitionFork:
      Opt.some(TimeZero)
    elif f == transitionFork:
      t
    else:
      Opt.none(EthTime)

  for f in low(HardFork) .. lastPurelyBlockNumberBasedFork:
    result.blockNumberThresholds[f] = blockNumberToUse(f)

  result.mergeForkTransitionThreshold.number = blockNumberToUse(HardFork.MergeFork)
  result.mergeForkTransitionThreshold.ttd = ttd
  result.mergeNetsplitBlock = blockNumberToUse(HardFork.MergeFork)

  for f in firstTimeBasedFork .. high(HardFork):
    result.timeThresholds[f] = timeToUse(f)

  for x in excludes:
    result.timeThresholds[x] = Opt.none(EthTime)

proc assignNumber(c: ChainConfig, transitionFork: HardFork, n: BlockNumber) =
  let table = createForkTransitionTable(transitionFork,
    Opt.some(n), Opt.none(EthTime), Opt.none(DifficultyInt))
  c.populateFromForkTransitionTable(table)

proc assignTime(c: ChainConfig, transitionFork: HardFork, t: EthTime, excludes: openArray[HardFork] = []) =
  let table = createForkTransitionTable(transitionFork,
    Opt.none(BlockNumber), Opt.some(t), Opt.none(DifficultyInt), excludes)

  c.populateFromForkTransitionTable(table)
  c.terminalTotalDifficulty = Opt.some(0.u256)

func getChainConfig*(network: string): Result[ChainConfig, string] =
  const DEPOSIT_CONTRACT_ADDRESS = address"0x00000000219ab540356cbb839cbe05303d7705fa"

  let c = ChainConfig()
  c.daoForkSupport = false
  c.chainId = 1.u256
  c.terminalTotalDifficulty = Opt.none(UInt256)
  c.blobSchedule = defaultBlobSchedule()
  c.depositContractAddress = Opt.some(DEPOSIT_CONTRACT_ADDRESS)

  case network
  of $TestFork.Frontier:
    c.assignNumber(HardFork.Frontier, BlockNumberZero)
  of $TestFork.Homestead:
    c.assignNumber(HardFork.Homestead, BlockNumberZero)
  of $TestFork.TangerineWhistle:
    c.assignNumber(HardFork.Tangerine, BlockNumberZero)
  of $TestFork.SpuriousDragon:
    c.assignNumber(HardFork.Spurious, BlockNumberZero)
  of $TestFork.Byzantium:
    c.assignNumber(HardFork.Byzantium, BlockNumberZero)
  of $TestFork.Constantinople:
    c.assignNumber(HardFork.Constantinople, BlockNumberZero)
  of $TestFork.ConstantinopleFix:
    c.assignNumber(HardFork.Petersburg, BlockNumberZero)
  of $TestFork.Istanbul:
    c.assignNumber(HardFork.Istanbul, BlockNumberZero)
  of $TestFork.Berlin:
    c.assignNumber(HardFork.Berlin, BlockNumberZero)
  of $TestFork.London:
    c.assignNumber(HardFork.London, BlockNumberZero)
  of $TestFork.ArrowGlacier:
    c.assignNumber(HardFork.ArrowGlacier, BlockNumberZero)
  of $TestFork.GrayGlacier:
    c.assignNumber(HardFork.GrayGlacier, BlockNumberZero)
  of $TestFork.Paris:
    c.assignNumber(HardFork.MergeFork, BlockNumberZero)
    c.terminalTotalDifficulty = Opt.some(0.u256)
  of $TestFork.Shanghai:
    c.assignTime(HardFork.Shanghai, TimeZero)
  of $TestFork.ParisToShanghaiAtTime15k:
    c.assignTime(HardFork.Shanghai, EthTime(15000))
  of $TestFork.Cancun:
    c.assignTime(HardFork.Cancun, TimeZero)
  of $TestFork.ShanghaiToCancunAtTime15k:
    c.assignTime(HardFork.Cancun, EthTime(15000))
  of $TestFork.Prague:
    c.assignTime(HardFork.Prague, TimeZero)
  of $TestFork.CancunToPragueAtTime15k:
    c.assignTime(HardFork.Prague, EthTime(15000))
  of $TestFork.Osaka:
    c.assignTime(HardFork.Osaka, TimeZero)
  of $TestFork.PragueToOsakaAtTime15k:
    c.assignTime(HardFork.Osaka, EthTime(15000))
  of $TestFork.BPO1:
    c.assignTime(HardFork.Bpo1, TimeZero)
  of $TestFork.OsakaToBPO1AtTime15k:
    c.assignTime(HardFork.Bpo1, EthTime(15000))
  of $TestFork.BPO2:
    c.assignTime(HardFork.Bpo2, TimeZero)
  of $TestFork.BPO1ToBPO2AtTime15k:
    c.assignTime(HardFork.Bpo2, EthTime(15000))
  of $TestFork.Amsterdam:
    c.assignTime(HardFork.Amsterdam, TimeZero)
  of $TestFork.BPO2ToAmsterdamAtTime15k:
    c.assignTime(HardFork.Amsterdam, EthTime(15000))
  of $TestFork.Heze:
    c.assignTime(HardFork.Heze, TimeZero)
  of $TestFork.AmsterdamToHezeAtTime15k:
    let excludes = [HardFork.Bpo3]
    c.assignTime(HardFork.Heze, EthTime(15000), excludes)
  of $TestFork.Bogota:
    c.assignTime(HardFork.Bogota, TimeZero)
  of $AmsterdamToBogotaAtTime15k:
    # Bogota includes Heze, so both activate at the transition.
    let excludes = [HardFork.Bpo3, HardFork.Bpo4, HardFork.Bpo5]
    c.assignTime(HardFork.Bogota, EthTime(15000), excludes)
    c.hezeTime = Opt.some(EthTime(15000))
  of $TestFork.BPO3:
    c.assignTime(HardFork.Bpo3, TimeZero)
  of $TestFork.AmsterdamBPOIncrease:
    c.assignTime(HardFork.Bpo3, TimeZero)
  of $TestFork.AmsterdamBPODecrease:
    c.assignTime(HardFork.Bpo3, TimeZero)
  of $TestFork.AmsterdamToBPOIncreaseAtTime15k:
    c.assignTime(HardFork.Bpo3, EthTime(15000))
  of $TestFork.AmsterdamToBPODecreaseAtTime15k:
    c.assignTime(HardFork.Bpo3, EthTime(15000))
  of $TestFork.BPO4:
    c.assignTime(HardFork.Bpo4, TimeZero)
  of $TestFork.BPO3ToBPO4AtTime15k:
    c.assignTime(HardFork.Bpo4, EthTime(15000))
  of $TestFork.HezeBPOIncrease:
    c.assignTime(HardFork.Bpo4, TimeZero)
  of $TestFork.HezeBPODecrease:
    c.assignTime(HardFork.Bpo4, TimeZero)
  of $TestFork.HezeToBPOIncreaseAtTime15k:
    c.assignTime(HardFork.Bpo4, EthTime(15000))
  of $TestFork.HezeToBPODecreaseAtTime15k:
    c.assignTime(HardFork.Bpo4, EthTime(15000))
  of $TestFork.BPO5:
    c.assignTime(HardFork.Bpo5, TimeZero)
  of $TestFork.BogotaBPOIncrease:
    c.assignTime(HardFork.Bpo5, TimeZero)
  of $TestFork.BogotaBPODecrease:
    c.assignTime(HardFork.Bpo5, TimeZero)
  of $TestFork.BogotaToBPOIncreaseAtTime15k:
    c.assignTime(HardFork.Bpo5, EthTime(15000))
  of $TestFork.BogotaToBPODecreaseAtTime15k:
    c.assignTime(HardFork.Bpo5, EthTime(15000))
  else:
    return err("Unsupported network: " & network)

  ok(c)
