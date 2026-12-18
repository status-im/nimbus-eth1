# Nimbus
# Copyright (c) 2021-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## EVM Opcode Handlers: System Operations
## ======================================
##

{.push raises: [].}

import
  stew/assign2,
    ../../../core/[eip8037, eip7702],
  ../../evm_errors,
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
# Private
# ------------------------------------------------------------------------------

proc returnOp(cpt: VmCpt): EvmResultVoid =
  ## 0xf3, Halt execution returning output data.
  ? cpt.stack.lsCheck(2)
  let
    pos = cpt.stack.lsPeekMemRef(^1)
    len = cpt.stack.lsPeekMemRef(^2)
  cpt.stack.lsShrink(2)

  ? cpt.opcodeGasCost(Return,
    cpt.gasCosts[Return].m_handler(cpt.memory.len, pos, len),
    reason = "RETURN")

  cpt.memory.extend(pos, len)
  assign(cpt.output, cpt.memory.read(pos, len))
  ok()


proc revertOp(cpt: VmCpt): EvmResultVoid =
  ## 0xfd, Halt execution reverting state changes but returning data
  ##       and remaining gas.
  ? cpt.stack.lsCheck(2)
  let
    pos = cpt.stack.lsPeekMemRef(^1)
    len = cpt.stack.lsPeekMemRef(^2)
  cpt.stack.lsShrink(2)

  ? cpt.opcodeGasCost(Revert,
      cpt.gasCosts[Revert].m_handler(cpt.memory.len, pos, len),
      reason = "REVERT")

  cpt.memory.extend(pos, len)
  assign(cpt.output, cpt.memory.read(pos, len))

  let revertReason = unpackRevertReason(cpt.output)

  let revertMsg =
    if revertReason.isSome:
      "execution reverted: " & revertReason.value
    else:
      "execution reverted"

  # setError(msg, false) will signal cheap revert
  cpt.setError(StatusCode.Revert, revertMsg, false)

  ok()

func invalidOp(cpt: VmCpt): EvmResultVoid =
  err(opErr(InvalidInstruction))

# -----------

proc selfDestructOp(cpt: VmCpt): EvmResultVoid =
  ## 0xff, Halt execution and register account for later deletion.
  let beneficiary = ? cpt.stack.popAddress()

  cpt.selfDestruct(beneficiary)
  ok()

proc selfDestructEIP150Op(cpt: VmCpt): EvmResultVoid =
  ## selfDestructEip150 (auto generated comment)
  let
    beneficiary = ? cpt.stack.popAddress()
    condition = not cpt.accountExistsOrAlive(beneficiary)
    gasCost = cpt.gasCosts[SelfDestruct].sc_handler(condition)

  ? cpt.opcodeGasCost(SelfDestruct,
    gasCost, reason = "SELFDESTRUCT EIP-150")
  cpt.selfDestruct(beneficiary)
  ok()

proc selfDestructEIP161Op(cpt: VmCpt): EvmResultVoid =
  ## selfDestructEip161 (auto generated comment)
  ? cpt.checkInStaticContext()

  let
    beneficiary = ? cpt.stack.popAddress()
    isDead      = not cpt.accountExistsOrAlive(beneficiary)
    balance     = cpt.getBalance(cpt.msg.currentTarget)
    condition   = isDead and not balance.isZero
    gasCost     = cpt.gasCosts[SelfDestruct].sc_handler(condition)

  ? cpt.opcodeGasCost(SelfDestruct,
    gasCost, reason = "SELFDESTRUCT EIP-161")
  cpt.selfDestruct(beneficiary)
  ok()

proc selfDestructEIP2929Op(cpt: VmCpt): EvmResultVoid =
  ## selfDestructEIP2929 (auto generated comment)
  ? cpt.checkInStaticContext()

  let beneficiary = ? cpt.stack.popAddress()

  var beneficiaryIsCold = false
  cpt.vmState.mutateLedger:
    if not ledger.inAccessList(beneficiary):
      beneficiaryIsCold = true

  var staticGasCosts = cpt.gasCosts[SelfDestruct].sc_handler(false)
  if beneficiaryIsCold:
    staticGasCosts += COLD_ACCOUNT_ACCESS_2929
  if staticGasCosts > cpt.gasMeter.executionGasLeft:
    return EvmResultVoid.err(gasErr(OutOfGas))

  let
    isDead = not cpt.accountExistsOrAlive(beneficiary)
    balance = cpt.getBalance(cpt.msg.currentTarget)
    condition = isDead and not balance.isZero

  var gasCost = cpt.gasCosts[SelfDestruct].sc_handler(condition)

  cpt.vmState.mutateLedger:
    if beneficiaryIsCold:
      ledger.accessList(beneficiary)
      gasCost = gasCost + COLD_ACCOUNT_ACCESS_2929

  ? cpt.opcodeGasCost(SelfDestruct,
    gasCost, reason = "SELFDESTRUCT EIP-2929")
  cpt.selfDestruct(beneficiary)
  ok()

proc selfDestructEIP8037Op(cpt: VmCpt): EvmResultVoid =
  ## selfDestructEIP2929 (auto generated comment)

  # EIP-8141: "In a frame transaction, executing `SELFDESTRUCT` (`0xFF`) at
  # any call depth reverts the current EVM call frame with empty return
  # data, before it reads the stack or charges gas."
  if cpt.vmState.frameEnabled:
    cpt.setError(StatusCode.Revert, "SELFDESTRUCT in a frame transaction", false)
    return ok()

  ? cpt.checkInStaticContext()

  let beneficiary = ? cpt.stack.popAddress()

  var beneficiaryIsCold = false
  cpt.vmState.mutateLedger:
    if not ledger.inAccessList(beneficiary):
      beneficiaryIsCold = true

  var staticGasCosts = cpt.gasCosts[SelfDestruct].sc_handler(false)
  if beneficiaryIsCold:
    staticGasCosts += COLD_ACCOUNT_ACCESS_8038
  if staticGasCosts > cpt.gasMeter.executionGasLeft:
    return EvmResultVoid.err(gasErr(OutOfGas))

  let
    isNewAccount = not cpt.accountExistsOrAlive(beneficiary)
    balance = cpt.getBalance(cpt.msg.currentTarget)
    condition = isNewAccount and not balance.isZero

  var gasCost = cpt.gasCosts[SelfDestruct].sc_handler(condition)

  cpt.vmState.mutateLedger:
    if beneficiaryIsCold:
      ledger.accessList(beneficiary)
      gasCost += COLD_ACCOUNT_ACCESS_8038

  # Charge execution gas before state gas so that a execution-gas OOG
  # does not consume state gas that would inflate the parent's
  # reservoir on frame failure.
  ? cpt.opcodeGasCost(SelfDestruct,
    gasCost, reason = "SELFDESTRUCT EIP-8037")

  if condition:
    ? cpt.chargeStateGas(CREATE_ACCOUNT_STATE_GAS,
      reason = "SELFDESTRUCT EIP-8037: State gas new account")

  cpt.selfDestruct(beneficiary)
  ok()

func isBeingCreated(cpt: VmCpt, authority: Address): bool =
  # EIP-7851: "An account is being created from the start of its initcode,
  # run by a `CREATE`, `CREATE2`, or contract-creation transaction, until
  # that creation completes. Its code is then empty, so only its initcode
  # frame and the frames reached from that frame through `DELEGATECALL` or
  # `CALLCODE` execute with it as the current execution-context address."
  var c = cpt
  while c.msg.kind in {CallKind.DelegateCall, CallKind.CallCode}:
    if c.parent.isNil:
      return false
    c = c.parent
  c.msg.kind in {CallKind.Create, CallKind.Create2} and
    c.msg.currentTarget == authority

proc setSelfDelegateOp(cpt: VmCpt): EvmResultVoid =
  ## 0xa7, EIP-7851: records an ECDSA-disabled delegation of the executing
  ## account, written when the top-level frame ends, and exits the call
  ## frame like `RETURN` with empty return data.
  ? cpt.opcodeGasCost(SetSelfDelegate,
      SETSELFDELEGATE_ACCESS_GAS,
      reason = "EIP-7851: SetSelfDelegate")
  ? cpt.checkInStaticContext()

  let
    delegateAddress = ? cpt.stack.popAddress()
    authority = cpt.msg.currentTarget
    beingCreated = cpt.isBeingCreated(authority)
    code = cpt.getCode(authority)

  if not beingCreated and code.parseDelegationAddress(cpt.fork).isNone:
    return err(opErr(SelfDelegateWithoutDelegation))
  if delegateAddress == zeroAddress:
    return err(opErr(SelfDelegateToInvalidDelegate))

  let
    ledger = cpt.vmState.ledger
    indicator = @(addressToDisabledDelegation(delegateAddress))

  # The creation deposits the indicator of an account being created, and
  # charges it as a code deposit.
  if not beingCreated:
    let current = ledger.getPendingDelegation(authority).valueOr:
      code.bytes()
    if current != indicator:
      ? cpt.gasMeter.consumeGas(SETSELFDELEGATE_WRITE_GAS,
          "EIP-7851: SetSelfDelegate write")

  ledger.setPendingDelegation(authority, indicator)
  ok()

# ------------------------------------------------------------------------------
# Public, op exec table entries
# ------------------------------------------------------------------------------

const
  VmOpExecSysOp*: seq[VmOpExec] = @[

    (opCode: Return,       ## 0xf3, Halt execution returning output data.
     forks: VmOpAllForks,
     name: "returnOp",
     info: "Halt execution returning output data",
     exec: returnOp),


    (opCode: Revert,       ## 0xfd, Halt and revert state changes
     forks: VmOpByzantiumAndLater,
     name: "revert",
     info: "Halt execution reverting state changes but returning data " &
           "and remaining gas",
     exec: revertOp),


    (opCode: Invalid,      ## 0xfe, invalid instruction.
     forks: VmOpAllForks,
     name: "invalidInstruction",
     info: "Designated invalid instruction",
     exec: invalidOp),


    (opCode: SelfDestruct, ## 0xff, Halt execution, prep for later deletion
     forks: VmOpAllForks - VmOpTangerineAndLater,
     name: "selfDestruct",
     info: "Halt execution and register account for later deletion",
     exec: selfDestructOp),


    (opCode: SelfDestruct, ## 0xff, EIP150: self destruct, Tangerine
     forks: VmOpTangerineAndLater - VmOpSpuriousAndLater,
     name: "selfDestructEIP150",
     info: "EIP150: Halt execution and register account for later deletion",
     exec: selfDestructEIP150Op),


    (opCode: SelfDestruct, ## 0xff, EIP161: self destruct, Spurious and later
     forks: VmOpSpuriousAndLater - VmOpBerlinAndLater,
     name: "selfDestructEIP161",
     info: "EIP161: Halt execution and register account for later deletion",
     exec: selfDestructEIP161Op),


    (opCode: SelfDestruct, ## 0xff, EIP2929: self destruct, Berlin and later
     forks: VmOpBerlinAndLater - VmOpAmsterdamAndLater,
     name: "selfDestructEIP2929",
     info: "EIP2929: Halt execution and register account for later deletion",
     exec: selfDestructEIP2929Op),

    (opCode: SelfDestruct, ## 0xff, EIP2929: self destruct, Berlin and later
     forks: VmOpAmsterdamAndLater,
     name: "selfDestructEIP8037",
     info: "EIP8037: Halt execution and register account for later deletion",
     exec: selfDestructEIP8037Op),

    (opCode: SetSelfDelegate, ## 0xa7, EIP-7851 The opcode updates only authority
     forks: VmOpBogotaAndLater,
     name: "SetSelfDelegate",
     info: "EIP-7851: The opcode updates only authority",
     exec: setSelfDelegateOp)]

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
