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
  std/[json, strutils],
  eth/common/headers_rlp,
  web3/eth_api_types,
  web3/engine_api_types,
  web3/primitives,
  json_serialization/std/tables,
  ./chain_config_wrapper,
  ./eest_reorg_steps,
  ../../execution_api/conversions,
  ../../execution_api/execution_types,
  ../../execution_chain/common/hardforks,
  ../../execution_chain/conf,
  ../../execution_chain/stateless/witness_types,
  ../../execution_chain/stateless/stateless_types

from ../../execution_chain/common/chain_config import GenesisAlloc, GenesisStorage, GenesisAccount

# Common Type Definitions
type
  GenesisHeader* = object
    parentHash: Hash32
    uncleHash: Hash32
    coinbase: Address
    stateRoot*: Hash32
    transactionsTrie: Hash32
    receiptTrie: Hash32
    bloom: Bytes256
    difficulty: UInt256
    number*: Quantity
    gasLimit: Quantity
    gasUsed: Quantity
    timestamp*: Quantity
    extraData: HistoricExtraData
    mixHash: Bytes32
    nonce: Bytes8
    baseFeePerGas: Opt[UInt256]
    withdrawalsRoot: Opt[Hash32]
    blobGasUsed: Opt[Quantity]
    excessBlobGas: Opt[Quantity]
    parentBeaconBlockRoot: Opt[Hash32]
    requestsHash: Opt[Hash32]
    blockAccessListHash: Opt[Hash32]
    slotNumber*: Opt[Quantity]
    hash*: Hash32

  BlockDesc* = object
    blk*: EthBlock
    badBlock*: bool
    expectException*: string
    bal*: Opt[BlockAccessListRef]
    witness*: Opt[ExecutionWitness]
    statelessInputBytes*: Opt[seq[byte]]
    statelessOutputBytes*: Opt[seq[byte]]

  RlpDecoded* = object
    blockAccessList*: JsonNode

  BlockDescNode* = object
    expectException*: string
    rlp*: seq[byte]
    blockAccessList*: JsonNode
    rlp_decoded*: Opt[RlpDecoded]
    executionWitness*: JsonNode
    statelessInputBytes*: Opt[seq[byte]]
    statelessOutputBytes*: Opt[seq[byte]]

  Numero* = distinct uint64

  PayloadParam* = object
    payload*: ExecutionPayload
    versionedHashes*: Opt[seq[Hash32]]
    parentBeaconBlockRoot*: Opt[Hash32]
    executionRequests*: Opt[seq[seq[byte]]]

  PayloadItem* = object
    params*: PayloadParam
    newPayloadVersion*: Numero
    forkchoiceUpdatedVersion*: Numero
    validationError*: Opt[string]
    errorCode*: Opt[string]

  EnvConfig* = object
    network*: string
    chainid*: UInt256
    blobSchedule*: array[HardFork.Cancun .. HardFork.high, Opt[BlobSchedule]]

  UnitEnv* = object of RootObj
    network*: string
    genesisBlockHeader*: GenesisHeader
    pre*: GenesisAlloc
    postStateHash*: Opt[Hash32]
    lastblockhash*: Hash32
    config*: EnvConfig

  ## Blockchain Test Types
  BlockchainUnitEnv* = object of UnitEnv
    blocks*: seq[BlockDescNode]

  BlockchainUnitDesc* = object
    name*: string
    unit*: BlockchainUnitEnv

  BlockchainFixture* = object
    units*: seq[BlockchainUnitDesc]

  ## Engine Test Types
  EngineUnitEnv* = object of UnitEnv
    engineNewPayloads*: seq[PayloadItem]

  EngineUnitDesc* = object
    name*: string
    unit*: EngineUnitEnv

  EngineFixture* = object
    units*: seq[EngineUnitDesc]

  ## Transaction Test Types
  TransactionResultDesc* = object
    network*: string
    intrinsicGas*: Opt[Numero]
    exception*: string
    hash*: Opt[Hash32]
    sender*: Opt[Address]

  TransactionUnitEnv* = object
    txbytes*: seq[byte]
    result*: TransactionResultDesc

  TransactionUnitDesc* = object
    name*: string
    unit*: TransactionUnitEnv

  TransactionFixture* = object
    units*: seq[TransactionUnitDesc]

  ## Engine Reorg Test Types
  EngineReorgBlock* = object
    parent*: string
    payload*: PayloadItem

  RawBranch* = object
    id*: string
    steps*: seq[RawStep]

  RawField* = object
    name*: string
    data*: JsonString

  RawStep* = object
    kind*: StepKind
    fields*: seq[RawField]
    branches*: seq[RawBranch]

  EngineReorgUnitEnv* = object of UnitEnv
    blocks*: Table[string, EngineReorgBlock]
    steps*: seq[RawStep]

  EngineReorgUnitDesc* = object
    name*: string
    unit*: EngineReorgUnitEnv

  EngineReorgFixture* = object
    units*: seq[EngineReorgUnitDesc]

  ## Sync Test Types
  SyncUnitEnv* = object of UnitEnv
    postState*: GenesisAlloc
    engineNewPayloads*: seq[PayloadItem]
    syncPayload*: Opt[PayloadItem]

  SyncUnitDesc* = object
    name*: string
    unit*: SyncUnitEnv

  SyncFixture* = object
    units*: seq[SyncUnitDesc]

GenesisHeader.useDefaultReaderIn EthJson
PayloadItem.useDefaultReaderIn EthJson
EngineUnitEnv.useDefaultReaderIn EthJson
BlockDescNode.useDefaultReaderIn EthJson
BlockchainUnitEnv.useDefaultReaderIn EthJson
EnvConfig.useDefaultReaderIn EthJson
BlobSchedule.useDefaultReaderIn EthJson
RlpDecoded.useDefaultReaderIn EthJson
TransactionUnitEnv.useDefaultReaderIn EthJson
EngineReorgBlock.useDefaultReaderIn EthJson
EngineReorgUnitEnv.useDefaultReaderIn EthJson
SyncUnitEnv.useDefaultReaderIn EthJson

template wrapValueError*(body: untyped) =
  try:
    body
  except ValueError as exc:
    r.raiseUnexpectedValue(exc.msg)

func translateBPOKey*(rawKey: string): string =
  case rawKey
  of "AmsterdamBPOIncrease", "AmsterdamBPODecrease": "bpo3"
  of "BogotaBPOIncrease", "BogotaBPODecrease": "bpo5"
  else: rawKey

proc readValue*(
    r: var JsonReader[EthJson], val: var Numero
) {.gcsafe, raises: [IOError, SerializationError].} =
  wrapValueError:
    val = fromHex[uint64](r.readValue(string)).Numero

proc readValue*(
    r: var JsonReader[EthJson],
    value: var array[HardFork.Cancun .. HardFork.high, Opt[BlobSchedule]],
) {.gcsafe, raises: [SerializationError, IOError].} =
  {.warning: "remove AmsterdamBPOInc/Dec if bpo3 already scheduled".}
  wrapValueError:
    for rawKey in r.readObjectFields:
      let key = translateBPOKey(rawKey)
      blobScheduleParser(r, key, value)

proc readValue*(r: var JsonReader[EthJson], val: var GenesisStorage)
       {.raises: [IOError, SerializationError].} =
  r.parseObjectCustomKey:
    let slot = r.readValue(UInt256)
  do:
    val[slot] = r.readValue(UInt256)

proc readValue*(r: var JsonReader[EthJson], val: var GenesisAccount)
       {.raises: [IOError, SerializationError].} =
  var balanceParsed = false
  r.parseObject(key):
    case key
    of "code"   : r.readValue(val.code)
    of "nonce"  : r.readValue(val.nonce)
    of "balance":
      r.readValue(val.balance)
      balanceParsed = true
    of "storage": r.readValue(val.storage)
    else: discard r.readValue(JsonString)
  if not balanceParsed:
    r.raiseUnexpectedValue("GenesisAccount: balance required")

proc readValue*(r: var JsonReader[EthJson], val: var GenesisAlloc)
       {.raises: [IOError, SerializationError].} =
  r.parseObjectCustomKey:
    let address = r.readValue(Address)
  do:
    val[address] = r.readValue(GenesisAccount)

proc readValue*(
    r: var JsonReader[EthJson], val: var PayloadParam
) {.gcsafe, raises: [IOError, SerializationError].} =
  wrapValueError:
    r.parseArray(i):
      case i
      of 0:
        r.readValue(val.payload)
      of 1:
        r.readValue(val.versionedHashes)
      of 2:
        r.readValue(val.parentBeaconBlockRoot)
      of 3:
        r.readValue(val.executionRequests)
      else:
        r.raiseUnexpectedValue("Unexpected element")

proc readValue*(
    r: var JsonReader[EthJson], val: var EngineFixture
) {.gcsafe, raises: [IOError, SerializationError].} =
  wrapValueError:
    parseObject(r, key):
      val.units.add EngineUnitDesc(name: key, unit: r.readValue(EngineUnitEnv))

proc readValue*(
    r: var JsonReader[EthJson], val: var BlockchainFixture
) {.gcsafe, raises: [IOError, SerializationError].} =
  wrapValueError:
    parseObject(r, key):
      val.units.add BlockchainUnitDesc(name: key, unit: r.readValue(BlockchainUnitEnv))

proc readValue*(r: var JsonReader[EthJson], val: var TransactionResultDesc)
       {.raises: [IOError, SerializationError].} =
  r.parseObject(network):
    val.network = network
    r.parseObject(key):
      case key
      of "intrinsicGas": val.intrinsicGas = Opt.some(r.readValue(Numero))
      of "exception": val.exception = r.readValue(string)
      of "hash": val.hash = Opt.some(r.readValue(Hash32))
      of "sender": val.sender = Opt.some(r.readValue(Address))
      else: discard r.readValue(JsonString)

proc readValue*(
    r: var JsonReader[EthJson], val: var TransactionFixture
) {.gcsafe, raises: [IOError, SerializationError].} =
  wrapValueError:
    parseObject(r, key):
      val.units.add TransactionUnitDesc(name: key, unit: r.readValue(TransactionUnitEnv))

proc readValue*(r: var JsonReader[EthJson], val: var RawStep)
       {.gcsafe, raises: [IOError, SerializationError].} =
  var parseKind = false
  r.parseObject(key):
    case key
    of "type":
      let rawKind = r.parseString()
      val.kind = StepKind.fromString(rawKind).valueOr:
        r.raiseUnexpectedValue("Unsupported step kind: " & rawKind)
      parseKind = true
    of "branches":
      r.parseObject(branchId):
        val.branches.add(
          RawBranch(
            id: branchId,
            steps: r.readValue(seq[RawStep])
          )
        )
    else:
      let isString = r.tokKind == JsonValueKind.String
      val.fields.add(
        RawField(
          name: key,
          data: if isString: r.parseString().JsonString else: r.parseAsString(),
        )
      )
  if not parseKind:
    r.raiseUnexpectedValue("Step have no type")

proc readValue*(
    r: var JsonReader[EthJson], val: var EngineReorgFixture
) {.gcsafe, raises: [IOError, SerializationError].} =
  wrapValueError:
    parseObject(r, key):
      val.units.add EngineReorgUnitDesc(name: key, unit: r.readValue(EngineReorgUnitEnv))

proc readValue*(
    r: var JsonReader[EthJson], val: var SyncFixture
) {.gcsafe, raises: [IOError, SerializationError].} =
  wrapValueError:
    parseObject(r, key):
      val.units.add SyncUnitDesc(name: key, unit: r.readValue(SyncUnitEnv))

func to*(x: Opt[Quantity], _: type Opt[uint64]): Opt[uint64] =
  if x.isSome:
    Opt.some(x.value.uint64)
  else:
    Opt.none(uint64)

func to*(g: GenesisHeader, _: type Header): Header =
  Header(
    parentHash: g.parentHash,
    ommersHash: g.uncleHash,
    coinbase: g.coinbase,
    stateRoot: g.stateRoot,
    transactionsRoot: g.transactionsTrie,
    receiptsRoot: g.receiptTrie,
    logsBloom: g.bloom,
    difficulty: g.difficulty,
    number: g.number.uint64,
    gasLimit: g.gasLimit.GasInt,
    gasUsed: g.gasUsed.GasInt,
    timestamp: g.timestamp.EthTime,
    extraData: toExtraData(g.extraData.data),
    mixHash: g.mixHash,
    nonce: g.nonce,
    baseFeePerGas: g.baseFeePerGas,
    withdrawalsRoot: g.withdrawalsRoot,
    blobGasUsed: g.blobGasUsed.to(Opt[uint64]),
    excessBlobGas: g.excessBlobGas.to(Opt[uint64]),
    parentBeaconBlockRoot: g.parentBeaconBlockRoot,
    requestsHash: g.requestsHash,
    blockAccessListHash: g.blockAccessListHash,
    slotNumber: g.slotNumber.to(Opt[uint64]),
  )

template parseAnyFixture(fileName: string, T: typedesc) =
  try:
    result = EthJson.loadFile(fileName, T)
  except JsonReaderError as exc:
    debugEcho exc.formatMsg(fileName)
    quit(QuitFailure)
  except IOError as exc:
    debugEcho "IO ERROR: ", exc.msg
    quit(QuitFailure)
  except SerializationError as exc:
    debugEcho "Serialization error: ", exc.msg
    quit(QuitFailure)

proc parseFixture*(fileName: string, _: type EngineFixture): EngineFixture =
  parseAnyFixture(fileName, EngineFixture)

proc parseFixture*(fileName: string, _: type BlockchainFixture): BlockchainFixture =
  parseAnyFixture(fileName, BlockchainFixture)

proc parseFixture*(fileName: string, _: type TransactionFixture): TransactionFixture =
  parseAnyFixture(fileName, TransactionFixture)

proc parseFixture*(fileName: string, _: type EngineReorgFixture): EngineReorgFixture =
  parseAnyFixture(fileName, EngineReorgFixture)

proc parseFixture*(fileName: string, _: type SyncFixture): SyncFixture =
  parseAnyFixture(fileName, SyncFixture)
