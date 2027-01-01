# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except according to those terms.

import
  std/sequtils,
  unittest2,
  ../execution_chain/common/evmforks,
  ../execution_chain/evm/code_bytes

func indicator(prefix: array[3, byte]): seq[byte] =
  # prefix || a 20-byte address
  @prefix & toSeq(0x11'u8 .. 0x24'u8)

suite "Delegation indicators (EIP-7702, EIP-7851)":
  let
    eip7702 = indicator([0xef'u8, 0x01, 0x00])
    eip7851 = indicator([0xef'u8, 0x01, 0x01])

  test "0xef0100 indicator is a delegation in every fork":
    check isDelegation(eip7702, FkPrague)
    check isDelegation(eip7702, FkBogota2)

  test "0xef0101 indicator is a delegation from Bogota2 only":
    check not isDelegation(eip7851, FkPrague)
    check isDelegation(eip7851, FkBogota2)

  test "code shorter than an indicator is not a delegation":
    for fork in [FkPrague, FkBogota2]:
      check not isDelegation(newSeq[byte](), fork)
      check not isDelegation(@[0xef'u8], fork)
      check not isDelegation(@[0xef'u8, 0x01], fork)
      check not isDelegation(@[0xef'u8, 0x01, 0x01], fork)

  test "third byte 0x01 alone does not make a delegation":
    # PUSH1 0x05 ADD ..., 23 bytes long
    var code = @[0x60'u8, 0x05, 0x01]
    code.setLen(23)
    check not isDelegation(code, FkBogota2)
    check not isDelegation(@[0x60'u8, 0x05, 0x01, 0x00], FkBogota2)

    var wrongPrefix = eip7851
    wrongPrefix[0] = 0xee
    check not isDelegation(wrongPrefix, FkBogota2)

  test "other 0xef01xx prefixes are not delegations":
    check not isDelegation(indicator([0xef'u8, 0x01, 0x02]), FkBogota2)

  test "contracts with third byte 0x01 keep their jump destinations":
    # PUSH1 0x05 ADD PUSH1 0x06 JUMP JUMPDEST STOP
    let code = @[0x60'u8, 0x05, 0x01, 0x60, 0x06, 0x56, 0x5b, 0x00]
    check storedJumpdests(code) == jumpdestBitmap(code)

  test "indicators store no jump destinations":
    check storedJumpdests(eip7702).len == 0
    check storedJumpdests(eip7851).len == 0
