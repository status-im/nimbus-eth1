# Nimbus
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.push raises: [].}

import
  std/[hashes],
  eth/common/addresses,
  ./[stack, memory, code_stream, evm_errors],
  ./interpreter/[gas_costs, op_codes],
  ./transient_storage,
  ../db/ledger,
  ../common/[common, evmforks],
  ../block_access_list/bal_tracker,
  ../concurrency/maybe_owned,
  ./frame_transaction

from ../common/hardforks import HardFork

export stack, memory, transient_storage, bal_tracker, hashes, frame_transaction

type
  VMFlag* = enum
    ExecutionOK

  BlockContext* = object
    timestamp*        : EthTime
    gasLimit*         : GasInt
    baseFeePerGas*    : GasInt
    prevRandao*       : Bytes32
    difficulty*       : UInt256
    coinbase*         : Address
    excessBlobGas*    : uint64
    parentHash*       : Hash32
    slotNumber*       : uint64

  TxContext* = object
    origin*           : Address
    effectiveGasPrice*: UInt256
    blobBaseFee*      : UInt256
    tx*               : ptr Transaction

  BaseVMState* = ref object of RootObj
    comRef            : MaybeOwned[CommonRef]
    ledger*           : LedgerRef
    parent*           : Header
    blockCtx*         : BlockContext
    txCtx*            : TxContext
    frameCtx*         : FrameContext
    flags*            : set[VMFlag]
    fork*             : EVMFork
    hardFork*         : HardFork
    tracer*           : TracerRef
    receipts*         : seq[StoredReceipt]
    receiptBlooms*    : seq[Bloom]
    cumulativeGasUsed*: GasInt
    blockExecutionGasUsed*: GasInt
    blockStateGasUsed*: GasInt
    authStateGasUsed* : int64
    gasCosts*         : GasCosts
    blobGasUsed*      : uint64
    txLogs*           : seq[Log]
    depositReqs*      : seq[byte] # EIP-6110
    refundCounter*    : int64    # Global refundCounter counter
    transientStorage* : TransientStorage
    balTracker*       : BlockAccessListTrackerRef

  Computation* = ref object
    # The execution computation
    vmState*:               BaseVMState
    msg*:                   Message
    memory*:                EvmMemory
    stack*:                 EvmStack
    gasMeter*:              GasMeter
    code*:                  CodeStream
    output*:                seq[byte]
    returnData*:            seq[byte]
    logEntries*:            seq[Log]
    transientSnapshot*:     TransientSnapshot
    transientAddressHash*:  uint64
    error*:                 Error
    savePoint*:             LedgerSpRef
    frameSnapshot*:         FrameSnapshotRef
    instr*:                 Op
    opIndex*:               int
    parent* {.cursor.}:     Computation  # non-owning back pointer
    child*:                 Computation  # owning front pointer
    continuation*:          proc(c: Computation): EvmResultVoid {.gcsafe, raises: [].}
    keepStack*:             bool
    finalStack*:            seq[UInt256]
    finalMemory*:           seq[byte]
    balTrackerEnabled*:     bool
    # For the tracer: the execution gas the frame starts with, after the
    # charges made before the top frame runs, and the state gas those charges
    # spilled into execution gas, which a failed frame refills.
    entryGas*:              GasInt
    entryStateGasSpilled*:  GasInt

  StatusCode* {.pure.} = enum
    None
    Revert
    Failure
    ContractValidationFailure
    OutOfGas
    PrecompileFailure

  Error* = ref object
    status*    : StatusCode
    info*      : string
    burnsGas*  : bool

  GasMeter* = object
    refundCounter*: int64
    executionGasLeft*: GasInt
    stateGasLeft*: GasInt
    stateGasUsed*: int64
    executionGasUsed*: GasInt
    stateGasSpilled*: GasInt

  CallKind* {.pure.} = enum
    Call          # Request CALL.
    DelegateCall  # Request DELEGATECALL. Valid since Homestead.
                  # The value param ignored.
    CallCode      # Request CALLCODE.
    Create        # Request CREATE.
    Create2       # Request CREATE2. Valid since Constantinople.

  MsgFlags* {.pure.} = enum
    Static
    Precompile
    Delegated

  Message* = ref object
    kind*:             CallKind
    depth*:            int
    gas*:              GasInt
    stateGasReservoir*:GasInt
    sender*:           Address
    currentTarget*:    Address
    codeAddress*:      Address
    delegateTo*:       Address
    value*:            UInt256
    dataPtr:           ptr UncheckedArray[byte]
    dataLen:           int
    flags*:            set[MsgFlags]

  TracerFlags* {.pure.} = enum
    DisableStorage
    DisableMemory
    DisableStack
    DisableState
    DisableStateDiff
    EnableAccount
    DisableReturnData

  TracerRef* = ref object of RootObj
    flags*: set[TracerFlags]

template com*(vmState: BaseVMState): CommonRef =
  vmState.comRef.get()

func `com=`*(vmState: BaseVMState, com: CommonRef) =
  vmState.comRef.own(com)

func borrowCom*(vmState: BaseVMState, com: CommonRef) =
  vmState.comRef.borrow(com)

template data*(msg: Message): openArray[byte] =
  msg.dataPtr.toOpenArray(0, msg.dataLen - 1)

template borrowData*(msg: Message, bytes: openArray[byte]) =
  ## Views `bytes` without copying, so `bytes` must outlive every read of `msg.data`.
  msg.dataLen = bytes.len
  msg.dataPtr =
    if msg.dataLen > 0: cast[ptr UncheckedArray[byte]](unsafeAddr bytes[0])
    else: nil

template clearData*(msg: Message) =
  msg.dataPtr = nil
  msg.dataLen = 0

# Transaction level
# This is called once fo each transaction
method captureTxStart*(ctx: TracerRef, gasLimit: GasInt) {.base, gcsafe.} =
  discard

method captureTxEnd*(ctx: TracerRef, restGas: GasInt) {.base, gcsafe.} =
  discard

# Top call frame
method captureStart*(ctx: TracerRef, comp: Computation,
                     sender: Address, to: Address,
                     create: bool, input: openArray[byte],
                     gasLimit: GasInt, value: UInt256) {.base, gcsafe.} =
  discard

method captureEnd*(ctx: TracerRef, comp: Computation, output: openArray[byte],
                   gasUsed: GasInt, error: Opt[string]) {.base, gcsafe.} =
  discard

# Rest of call frames
method captureEnter*(ctx: TracerRef, comp: Computation, op: Op,
                     sender: Address, to: Address,
                     input: openArray[byte], gasLimit: GasInt,
                     value: UInt256) {.base, gcsafe.} =
  discard

method captureExit*(ctx: TracerRef, comp: Computation, output: openArray[byte],
                    gasUsed: GasInt, error: Opt[string]) {.base, gcsafe.} =
  discard

# Opcode level
method captureOpStart*(ctx: TracerRef, comp: Computation,
                       fixed: bool, pc: int, op: Op, gas: GasInt,
                       depth: int): int {.base, gcsafe.} =
  discard

method captureGasCost*(ctx: TracerRef, comp: Computation,
                       fixed: bool, op: Op, gasCost: GasInt,
                       executionGasLeft: GasInt, depth: int) {.base, gcsafe.} =
  discard

method captureOpEnd*(ctx: TracerRef, comp: Computation,
                     fixed: bool, pc: int, op: Op, gas: GasInt, refund: int64,
                     rData: openArray[byte],
                     depth: int, opIndex: int) {.base, gcsafe.} =
  discard

method captureFault*(ctx: TracerRef, comp: Computation,
                     fixed: bool, pc: int, op: Op, gas: GasInt, refund: int64,
                     rData: openArray[byte],
                     depth: int, error: Opt[string]) {.base, gcsafe.} =
  discard

# Called at the start of EVM interpreter loop
method capturePrepare*(ctx: TracerRef, comp: Computation, depth: int) {.base, gcsafe.} =
  discard
