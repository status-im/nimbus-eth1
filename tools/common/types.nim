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

type
  TestFork* = enum
    Frontier
    Homestead
    TangerineWhistle
    SpuriousDragon
    Byzantium
    Constantinople
    ConstantinopleFix
    Istanbul
    Berlin
    London
    ArrowGlacier
    GrayGlacier
    Paris
    Shanghai
    ParisToShanghaiAtTime15k
    Cancun
    ShanghaiToCancunAtTime15k
    Prague
    CancunToPragueAtTime15k
    Osaka
    PragueToOsakaAtTime15k
    BPO1
    OsakaToBPO1AtTime15k
    BPO2
    BPO1ToBPO2AtTime15k
    Amsterdam
    BPO2ToAmsterdamAtTime15k
    Bogota
    AmsterdamToBogotaAtTime15k
    # Note: the Heze names map to Bogota until a new EEST fixtures release
    # uses the Bogota names. The HezeBPO* names below are the same.
    Heze
    AmsterdamToHezeAtTime15k
    # Note: Bogota2 is a placeholder name, see `HardFork.Bogota2`.
    Bogota2
    BogotaToBogota2AtTime15k
    BPO3
    AmsterdamBPOIncrease
    AmsterdamBPODecrease
    AmsterdamToBPOIncreaseAtTime15k
    AmsterdamToBPODecreaseAtTime15k
    BPO4
    BPO3ToBPO4AtTime15k
    HezeBPOIncrease
    HezeBPODecrease
    HezeToBPOIncreaseAtTime15k
    HezeToBPODecreaseAtTime15k
    BPO5
    BogotaBPOIncrease
    BogotaBPODecrease
    BogotaToBPOIncreaseAtTime15k
    BogotaToBPODecreaseAtTime15k
    
  LogLevel* = enum
    Silent
    Error
    Warn
    Info
    Debug
    Detail
