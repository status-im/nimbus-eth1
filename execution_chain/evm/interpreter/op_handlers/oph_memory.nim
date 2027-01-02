# Nimbus
# Copyright (c) 2021-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## EVM Opcode Handlers: Stack, Memory, Storage And Flow Operations
## ===============================================================
##

{.push raises: [].}

import
  ../../evm_errors,
  ../../code_stream,
  ../../computation,
  ../../memory,
  ../../stack,
  ../../types,
  ../gas_meter,
  ../gas_costs,
  ../op_codes,
  ./oph_defs,
  ./oph_helpers,
  ../../state,
  ../../../db/ledger

# ------------------------------------------------------------------------------
# Private helpers
# ------------------------------------------------------------------------------

proc sstoreImpl(c: Computation, slot, newValue: UInt256): EvmResultVoid =
  let
    currentValue = c.getStorage(slot)
    gasParam = GasParamsSs(
      currentValue: currentValue)
    res = c.gasCosts[Sstore].ss_handler(newValue, gasParam)

  ? c.opcodeGasCost(Sstore, res.gasCost, "SSTORE")
  c.gasMeter.refundGas(res.gasRefund)

  c.vmState.mutateLedger:
    ledger.setStorage(c.msg.currentTarget, slot, newValue)
  ok()


proc sstoreNetGasMeteringImpl(c: Computation; slot, newValue: UInt256, coldAccess = 0.GasInt): EvmResultVoid =
  let
    ledger = c.vmState.readOnlyLedger
    currentValue = c.getStorage(slot)

    gasParam = GasParamsSs(
      currentValue: currentValue,
      originalValue: ledger.getCommittedStorage(c.msg.currentTarget, slot),
      )

    res = c.gasCosts[Sstore].ss_handler(newValue, gasParam)

  ? c.opcodeGasCost(Sstore, res.gasCost + coldAccess, "SSTORE")
  c.gasMeter.refundGas(res.gasRefund)

  c.vmState.mutateLedger:
    ledger.setStorage(c.msg.currentTarget, slot, newValue)
  ok()

func jumpImpl(c: Computation; jumpTarget: UInt256): EvmResultVoid =
  if jumpTarget >= c.code.len.u256:
    return err(opErr(InvalidJumpDest))

  let jt = jumpTarget.truncate(int)
  c.code.pc = jt

  if not c.code.isValidJumpdest(jt):
    return err(opErr(InvalidJumpDest))

  ok()

# ------------------------------------------------------------------------------
# Private, op handlers implementation
# ------------------------------------------------------------------------------

template popOp*(cpt: VmCpt): EvmResultVoid =
  ## 0x50, Remove item from stack.
  cpt.stack.pop()

proc mloadOp(cpt: VmCpt): EvmResultVoid =
  ## 0x51, Load word from memory

  ? cpt.stack.lsCheck(1)
  let memPos = cpt.stack.lsPeekMemRef(^1)

  ? cpt.opcodeGasCost(Mload,
    cpt.gasCosts[Mload].m_handler(cpt.memory.len, memPos, 32),
    reason = "MLOAD: GasVeryLow + memory expansion")

  cpt.memory.extend(memPos, 32)
  cpt.stack.lsTop cpt.memory.read32Bytes(memPos)
  ok()


proc mstoreOp(cpt: VmCpt): EvmResultVoid =
  ## 0x52, Save word to memory
  ? cpt.stack.lsCheck(2)
  let
    memPos = cpt.stack.lsPeekMemRef(^1)
    value  = cpt.stack.lsPeekInt(^2)
  cpt.stack.lsShrink(2)

  ? cpt.opcodeGasCost(Mstore,
    cpt.gasCosts[Mstore].m_handler(cpt.memory.len, memPos, 32),
    reason = "MSTORE: GasVeryLow + memory expansion")

  cpt.memory.extend(memPos, 32)
  cpt.memory.write(memPos, value.toBytesBE)


proc mstore8Op(cpt: VmCpt): EvmResultVoid =
  ## 0x53, Save byte to memory
  ? cpt.stack.lsCheck(2)
  let
    memPos = cpt.stack.lsPeekMemRef(^1)
    value  = cpt.stack.lsPeekInt(^2)
  cpt.stack.lsShrink(2)

  ? cpt.opcodeGasCost(Mstore8,
    cpt.gasCosts[Mstore8].m_handler(cpt.memory.len, memPos, 1),
    reason = "MSTORE8: GasVeryLow + memory expansion")

  cpt.memory.extend(memPos, 1)
  cpt.memory.write(memPos, value.toBytesBE[31])


# -------

proc sloadOp(cpt: VmCpt): EvmResultVoid =
  ## 0x54, Load word from storage.
  template sload256(top, slot, conv) =
    conv(cpt.getStorage(slot), top)
  cpt.stack.unaryWithTop(sload256)

proc sloadEIP2929Op(cpt: VmCpt): EvmResultVoid =
  ## 0x54, EIP2929: Load word from storage for Berlin and later
  template sloadEIP2929(top, slot, conv) =
    let gasCost = cpt.gasEip2929AccountCheck(cpt.msg.currentTarget, slot)
    ? cpt.opcodeGasCost(Sload, gasCost, reason = "sloadEIP2929")
    conv(cpt.getStorage(slot), top)
  cpt.stack.unaryWithTop(sloadEIP2929)

# -------

proc sstoreOp(cpt: VmCpt): EvmResultVoid =
  ## 0x55, Save word to storage.
  ? cpt.stack.lsCheck(2)
  let
    slot = cpt.stack.lsPeekInt(^1)
    newValue = cpt.stack.lsPeekInt(^2)
  cpt.stack.lsShrink(2)

  ? checkInStaticContext(cpt)
  sstoreImpl(cpt, slot, newValue)


proc sstoreEIP1283Op(cpt: VmCpt): EvmResultVoid =
  ## 0x55, EIP1283: sstore for Constantinople and later
  ? cpt.stack.lsCheck(2)
  let
    slot = cpt.stack.lsPeekInt(^1)
    newValue = cpt.stack.lsPeekInt(^2)
  cpt.stack.lsShrink(2)

  ? checkInStaticContext(cpt)
  sstoreNetGasMeteringImpl(cpt, slot, newValue)


proc sstoreEIP2200Op(cpt: VmCpt): EvmResultVoid =
  ## 0x55, EIP2200: sstore for Istanbul and later
  ? cpt.stack.lsCheck(2)
  let
    slot = cpt.stack.lsPeekInt(^1)
    newValue = cpt.stack.lsPeekInt(^2)
  cpt.stack.lsShrink(2)

  ? checkInStaticContext(cpt)
  const SentryGasEIP2200 = 2300

  if cpt.gasMeter.executionGasLeft <= SentryGasEIP2200:
    return err(opErr(OutOfGas))

  sstoreNetGasMeteringImpl(cpt, slot, newValue)


proc sstoreEIP2929Op(cpt: VmCpt): EvmResultVoid =
  ## 0x55, EIP2929: sstore for Berlin and later
  ? cpt.stack.lsCheck(2)
  let
    slot = cpt.stack.lsPeekInt(^1)
    newValue = cpt.stack.lsPeekInt(^2)
  cpt.stack.lsShrink(2)

  ? checkInStaticContext(cpt)

  # Minimum gas required to be present for an SSTORE call, not consumed
  const SentryGasEIP2200 = 2300

  if cpt.gasMeter.executionGasLeft <= SentryGasEIP2200:
    return err(opErr(OutOfGas))

  var coldAccessGas = 0.GasInt
  cpt.vmState.mutateLedger:
    if not ledger.inAccessList(cpt.msg.currentTarget, slot):
      ledger.accessList(cpt.msg.currentTarget, slot)
      coldAccessGas = COLD_STORAGE_ACCESS_2929

  sstoreNetGasMeteringImpl(cpt, slot, newValue, coldAccessGas)

proc sstore8038Impl(c: Computation; slot, newValue: UInt256, coldAccess = 0.GasInt): EvmResultVoid =
  let
    ledger = c.vmState.readOnlyLedger
    currentValue = c.getStorage(slot)

    gasParam = GasParamsSs(
      currentValue: currentValue,
      originalValue: ledger.getCommittedStorage(c.msg.currentTarget, slot),
      )

    res = c.gasCosts[Sstore].ss_handler(newValue, gasParam)

  # Charge execution gas before state gas so that a execution-gas OOG
  # does not consume state gas that would inflate the parent's
  # reservoir on frame failure.
  ? c.opcodeGasCost(Sstore, res.gasCost + coldAccess, "SSTORE")

  # https://github.com/ethereum/execution-specs/pull/2733/changes
  if res.creditStateGas > 0:
    c.creditStateGasRefund(res.creditStateGas, Opt.some(slot))
  if res.stateGas > 0:
    ? c.chargeStateGas(res.stateGas, reason = "SSTORE state gas")

  c.gasMeter.refundGas(res.gasRefund)

  # Record the executing frame as the outstanding charge's owner: a
  # later refill of this slot is attributed back to it.
  if c.vmState.frameEnabled and res.stateGas != 0:
    let
      snapshot = c.vmState.frameCtx.snapshot
      key = AccountSlot(address: c.msg.currentTarget, slot: slot)
    snapshot.ocOwners[key] = snapshot.currentFrameIndex

  if c.balTrackerEnabled:
    c.vmState.balTracker.trackStorageWrite(c.msg.currentTarget, slot, newValue)
  c.vmState.mutateLedger:
    ledger.setStorage(c.msg.currentTarget, slot, newValue)
  ok()

proc sstoreEIP8038Op(cpt: VmCpt): EvmResultVoid =
  ## 0x55, EIP8038: sstore for Amsterdam and later
  ? cpt.stack.lsCheck(2)
  let
    slot = cpt.stack.lsPeekInt(^1)
    newValue = cpt.stack.lsPeekInt(^2)
  cpt.stack.lsShrink(2)

  ? checkInStaticContext(cpt)

  # Minimum gas required to be present for an SSTORE call, not consumed
  const SentryGasEIP2200 = 2300
  let
    ledger = cpt.vmState.ledger
    isColdAccess = not ledger.inAccessList(cpt.msg.currentTarget, slot)
    coldAccessGas = if isColdAccess: COLD_STORAGE_ACCESS_8038
                    else: WARM_ACCESS

  ? cpt.gasMeter.checkGas(max(coldAccessGas, SentryGasEIP2200 + 1).GasInt)
  if isColdAccess:
    ledger.accessList(cpt.msg.currentTarget, slot)

  sstore8038Impl(cpt, slot, newValue, coldAccessGas.GasInt)

# -------

template jumpOp*(cpt: VmCpt): EvmResultVoid =
  ## 0x56, Alter the program counter
  let jumpTarget = ? cpt.stack.popInt()
  cpt.jumpImpl(jumpTarget)


template jumpIOp*(cpt: VmCpt): EvmResultVoid =
  ## 0x57, Conditionally alter the program counter.
  ? cpt.stack.lsCheck(2)
  let
    jumpTarget  = cpt.stack.lsPeekInt(^1)
    testedValue = cpt.stack.lsPeekInt(^2)
  cpt.stack.lsShrink(2)

  if testedValue.isZero:
    EvmResultVoid.ok()
  else:
    cpt.jumpImpl(jumpTarget)

template pcOp*(cpt: VmCpt): EvmResultVoid =
  ## 0x58, Get the value of the program counter prior to the increment
  ##       corresponding to this instruction.
  cpt.stack.push max(cpt.code.pc - 1, 0)

func msizeOp(cpt: VmCpt): EvmResultVoid =
  ## 0x59, Get the size of active memory in bytes.
  cpt.stack.push cpt.memory.len

template gasOp*(cpt: VmCpt): EvmResultVoid =
  ## 0x5a, Get the amount of available gas, including the corresponding
  ##       reduction for the cost of this instruction.
  cpt.stack.push cpt.gasMeter.executionGasLeft

template jumpDestOp*(cpt: VmCpt): EvmResultVoid =
  ## 0x5b, Mark a valid destination for jumps. This operation has no effect
  ##       on machine state during execution.
  EvmResultVoid.ok()

func tloadOp(cpt: VmCpt): EvmResultVoid =
  ## 0x5c, Load word from transient storage.
  ? cpt.stack.lsCheck(1)
  let
    slot = cpt.stack.lsPeekInt(^1)
    val  = cpt.getTransientStorage(slot)
  cpt.stack.lsTop val
  ok()

func tstoreOp(cpt: VmCpt): EvmResultVoid =
  ## 0x5d, Save word to transient storage.
  ? cpt.checkInStaticContext()

  ? cpt.stack.lsCheck(2)
  let
    slot = cpt.stack.lsPeekInt(^1)
    val  = cpt.stack.lsPeekInt(^2)
  cpt.stack.lsShrink(2)

  cpt.setTransientStorage(slot, val)
  ok()

func vouchOp(cpt: VmCpt): EvmResultVoid =
  ## 0xa5, EIP-8565: Save word to vouch storage.
  ? cpt.checkInStaticContext()

  ? cpt.stack.lsCheck(2)
  let
    key = cpt.stack.lsPeekInt(^1)
    val = cpt.stack.lsPeekInt(^2)
  cpt.stack.lsShrink(2)

  cpt.setVouchStorage(key, val)
  ok()

proc mCopyOp(cpt: VmCpt): EvmResultVoid =
  ## 0x5e, Copy memory
  ? cpt.stack.lsCheck(3)
  let
    dstPos = cpt.stack.lsPeekMemRef(^1)
    srcPos = cpt.stack.lsPeekMemRef(^2)
    len    = cpt.stack.lsPeekMemRef(^3)
  cpt.stack.lsShrink(3)

  ? cpt.opcodeGasCost(Mcopy,
    cpt.gasCosts[Mcopy].m_handler(cpt.memory.len, max(dstPos, srcPos), len),
    reason = "Mcopy fee")

  cpt.memory.copy(dstPos, srcPos, len)
  ok()

# ------------------------------------------------------------------------------
# Public, op exec table entries
# ------------------------------------------------------------------------------

const
  VmOpExecMemory*: seq[VmOpExec] = @[

    (opCode: Pop,       ## x50, Remove item from stack
     forks: VmOpAllForks,
     name: "pop",
     info: "Remove item from stack",
     exec: VmOpInlined),


    (opCode: Mload,     ## 0x51, Load word from memory
     forks: VmOpAllForks,
     name: "mload",
     info: "Load word from memory",
     exec: mloadOp),


    (opCode: Mstore,    ## 0x52, Save word to memory
     forks: VmOpAllForks,
     name: "mstore",
     info: "Save word to memory",
     exec: mstoreOp),


    (opCode: Mstore8,   ## 0x53, Save byte to memory
     forks: VmOpAllForks,
     name: "mstore8",
     info: "Save byte to memory",
     exec: mstore8Op),


    (opCode: Sload,     ## 0x54, Load word from storage
     forks: VmOpAllForks - VmOpBerlinAndLater,
     name: "sload",
     info: "Load word from storage",
     exec: sloadOp),


    (opCode: Sload,     ## 0x54, sload for Berlin and later
     forks: VmOpBerlinAndLater,
     name: "sloadEIP2929",
     info: "EIP2929: sload for Berlin and later",
     exec: sloadEIP2929Op),


    (opCode: Sstore,    ## 0x55, Save word
     forks: VmOpAllForks - VmOpConstantinopleAndLater,
     name: "sstore",
     info: "Save word to storage",
     exec: sstoreOp),


    (opCode: Sstore,    ## 0x55, sstore for Constantinople and later
     forks: VmOpConstantinopleAndLater - VmOpPetersburgAndLater,
     name: "sstoreEIP1283",
     info: "EIP1283: sstore for Constantinople and later",
     exec: sstoreEIP1283Op),


    (opCode: Sstore,    ## 0x55, sstore for Petersburg and later
     forks: VmOpPetersburgAndLater - VmOpIstanbulAndLater,
     name: "sstore",
     info: "sstore for Constantinople and later",
     exec: sstoreOp),


    (opCode: Sstore,    ##  0x55, sstore for Istanbul and later
     forks: VmOpIstanbulAndLater - VmOpBerlinAndLater,
     name: "sstoreEIP-2200",
     info: "EIP-2200: sstore for Istanbul and later",
     exec: sstoreEIP2200Op),


    (opCode: Sstore,    ##  0x55, sstore for Berlin and later
     forks: VmOpBerlinAndLater - VmOpAmsterdamAndLater,
     name: "sstoreEIP-2929",
     info: "EIP-2929: sstore for Istanbul and later",
     exec: sstoreEIP2929Op),


    (opCode: Sstore,    ##  0x55, sstore for Amsterdam and later
     forks: VmOpAmsterdamAndLater,
     name: "sstoreEIP-8038",
     info: "EIP-8038: sstore for Amsterdam and later",
     exec: sstoreEIP8038Op),


    (opCode: Jump,      ## 0x56, Jump
     forks: VmOpAllForks,
     name: "jump",
     info: "Alter the program counter",
     exec: VmOpInlined),


    (opCode: JumpI,     ## 0x57, Conditional jump
     forks: VmOpAllForks,
     name: "jumpI",
     info: "Conditionally alter the program counter",
     exec: VmOpInlined),


    (opCode: Pc,        ## 0x58, Program counter prior to instruction
     forks: VmOpAllForks,
     name: "pc",
     info: "Get the value of the program counter prior to the increment "&
           "corresponding to this instruction",
     exec: VmOpInlined),


    (opCode: Msize,     ## 0x59, Memory size
     forks: VmOpAllForks,
     name: "msize",
     info: "Get the size of active memory in bytes",
     exec: msizeOp),


    (opCode: Gas,       ##  0x5a, Get available gas
     forks: VmOpAllForks,
     name: "gas",
     info: "Get the amount of available gas, including the corresponding "&
           "reduction for the cost of this instruction",
     exec: VmOpInlined),


    (opCode: JumpDest,  ## 0x5b, Mark jump target. This operation has no effect
                        ##       on machine state during execution
     forks: VmOpAllForks,
     name: "jumpDest",
     info: "Mark a valid destination for jumps",
     exec: VmOpInlined),


    (opCode: Tload,     ## 0x5c, Load word from transient storage.
     forks: VmOpCancunAndLater,
     name: "tLoad",
     info: "Load word from transient storage",
     exec: tloadOp),


    (opCode: Tstore,     ## 0x5d, Save word to transient storage.
     forks: VmOpCancunAndLater,
     name: "tStore",
     info: "Save word to transient storage",
     exec: tstoreOp),

    (opCode: Vouch,      ## 0xa5, EIP-8565: Save word to vouch storage.
     forks: VmOpBogota2AndLater,
     name: "vouch",
     info: "EIP-8565: Save word to vouch storage",
     exec: vouchOp),


    (opCode: Mcopy,     ## 0x5e, Copy memory
     forks: VmOpCancunAndLater,
     name: "MCopy",
     info: "Copy memory",
     exec: mCopyOp)]

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
