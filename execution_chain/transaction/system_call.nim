# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  ../evm/[types, state, computation, interpreter_dispatch, code_stream],
  ../evm/protocol_verifiers,
  ../db/ledger,
  ../core/[eip8037, eip7702]

from ./call_types import OutputResult
from ../evm/message import getDelegatedCode

export
  OutputResult

type
  SysCallParams* = object
    vmState*:  BaseVMState          # Chain, database, state, block, fork.
    gasLimit*: GasInt               # Maximum gas available for this call.
    sender*:   addresses.Address    # Sender account.
    to*:       addresses.Address    # Recipient.
    input*:    seq[byte]            # Input data.

proc getRecipientCode(vmState: BaseVMState, msg: Message): Result[CodeBytes, string] =
  let code {.cursor.} = vmState.ledger.getCode(msg.currentTarget)
  if vmState.fork >= FkPrague:
    if msg.currentTarget == WITHDRAWAL_REQUEST_PREDEPLOY_ADDRESS or
       msg.currentTarget == CONSOLIDATION_REQUEST_PREDEPLOY_ADDRESS:

      # EIP-7002 and EIP-7215 dictates that the code must be present, or else block is invalid
      if code.len <= 0:
        return err("No code found for withdrawal or consolidation requests contract")

    if vmState.fork >= FkAmsterdam and (
      msg.currentTarget == BUILDER_DEPOSIT_CONTRACT_ADDRESS or
      msg.currentTarget == BUILDER_EXIT_CONTRACT_ADDRESS
    ):
      # EIP-8282 dictates that the code must be present, or else block is invalid
      if code.len <= 0:
        return err("No code found for builder deposit or exit requests contract")

    if vmState.fork >= FkBogota and (
      msg.currentTarget == VALIDATOR_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS or
      msg.currentTarget == BUILDER_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS
    ):
      # EIP-8483 dictates that the code must be present, or else block is invalid
      if code.len <= 0:
        return err("No code found for validator or builder PQ registration requests contract")

    if vmState.fork >= FkBogota and msg.codeAddress in PROTOCOL_VERIFIERS:
      return ok(code.share())

    msg.delegateTo = parseDelegationAddress(code, vmState.fork).valueOr:
      return ok(code.share())

    msg.flags.incl MsgFlags.Delegated
    if vmState.balTrackerEnabled:
      vmState.balTracker.trackAddressAccess(msg.delegateTo)
    return ok(vmState.getDelegatedCode(msg.delegateTo).share())

  ok(code.share())

proc setupComputation(params: SysCallParams): Result[Computation, string] =
  let
    vmState = params.vmState

  # non Frame Transaction should not use frame related features
  vmState.disableFrame()

  let
    stateGasReservoir = if vmState.fork >= FkAmsterdam: SYSTEM_STATE_GAS_RESERVOIR.GasInt
                        else: 0.GasInt
    msg = Message(
      kind:              CallKind.Call,
      gas:               params.gasLimit,
      stateGasReservoir: stateGasReservoir,
      currentTarget:     params.to,
      codeAddress:       params.to,
      sender:            params.sender,
    )
    code = ? vmState.getRecipientCode(msg)
    computation = newComputation(vmState, false, msg, code)

  msg.borrowData(params.input)

  vmState.txCtx = TxContext(
    origin: params.sender,
  )

  # reset global refundCounter counter each time
  # EVM called for a new transaction
  vmState.refundCounter = 0
  vmState.transientStorage.dispose()
  vmState.vouchStorage.dispose()
  vmState.captureStart(computation, params.sender, params.to,
                       false, params.input,
                       params.gasLimit, 0.u256)
  ok(computation)

func sysCallGasUsed(c: Computation): GasInt =
  c.msg.gas - c.gasMeter.executionGasLeft - c.gasMeter.stateGasLeft

proc finishRunningComputation(c: Computation, T: type): T =
  let
    gasUsed = sysCallGasUsed(c)

  # evm gas used without intrinsic gas
  c.vmState.captureEnd(c, c.output, gasUsed, c.errorOpt)

  when T is OutputResult:
    if c.isError:
      result.error = c.error.info
      result.status = c.error.status
    result.output = move(c.output)
  elif T is void:
    discard
  else:
    {.error: "Unknown systemCall output".}

proc systemCall*(params: SysCallParams, T: type): T =
  let
    vmState = params.vmState
    c = setupComputation(params).valueOr:
      when T is OutputResult:
        return T(error: error)
      elif T is void:
        discard error
        return
      else:
        {.error: "Unknown systemCall output".}

  if c.isSuccess:
    c.execCallOrCreate()
    if c.isSuccess and c.fork >= FkBogota:
      vmState.commitPendingDelegations()
    vmState.ledger.persist(c.fork.clearEmptyAccounts(), hold = true)
  else:
    # execCallOrCreate normally disposes the computation, dispose here too
    # otherwise the EVM stack leaks.
    c.dispose()
  finishRunningComputation(c, T)
