# Nimbus
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except according to those terms.

import
  std/[importutils, sequtils, tables],
  minilru,
  stew/byteutils,
  unittest2,
  eth/common/[keys, transaction_utils],
  ../execution_chain/common,
  ../execution_chain/transaction,
  ../execution_chain/db/core_db/memory_only,
  ../execution_chain/evm/types,
  ../execution_chain/evm/state,
  ../execution_chain/evm/evm_errors,
  ../execution_chain/evm/stack,
  ../execution_chain/evm/memory,
  ../execution_chain/evm/code_stream,
  ../execution_chain/evm/internals,
  ../execution_chain/evm/computation,
  ../execution_chain/evm/interpreter_dispatch,
  ../execution_chain/constants,
  ../execution_chain/core/pow/header,
  ../execution_chain/core/executor/process_transaction,
  ../execution_chain/concurrency/shared_types,
  ../execution_chain/db/[code_cache, ledger],
  ../execution_chain/transaction/call_evm,
  ../execution_chain/utils/utils

from macro_assembler import initVMEnv, evmByteCode

template testPush(value: untyped, expected: untyped): untyped =
  privateAccess(EvmStack)
  var stack = EvmStack.init()
  defer: stack.dispose()
  check stack.push(value).isOk
  check(toSeq(stack.items()) == @[expected])

proc runStackTests() =
  suite "Stack tests":
    test "push only valid":
      testPush(0'u, 0.u256)
      testPush(UINT_256_MAX, UINT_256_MAX)
      # testPush("ves".toBytes, "ves".toBytes.bigEndianToInt)

    test "push does not allow stack to exceed 1024":
      var stack = EvmStack.init()
      defer: stack.dispose()
      for z in 0 ..< 1024:
        check stack.push(z.uint).isOk
      check(stack.len == 1024)
      check stack.push(1025).error.code == EvmErrorCode.StackFull

    test "dup does not allow stack to exceed 1024":
      var stack = EvmStack.init()
      defer: stack.dispose()
      check stack.push(1.u256).isOk
      for z in 0 ..< 1023:
        check stack.dup(1).isOk
      check(stack.len == 1024)
      check stack.dup(1).error.code == EvmErrorCode.StackFull

    test "pop returns latest stack item":
      var stack = EvmStack.init()
      defer: stack.dispose()
      for element in @[1'u, 2'u, 3'u]:
        check stack.push(element).isOk
      check(stack.popInt.get == 3.u256)

    test "pop requires stack item":
      var stack = EvmStack.init()
      defer: stack.dispose()
      check:
        stack.pop().isErr()
        stack.push(1'u).isOk()
        stack.pop().isOk()

    test "swap correct":
      privateAccess(EvmStack)
      var stack = EvmStack.init()
      defer: stack.dispose()
      for z in 0 ..< 5:
        check stack.push(z.uint).isOk
      check(toSeq(stack.items()) == @[0.u256, 1.u256, 2.u256, 3.u256, 4.u256])
      check stack.swap(3).isOk
      check(toSeq(stack.items()) == @[0.u256, 4.u256, 2.u256, 3.u256, 1.u256])
      check stack.swap(1).isOk
      check(toSeq(stack.items()) == @[0.u256, 4.u256, 2.u256, 1.u256, 3.u256])

    test "dup correct":
      privateAccess(EvmStack)
      var stack = EvmStack.init()
      defer: stack.dispose()
      for z in 0 ..< 5:
        check stack.push(z.uint).isOk
      check(toSeq(stack.items()) == @[0.u256, 1.u256, 2.u256, 3.u256, 4.u256])
      check stack.dup(1).isOk
      check(toSeq(stack.items()) == @[0.u256, 1.u256, 2.u256, 3.u256, 4.u256, 4.u256])
      check stack.dup(5).isOk
      check(toSeq(stack.items()) == @[0.u256, 1.u256, 2.u256, 3.u256, 4.u256, 4.u256, 1.u256])

    test "pop raises InsufficientStack appropriately":
      var stack = EvmStack.init()
      defer: stack.dispose()
      check stack.popInt().error.code == EvmErrorCode.StackInsufficient

    test "swap raises InsufficientStack appropriately":
      var stack = EvmStack.init()
      defer: stack.dispose()
      check stack.swap(0).error.code == EvmErrorCode.StackInsufficient

    test "dup raises InsufficientStack appropriately":
      var stack = EvmStack.init()
      defer: stack.dispose()
      check stack.dup(0).error.code == EvmErrorCode.StackInsufficient

    test "binary operations raises InsufficientStack appropriately":
      # https://github.com/status-im/nimbus/issues/31
      # ./tests/fixtures/VMTests/vmArithmeticTest/mulUnderFlow.json

      var stack = EvmStack.init()
      defer: stack.dispose()
      check stack.push(123).isOk
      check stack.binaryOp(`+`).error.code == EvmErrorCode.StackInsufficient

proc memory32: EvmMemory =
  result = EvmMemory.init(32)

proc memory128: EvmMemory =
  result = EvmMemory.init(123)

proc runMemoryTests() =
  suite "Memory tests":
    test "write":
      var mem = memory32()
      defer: mem.dispose()
      # Test that write creates 32byte string == value padded with zeros
      check mem.write(startPos = 0, value = @[1.byte, 0.byte, 1.byte, 0.byte]).isOk
      check(@(mem.bytes) == @[1.byte, 0.byte, 1.byte, 0.byte].concat(repeat(0.byte, 28)))

    test "write rejects values beyond memory size":
      var mem = memory128()
      defer: mem.dispose()
      check mem.write(startPos = 128, value = @[1.byte, 0.byte, 1.byte, 0.byte]).error.code == EvmErrorCode.MemoryFull
      check mem.write(startPos = 128, value = 1.byte).error.code == EvmErrorCode.MemoryFull

    test "extends appropriately extends memory":
      var mem = EvmMemory.init()
      defer: mem.dispose()
      # Test extends to 32 byte array: 0 < (start_position + size) <= 32
      mem.extend(startPos = 0, size = 10)
      check(@(mem.bytes) == repeat(0.byte, 32))
      # Test will extend past length if params require: 32 < (start_position + size) <= 64
      mem.extend(startPos = 28, size = 32)
      check(@(mem.bytes) == repeat(0.byte, 64))
      # Test won't extend past length unless params require: 32 < (start_position + size) <= 64
      mem.extend(startPos = 48, size = 10)
      check(@(mem.bytes) == repeat(0.byte, 64))

    test "read returns correct bytes":
      var mem = memory32()
      defer: mem.dispose()
      check mem.write(startPos = 5, value = @[1.byte, 0.byte, 1.byte, 0.byte]).isOk
      check(@(mem.read(startPos = 5, size = 4)) == @[1.byte, 0.byte, 1.byte, 0.byte])
      check(@(mem.read(startPos = 6, size = 4)) == @[0.byte, 1.byte, 0.byte, 0.byte])
      check(@(mem.read(startPos = 1, size = 3)) == @[0.byte, 0.byte, 0.byte])

proc runTransientStorageTests() =
  suite "Transient storage tests":
    const
      contractA = address"0x00000000000000000000000000000000000000aa"
      contractB = address"0x00000000000000000000000000000000000000bb"

    test "revert restores overwritten slots and removes new slots":
      var
        ts: TransientStorage
        hashA, hashB: uint64
      defer: ts.dispose()
      let root = ts.snapshot()
      ts.setStorage(contractA, hashA, 1.u256, 10.u256, root)

      let outer = ts.snapshot()
      ts.setStorage(contractA, hashA, 1.u256, 11.u256, outer)
      ts.setStorage(contractB, hashB, 1.u256, 30.u256, outer)

      let reverted = ts.snapshot()
      ts.setStorage(contractA, hashA, 1.u256, 12.u256, reverted)
      ts.setStorage(contractA, hashA, 1.u256, 13.u256, reverted)
      ts.setStorage(contractA, hashA, 2.u256, 20.u256, reverted)
      ts.revert(reverted)
      check:
        ts.getStorage(contractA, hashA, 1.u256) == 11.u256
        ts.getStorage(contractA, hashA, 2.u256) == 0.u256
        ts.getStorage(contractB, hashB, 1.u256) == 30.u256

      let committed = ts.snapshot()
      ts.setStorage(contractA, hashA, 1.u256, 14.u256, committed)
      ts.setStorage(contractA, hashA, 3.u256, 33.u256, committed)
      ts.setStorage(contractA, hashA, 1.u256, 15.u256, outer)
      ts.revert(outer)
      check:
        ts.getStorage(contractA, hashA, 1.u256) == 10.u256
        ts.getStorage(contractA, hashA, 3.u256) == 0.u256
        ts.getStorage(contractB, hashB, 1.u256) == 0.u256

    test "slots stay consistent across reverts and index growth":
      var
        ts: TransientStorage
        hashA: uint64
      defer: ts.dispose()
      let root = ts.snapshot()
      for i in 0 ..< 100:
        ts.setStorage(contractA, hashA, i.u256, (i + 1).u256, root)

      let reverted = ts.snapshot()
      for i in 50 ..< 300:
        ts.setStorage(contractA, hashA, i.u256, (1000 + i).u256, reverted)
      ts.revert(reverted)

      let committed = ts.snapshot()
      for i in 200 ..< 400:
        ts.setStorage(contractA, hashA, i.u256, (2000 + i).u256, committed)

      for i in 0 ..< 100:
        check ts.getStorage(contractA, hashA, i.u256) == (i + 1).u256
      for i in 100 ..< 200:
        check ts.getStorage(contractA, hashA, i.u256) == 0.u256
      for i in 200 ..< 400:
        check ts.getStorage(contractA, hashA, i.u256) == (2000 + i).u256

      ts.dispose()
      check ts.getStorage(contractA, hashA, 1.u256) == 0.u256

    test "unchanged writes and zero writes to missing slots are not recorded":
      var
        ts: TransientStorage
        hashA: uint64
      defer: ts.dispose()
      let root = ts.snapshot()
      ts.setStorage(contractA, hashA, 1.u256, 10.u256, root)
      let frame = ts.snapshot()
      ts.setStorage(contractA, hashA, 2.u256, 0.u256, root)
      check ts.snapshot() == frame

      ts.setStorage(contractA, hashA, 1.u256, 10.u256, frame)
      ts.setStorage(contractA, hashA, 3.u256, 0.u256, frame)
      check ts.snapshot() == frame

      ts.setStorage(contractA, hashA, 1.u256, 0.u256, frame)
      check:
        ts.snapshot() != frame
        ts.getStorage(contractA, hashA, 1.u256) == 0.u256

      ts.revert(frame)
      check:
        ts.snapshot() == frame
        ts.getStorage(contractA, hashA, 1.u256) == 10.u256
        ts.getStorage(contractA, hashA, 2.u256) == 0.u256
        ts.getStorage(contractA, hashA, 3.u256) == 0.u256

    test "every frame's address hash resolves the same slots":
      var
        ts: TransientStorage
        hashA, hashB: uint64
      defer: ts.dispose()
      let root = ts.snapshot()
      for i in 0 ..< 200:
        ts.setStorage(contractA, hashA, i.u256, (i + 1).u256, root)
        ts.setStorage(contractB, hashB, i.u256, (i + 1001).u256, root)

      var otherA, otherB: uint64
      for i in 0 ..< 200:
        check:
          ts.getStorage(contractA, otherA, i.u256) == (i + 1).u256
          ts.getStorage(contractB, otherB, i.u256) == (i + 1001).u256
      check:
        hashA != hashB
        otherA == hashA
        otherB == hashB
        otherA.isHashOf(contractA)
        not otherA.isHashOf(contractB)
        0'u64.isHashOf(contractB)

proc runCodeStreamTests() =
  suite "Codestream tests":
    test "accepts bytes":
      let codeStream = CodeStream.init("\x01")
      check(codeStream.len == 1)

    test "next returns the correct opcode":
      var codeStream = CodeStream.init("\x01\x02\x30")
      check(codeStream.next == Op.ADD)
      check(codeStream.next == Op.MUL)
      check(codeStream.next == Op.ADDRESS)

    test "peek returns next opcode without changing location":
      var codeStream = CodeStream.init("\x01\x02\x30")
      check(codeStream.pc == 0)
      check(codeStream.peek == Op.ADD)
      check(codeStream.pc == 0)
      check(codeStream.next == Op.ADD)
      check(codeStream.pc == 1)
      check(codeStream.peek == Op.MUL)
      check(codeStream.pc == 1)

    test "stop opcode is returned when end reached":
      var codeStream = CodeStream.init("\x01\x02")
      discard codeStream.next
      discard codeStream.next
      check(codeStream.next == Op.STOP)

    test "[] returns opcode":
      let codeStream = CodeStream.init("\x01\x02\x30")
      check(codeStream[0] == Op.ADD)
      check(codeStream[1] == Op.MUL)
      check(codeStream[2] == Op.ADDRESS)

    test "isValidJumpdest invalidates after PUSHXX":
      var codeStream = CodeStream.init("\x5b\x60\x5b\x5b")
      check(codeStream.isValidJumpdest(0))
      check(not codeStream.isValidJumpdest(1))
      check(not codeStream.isValidJumpdest(2))
      check(codeStream.isValidJumpdest(3))
      check(not codeStream.isValidJumpdest(4))

    test "isValidJumpdest 0":
      var codeStream = CodeStream.init(@[0x5b.byte, 0x5b.byte, 0x72.byte].concat(repeat(0x5b.byte, 32)).concat(@[0x5b.byte]))
      # valid: 0, 1 :: 22 - 35
      # invalid: 2 (PUSH19) :: 3-21 (PUSH19 data) :: 36+ (too long)
      check(codeStream.isValidJumpdest(0))
      check(codeStream.isValidJumpdest(1))
      check(not codeStream.isValidJumpdest(2))
      check(not codeStream.isValidJumpdest(3))
      check(not codeStream.isValidJumpdest(21))
      check(codeStream.isValidJumpdest(22))
      check(codeStream.isValidJumpdest(35))
      check(not codeStream.isValidJumpdest(36))

    test "isValidJumpdest 1":
      let test = @[0x5b.byte, 0x5b.byte, 0x7d.byte].concat(repeat(0x5b.byte, 32)).concat(@[0x5b.byte, 0x7e.byte]).concat(repeat(0x5b.byte, 35)).concat(@[0x5b.byte, 0x61.byte, 0x5b.byte, 0x5b.byte, 0x5b.byte])
      var codeStream = CodeStream.init(test)
      # valid: 0, 1 :: 33 - 35 :: 68 - 72 :: 76
      # invalid: 2 (PUSH30) :: 3 - 32 (data) :: 36 (PUSH31) :: 37 - 67 (data) :: 73 (PUSH2) :: 74, 75 (data) :: 77+ (too long)
      check(codeStream.isValidJumpdest(0))
      check(codeStream.isValidJumpdest(1))
      check(not codeStream.isValidJumpdest(2))
      check(not codeStream.isValidJumpdest(3))
      check(not codeStream.isValidJumpdest(32))
      check(codeStream.isValidJumpdest(33))
      check(codeStream.isValidJumpdest(35))
      check(not codeStream.isValidJumpdest(36))
      check(not codeStream.isValidJumpdest(37))
      check(not codeStream.isValidJumpdest(67))
      check(codeStream.isValidJumpdest(68))
      check(codeStream.isValidJumpdest(71))
      check(codeStream.isValidJumpdest(72))
      check(not codeStream.isValidJumpdest(73))
      check(not codeStream.isValidJumpdest(74))
      check(not codeStream.isValidJumpdest(75))
      check(codeStream.isValidJumpdest(76))
      check(not codeStream.isValidJumpdest(77))

    test "right number of bytes invalidates":
      var codeStream = CodeStream.init("\x5b\x5b\x60\x5b\x5b")
      check(codeStream.isValidJumpdest(0))
      check(codeStream.isValidJumpdest(1))
      check(not codeStream.isValidJumpdest(2))
      check(not codeStream.isValidJumpdest(3))
      check(codeStream.isValidJumpdest(4))
      check(not codeStream.isValidJumpdest(5))

    test "isValidJumpdest rejects non-JUMPDEST opcodes":
      var codeStream = CodeStream.init("\x00\x56\x5b\x57")
      check(not codeStream.isValidJumpdest(0))
      check(not codeStream.isValidJumpdest(1))
      check(codeStream.isValidJumpdest(2))
      check(not codeStream.isValidJumpdest(3))
      check(not codeStream.isValidJumpdest(-1))
      check(not codeStream.isValidJumpdest(int.high))

    test "isValidJumpdest does not depend on query order":
      var codeStream = CodeStream.init("\x61\x5b\x60\x5b")
      check(not codeStream.isValidJumpdest(1))
      check(codeStream.isValidJumpdest(3))
      codeStream = CodeStream.init("\x61\x5b\x60\x61\x5b\x5b\x5b")
      check(not codeStream.isValidJumpdest(1))
      check(not codeStream.isValidJumpdest(4))
      check(not codeStream.isValidJumpdest(5))
      check(codeStream.isValidJumpdest(6))

    test "precomputed jumpdest bitmap is used as is":
      let
        bytes = @[0x00'u8, 0x5b, 0x60, 0x5b]
        code = CodeBytes.init(bytes, jumpdestBitmap(bytes))
        forged = CodeBytes.init(bytes, @[0b0101'u8])
      check(not code.isValidJumpdest(0))
      check(code.isValidJumpdest(1))
      check(not code.isValidJumpdest(3))
      check(forged.isValidJumpdest(0))
      check(not forged.isValidJumpdest(1))
      check(forged.isValidJumpdest(2))
      check(not forged.isValidJumpdest(4))

    test "empty code has no jump destinations":
      let code = CodeBytes.init(newSeq[byte](), newSeq[byte]())
      check(jumpdestBitmap([]).len == 0)
      check(not code.isValidJumpdest(0))

    test "code bytes accessors":
      let code = CodeBytes.init(@[0x60'u8, 0x01, 0x5b, 0x00])
      check(code.len == 4)
      check(code == [0x60'u8, 0x01, 0x5b, 0x00])
      check(not (code == [0x60'u8, 0x01]))
      check(code.hasPrefix([0x60'u8, 0x01]))
      check(code.hasPrefix([]))
      check(not code.hasPrefix([0x60'u8, 0x02]))
      check(not code.hasPrefix([0x60'u8, 0x01, 0x5b, 0x00, 0x00]))
      check(slice[2](code, 1, 2) == [0x01'u8, 0x5b])

    test "readVmWord reads a full-length immediate":
      var codeStream = CodeStream.init(@[0x61'u8, 0x12, 0x34, 0x00])
      check(codeStream.next == Op.PUSH2)
      check(codeStream.readVmWord(2) == 0x1234.u256)
      check(codeStream.pc == 3)

      codeStream = CodeStream.init(@[0x68'u8] & repeat(0xaa'u8, 9))
      check(codeStream.next == Op.PUSH9)
      check(codeStream.readVmWord(9) == UInt256.fromHex("0xaaaaaaaaaaaaaaaaaa"))
      check(codeStream.pc == 10)

    test "readVmWord pads a truncated immediate with zeros on the right":
      # PUSH2 with one byte left: the missing byte reads as zero
      var codeStream = CodeStream.init(@[0x61'u8, 0x12])
      check(codeStream.next == Op.PUSH2)
      check(codeStream.readVmWord(2) == 0x1200.u256)
      check(codeStream.pc == 2)

      # PUSH8 with three bytes left
      codeStream = CodeStream.init(@[0x67'u8, 0x01, 0x02, 0x03])
      check(codeStream.next == Op.PUSH8)
      check(codeStream.readVmWord(8) == 0x0102030000000000'u64.u256)
      check(codeStream.pc == 4)

      # PUSH2 with no bytes left
      codeStream = CodeStream.init(@[0x61'u8])
      check(codeStream.next == Op.PUSH2)
      check(codeStream.readVmWord(2) == 0.u256)
      check(codeStream.pc == 1)

      # PUSH9 with five bytes left
      codeStream = CodeStream.init(@[0x68'u8, 0x11, 0x22, 0x33, 0x44, 0x55])
      check(codeStream.next == Op.PUSH9)
      check(codeStream.readVmWord(9) == UInt256.fromHex("0x112233445500000000"))
      check(codeStream.pc == 6)

      # PUSH32 with 31 bytes left
      codeStream = CodeStream.init(@[0x7f'u8] & repeat(0xaa'u8, 31))
      check(codeStream.next == Op.PUSH32)
      check(codeStream.readVmWord(32) == UInt256.fromHex(
        "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa00"))
      check(codeStream.pc == 32)

      # PUSH32 with no bytes left
      codeStream = CodeStream.init(@[0x7f'u8])
      check(codeStream.next == Op.PUSH32)
      check(codeStream.readVmWord(32) == 0.u256)
      check(codeStream.pc == 1)


proc initGasMeter(startGas: GasInt): GasMeter = result.init(startGas, 0)

proc gasMeters: seq[GasMeter] =
  @[initGasMeter(10), initGasMeter(100), initGasMeter(999)]

template runTest(body: untyped) =
  var res = gasMeters()
  for gasMeter {.inject.} in res.mitems:
    let StartGas {.inject.} = gasMeter.executionGasLeft
    body

proc runGasMeterTests() =
  suite "GasMeter tests":
    test "consume spends":
      runTest:
        check(gasMeter.executionGasLeft == StartGas)
        let consume = StartGas
        check gasMeter.consumeGas(consume, "0").isOk
        check(gasMeter.executionGasLeft - (StartGas - consume) == 0)

    test "consume errors":
      runTest:
        check(gasMeter.executionGasLeft == StartGas)
        check gasMeter.consumeGas(StartGas + 1, "").error.code == EvmErrorCode.OutOfGas

    test "return refund works correctly":
      runTest:
        check(gasMeter.executionGasLeft == StartGas)
        check(gasMeter.refundCounter == 0)
        check gasMeter.consumeGas(5, "").isOk
        check(gasMeter.executionGasLeft == StartGas - 5)
        gasMeter.returnGas(5)
        check(gasMeter.executionGasLeft == StartGas)
        gasMeter.refundGas(5)
        check(gasMeter.refundCounter == 5)

proc runMiscTests() =
  suite "Misc test suite":
    test "calcGasLimitEIP1559":
      type
        GLT = object
          limit: GasInt
          max  : GasInt
          min  : GasInt

      const testData = [
        GLT(limit: 20000000, max: 20019530, min: 19980470),
        GLT(limit: 40000000, max: 40039061, min: 39960939)
      ]

      for x in testData:
        # Increase
        var have = calcGasLimit1559(x.limit, 2*x.limit)
        var want = x.max
        check have == want

        # Decrease
        have = calcGasLimit1559(x.limit, 0)
        want = x.min
        check have == want

        # Small decrease
        have = calcGasLimit1559(x.limit, x.limit-1)
        want = x.limit-1
        check have == want

        # Small increase
        have = calcGasLimit1559(x.limit, x.limit+1)
        want = x.limit+1
        check have == want

        # No change
        have = calcGasLimit1559(x.limit, x.limit)
        want = x.limit
        check have == want

const
  data = [0x5b.uint8, 0x5a, 0x5a, 0x30, 0x30, 0x30, 0x30, 0x72, 0x00, 0x00, 0x00, 0x58,
    0x58, 0x24, 0x58, 0x58, 0x3a, 0x19, 0x75, 0x75, 0x2e, 0x2e, 0x2e, 0x2e,
    0xec, 0x9f, 0x69, 0x67, 0x7f, 0xff, 0xff, 0xff, 0xff, 0x6c, 0x5a, 0x32,
    0x07, 0xf4, 0x75, 0x75, 0xf5, 0x75, 0x75, 0x75, 0x7f, 0x5b, 0xd9, 0x32,
    0x5a, 0x07, 0x19, 0x34, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e,
    0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e,
    0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0xec,
    0x9f, 0x69, 0x67, 0x7f, 0xff, 0xff, 0xff, 0xff, 0x6c, 0xfc, 0xf7, 0xfc,
    0xfc, 0xfc, 0xfc, 0xf4, 0x03, 0x03, 0x81, 0x81, 0x81, 0xfb, 0x7a, 0x30,
    0x80, 0x3d, 0x59, 0x59, 0x59, 0x59, 0x81, 0x00, 0x59, 0x2f, 0x45, 0x30,
    0x32, 0xf4, 0x5d, 0x5b, 0x37, 0x19]

  codeAddress = address"000000000000000000000000636f6e7472616374"
  coinbase = address"4444588443C3a91288c5002483449Aba1054192b"

proc runTestOverflow() =
  test "GasCall unhandled overflow":
    let header = Header(
      stateRoot: EMPTY_ROOT_HASH,
      number: 1150000'u64,
      coinBase: coinbase,
      gasLimit: 30000000,
      timeStamp: EthTime(123456),
    )

    let com = CommonRef.new(
      newCoreDbRef(DefaultDbMemory),
      config = chainConfigForNetwork(MainNet)
    )

    let vmState = BaseVMState.new(
      header,
      header,
      com,
      com.db.baseTxFrame()
    )
    defer:
      vmState.dispose()

    vmState.ledger.setCode(codeAddress, @data)
    let unsignedTx = Transaction(
      txType: TxLegacy,
      nonce: 0,
      chainId: MainNet.ChainId,
      gasPrice: 0.u256,
      gasLimit: 30000000,
      to: Opt.some codeAddress,
      value: 0.u256,
      payload: @data
    )

    let
      privateKey = PrivateKey.fromHex("0000000000000000000000000000000000000000000000000000001000000000")[]
      tx = signTransaction(unsignedTx, privateKey, false)
      sender = tx.recoverSender().expect("valid signature")
      res = txCallEvm(tx, sender, vmState, IntrinsicGas(), CallResult)

    # After gasCall values always on positive, this test become OOG
    check res.error == "Opcode Dispatch Error: OutOfGas, depth=1"

const
  factoryAddress = address"0000000000000000000000000000000000001000"
  factoryCaller = address"0000000000000000000000000000000000002000"

func factoryCode(op: Op, revertAfter = false, salt = 0.byte): seq[byte] =
  # Copy calldata to memory and use it as initcode.
  result = hexToSeqByte("366000600037")
  if op == Create2:
    result.add @[Push1.byte, salt]
  result.add hexToSeqByte("3660006000")
  result.add op.byte
  if revertAfter:
    result.add hexToSeqByte("60006000fd")
  else:
    result.add Stop.byte

proc runFactory(vm: BaseVMState, code, initcode: seq[byte], gas = 1_000_000.GasInt): Computation =
  let msg = Message(
    kind: CallKind.Call,
    gas: gas,
    sender: factoryCaller,
    currentTarget: factoryAddress,
    codeAddress: factoryAddress)
  msg.borrowData(initcode)
  result = newComputation(vm, keepStack = true, msg, CodeBytes.init(code))
  result.execCallOrCreate()

const workerAddress = address"0000000000000000000000000000000000003000"

let
  workerCode = evmByteCode:
    Push0
    CallDataLoad
    Push1 "0x01"
    Tstore
    Push1 "0x20"
    CallDataLoad
    Push1 "0x0c"
    JumpI
    Stop
    JumpDest
    Push0
    Push0
    Revert
  storeOwnSlot = evmByteCode:
    Push1 "0xaa"
    Push1 "0x01"
    Tstore
  revertingArgs = evmByteCode:
    Push1 "0xbb"
    Push0
    Mstore
    Push1 "0x01"
    Push1 "0x20"
    Mstore
  returningArgs = evmByteCode:
    Push1 "0xcc"
    Push0
    Mstore
    Push0
    Push1 "0x20"
    Mstore
  delegateCallWorker = evmByteCode:
    Push0
    Push0
    Push1 "0x40"
    Push0
    Push20 "0x0000000000000000000000000000000000003000"
    Gas
    DelegateCall
    Pop
  callWorker = evmByteCode:
    Push0
    Push0
    Push1 "0x40"
    Push0
    Push0
    Push20 "0x0000000000000000000000000000000000003000"
    Gas
    Call
    Pop
  recordFirst = evmByteCode:
    Push1 "0x01"
    Tload
    Push1 "0x40"
    Mstore
  recordSecond = evmByteCode:
    Push1 "0x01"
    Tload
    Push1 "0x60"
    Mstore
  returnRecords = evmByteCode:
    Push1 "0x40"
    Push1 "0x40"
    Return
  returnOwnSlot = evmByteCode:
    Push1 "0x01"
    Tload
    Push0
    Mstore
    Push1 "0x20"
    Push0
    Return

template word(output: seq[byte], index: int): UInt256 =
  UInt256.fromBytesBE(output.toOpenArray(index * 32, index * 32 + 31))

proc runTransientStorageFrameTests() =
  suite "Transient storage across call frames and transactions":
    setup:
      let vm = initVMEnv("Cancun")
      let ledger = vm.ledger
      ledger.setCode(workerAddress, workerCode)

    teardown:
      vm.dispose()

    test "a delegate call's writes are reverted with it or kept with it":
      let c = vm.runFactory(
        storeOwnSlot & revertingArgs & delegateCallWorker & recordFirst &
          returningArgs & delegateCallWorker & recordSecond & returnRecords,
        @[])
      require c.isSuccess
      require c.output.len == 64
      check:
        c.output.word(0) == 0xaa.u256
        c.output.word(1) == 0xcc.u256

    test "a call writes the callee's slots and leaves the caller's alone":
      let c = vm.runFactory(
        storeOwnSlot & revertingArgs & callWorker & recordFirst &
          returningArgs & callWorker & recordSecond & returnRecords,
        @[])
      require c.isSuccess
      require c.output.len == 64
      check:
        c.output.word(0) == 0xaa.u256
        c.output.word(1) == 0xaa.u256

    test "a top-level frame leaves nothing behind for the next one":
      require vm.runFactory(storeOwnSlot, @[]).isSuccess
      let c = vm.runFactory(returnOwnSlot, @[])
      require c.isSuccess
      require c.output.len == 32
      check c.output.word(0) == 0.u256

    test "a transaction starts with empty transient storage":
      var addressHash: uint64
      vm.transientStorage.setStorage(
        factoryAddress, addressHash, 1.u256, 0xaa.u256, vm.transientStorage.snapshot())
      vm.blockCtx.gasLimit = 2_000_000
      ledger.setCode(factoryAddress, returnOwnSlot)
      ledger.setBalance(factoryCaller, 10_000_000.u256)
      let
        tx = Transaction(
          gasLimit: 1_000_000, gasPrice: 1.u256, to: Opt.some(factoryAddress),
          V: 27, R: 1.u256, S: 1.u256)
        res = tx.txCallEvm(factoryCaller, vm, IntrinsicGas(), CallResult)
      require res.error.len == 0
      require res.output.len == 32
      check res.output.word(0) == 0.u256

proc runCreateCacheTests() =
  privateAccess(LedgerRef)
  privateAccess(LedgerSpRef)
  privateAccess(CodeBytes)
  privateAccess(typeof(default(CodeBytes).p[]))

  # Jump over a PUSH containing a fake JUMPDEST, then deploy one STOP byte.
  let initcode = hexToSeqByte("600656605b005b60016000f3")
  let codeHash = keccak256(initcode)

  for creationOp in [Create2]:
    let op = creationOp
    suite $op & " initcode cache":
      setup:
        let vm = initVMEnv("Cancun")
        let ledger = vm.ledger
        ledger.setNonce(factoryAddress, 1)
        ledger.code.dispose()
        reset(ledger.code)
        ledger.code.init(2)
        let otherHash {.used.} = keccak256([0xfe.byte])

      teardown:
        vm.dispose()

      test "successful execution admits its jump filter only on transaction commit":
        let outer = ledger.beginSavePoint()
        let cold = vm.runFactory(factoryCode(op), initcode)
        require cold.isSuccess
        require cold.finalStack.len == 1
        check cold.finalStack[0] != 0.u256
        check ledger.peekCode(codeHash).isNil
        require outer.pendingCode.hasKey(codeHash)
        let executed = outer.pendingCode[codeHash].share()
        check:
          executed.p.jumpdests.len > 0
          not executed.isValidJumpdest(4) # PUSH data, despite being 0x5b
          not executed.persisted

        let expectedAddress =
          generateSafeAddress(factoryAddress, ZERO_CONTRACTSALT, initcode)
        check cold.finalStack[0] == UInt256.fromBytesBE(expectedAddress.data)
        check @(ledger.getCode(expectedAddress).bytes) == [0x00.byte]

        ledger.commit(outer)
        check ledger.peekCode(codeHash).p == executed.p

        let other = CodeBytes.init(@[0xfe.byte])
        ledger.code.put(otherHash, other)
        let next = ledger.beginSavePoint()
        let warm = vm.runFactory(factoryCode(op, salt = 1), initcode)
        require warm.isSuccess
        check warm.finalStack[0] != 0.u256
        check warm.gasMeter.executionGasUsed == cold.gasMeter.executionGasUsed
        require next.pendingCode.hasKey(codeHash)
        check next.pendingCode[codeHash].p == executed.p
        ledger.commit(next)
        ledger.code.put(keccak256([0xfd.byte]), other)
        check:
          not ledger.peekCode(codeHash).isNil
          ledger.peekCode(otherHash).isNil

      test "successful execution followed by transaction rollback does not admit code":
        let outer = ledger.beginSavePoint()
        let c = vm.runFactory(factoryCode(op), initcode)
        require c.isSuccess
        require outer.pendingCode.hasKey(codeHash)
        ledger.rollback(outer)
        check ledger.peekCode(codeHash).isNil

      test "transaction inclusion and prefetch rollbacks leave initcode uncached":
        vm.blockCtx.gasLimit = 2_000_000
        ledger.setCode(factoryAddress, factoryCode(op))
        ledger.setBalance(factoryCaller, 10_000_000.u256)
        let tx = Transaction(
          gasLimit: 1_000_000, gasPrice: 1.u256, to: Opt.some(factoryAddress),
          payload: initcode, V: 27, R: 1.u256, S: 1.u256)

        vm.prefetchTransaction(tx, factoryCaller)
        check vm.status # execution succeeded before prefetch rolled it back
        check ledger.peekCode(codeHash).isNil

        vm.cumulativeGasUsed = vm.blockCtx.gasLimit - 1
        let rejected = vm.processTransaction(tx, factoryCaller, persist = false)
        check rejected.isErr
        check vm.status # execution succeeded before the gas-limit check
        check ledger.peekCode(codeHash).isNil

        vm.cumulativeGasUsed = 0
        let accepted = vm.processTransaction(tx, factoryCaller)
        require accepted.isOk
        check vm.status
        require not ledger.peekCode(codeHash).isNil
        check not ledger.peekCode(codeHash).persisted

      test "failed creation stays excluded even when the caller succeeds":
        for badCode in [
            "60006000fd", # REVERT
            "fe", # invalid opcode
            "600456605b00", # jump into PUSH data
            "60ef60005360016000f3", # forbidden runtime-code prefix
            "6160016000f3" # runtime code exceeds EIP-170 size limit
          ]:
          let failedInitcode = hexToSeqByte(badCode)
          let c = vm.runFactory(factoryCode(op), failedInitcode)
          require c.isSuccess
          check c.finalStack == @[0.u256]
          check ledger.peekCode(keccak256(failedInitcode)).isNil

      test "code deposit out of gas does not admit initcode":
        let c = vm.runFactory(factoryCode(op), initcode, gas = 32_100)
        require c.isSuccess
        check c.finalStack == @[0.u256]
        check ledger.peekCode(codeHash).isNil

      test "outer revert neither admits new code nor refreshes cached code":
        let c = vm.runFactory(factoryCode(op, revertAfter = true), initcode)
        check c.isError
        check ledger.peekCode(codeHash).isNil

        let cached = CodeBytes.init(initcode)
        ledger.code.put(codeHash, cached)
        let other = CodeBytes.init(@[0xfe.byte])
        ledger.code.put(otherHash, other)
        let warm = vm.runFactory(factoryCode(op, revertAfter = true), initcode)
        check warm.isError
        check cached.p.jumpdests.len > 0 # the cached instance was executed
        ledger.code.put(keccak256([0xfd.byte]), other)
        check:
          ledger.peekCode(codeHash).isNil
          not ledger.peekCode(otherHash).isNil

      test "reverted enclosing CALL excludes creation from a successful transaction":
        let innerAddress = address"0000000000000000000000000000000000003000"
        ledger.setCode(innerAddress, factoryCode(op, revertAfter = true))
        var caller = hexToSeqByte("36600060003760006000366000600073")
        caller.add innerAddress.data
        caller.add hexToSeqByte("5af100") # GAS, CALL, STOP
        let c = vm.runFactory(caller, initcode)
        require c.isSuccess
        check c.finalStack == @[0.u256]
        check ledger.peekCode(codeHash).isNil

  test "CREATE neither looks up nor caches its initcode":
    let vm = initVMEnv("Cancun")
    defer: vm.dispose()
    let ledger = vm.ledger
    ledger.setNonce(factoryAddress, 1)
    let cached = CodeBytes.init(initcode)
    ledger.code.put(codeHash, cached)
    let outer = ledger.beginSavePoint()
    let c = vm.runFactory(factoryCode(Create), initcode)
    require c.isSuccess
    require c.finalStack.len == 1
    check:
      c.finalStack[0] == UInt256.fromBytesBE(generateAddress(factoryAddress, 1).data)
      @(ledger.getCode(generateAddress(factoryAddress, 1)).bytes) == [0x00.byte]
      cached.p.jumpdests.len == 0
      outer.pendingCode.len == 0
    ledger.commit(outer)
    check ledger.peekCode(codeHash).p == cached.p

  test "top-level deployment initcode is not admitted":
    let vmState = initVMEnv("Cancun")
    defer: vmState.dispose()
    let tx = Transaction(gasLimit: 1_000_000, payload: initcode)
    let res = txCallEvm(tx, factoryCaller, vmState, IntrinsicGas(), CallResult)
    check res.error.len == 0
    check vmState.ledger.peekCode(codeHash).isNil

proc evmSupportMain() =
  runStackTests()
  runMemoryTests()
  runTransientStorageTests()
  runTransientStorageFrameTests()
  runCodeStreamTests()
  runGasMeterTests()
  runMiscTests()
  runTestOverflow()
  runCreateCacheTests()

evmSupportMain()
