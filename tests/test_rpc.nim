# Nimbus
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except according to those terms.

import
  chronicles,
  std/[json, typetraits, math, strutils],
  asynctest,
  web3/eth_api,
  stew/byteutils,
  json_rpc/[rpcserver, rpcclient],
  eth/rlp,
  eth/common/[transaction_utils, addresses, keys, transactions_rlp],
  ../execution_api/engine_client,
  ../execution_chain/[constants, transaction, conf, version_info],
  ../execution_chain/evm/[state, types],
  ../execution_chain/transaction/call_evm_rpc,
  ../execution_chain/rpc/params,
  ../execution_chain/core/eip8037,
  ../execution_chain/evm/interpreter/gas_costs,
  ../execution_chain/evm/tracer/parity_tracer,
  ../execution_chain/rpc/trace_types,
  ../execution_chain/db/core_db/memory_only,
  ../execution_chain/db/[ledger, storage_types],
  ../execution_chain/sync/wire_protocol,
  ../execution_chain/core/[tx_pool, chain, pow/difficulty],
  ../execution_chain/core/pooled_txs_rlp,
  ../execution_chain/core/eip4844,
  ../execution_chain/utils/utils,
  ../execution_chain/[common, rpc],
  ../execution_chain/rpc/[rpc_types, rpc_utils, common as rpc_common],
  ../execution_chain/beacon/web3_eth_conv,
  ../execution_chain/core/gaslimit,
  ../execution_chain/networking/p2p,
  ../execution_chain/nimbus_desc,
   ./shared_data/eip8282data,
   ./test_helpers,
   ./macro_assembler,
   ./test_block_fixture,
   ./proof_helpers

type
  GasUsedTracer = ref object of TracerRef
    gasUsed: GasInt

  TestEnv = object
    conf     : ExecutionClientConf
    com      : CommonRef
    txPool   : TxPoolRef
    server   : RpcHttpServer
    client   : RpcHttpClient
    chain    : ForkedChainRef
    am       : ref AccountsManager
    node     : EthereumNode
    txHash   : Hash32
    contractTxHash: Hash32
    blockHash: Hash32
    nonce    : uint64
    chainId  : ChainId

const
  zeroHash = hash32"0x0000000000000000000000000000000000000000000000000000000000000000"
  emptyCodeHash = hash32"0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470"
  emptyStorageHash = hash32"0x56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421"
  genesisFile = "tests/customgenesis/cancun123.json"
  contractCode = evmByteCode:
    Push4 "0xDEADBEEF"  # PUSH
    Push1 "0x00"        # MSTORE AT 0x00
    Mstore
    Push1 "0x04"        # RETURN LEN
    Push1 "0x1C"        # RETURN OFFSET at 28
    Return
  blockNumberCode = evmByteCode:
    Number
    Push1 "0x00"
    Mstore
    Push1 "0x20"
    Push1 "0x00"
    Return
  blockNumberAddress = address"0x00000000000000000000000000000000000000b1"
  baseFeeCode = evmByteCode:
    BaseFee
    Push1 "0x00"
    Mstore
    Push1 "0x20"
    Push1 "0x00"
    Return
  baseFeeAddress = address"0x00000000000000000000000000000000000000b2"
  gasLeftCode = evmByteCode:
    Gas
    Push1 "0x00"
    Mstore
    Push1 "0x20"
    Push1 "0x00"
    Return
  gasLeftAddress = address"0x00000000000000000000000000000000000000b3"
  # reverts unless more than TX_MAX_GAS_LIMIT gas is left
  capCheckerCode = evmByteCode:
    Push4 "0x01000000"
    Gas
    Gt
    Push1 "0x0f"
    JumpI
    Push1 "0x00"
    Push1 "0x00"
    Revert
    JumpDest
    Stop
  capCheckerAddress = address"0x00000000000000000000000000000000000000b4"
  # clears storage slot 0, which holds 1
  clearSlotCode = evmByteCode:
    Push1 "0x00"
    Push1 "0x00"
    Sstore
    Stop
  clearSlotAddress = address"0x00000000000000000000000000000000000000b5"
  delegatedToGasLeft = address"0x00000000000000000000000000000000000000b6"
  delegatedToRevert = address"0x00000000000000000000000000000000000000b7"
  freshAddress = address"0x00000000000000000000000000000000000000b8"
  # sets storage slot 0 to 1, then back to 0
  setClearCode = evmByteCode:
    Push1 "0x01"
    Push1 "0x00"
    Sstore
    Push1 "0x00"
    Push1 "0x00"
    Sstore
    Stop
  setClearAddress = address"0x00000000000000000000000000000000000000b9"
  # sets storage slot 0 to 1
  setterCode = evmByteCode:
    Push1 "0x01"
    Push1 "0x00"
    Sstore
    Stop
  setterAddress = address"0x00000000000000000000000000000000000000ba"
  # calls setterAddress with all its gas
  callSetterCode = evmByteCode:
    Push1 "0x00"
    Push1 "0x00"
    Push1 "0x00"
    Push1 "0x00"
    Push1 "0x00"
    Push1 "0xba"
    Gas
    Call
    Stop
  callSetterAddress = address"0x00000000000000000000000000000000000000bb"
  # sends 1 wei, which it does not have, to freshAddress
  sendUnfundedCode = evmByteCode:
    Push1 "0x00"
    Push1 "0x00"
    Push1 "0x00"
    Push1 "0x00"
    Push1 "0x01"
    Push1 "0xb8"
    Gas
    Call
    Stop
  sendUnfundedAddress = address"0x00000000000000000000000000000000000000bc"
  # sets storage slot 0 to 1, then reverts
  setRevertCode = evmByteCode:
    Push1 "0x01"
    Push1 "0x00"
    Sstore
    Push1 "0x00"
    Push1 "0x00"
    Revert
  setRevertAddress = address"0x00000000000000000000000000000000000000bd"
  revertCode = evmByteCode:
    Push4 "0xDEADBEEF"
    Push1 "0x00"
    Mstore
    Push1 "0x04"
    Push1 "0x1C"
    Revert
  revertAddress = address"0x000000000000000000000000000000000000beef"
  keyStore = "tests/keystore"
  signer = address"0x0e69cde81b1aa07a45c32c6cd85d67229d36bb1b"
  contractAddress = address"0xa3b2222afa5c987da6ef773fde8d01b9f23d481f"
  extraAddress = address"0x597176e9a64aad0845d83afdaf698fbeff77703b"
  regularAcc = address"0x0000000000000000000000000000000000000001"
  contractAccWithStorage = address"0x0000000000000000000000000000000000000002"
  contractAccNoStorage = address"0x0000000000000000000000000000000000000003"
  feeRecipient = address"0000000000000000000000000000000000000212"
  prevRandao = Bytes32 EMPTY_UNCLE_HASH # it can be any valid hash
  oneETH = 1.u256 * 1_000_000_000.u256 * 1_000_000_000.u256
  DEPOSIT_CONTRACT_ADDRESS = address"0x4242424242424242424242424242424242424242"
  # Arachnid's deterministic-deployment proxy: CREATE2-deploys the init code
  # supplied as calldata (32-byte salt ++ init code) and reverts on failure.
  create2Deployer = address"0x4e59b44847b379578588920cA78FbF26c0B4956C"
  create2DeployerCode = hexToSeqByte(
    "0x7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe0" &
    "3601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3")
  # 32-byte zero salt ++ init code that deploys the 10-byte runtime `602a...f3`.
  create2DeployInput = hexToSeqByte(
    "0x0000000000000000000000000000000000000000000000000000000000000000" &
    "600a600c600039600a6000f3602a60005260206000f3")
  # Init code from ethereum/execution-apis#1070. It reverts unless the gas
  # left at its start reaches a threshold, then burns the rest. The first needs
  # a gas limit of 2^24 + 1, above the EIP-7825 cap, the second exactly 2^24.
  needsAboveTxGasCap = hexToSeqByte(
    "0x5a6300ff2f7d116014575b6127105a11600a57005b60205ffd")
  needsTxGasCap = hexToSeqByte(
    "0x5a6300ff2f7c116014575b6127105a11600a57005b60205ffd")
  # From ethereum/execution-apis#1070: needs a gas limit of exactly 2^24,
  # and sets and clears 13 storage slots, so its refund lowers the gas used
  # below 2^24.
  needsTxGasCapWithRefund = hexToSeqByte(
    "0x5a6300ff283c1160895760016000555f60005560016001555f600155600160" &
    "02555f60025560016003555f60035560016004555f60045560016005555f60" &
    "055560016006555f60065560016007555f60075560016008555f6008556001" &
    "6009555f6009556001600a555f600a556001600b555f600b556001600c555f" &
    "600c555b6107d05a11607f57005b60205ffd")

proc persistFixtureBlock(chainDB: CoreDbTxRef) =
  let header = getBlockHeader4514995()
  # Manually inserting header to avoid any parent checks
  discard chainDB.put(genericHashKey(header.computeBlockHash).toOpenArray, rlp.encode(header))
  chainDB.addBlockNumberToHashLookup(header.number, header.computeBlockHash)
  chainDB.persistTransactions(header.number, header.txRoot, getBlockBody4514995().transactions)
  chainDB.persistReceipts(header.receiptsRoot, getReceipts4514995())

proc setupConfig(): ExecutionClientConf =
  makeConfig(@[
    "--network:" & genesisFile
  ])

proc setupCom(params: NetworkParams): CommonRef =
  CommonRef.new(
    newCoreDbRef DefaultDbMemory,
    params
  )

proc setupClient(port: Port): RpcHttpClient =
  let client = newRpcHttpClient()
  waitFor client.connect("127.0.0.1", port, false)
  return client

proc close(env: TestEnv) =
  waitFor env.client.close()
  waitFor env.server.closeWait()

proc setupFixtureNode(): (RpcHttpServer, RpcHttpClient) =
  ## A node whose base is the fixture block, as era import leaves it. The FC
  ## serves blocks from disk only at or below base.
  let
    com = setupCom(setupConfig().computeNetworkParams())
    txFrame = com.db.baseTxFrame().txFrameBegin()
  txFrame.persistFixtureBlock()
  txFrame.checkpoint(getBlockHeader4514995().number, skipSnapshot = true)
  com.db.persist(txFrame)

  let server = newRpcHttpServerWithParams("127.0.0.1:0").valueOr:
    echo "Failed to create rpc server: ", error
    quit(QuitFailure)
  setupServerAPI(newServerAPI(TxPoolRef.new(ForkedChainRef.init(com))),
    server, new AccountsManager)
  server.start()
  (server, setupClient(server.localAddress[0].port))

func makeTx(
    env: var TestEnv,
    signerKey: PrivateKey,
    recipient: Opt[addresses.Address],
    amount: UInt256,
    gasPrice: GasInt,
    payload: openArray[byte] = []
): Transaction =
  const
    gasLimit = 70000.GasInt

  let tx = Transaction(
    txType: TxLegacy,
    chainId: env.chainId,
    nonce: AccountNonce(env.nonce),
    gasPrice: gasPrice.u256,
    gasLimit: gasLimit,
    to: recipient,
    value: amount,
    payload: @payload,
  )

  inc env.nonce
  signTransaction(tx, signerKey, eip155 = true)

proc makeBlobTx(env: var TestEnv, nonce: int): PooledTransaction =
  const
    source    = address"0x0000000000000000000000000000000000000001"
    storageKey= default(Bytes32)
    accesses  = @[AccessPair(address: source, storageKeys: @[storageKey])]
    blob      = default(kzg.KzgBlob)
    blobs     = @[pooled_txs.KzgBlob(blob.bytes)]

  let
    am = env.am
    acc = am[].getAccount(signer).tryGet()
    commitment = blobToKzgCommitment(blob).expect("good blob")
    proof = computeBlobKzgProof(blob, commitment).expect("good commitment")
    digest = kzgToVersionedHash(commitment.bytes)

    utx = Transaction(
      txType:              TxEip4844,
      chainId:             env.chainId,
      nonce:               AccountNonce(nonce),
      gasPrice:            70000.u256,
      gasLimit:            123457.GasInt,
      to:                  Opt.some(zeroAddress),
      maxPriorityFeePerGas:(10 ^ 9).u256,
      maxFeePerGas:        (10 ^ 9).u256,
      maxFeePerBlobGas:    1.u256,
      accessList:          accesses,
      versionedHashes:     @[digest])

  let tx = signTransaction(utx, acc.privateKey, eip155 = true)

  PooledTransaction(
    tx: tx,
    blobsBundle: BlobsBundle(
      wrapperVersion: WrapperVersionEIP4844,
      blobs: blobs,
      commitments: @[pooled_txs.KzgCommitment(commitment.bytes)],
      proofs: @[pooled_txs.KzgProof(proof.bytes)]))

method captureEnd(ctx: GasUsedTracer, comp: Computation, output: openArray[byte],
                  gasUsed: GasInt, error: Opt[string]) {.gcsafe.} =
  ctx.gasUsed = gasUsed

proc setupEnv(envFork: HardFork = MergeFork, gasCap = DEFAULT_RPC_GAS_CAP): TestEnv =
  doAssert(envFork >= MergeFork)

  let
    conf  = setupConfig()
    params = conf.computeNetworkParams()

  params.genesis.alloc[contractAddress] = GenesisAccount(code: contractCode)
  params.genesis.alloc[blockNumberAddress] = GenesisAccount(code: blockNumberCode)
  params.genesis.alloc[baseFeeAddress] = GenesisAccount(code: baseFeeCode)
  params.genesis.alloc[gasLeftAddress] = GenesisAccount(code: gasLeftCode)
  params.genesis.alloc[capCheckerAddress] = GenesisAccount(code: capCheckerCode)
  params.genesis.alloc[clearSlotAddress] = GenesisAccount(
    code: clearSlotCode, storage: {0.u256: 1.u256}.toTable)
  params.genesis.alloc[delegatedToGasLeft] =
    GenesisAccount(code: @[0xef'u8, 0x01, 0x00] & @(gasLeftAddress.data))
  params.genesis.alloc[delegatedToRevert] =
    GenesisAccount(code: @[0xef'u8, 0x01, 0x00] & @(revertAddress.data))
  params.genesis.alloc[revertAddress] = GenesisAccount(code: revertCode)
  params.genesis.alloc[setClearAddress] = GenesisAccount(code: setClearCode)
  params.genesis.alloc[setterAddress] = GenesisAccount(code: setterCode)
  params.genesis.alloc[callSetterAddress] = GenesisAccount(code: callSetterCode)
  params.genesis.alloc[sendUnfundedAddress] = GenesisAccount(code: sendUnfundedCode)
  params.genesis.alloc[setRevertAddress] = GenesisAccount(code: setRevertCode)
  params.genesis.alloc[signer] = GenesisAccount(balance: oneETH)
  params.genesis.alloc[create2Deployer] =
    GenesisAccount(code: create2DeployerCode, nonce: 1)

  # Test data created for eth_getProof tests
  params.genesis.alloc[regularAcc] = GenesisAccount(
    balance: 2_000_000_000.u256,
    nonce: 1.uint64)

  params.genesis.alloc[contractAccWithStorage] = GenesisAccount(
    balance: 1_000_000_000.u256,
    nonce: 2.uint64,
    code: contractCode,
    storage: {
      0.u256: 1234.u256,
      1.u256: 2345.u256,
    }.toTable)

  params.genesis.alloc[contractAccNoStorage] = GenesisAccount(code: contractCode)

  if envFork >= Shanghai:
    params.config.shanghaiTime = Opt.some(0.EthTime)

  if envFork >= Cancun:
    params.config.cancunTime = Opt.some(0.EthTime)

  if envFork >= Prague:
    params.config.depositContractAddress = Opt.some(DEPOSIT_CONTRACT_ADDRESS)
    params.config.pragueTime = Opt.some(0.EthTime)
    params.config.osakaTime = Opt.some(3805601325.EthTime)
    params.config.bpo1Time = Opt.some(3805701325.EthTime)
    params.config.bpo2Time = Opt.some(3805801325.EthTime)

  if envFork >= Osaka:
    params.config.osakaTime = Opt.some(0.EthTime)
    params.config.bpo1Time = Opt.some(0.EthTime)
    params.config.bpo2Time = Opt.some(0.EthTime)

  if envFork >= Amsterdam:
    params.config.amsterdamTime = Opt.some(0.EthTime)
    params.genesis.alloc[BUILDER_DEPOSIT_CONTRACT_ADDRESS] = GenesisAccount(code: builderDepositRequestCode)
    params.genesis.alloc[BUILDER_EXIT_CONTRACT_ADDRESS] = GenesisAccount(code: builderExitRequestCode)

  let
    com   = setupCom(params)
    chain = ForkedChainRef.init(com)
    txPool = TxPoolRef.new(chain)
    server = newRpcHttpServerWithParams("127.0.0.1:0").valueOr:
      echo "Failed to create rpc server: ", error
      quit(QuitFailure)
    serverApi = newServerAPI(txPool, gasCap)
    client = setupClient(server.localAddress[0].port)
    rng    = newRng()
    am     = new AccountsManager
    node   = setupEthNode(conf, params, rng[], eth69)
    nimbus = NimbusNode(
      ethNode: node,
    )

  am[].loadKeystores(keyStore).isOkOr:
    debugEcho error
    quit(QuitFailure)

  let acc1 = am[].getAccount(signer).tryGet()
  am[].unlockAccount(signer, acc1.keystore["password"].getStr()).isOkOr:
    debugEcho error
    quit(QuitFailure)

  setupServerAPI(serverApi, server, am)
  setupCommonRpc(node, conf, com, server)
  setupAdminRpc(nimbus, conf, server)
  setupDebugRpc(com, txPool, server)
  server.start()

  TestEnv(
    conf   : conf,
    com    : com,
    txPool : txPool,
    server : server,
    client : client,
    chain  : chain,
    am     : am,
    node   : node,
    chainId: params.config.chainId,
  )

proc traceGasUsed(env: TestEnv, args: TransactionArgs): (GasInt, string) =
  ## The EVM gas used that a call reports to a tracer, and the call error.
  let
    header = env.chain.latestHeader
    txFrame = env.chain.txFrame(header).txFrameBegin()
    tracer = GasUsedTracer(gasUsed: high(GasInt))
    vmState = BaseVMState.new(
      Header(number: header.number - 1), header, env.com, txFrame, tracer)
  defer:
    vmState.dispose()
    txFrame.dispose()
  vmState.blockCtx.baseFeePerGas = 0
  # Keep the execution gas cap, as a transaction has it.
  let res = rpcCallEvm(args, header, vmState, DEFAULT_RPC_GAS_CAP, false).expect("call runs")
  (tracer.gasUsed, res.error)

proc parityTracer(env: TestEnv, args: TransactionArgs,
                  traceTypes: set[TraceTypeFlag],
                  skipExecutionGasCap = true): ParityTracer =
  ## The parity tracer after a call, by default as trace_call runs it.
  let
    header = env.chain.latestHeader
    txFrame = env.chain.txFrame(header).txFrameBegin()
    tracer = newParityTracer(traceTypes)
    vmState = BaseVMState.new(
      Header(number: header.number - 1), header, env.com, txFrame, tracer)
  defer:
    vmState.dispose()
    txFrame.dispose()
  vmState.blockCtx.baseFeePerGas = 0
  discard rpcCallEvm(args, header, vmState, DEFAULT_RPC_GAS_CAP,
    skipExecutionGasCap).expect("call runs")
  tracer

proc parityTrace(env: TestEnv, args: TransactionArgs): TraceObject =
  ## The top-level parity trace of a call.
  env.parityTracer(args, {ttTrace}).results[0]

proc evmGas(env: TestEnv, args: TransactionArgs): GasInt =
  ## The gas limit of args minus its intrinsic execution gas.
  let
    header = env.chain.latestHeader
    txFrame = env.chain.txFrame(header).txFrameBegin()
    vmState = BaseVMState.new(
      Header(number: header.number - 1), header, env.com, txFrame)
  defer:
    vmState.dispose()
    txFrame.dispose()
  let tx = toTransaction(vmState, args, 0).expect("valid args")
  tx.gasLimit - tx.intrinsicGas(vmState.hardFork, args.sender).execution

proc generateBlock(env: var TestEnv) =
  let
    xp  = env.txPool
    am =  env.am
    acc = am[].getAccount(signer).tryGet()
    tx1 = env.makeTx(acc.privateKey, Opt.some(zeroAddress), 1.u256, 30_000_000_000'u64)
    tx2 = env.makeTx(acc.privateKey, Opt.some(zeroAddress), 2.u256, 30_000_000_100'u64)
    tx3 = env.makeTx(acc.privateKey, Opt.none(addresses.Address), 0.u256, 30_000_000_200'u64, payload=contractCode)
    chain = env.chain

  doAssert xp.addTx(tx1).isOk
  doAssert xp.addTx(tx2).isOk
  doAssert xp.addTx(tx3).isOk
  doAssert(xp.len == 3)

  # generate block
  xp.prevRandao = prevRandao
  xp.feeRecipient = feeRecipient
  xp.timestamp = EthTime.now()

  let bundle = xp.assembleBlock(xp.chain.latestHash).valueOr:
    debugEcho error
    quit(QuitFailure)

  let blk = bundle.blk
  doAssert(blk.transactions.len == 3)

  # import block
  (waitFor chain.importBlock(blk)).isOkOr:
    debugEcho error.msg
    quit(QuitFailure)

  xp.removeNewBlockTxs(blk)

  env.txHash = tx1.computeRlpHash
  env.contractTxHash = tx3.computeRlpHash
  env.blockHash = blk.header.computeBlockHash

func contractsInConfig(c: ConfigObject, contracts: openArray[addresses.Address]): bool =
  for z in contracts:
    var found = false
    for x in c.systemContracts:
      if x.address == z:
        found = true
        break
    if not found:
      return false

  contracts.len == c.systemContracts.len

const
  cancunSystemContracts = [
    BEACON_ROOTS_ADDRESS
  ]
  pragueSystemContracts = [
    BEACON_ROOTS_ADDRESS,
    DEPOSIT_CONTRACT_ADDRESS,
    CONSOLIDATION_REQUEST_PREDEPLOY_ADDRESS,
    HISTORY_STORAGE_ADDRESS,
    WITHDRAWAL_REQUEST_PREDEPLOY_ADDRESS,
  ]
  amsterdamSystemContracts = [
    BEACON_ROOTS_ADDRESS,
    DEPOSIT_CONTRACT_ADDRESS,
    CONSOLIDATION_REQUEST_PREDEPLOY_ADDRESS,
    HISTORY_STORAGE_ADDRESS,
    WITHDRAWAL_REQUEST_PREDEPLOY_ADDRESS,
    BUILDER_DEPOSIT_CONTRACT_ADDRESS,
    BUILDER_EXIT_CONTRACT_ADDRESS,
  ]

createRpcSigsFromNim(RpcClient, EthJson):
  proc web3_clientVersion(): string
  proc web3_sha3(data: seq[byte]): Hash32
  proc net_version(): string
  proc net_listening(): bool
  proc net_peerCount(): Quantity
  proc admin_nodeInfo(): NodeInfo
  proc admin_peers(): seq[PeerInfo]
  proc eth_maxPriorityFeePerGas(): Quantity

proc rpcMain*() =
  suite "Remote Procedure Calls":
    var env = setupEnv(Prague)
    env.generateBlock()
    let
      client = env.client
      node = env.node
      com = env.com
      (fixtureServer, fixtureClient) = setupFixtureNode()

    test "web3_clientVersion":
      let res = await client.web3_clientVersion()
      check res == ClientId

    test "web3_sha3":
      let data = @(NimbusName.toOpenArrayByte(0, NimbusName.len-1))
      let res = await client.web3_sha3(data)
      let hash = keccak256(data)
      check hash == res

    test "net_version":
      let res = await client.net_version()
      check res == $env.com.networkId

    test "net_listening":
      let res = await client.net_listening()
      let listening = node.numPeers < env.conf.maxPeers
      check res == listening

    test "net_peerCount":
      let res = await client.net_peerCount()
      let peerCount = node.numPeers
      check res == w3Qty(peerCount)

    test "admin_nodeInfo":
      let res = await client.admin_nodeInfo()
      check:
        res.id.len > 0
        res.name == env.conf.agentString
        res.enode.startsWith("enode://")
        res.enr.isSome
        res.enr.get().startsWith("enr:")
        res.ip.len > 0
        res.ports.discovery > 0
        res.ports.listener > 0

    test "admin_peers":
      let peers = await client.admin_peers()
      check peers.len == node.numPeers

      # If there are peers, verify the structure matches Geth specification
      for peer in peers:
        check:
          peer.caps.len > 0
          peer.enode.startsWith("enode://")
          peer.id.len > 0
          peer.name.len > 0
          peer.network.localAddress.len > 0
          peer.network.remoteAddress.len > 0

    test "eth_chainId":
      let res = await client.eth_chainId()
      check res == com.chainId

    test "eth_config":
      let res = await client.eth_config()
      check res.current.chainId == com.chainId
      check res.current.activationTime.uint64 == 0'u64

      check res.next.isSome() and res.last.isSome()

      check res.next.get().chainId == com.chainId
      check res.next.get().activationTime.uint64 == 3805601325'u64

      check res.last.get().chainId == com.chainId
      check res.last.get().activationTime.uint64 == 3805801325'u64

      check res.current.contractsInConfig(pragueSystemContracts)

    test "eth_syncing":
      let res = await client.eth_syncing()
      if res.syncing == false:
        let syncing = node.numPeers > 0
        check syncing == false
      else:
        let progress = com.beaconSyncerProgress()
        check progress.start == res.syncObject.startingBlock.uint64
        check progress.current == res.syncObject.currentBlock.uint64
        check progress.target == res.syncObject.highestBlock.uint64

    test "eth_baseFee":
      let res = await client.call("eth_baseFee", %[], EthJson)
      check EthJson.decode(res.string, UInt256) ==
        com.calcEip1599BaseFee(env.chain.latestHeader)

    test "eth_gasPrice":
      let res = await client.eth_gasPrice()
      check res == w3Qty(30_000_000_100)  # Median of `unsignedTx1`, `unsignedTx2`, `tx3`

    test "eth_maxPriorityFeePerGas":
      let res = await client.eth_maxPriorityFeePerGas()
      check res == w3Qty(calculateMedianMaxPriorityFeePerGas(env.chain)
        .expect("body present in test db").uint64)

    test "eth_accounts":
      let res = await client.eth_accounts()
      check signer in res
      check contractAddress in res
      check extraAddress in res

    test "eth_blockNumber":
      let res = await client.eth_blockNumber()
      check res == w3Qty(0x1'u64)

    test "eth_getBalance":
      let a = await client.eth_getBalance(signer, blockId(1'u64))
      check a == 997119519987096797'u256
      let b = await client.eth_getBalance(regularAcc, blockId(1'u64))
      check b == 2_000_000_000.u256
      let c = await client.eth_getBalance(contractAccWithStorage, blockId(1'u64))
      check c == 1_000_000_000.u256

    test "eth_getStorageAt":
      let res = await client.eth_getStorageAt(contractAccWithStorage, 1.u256, blockId(1'u64))
      check FixedBytes[32](2345.u256.toBytesBE) == res

    test "eth_getStorageAt storage key too long is invalid params":
      try:
        discard await client.call("eth_getStorageAt",
          %[%(contractAccWithStorage.to0xHex), %("0x" & '0'.repeat(65)), %"latest"], EthJson)
        check false
      except RpcResponseError as exc:
        check exc.code == -32602

    test "eth_getStorageValues":
      let r = await client.call("eth_getStorageValues",
        %[%*{contractAccWithStorage.to0xHex: [0.u256.to(Bytes32).to0xHex, 1.u256.to(Bytes32).to0xHex]}, %"latest"], EthJson)
      let res = EthJson.decode(r.string, StorageValuesResponse)
      check res.list.len == 1
      check res.list[0].data == @[Bytes32(1234.u256.toBytesBE), Bytes32(2345.u256.toBytesBE)]

    test "eth_getStorageValues empty request is invalid params":
      try:
        discard await client.call("eth_getStorageValues", %[%*{}, %"latest"], EthJson)
        check false
      except RpcResponseError as exc:
        check exc.code == -32602

    test "eth_getTransactionCount":
      let res = await client.eth_getTransactionCount(signer, blockId(1'u64))
      check res == w3Qty(3'u64)

    test "eth_getTransactionCount pending":
      let
        acc = env.am[].getAccount(signer).tryGet()
        head = await client.eth_getTransactionCount(signer, blockId("latest"))
        pendingEmpty = await client.eth_getTransactionCount(signer, blockId("pending"))

      # Nothing pooled for the signer: "pending" is the head-state nonce.
      check pendingEmpty == head

      let tx = env.makeTx(acc.privateKey, Opt.some(zeroAddress), 1.u256, 30_000_000_000'u64)
      check tx.nonce == AccountNonce(head)
      doAssert env.txPool.addTx(tx).isOk

      let pending = await client.eth_getTransactionCount(signer, blockId("pending"))
      check pending == w3Qty(uint64(head) + 1)

      env.txPool.removeTx(tx.computeRlpHash)

    test "eth_getBlockTransactionCountByHash":
      let res = await client.eth_getBlockTransactionCountByHash(env.blockHash)
      check res == w3Qty(3'u64)

    test "eth_getBlockTransactionCountByNumber":
      let res = await client.eth_getBlockTransactionCountByNumber(blockId(1'u64))
      check res == w3Qty(3'u64)

    test "eth_getUncleCountByBlockHash":
      let res = await client.eth_getUncleCountByBlockHash(env.blockHash)
      check res == w3Qty(0'u64)

    test "eth_getUncleCountByBlockNumber":
      let res = await client.eth_getUncleCountByBlockNumber(blockId(0'u64))
      check res == w3Qty(0'u64)

    test "eth_getCode":
      let res = await client.eth_getCode(contractAddress, blockId(1'u64))
      check res.len == contractCode.len

    test "omitted block parameter defaults to latest":
      let
        balance = await client.call("eth_getBalance", %[%(signer.to0xHex)], EthJson)
        code = await client.call("eth_getCode", %[%(contractAddress.to0xHex)], EthJson)
        nonce = await client.call("eth_getTransactionCount", %[%(signer.to0xHex)], EthJson)
        slot = await client.call("eth_getStorageAt",
          %[%(contractAccWithStorage.to0xHex), %"0x1"], EthJson)
        proof = await client.call("eth_getProof", %[%(regularAcc.to0xHex), %[]], EthJson)
        values = await client.call("eth_getStorageValues",
          %[%*{contractAccWithStorage.to0xHex: [1.u256.to(Bytes32).to0xHex]}], EthJson)
        expectedBalance = await client.eth_getBalance(signer, blockId("latest"))
        expectedNonce = await client.eth_getTransactionCount(signer, blockId("latest"))
        expectedProof = await client.eth_getProof(regularAcc, @[], blockId("latest"))
      check:
        EthJson.decode(balance.string, UInt256) == expectedBalance
        EthJson.decode(code.string, seq[byte]).len == contractCode.len
        EthJson.decode(nonce.string, Quantity) == expectedNonce
        EthJson.decode(slot.string, FixedBytes[32]) == FixedBytes[32](2345.u256.toBytesBE)
        EthJson.decode(proof.string, ProofResponse).balance == expectedProof.balance
        EthJson.decode(values.string, StorageValuesResponse).list[0].data[0] ==
          FixedBytes[32](2345.u256.toBytesBE)

    test "eth_sign":
      let msg = "hello world"
      let msgBytes = @(msg.toOpenArrayByte(0, msg.len-1))

      expect RpcResponseError:
        discard await client.eth_sign(contractAddress, msgBytes)

      let res = await client.eth_sign(signer, msgBytes)
      let sig = Signature.fromRaw(res).tryGet()

      # now let us try to verify signature
      let msgData  = "\x19Ethereum Signed Message:\n" & $msg.len & msg
      let msgDataBytes = @(msgData.toOpenArrayByte(0, msgData.len-1))
      let msgHash = await client.web3_sha3(msgDataBytes)
      let pubkey = recover(sig, SkMessage(msgHash.data)).tryGet()
      let recoveredAddr = pubkey.toCanonicalAddress()
      check recoveredAddr == signer # verified

    test "eth_signTransaction, eth_sendTransaction":
      let unsignedTx = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(contractAddress),
        gas: Opt.some(w3Qty(100000'u)),
        gasPrice: Opt.none(UInt256),
        value: Opt.some(100.u256),
        nonce: Opt.some(4.Quantity)
        )

      let signedTxBytes = await client.eth_signTransaction(unsignedTx)
      let signedTx = rlp.decode(signedTxBytes, Transaction)
      check signer == signedTx.recoverSender().expect("valid signature") # verified

      let txHash = await client.eth_sendTransaction(unsignedTx)
      check txHash == keccak256(signedTxBytes)

    test "eth_sendRawTransaction":
      let unsignedTx = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(contractAddress),
        gas: Opt.some(w3Qty(100001'u)),
        gasPrice: Opt.none(UInt256),
        value: Opt.some(100.u256),
        nonce: Opt.some(5.Quantity)
        )

      let signedTxBytes = await client.eth_signTransaction(unsignedTx)
      let signedTx = rlp.decode(signedTxBytes, Transaction)
      check signer == signedTx.recoverSender().expect("valid signature") # verified

      let txHash = await client.eth_sendRawTransaction(signedTxBytes)
      check txHash == keccak256(signedTxBytes)

      let
        blobTx = env.makeBlobTx(6)
        blobTxBytes = rlp.encode(blobTx)
        blobTxHash = await client.eth_sendRawTransaction(blobTxBytes)
        expected = computeRlpHash(blobTx.tx) # use inner tx hash
      check expected == blobTxHash # should return inner tx hash

    test "eth_signTransaction, eth_sendTransaction without from":
      let args = TransactionArgs(to: Opt.some(contractAddress))
      expect RpcResponseError:
        discard await client.eth_signTransaction(args)
      expect RpcResponseError:
        discard await client.eth_sendTransaction(args)

    test "eth_signTransaction without nonce uses the pending nonce":
      let
        args = TransactionArgs(
          `from`: Opt.some(signer),
          to: Opt.some(contractAddress),
          gas: Opt.some(w3Qty(100000'u)),
          value: Opt.some(100.u256))
        pending = await client.eth_getTransactionCount(signer, blockId("pending"))
        signedTx = rlp.decode(await client.eth_signTransaction(args), Transaction)
      check signedTx.nonce == AccountNonce(pending)

    test "eth_call":
      let ec = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(contractAddress),
        gas: Opt.some(w3Qty(100000'u)),
        gasPrice: Opt.none(UInt256),
        value: Opt.some(100.u256)
        )

      let res = await client.eth_call(ec, "latest")
      check res == hexToSeqByte("deadbeef")

    test "eth_call runs in the context of the requested block":
      let ec = TransactionArgs(
        to: Opt.some(blockNumberAddress),
        gas: Opt.some(w3Qty(100000'u)))
      let head = await client.eth_blockNumber()
      check uint64(head) > 0
      let res = await client.eth_call(ec, "latest")
      check UInt256.fromBytesBE(res) == u256(uint64(head))
      let genesis = await client.eth_call(ec, "earliest")
      check UInt256.fromBytesBE(genesis) == 0.u256

    test "eth_call gas is capped at the RPC gas cap":
      # The contract returns the gas left (GAS opcode): the gas limit minus the
      # intrinsic gas and the GAS opcode itself.
      const capped = (DEFAULT_RPC_GAS_CAP - 21_000 - 2).u256
      # No gas given: the cap is the default
      var ec = TransactionArgs(to: Opt.some(gasLeftAddress))
      check UInt256.fromBytesBE(await client.eth_call(ec, "latest")) == capped

      ec.gas = Opt.some(w3Qty(2 * DEFAULT_RPC_GAS_CAP))
      check UInt256.fromBytesBE(await client.eth_call(ec, "latest")) == capped

    test "eth_call base fee depends on the call fees":
      let
        latestBlock = await client.eth_getBlockByNumber("latest", false)
        baseFee = latestBlock.baseFeePerGas.get(0.u256)
      check baseFee > 0.u256

      # Without fees the call sees a zero base fee.
      var ec = TransactionArgs(to: Opt.some(baseFeeAddress))
      let free = await client.eth_call(ec, "latest")
      check UInt256.fromBytesBE(free) == 0.u256

      # With a sufficient fee cap the call sees the block base fee.
      ec.`from` = Opt.some(signer)
      ec.maxFeePerGas = Opt.some(baseFee)
      let paid = await client.eth_call(ec, "latest")
      check UInt256.fromBytesBE(paid) == baseFee

      # A fee cap below the base fee is rejected.
      ec.maxFeePerGas = Opt.some(1.u256)
      expect RpcResponseError:
        discard await client.eth_call(ec, "latest")

    test "eth_estimateGas with zero EIP-1559 fees at a positive base fee":
      let latestBlock = await client.eth_getBlockByNumber("latest", false)
      check latestBlock.baseFeePerGas.get(0.u256) > 0.u256
      let ec = TransactionArgs(
        to: Opt.some(extraAddress),
        maxFeePerGas: Opt.some(0.u256),
        maxPriorityFeePerGas: Opt.some(0.u256),
        value: Opt.some(100.u256))
      let res = await client.eth_estimateGas(ec)
      check res == w3Qty(21000'u64)
    test "eth_call revert is error code 3 with revert data":
      let ec = TransactionArgs(
        to: Opt.some(revertAddress),
        gas: Opt.some(w3Qty(100000'u)))
      try:
        discard await client.eth_call(ec, "latest")
        check false
      except RpcResponseError as exc:
        check exc.code == 3
        check exc.msg == "execution reverted"
        check exc.data == JsonString("\"0xdeadbeef\"")

    test "eth_call out of gas is an error":
      let ec = TransactionArgs(
        to: Opt.some(contractAddress),
        gas: Opt.some(w3Qty(21_001'u)))
      try:
        discard await client.eth_call(ec, "latest")
        check false
      except RpcResponseError as exc:
        check exc.code == -32000

    test "eth_call gas below the calldata floor is an error":
      # 1000 zero bytes: intrinsic gas 25000, calldata floor 31000
      var ec = TransactionArgs(
        to: Opt.some(extraAddress),
        gas: Opt.some(w3Qty(25_000'u)),
        input: Opt.some(newSeq[byte](1000)))
      expect RpcResponseError:
        discard await client.eth_call(ec, "latest")

      ec.gas = Opt.some(w3Qty(31_000'u))
      check (await client.eth_call(ec, "latest")).len == 0

    test "eth_call contract creation returns the created code":
      # PUSH4 0xdeadbeef PUSH1 0 MSTORE PUSH1 4 PUSH1 28 RETURN
      let ec = TransactionArgs(
        `from`: Opt.some(signer),
        gas: Opt.some(w3Qty(100000'u)),
        input: Opt.some(hexToSeqByte("63deadbeef6000526004601cf3")))
      let res = await client.eth_call(ec, "latest")
      check res == hexToSeqByte("deadbeef")

    test "eth_estimateGas rejected contract code is not error data":
      # PUSH4 0xef000000 PUSH1 0 MSTORE PUSH1 4 PUSH1 28 RETURN
      let ec = TransactionArgs(
        `from`: Opt.some(signer),
        input: Opt.some(hexToSeqByte("63ef0000006000526004601cf3")))
      try:
        discard await client.eth_estimateGas(ec)
        check false
      except RpcResponseError as exc:
        check exc.data == JsonString("")

    test "eth_estimateGas":
      let ec = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(extraAddress),
        gas: Opt.some(w3Qty(42000'u)),
        gasPrice: Opt.some(100.u256),
        value: Opt.some(100.u256)
        )

      let res = await client.eth_estimateGas(ec)
      check res == w3Qty(21000'u64)

    test "eth_estimateGas at the requested block":
      # The signer starts with exactly oneETH and spends some of it later, so
      # only genesis can afford this transfer plus its 21000 gas.
      let
        gasPrice = 30_000_000_000'u64
        value = oneETH - (21000'u64 * gasPrice).u256
        args = %*{
          "from": signer.to0xHex,
          "to": extraAddress.to0xHex,
          "gasPrice": "0x" & gasPrice.toHex,
          "value": "0x" & value.toHex,
        }
      for blk in [%"earliest", %"0x0", %(env.com.genesisHash.to0xHex)]:
        let res = await client.call("eth_estimateGas", %[args, blk], EthJson)
        check EthJson.decode(res.string, Quantity) == w3Qty(21000'u64)

      expect RpcResponseError:
        discard await client.call("eth_estimateGas", %[args, %"latest"], EthJson)
      expect RpcResponseError:
        discard await client.call("eth_estimateGas", %[args], EthJson)

    test "eth_call and eth_createAccessList default to latest":
      let
        args = %*{"to": contractAddress.to0xHex}
        call = await client.call("eth_call", %[args], EthJson)
        accessList = await client.call("eth_createAccessList", %[args], EthJson)
        latestCall = await client.call("eth_call", %[args, %"latest"], EthJson)
        latestAccessList =
          await client.call("eth_createAccessList", %[args, %"latest"], EthJson)
      check:
        call.string == latestCall.string
        accessList.string == latestAccessList.string

    test "blob fee without blob hashes and empty blob hashes are rejected":
      const
        missingHashes = "blob transaction missing blob hashes"
        loneBlobFee = "maxFeePerBlobGas specified without blobVersionedHashes"
      let
        base = %*{
          "from": signer.to0xHex,
          "to": contractAddress.to0xHex,
          "gas": "0x30000",
        }
        hash = "0x0100000000000000000000000000000000000000000000000000000000000000"
      var
        loneCap = base.copy()
        nullHashesCap = base.copy()
        emptyHashes = base.copy()
        emptyHashesCap = base.copy()
        oneHashCap = base.copy()
      loneCap["maxFeePerBlobGas"] = %"0x3b9aca00"
      nullHashesCap["blobVersionedHashes"] = newJNull()
      nullHashesCap["maxFeePerBlobGas"] = %"0x3b9aca00"
      emptyHashes["blobVersionedHashes"] = %[]
      emptyHashesCap["blobVersionedHashes"] = %[]
      emptyHashesCap["maxFeePerBlobGas"] = %"0x3b9aca00"
      oneHashCap["blobVersionedHashes"] = %[%hash]
      oneHashCap["maxFeePerBlobGas"] = %"0x3b9aca00"

      for (args, msg) in [(loneCap, loneBlobFee), (nullHashesCap, loneBlobFee),
                          (emptyHashes, missingHashes), (emptyHashesCap, loneBlobFee)]:
        try:
          discard await client.call("eth_call", %[args, %"latest"], EthJson)
          check false
        except RpcResponseError as exc:
          check exc.code == -32000
          check exc.msg == "rpcCallEvm error: " & msg
        try:
          discard await client.call("eth_estimateGas", %[args, %"latest"], EthJson)
          check false
        except RpcResponseError as exc:
          check exc.code == -32000
          check exc.msg == msg

      let
        call = await client.call("eth_call", %[oneHashCap, %"latest"], EthJson)
        gas = await client.call("eth_estimateGas", %[oneHashCap, %"latest"], EthJson)
        al = parseJson(
          (await client.call("eth_createAccessList", %[oneHashCap, %"latest"], EthJson)).string)
      check EthJson.decode(call.string, seq[byte]) == hexToSeqByte("deadbeef")
      check EthJson.decode(gas.string, Quantity).uint64 > 21000'u64
      check al{"error"}.isNil or al["error"].kind == JNull

    test "eth_estimateGas includes EIP-7702 authorization intrinsic cost":
      let
        baseArgs = TransactionArgs(
          `from`: Opt.some(signer),
          to: Opt.some(extraAddress),
          gas: Opt.some(w3Qty(100000'u)),
          gasPrice: Opt.some(100.u256),
          value: Opt.some(100.u256),
        )
        auth = Authorization(
          chainId: env.chainId,
          address: extraAddress,
          nonce: 0.AccountNonce,
          yParity: 0'u8,
          r: 1.u256,
          s: 1.u256,
        )
        argsWithAuth = TransactionArgs(
          `from`: baseArgs.`from`,
          to: baseArgs.to,
          gas: baseArgs.gas,
          gasPrice: baseArgs.gasPrice,
          value: baseArgs.value,
          authorizationList: Opt.some(@[auth]),
        )

      let
        baseRes = await client.eth_estimateGas(baseArgs)
        authRes = await client.eth_estimateGas(argsWithAuth)
      check baseRes != authRes

    test "eth_estimateGas respects available funds with EIP-1559 fees":
      let
        latestTag = blockId(1'u64)
        latestBlock = await client.eth_getBlockByNumber(latestTag, false)
      doAssert latestBlock.baseFeePerGas.isSome()

      let
        baseFee = latestBlock.baseFeePerGas.get().truncate(GasInt)
        priorityFee = 1_000_000_000.GasInt
        actualPrice = baseFee + priorityFee
        hugeMaxFee = actualPrice * 50.GasInt
        gasBudget = 21_000'u64
        gasCost = actualPrice.uint64.u256 * gasBudget.u256
        balance = await client.eth_getBalance(signer, latestTag)
      doAssert balance > gasCost + 1.u256

      let spendValue = balance - gasCost - 1.u256
      let eip1559Args = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(extraAddress),
        value: Opt.some(spendValue),
        maxFeePerGas: Opt.some(hugeMaxFee.u256),
        maxPriorityFeePerGas: Opt.some(priorityFee.u256),
      )

      let res = await client.eth_estimateGas(eip1559Args)
      check res == w3Qty(gasBudget)

    test "eth_estimateGas insufficient funds returns error":
      let ec = TransactionArgs(
        `from`: Opt.some(extraAddress),
        to: Opt.some(signer),
        gas: Opt.some(w3Qty(21000'u)),
        gasPrice: Opt.some(1.u256),
        value: Opt.some(1.u256),
      )
      expect(CatchableError):
        discard await client.eth_estimateGas(ec)

    test "eth_estimateGas contract call with data uses full estimation(optimistic gas limit)":
      let ec = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(contractAddress),
        gas: Opt.some(w3Qty(100_000'u)),
        gasPrice: Opt.some(8.u256),
        value: Opt.some(8.u256),
        input: Opt.some(hexToSeqByte("0001020304")),
      )
      let res = await client.eth_estimateGas(ec)
      # gas should be 21k + call overhead
      check res > w3Qty(20999'u64)
      check res <= w3Qty(100_000'u64)

    test "eth_estimateGas CREATE2 deploy converges (no cross-trial state leak)":
      # Regression: each binary-search trial must run against pristine state.
      # A successful CREATE2 deploy in one trial otherwise leaks into later
      # trials (address collision -> revert), driving the estimate to the
      # ceiling instead of the true (small) requirement.
      let ec = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(create2Deployer),
        input: Opt.some(create2DeployInput),
      )
      # Sanity: the call itself succeeds and returns the 20-byte deployed address.
      let callRes = await client.eth_call(ec, "latest")
      check callRes.len == 20

      let res = await client.eth_estimateGas(ec)
      # A CREATE2 deploy of a 10-byte contract costs tens of thousands of gas,
      # well under the ceiling (block gas limit / 50M gas cap) returned by the bug.
      check res > w3Qty(20999'u64)
      check res < w3Qty(1_000_000'u64)

    test "eth_estimateGas is not capped at 2^24 before Osaka":
      let ec = TransactionArgs(
        `from`: Opt.some(signer),
        input: Opt.some(needsAboveTxGasCap))
      let res = await client.eth_estimateGas(ec)
      check res.uint64 > TX_MAX_GAS_LIMIT.uint64

    test "eth_getBlockByHash":
      let res = await client.eth_getBlockByHash(env.blockHash, true)
      check res.isNil.not
      check res.hash == env.blockHash
      for item in res.transactions:
        if item.tx.hash == env.contractTxHash:
          check item.tx.to.isNone
        else:
          check item.tx.to.isSome
      let res2 = await client.eth_getBlockByHash(env.txHash, true)
      check res2.isNil

    test "eth_getBlockByNumber":
      let res = await client.eth_getBlockByNumber("latest", true)
      check res.isNil.not
      check res.hash == env.blockHash
      let blk = env.chain.blockByHash(env.blockHash).expect("block exists")
      check res.size == w3Qty(uint64(rlp.encode(blk).len))

      expect RpcResponseError:
        discard await client.eth_getBlockByNumber($1, true)

    test "eth_getTransactionByHash":
      let res = await client.eth_getTransactionByHash(env.txHash)
      check res.isNil.not
      check res.blockNumber.get() == w3Qty(1'u64)
      let res2 = await client.eth_getTransactionByHash(env.blockHash)
      check res2.isNil

      # Contract creation tx should have null `to` field instead of zeroAddress
      let contractTx = await client.eth_getTransactionByHash(env.contractTxHash)
      check contractTx.isNil.not
      check contractTx.to.isNone

      # Mined EIP-155 legacy tx: chainId set, no yParity, gasPrice as paid.
      check res.chainId == Opt.some(env.chainId)
      check res.yParity.isNone
      check res.gasPrice == 30_000_000_000.u256

      # Pending typed tx: gasPrice is the max fee, yParity is set.
      let pendingTx = env.makeBlobTx(6)
      discard env.txPool.addTx(pendingTx) # no-op when an earlier test added it
      let pending = await client.eth_getTransactionByHash(computeRlpHash(pendingTx.tx))
      check pending.isNil.not
      check pending.blockNumber.isNone
      check pending.gasPrice == (10 ^ 9).u256
      check pending.yParity == Opt.some(w3Qty(uint64(pendingTx.tx.V)))
      check pending.yParity.get.uint64 <= 1

    test "eth_getTransactionByBlockHashAndIndex":
      let res = await client.eth_getTransactionByBlockHashAndIndex(env.blockHash, w3Qty(0'u64))
      check res.isNil.not
      check res.blockNumber.get() == w3Qty(1'u64)

      let res2 = await client.eth_getTransactionByBlockHashAndIndex(env.blockHash, w3Qty(3'u64))
      check res2.isNil

      let res3 = await client.eth_getTransactionByBlockHashAndIndex(env.txHash, w3Qty(3'u64))
      check res3.isNil

    test "eth_getTransactionByBlockNumberAndIndex":
      let res = await client.eth_getTransactionByBlockNumberAndIndex("latest", w3Qty(1'u64))
      check res.isNil.not
      check res.blockNumber.get() == w3Qty(1'u64)

      let res2 = await client.eth_getTransactionByBlockNumberAndIndex("latest", w3Qty(3'u64))
      check res2.isNil

    test "eth_getBlockReceipts":
      let recs = await client.eth_getBlockReceipts(blockId(1'u64))
      check recs.isSome
      if recs.isSome:
        let receipts = recs.get
        check receipts.len == 3
        check receipts[0].transactionIndex == 0.Quantity
        check receipts[1].transactionIndex == 1.Quantity

    test "debug_getRawReceipts":
      let
        rawReceipts = await client.debug_getRawReceipts(blockId(1'u64))
        receipts = await client.eth_getBlockReceipts(blockId(1'u64))

      check receipts.isSome
      if receipts.isSome:
        check rawReceipts.len == receipts.get.len

      for receipt in rawReceipts:
        check seq[byte](receipt).len > 0

    test "debug_getRawBlockAccessList":
      try:
        discard await client.call("debug_getRawBlockAccessList",
          %[%"latest"], EthJson)
        check false
      except RpcResponseError as exc:
        check:
          exc.code == -32000
          exc.msg == "`debug_getRawBlockAccessList` raised an exception"
          exc.data == JsonString("\"Resource not found\"")

      # Unknown block tag must raise an error.
      expect RpcResponseError:
        discard await client.call("debug_getRawBlockAccessList",
          %[%"0xabcdabcd"], EthJson)

    test "eth_getBlockReceipts with EIP-1898 object param":
      # blockHash object form (what go-ethereum's ethclient sends)
      let r1 = await client.call("eth_getBlockReceipts",
        %[%*{"blockHash": $env.blockHash}], EthJson)
      let recs1 = EthJson.decode(r1.string, Opt[seq[ReceiptObject]])
      check recs1.isSome
      check recs1.get.len == 3

      # blockHash with requireCanonical=false
      let r2 = await client.call("eth_getBlockReceipts",
        %[%*{"blockHash": $env.blockHash, "requireCanonical": false}], EthJson)
      let recs2 = EthJson.decode(r2.string, Opt[seq[ReceiptObject]])
      check recs2.isSome
      check recs2.get.len == 3

      # blockNumber object form
      let r3 = await client.call("eth_getBlockReceipts",
        %[%*{"blockNumber": "0x1"}], EthJson)
      let recs3 = EthJson.decode(r3.string, Opt[seq[ReceiptObject]])
      check recs3.isSome
      check recs3.get.len == 3

      # requireCanonical=true should fail
      expect RpcResponseError:
        discard await client.call("eth_getBlockReceipts",
          %[%*{"blockHash": $env.blockHash, "requireCanonical": true}], EthJson)

    test "eth_getTransactionReceipt":
      let res = await client.eth_getTransactionReceipt(env.txHash)
      check res.isNil.not
      check res.blockNumber == w3Qty(1'u64)

      let res2 = await client.eth_getTransactionReceipt(env.blockHash)
      check res2.isNil

    test "eth_getUncleByBlockHashAndIndex":
      let res = await client.eth_getUncleByBlockHashAndIndex(env.blockHash, w3Qty(0'u64))
      check res.isNil

      let res2 = await client.eth_getUncleByBlockHashAndIndex(env.blockHash, w3Qty(1'u64))
      check res2.isNil

      let res3 = await client.eth_getUncleByBlockHashAndIndex(env.txHash, w3Qty(0'u64))
      check res3.isNil

    test "eth_getUncleByBlockNumberAndIndex":
      let res = await client.eth_getUncleByBlockNumberAndIndex("latest", w3Qty(0'u64))
      check res.isNil

      let res2 = await client.eth_getUncleByBlockNumberAndIndex("latest", w3Qty(1'u64))
      check res2.isNil

    test "eth_getLogs range beyond head is invalid params":
      let head = await client.eth_blockNumber()
      for filterOptions in [
          FilterOptions(fromBlock: Opt.some(blockId(uint64(head) + 1))),
          FilterOptions(toBlock: Opt.some(blockId(uint64(head) + 1)))]:
        try:
          discard await client.eth_getLogs(filterOptions)
          check false
        except RpcResponseError as exc:
          check exc.code == -32602

    test "eth_getLogs by blockhash, no filters":
      let testHeader = getBlockHeader4514995()
      let testHash = testHeader.computeBlockHash
      let filterOptions = FilterOptions(
        blockHash: Opt.some(testHash),
        topics: @[]
      )
      let logs = await fixtureClient.eth_getLogs(filterOptions)

      check:
        len(logs) == 54

      var i = 0
      for l in logs:
        check:
          l.blockHash.isSome()
          l.blockHash.get() == testHash
          l.logIndex.get() == w3Qty(i.uint64)
        inc i

    test "receipt logIndex is the position of the log in the block":
      let recs = (await fixtureClient.eth_getBlockReceipts(
        blockId(getBlockHeader4514995().number))).get

      var logIndex = 0'u64
      for rec in recs:
        let single = await fixtureClient.eth_getTransactionReceipt(rec.transactionHash)
        check single.logs.len == rec.logs.len
        for i, log in rec.logs:
          check log.logIndex.get == w3Qty(logIndex)
          check single.logs[i].logIndex == log.logIndex
          inc logIndex
      check logIndex == 54

    test "eth_getLogs by blockhash, filter logs at specific positions":
      let testHeader = getBlockHeader4514995()
      let testHash = testHeader.computeBlockHash

      let topic = bytes32"0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
      let topic1 = bytes32"0x000000000000000000000000fdc183d01a793613736cd40a5a578f49add1772b"

      let filterOptions = FilterOptions(
        blockHash: Opt.some(testHash),
        topics: @[
          TopicOrList(kind: slkList, list: @[topic]),
          TopicOrList(kind: slkNull),
          TopicOrList(kind: slkList, list: @[topic1])
        ]
      )

      let logs = await fixtureClient.eth_getLogs(filterOptions)

      check:
        len(logs) == 1


    test "eth_getLogs by blockhash, filter logs at specific postions with or options":
      let testHeader = getBlockHeader4514995()
      let testHash = testHeader.computeBlockHash

      let topic = bytes32"0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
      let topic1 = bytes32"0xa64da754fccf55aa65a1f0128a648633fade3884b236e879ee9f64c78df5d5d7"

      let topic2 = bytes32"0x000000000000000000000000e16c02eac87920033ac72fc55ee1df3151c75786"
      let topic3 = bytes32"0x000000000000000000000000b626a5facc4de1c813f5293ec3be31979f1d1c78"



      let filterOptions = FilterOptions(
        blockHash: Opt.some(testHash),
        topics: @[
          TopicOrList(kind: slkList, list: @[topic, topic1]),
          TopicOrList(kind: slkList, list: @[topic2, topic3])
        ]
      )

      let logs = await fixtureClient.eth_getLogs(filterOptions)

      check:
        len(logs) == 2

    test "eth_getProof - Non existent account and storage slots":
      let blockData = await client.eth_getBlockByNumber("latest", true)

      block:
        # account doesn't exist
        let
          address = address"0x0000000000000000000000000000000000000004"
          proofResponse = await client.eth_getProof(address, @[], blockId(1'u64))
          storageProof = proofResponse.storageProof

        check:
          proofResponse.address == address
          verifyAccountLeafMissing(blockData.stateRoot, proofResponse)
          proofResponse.balance == 0.u256
          proofResponse.codeHash == zeroHash
          proofResponse.nonce == w3Qty(0.uint64)
          proofResponse.storageHash == zeroHash
          storageProof.len() == 0

      block:
        # account exists but requested slots don't exist
        let
          address = regularAcc
          slot1Key = 0.u256
          slot2Key = 1.u256
          proofResponse = await client.eth_getProof(address, @[slot1Key.to(Bytes32), slot2Key.to(Bytes32)], blockId(1'u64))
          storageProof = proofResponse.storageProof

        check:
          proofResponse.address == address
          verifyAccountLeafExists(blockData.stateRoot, proofResponse)
          proofResponse.balance == 2_000_000_000.u256
          proofResponse.codeHash == emptyCodeHash
          proofResponse.nonce == w3Qty(1.uint64)
          proofResponse.storageHash == emptyStorageHash
          storageProof.len() == 2
          storageProof[0].key == slot1Key
          storageProof[0].proof.len() == 0
          storageProof[0].value == 0.u256
          storageProof[1].key == slot2Key
          storageProof[1].proof.len() == 0
          storageProof[1].value == 0.u256

      block:
        # contract account with no storage slots
        let
          address = contractAccNoStorage
          slot1Key = 0.u256 # Doesn't exist
          proofResponse = await client.eth_getProof(address, @[slot1Key.to(Bytes32)], blockId(1'u64))
          storageProof = proofResponse.storageProof

        check:
          proofResponse.address == address
          verifyAccountLeafExists(blockData.stateRoot, proofResponse)
          proofResponse.balance == 0.u256
          proofResponse.codeHash == hash32"0x09044b55d7aba83cb8ac3d2c9c8d8bcadbfc33f06f1be65e8cc1e4ddab5f3074"
          proofResponse.nonce == w3Qty(0.uint64)
          proofResponse.storageHash == emptyStorageHash
          storageProof.len() == 1
          storageProof[0].key == slot1Key
          storageProof[0].proof.len() == 0
          storageProof[0].value == 0.u256

    test "eth_getProof - Existing accounts and storage slots":
      let blockData = await client.eth_getBlockByNumber("latest", true)

      block:
        # contract account with storage slots
        let
          address = contractAccWithStorage
          slot1Key = 0.u256
          slot2Key = 1.u256
          slot3Key = 2.u256 # Doesn't exist
          proofResponse = await client.eth_getProof(
            address,
            @[slot1Key.to(Bytes32), slot2Key.to(Bytes32), slot3Key.to(Bytes32)],
            blockId(1'u64),
          )
          storageProof = proofResponse.storageProof

        check:
          proofResponse.address == address
          verifyAccountLeafExists(blockData.stateRoot, proofResponse)
          proofResponse.balance == 1_000_000_000.u256
          proofResponse.codeHash == hash32"0x09044b55d7aba83cb8ac3d2c9c8d8bcadbfc33f06f1be65e8cc1e4ddab5f3074"
          proofResponse.nonce == w3Qty(2.uint64)
          proofResponse.storageHash == hash32"0x2ed06ec37dad4cd8c8fc1a1172d633a8973987fa6995b14a7c0a50c0e8d1a9c3"
          storageProof.len() == 3
          storageProof[0].key == slot1Key
          storageProof[0].proof.len() > 0
          storageProof[0].value == 1234.u256
          storageProof[1].key == slot2Key
          storageProof[1].proof.len() > 0
          storageProof[1].value == 2345.u256
          storageProof[2].key == slot3Key
          storageProof[2].proof.len() > 0
          storageProof[2].value == 0.u256
          verifySlotLeafExists(proofResponse.storageHash, storageProof[0])
          verifySlotLeafExists(proofResponse.storageHash, storageProof[1])
          verifySlotLeafMissing(proofResponse.storageHash, storageProof[2])

      block:
        # externally owned account
        let
          address = regularAcc
          proofResponse = await client.eth_getProof(address, @[], blockId(1'u64))
          storageProof = proofResponse.storageProof

        check:
          proofResponse.address == address
          verifyAccountLeafExists(blockData.stateRoot, proofResponse)
          proofResponse.balance == 2_000_000_000.u256
          proofResponse.codeHash == emptyCodeHash
          proofResponse.nonce == w3Qty(1.uint64)
          proofResponse.storageHash == emptyStorageHash
          storageProof.len() == 0

    test "eth_getProof - Multiple blocks":
      let blockData = await client.eth_getBlockByNumber("latest", true)

      block:
        # block 1 - account has balance, code and storage
        let
          address = contractAccWithStorage
          slot2Key = 1.u256
          proofResponse = await client.eth_getProof(address, @[slot2Key.to(Bytes32)], blockId(1'u64))
          storageProof = proofResponse.storageProof

        check:
          proofResponse.address == address
          verifyAccountLeafExists(blockData.stateRoot, proofResponse)
          proofResponse.balance == 1_000_000_000.u256
          proofResponse.codeHash == hash32"0x09044b55d7aba83cb8ac3d2c9c8d8bcadbfc33f06f1be65e8cc1e4ddab5f3074"
          proofResponse.nonce == w3Qty(2.uint64)
          proofResponse.storageHash == hash32"0x2ed06ec37dad4cd8c8fc1a1172d633a8973987fa6995b14a7c0a50c0e8d1a9c3"
          storageProof.len() == 1
          verifySlotLeafExists(proofResponse.storageHash, storageProof[0])

    test "eth_getProof - Storage key echo":
      const
        key63 = "0x" & repeat('0', 62) & "1"
        key64 = "0x" & repeat('0', 63) & "1"
        key64Upper = "0x" & repeat('0', 62) & "AB"
      let
        r = await client.call("eth_getProof", %[
          %(contractAccWithStorage.to0xHex),
          %[%key63, %key64, %"0x", %"0x01", %"0x1", %"0x1", %key64Upper],
          %"latest"], EthJson)
        storageProof = parseJson(r.string)["storageProof"]

      check:
        storageProof.len == 7
        storageProof[0]["key"].getStr == key64
        storageProof[1]["key"].getStr == key64
        storageProof[2]["key"].getStr == "0x0"
        storageProof[3]["key"].getStr == "0x1"
        storageProof[4]["key"].getStr == "0x1"
        storageProof[5]["key"].getStr == "0x1"
        storageProof[6]["key"].getStr == "0x" & repeat('0', 62) & "ab"
        storageProof[0]["value"].getStr == "0x929"
        storageProof[1]["value"].getStr == "0x929"
        storageProof[2]["value"].getStr == "0x4d2"
        storageProof[3]["value"].getStr == "0x929"
        storageProof[4] == storageProof[5]

    test "eth_getProof - Invalid storage keys":
      for key in ["0xzz", "0x" & repeat('0', 64) & "1", "01", ""]:
        try:
          discard await client.call("eth_getProof",
            %[%(contractAccWithStorage.to0xHex), %[%key], %"latest"], EthJson)
          check false
        except RpcResponseError as exc:
          check exc.code == -32602

    test "eth_getProof - 1024 storage keys":
      var keys = newJArray()
      for i in 0 ..< 1024:
        keys.add %("0x" & i.u256.toHex)
      let
        r = await client.call("eth_getProof",
          %[%(contractAccWithStorage.to0xHex), keys, %"latest"], EthJson)
        storageProof = parseJson(r.string)["storageProof"]
      check:
        storageProof.len == 1024
        storageProof[0]["key"].getStr == "0x0"
        storageProof[1023]["key"].getStr == "0x3ff"

    test "eth_getProof - Block below the base is pruned history":
      # The fixture node keeps state from its base block only.
      try:
        discard await fixtureClient.call("eth_getProof",
          %[%(regularAcc.to0xHex), %[], %"0x0"], EthJson)
        check false
      except RpcResponseError as exc:
        check:
          exc.code == 4444
          exc.msg == "Pruned history unavailable"

    test "debug_setHead":
      # The current head is a valid target
      let res = await client.call("debug_setHead", %[%"latest"], EthJson)
      check res.string == "true"

      # An unknown block cannot become the head
      expect RpcResponseError:
        discard await client.call("debug_setHead",
          %[%"0x0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"],
          EthJson)

      # Rewind to genesis: block 1 is discarded. This is the last test in
      # the suite because it is destructive.
      let res2 = await client.call("debug_setHead", %[%"0x0"], EthJson)
      check res2.string == "true"

      let bn = await client.eth_blockNumber()
      check bn == w3Qty(0'u64)

    env.close()
    waitFor fixtureClient.close()
    waitFor fixtureServer.closeWait()

  suite "Remote Procedure Calls - RPC gas cap":
    const gasCap = 100_000_000.GasInt
    var env = setupEnv(Prague, gasCap)
    env.generateBlock()
    let client = env.client

    test "eth_call gas is capped at the configured RPC gas cap":
      const capped = (gasCap - 21_000 - 2).u256
      var ec = TransactionArgs(to: Opt.some(gasLeftAddress))
      check UInt256.fromBytesBE(await client.eth_call(ec, "latest")) == capped

      ec.gas = Opt.some(w3Qty(2 * gasCap))
      check UInt256.fromBytesBE(await client.eth_call(ec, "latest")) == capped

    env.close()

  suite "Remote Procedure Calls - no RPC gas cap":
    var env = setupEnv(Prague, 0.GasInt)
    env.generateBlock()
    let client = env.client

    test "eth_call gas is not capped when the RPC gas cap is 0":
      var ec = TransactionArgs(to: Opt.some(gasLeftAddress))
      check UInt256.fromBytesBE(await client.eth_call(ec, "latest")) ==
        (high(uint64) div 2 - 21_000 - 2).u256

      ec.gas = Opt.some(w3Qty(2_000_000_000'u64))
      check UInt256.fromBytesBE(await client.eth_call(ec, "latest")) ==
        (2_000_000_000'u64 - 21_000 - 2).u256

    env.close()

  suite "Remote Procedure Calls - Cancun":
    var env = setupEnv(Cancun)
    env.generateBlock()
    let
      client = env.client
      com = env.com

    test "eth_config":
      let res = await client.eth_config()
      check res.current.chainId == com.chainId
      check res.current.activationTime.uint64 == 0'u64

      check res.current.contractsInConfig(cancunSystemContracts)

    test "eth_config object for Shanghai has an empty blob schedule":
      let config = com.populateConfigObject(Shanghai)
      check config.blobSchedule.max.uint64 == 0
      check config.blobSchedule.target.uint64 == 0
      check config.blobSchedule.baseFeeUpdateFraction.uint64 == 0

    env.close()

  suite "Remote Procedure Calls - Osaka":
    var env = setupEnv(Osaka)
    env.generateBlock()
    let client = env.client

    test "EVM gas used is counted before the refund":
      # PUSH1 PUSH1 and a warm SSTORE that clears the slot cost 2906. The
      # refund of 4800 is larger.
      check env.traceGasUsed(TransactionArgs(
        to: Opt.some(clearSlotAddress),
        gas: Opt.some(w3Qty(1_000_000'u64)),
        accessList: Opt.some(@[AccessPair(
          address: clearSlotAddress, storageKeys: @[default(Bytes32)])]))) ==
        (2906.GasInt, "")

    test "eth_estimateGas is capped at the EIP-7825 gas limit":
      var ec = TransactionArgs(
        `from`: Opt.some(signer),
        input: Opt.some(needsTxGasCap))
      check (await client.eth_estimateGas(ec)) == w3Qty(TX_MAX_GAS_LIMIT.uint64)

      # A request gas above the cap is valid, the cap is used in its place.
      ec.gas = Opt.some(w3Qty(2'u64 * TX_MAX_GAS_LIMIT.uint64))
      check (await client.eth_estimateGas(ec)) == w3Qty(TX_MAX_GAS_LIMIT.uint64)

    test "eth_estimateGas reverts when more than the EIP-7825 gas limit is needed":
      let ec = TransactionArgs(
        `from`: Opt.some(signer),
        input: Opt.some(needsAboveTxGasCap))
      try:
        discard await client.eth_estimateGas(ec)
        check false
      except RpcResponseError as exc:
        check exc.code == 3
        check exc.msg == "execution reverted"
        check exc.data == JsonString("\"0x" & "00".repeat(32) & "\"")

    test "eth_estimateGas is capped at the EIP-7825 gas limit with a refund":
      let ec = TransactionArgs(
        `from`: Opt.some(signer),
        input: Opt.some(needsTxGasCapWithRefund))
      check (await client.eth_estimateGas(ec)) == w3Qty(TX_MAX_GAS_LIMIT.uint64)

    test "eth_estimateGas of a transfer is unchanged":
      let ec = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(extraAddress),
        value: Opt.some(100.u256))
      check (await client.eth_estimateGas(ec)) == w3Qty(21000'u64)

    env.close()

  suite "Remote Procedure Calls - Amsterdam":
    var env = setupEnv(Amsterdam)
    env.generateBlock()
    let
      client = env.client
      com = env.com

    test "eth_call gets its whole gas limit as execution gas":
      # EIP-8037 caps the execution gas of a transaction at TX_MAX_GAS_LIMIT;
      # eth_call is not a transaction and has no such cap.
      var ec = TransactionArgs(
        to: Opt.some(gasLeftAddress),
        gas: Opt.some(w3Qty(1_000_000'u64)))
      let small = UInt256.fromBytesBE(await client.eth_call(ec, "latest"))
      ec.gas = Opt.some(w3Qty(40_000_000'u64))
      let large = UInt256.fromBytesBE(await client.eth_call(ec, "latest"))
      check large - small == 39_000_000.u256
      check large > TX_MAX_GAS_LIMIT.u256

    test "eth_estimateGas and eth_createAccessList keep the execution gas cap":
      let args = %*{"to": capCheckerAddress.to0xHex, "gas": "0x2625a00"}
      discard await client.call("eth_call", %[args, %"latest"], EthJson)
      try:
        discard await client.call("eth_estimateGas", %[args, %"latest"], EthJson)
        check false
      except RpcResponseError:
        discard
      let accessList =
        await client.call("eth_createAccessList", %[args, %"latest"], EthJson)
      check parseJson(accessList.string).hasKey("error")

    test "debug_getRawBlockAccessList - happy path":
      let r = await client.call("debug_getRawBlockAccessList",
        %[%"latest"], EthJson)
      let raw = EthJson.decode(r.string, seq[byte])
      check raw.len > 0

      let bal = ethBlockAccessList(raw)
      check rlp.encode(bal[]) == raw

    test "eth_config":
      let res = await client.eth_config()
      check res.current.chainId == com.chainId
      check res.current.activationTime.uint64 == 0'u64

      check res.current.contractsInConfig(amsterdamSystemContracts)

    test "EVM gas used excludes the state gas reservoir":
      # GAS PUSH1 MSTORE PUSH1 PUSH1 RETURN costs 17. Above TX_MAX_GAS_LIMIT
      # the rest of the gas limit goes to the state gas reservoir.
      check env.traceGasUsed(TransactionArgs(
        to: Opt.some(gasLeftAddress),
        gas: Opt.some(w3Qty(40_000_000'u64)))) == (17.GasInt, "")

    test "EVM gas used excludes the charges made before the frame runs":
      # With 300000 gas there is no state gas reservoir, so the new-account
      # and delegated-account charges come from execution gas before the
      # frame runs. The frame itself costs 0 (no code), 17 (gasLeftCode),
      # 18 (revertCode), 6 (PUSH1 PUSH1 REVERT) or 0 (STOP).
      let gas = Opt.some(w3Qty(300_000'u64))
      check env.traceGasUsed(TransactionArgs(
        `from`: Opt.some(signer), to: Opt.some(freshAddress),
        value: Opt.some(1.u256), gas: gas)) == (0.GasInt, "")
      check env.traceGasUsed(TransactionArgs(
        to: Opt.some(delegatedToGasLeft), gas: gas)) == (17.GasInt, "")
      let reverted = env.traceGasUsed(TransactionArgs(
        to: Opt.some(delegatedToRevert), gas: gas))
      check reverted[0] == 18 and reverted[1].len > 0
      let createReverted = env.traceGasUsed(TransactionArgs(
        `from`: Opt.some(signer), gas: gas,
        input: Opt.some(hexToSeqByte("60006000fd"))))
      check createReverted[0] == 6 and createReverted[1].len > 0
      check env.traceGasUsed(TransactionArgs(
        `from`: Opt.some(signer), gas: gas,
        input: Opt.some(hexToSeqByte("00")))) == (0.GasInt, "")

    test "EVM gas used when the frame or the charges before it fail":
      # A halt burns the whole frame, which starts after the new-account
      # charge.
      let halt = TransactionArgs(
        `from`: Opt.some(signer), gas: Opt.some(w3Qty(300_000'u64)),
        input: Opt.some(hexToSeqByte("fe")))
      let halted = env.traceGasUsed(halt)
      check halted[0] == env.evmGas(halt) - CREATE_ACCOUNT_STATE_GAS
      check halted[1].len > 0

      # The new-account charge does not fit, so the frame never starts.
      let noRoom = TransactionArgs(
        `from`: Opt.some(signer), to: Opt.some(freshAddress),
        value: Opt.some(1.u256), gas: Opt.some(w3Qty(60_000'u64)))
      check env.evmGas(noRoom) < CREATE_ACCOUNT_STATE_GAS
      let noRoomRes = env.traceGasUsed(noRoom)
      check noRoomRes[0] == env.evmGas(noRoom)
      check noRoomRes[1].len > 0

      # Two new authorities: the first is charged in full, then the account
      # write of the second fails after its new-account charge. go-ethereum
      # charges an authorization as one, so the frame gas is the gas left
      # before the second authorization.
      proc signedAuth(keyHex: string): Authorization =
        let key = PrivateKey.fromHex(keyHex).expect("valid key")
        result = Authorization(
          chainId: com.chainId, address: gasLeftAddress, nonce: 0.AccountNonce)
        let raw = sign(key, SkMessage(result.rlpHashForSigning().data)).toRaw()
        result.r = UInt256.fromBytesBE(raw.toOpenArray(0, 31))
        result.s = UInt256.fromBytesBE(raw.toOpenArray(32, 63))
        result.yParity = raw[64].uint8
      var withAuth = TransactionArgs(
        `from`: Opt.some(signer), to: Opt.some(gasLeftAddress),
        gas: Opt.some(w3Qty(1_000_000'u64)),
        authorizationList: Opt.some(@[
          signedAuth("45a915e4d060149eb4365960e6a7a45f334393093061116b197e3240065ff2d8"),
          signedAuth("6c2ecbf25a7bd2b2b1e3a4ccbdd3d6a2b07b48d5e30bf2d0e0bff2fb09ffd0a1")]))
      let
        intrinsic = 1_000_000'u64 - env.evmGas(withAuth)
        firstAuth = GasInt(
          CREATE_ACCOUNT_STATE_GAS + ACCOUNT_WRITE_8038 + AUTH_BASE_STATE_GAS)
        secondAuthGas = GasInt(CREATE_ACCOUNT_STATE_GAS + 5000)
      withAuth.gas = Opt.some(w3Qty(intrinsic + firstAuth + secondAuthGas))
      let authRes = env.traceGasUsed(withAuth)
      check authRes[0] == secondAuthGas
      check authRes[1].len > 0

      # The recipient new-account charge fails after one authorization.
      var authThenFresh = TransactionArgs(
        `from`: Opt.some(signer), to: Opt.some(freshAddress),
        value: Opt.some(1.u256), gas: Opt.some(w3Qty(1_000_000'u64)),
        authorizationList: Opt.some(@[
          signedAuth("45a915e4d060149eb4365960e6a7a45f334393093061116b197e3240065ff2d8")]))
      let freshIntrinsic = 1_000_000'u64 - env.evmGas(authThenFresh)
      authThenFresh.gas = Opt.some(w3Qty(freshIntrinsic + firstAuth + 1000))
      check env.traceGasUsed(authThenFresh)[0] == 1000

      # The delegated-account access does not fit.
      var delegated = TransactionArgs(
        to: Opt.some(delegatedToGasLeft), gas: Opt.some(w3Qty(1_000_000'u64)))
      let delegatedIntrinsic = 1_000_000'u64 - env.evmGas(delegated)
      delegated.gas = Opt.some(w3Qty(delegatedIntrinsic + 100))
      check env.traceGasUsed(delegated)[0] == 100

    test "parity top-level trace starts after the charges made before it":
      let create = TransactionArgs(
        `from`: Opt.some(signer), gas: Opt.some(w3Qty(300_000'u64)),
        input: Opt.some(hexToSeqByte("00")))
      let created = env.parityTrace(create)
      check created.action.createAction.gas.uint64 ==
        env.evmGas(create) - CREATE_ACCOUNT_STATE_GAS
      check created.result.get.createResult.gasUsed.uint64 == 0

      let noRoom = TransactionArgs(
        `from`: Opt.some(signer), to: Opt.some(freshAddress),
        value: Opt.some(1.u256), gas: Opt.some(w3Qty(60_000'u64)))
      let halted = env.parityTrace(noRoom)
      check halted.action.callAction.gas.uint64 == env.evmGas(noRoom)
      check halted.result.isNone
      check halted.error.isSome

    test "parity trace reports state gas apart from execution gas":
      const stateGas = STATE_GAS_STORAGE_SET.int64
      let setClear = env.parityTracer(TransactionArgs(
        to: Opt.some(setClearAddress), gas: Opt.some(w3Qty(300_000'u64))),
        {ttTrace, ttVmTrace})
      var stateGasCosts: seq[int64]
      for op in setClear.vmTrace.get.ops:
        stateGasCosts.add op.stateGasCost
      check stateGasCosts == @[0'i64, 0, stateGas, 0, 0, -stateGas, 0]
      check setClear.vmTrace.get.ops[^1].op == "STOP"
      check setClear.results[0].result.get.callResult.stateGasUsed ==
        Opt.some(0'i64)

      # The child pays the state gas from execution gas. The parent counts
      # it as state gas, not as execution gas.
      let args = TransactionArgs(
        to: Opt.some(callSetterAddress), gas: Opt.some(w3Qty(300_000'u64)))
      let
        nested = env.parityTracer(args, {ttTrace}).results
        (evmGasUsed, _) = env.traceGasUsed(args)
      check nested[1].action.callAction.stateGasReservoir ==
        Opt.some(Quantity(0))
      check nested[1].result.get.callResult.stateGasUsed == Opt.some(stateGas)
      check nested[0].result.get.callResult.stateGasUsed == Opt.some(stateGas)
      check nested[0].result.get.callResult.gasUsed.int64 + stateGas ==
        evmGasUsed.int64

      # A reverted frame keeps no state gas.
      let reverted = env.parityTrace(TransactionArgs(
        to: Opt.some(setRevertAddress), gas: Opt.some(w3Qty(300_000'u64))))
      check reverted.error == Opt.some("Reverted")
      check reverted.result.get.callResult.stateGasUsed == Opt.some(0'i64)

      # The charge for the delegated account is made before the frame runs.
      let delegated = env.parityTrace(TransactionArgs(
        to: Opt.some(delegatedToGasLeft), gas: Opt.some(w3Qty(300_000'u64))))
      check delegated.result.get.callResult.gasUsed.uint64 == 17

    test "parity trace reports the state gas reservoir":
      # With the execution gas cap, gas above it goes to the reservoir, which
      # pays for the SSTORE.
      let
        args = TransactionArgs(
          to: Opt.some(setterAddress), gas: Opt.some(w3Qty(40_000_000'u64)))
        tracer = env.parityTracer(args, {ttTrace, ttVmTrace},
          skipExecutionGasCap = false)
        action = tracer.results[0].action.callAction
        reservoir = action.stateGasReservoir.get.uint64
      check reservoir > 0
      check action.gas.uint64 + reservoir == env.evmGas(args)
      check tracer.vmTrace.get.ops[2].ex.get.stateUsed ==
        GasInt(reservoir - STATE_GAS_STORAGE_SET)

    test "parity vmTrace reports the state gas of a call that fails its precheck":
      # The new-account charge is refunded when the value transfer fails.
      let ops = env.parityTracer(TransactionArgs(
        to: Opt.some(sendUnfundedAddress), gas: Opt.some(w3Qty(300_000'u64))),
        {ttVmTrace}).vmTrace.get.ops
      check ops[7].op == "CALL"
      check ops[7].stateGasCost == CREATE_ACCOUNT_STATE_GAS.int64

    test "parity vmTrace reports no effects for the operation that halts":
      # SSTORE cannot pay its state gas from what is left of 60000 gas.
      let halted = env.parityTracer(TransactionArgs(
        to: Opt.some(setterAddress), gas: Opt.some(w3Qty(60_000'u64))),
        {ttTrace, ttVmTrace})
      let ops = halted.vmTrace.get.ops
      check ops[^1].op == "SSTORE"
      check ops[^1].ex.isNone
      check halted.results[0].result.isNone

    env.close()

rpcMain()
