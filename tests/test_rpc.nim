# Nimbus
# Copyright (c) 2018-2027 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except according to those terms.

import
  chronicles,
  std/[json, typetraits, math, strutils, sequtils],
  asynctest,
  web3/eth_api,
  stew/byteutils,
  json_rpc/[rpcserver, rpcclient],
  eth/[eip1559, rlp],
  eth/common/[transaction_utils, addresses],
  ../execution_api/engine_client,
  ../execution_chain/[constants, transaction, conf, version_info],
  ../execution_chain/db/core_db/memory_only,
  ../execution_chain/db/[ledger, storage_types],
  ../execution_chain/pruner/db_utils,
  ../execution_chain/sync/wire_protocol,
  ../execution_chain/core/[tx_pool, chain, block_import, pow/difficulty],
  ../execution_chain/core/pooled_txs_rlp,
  ../execution_chain/core/eip4844,
  ../execution_chain/utils/utils,
  ../execution_chain/[common, rpc],
  ../execution_chain/rpc/[rpc_types, rpc_utils, common as rpc_common, params, oracle],
  ../execution_chain/beacon/web3_eth_conv,
  ../execution_chain/core/gaslimit,
  ../execution_chain/evm/[state, types],
  ../execution_chain/networking/p2p,
  ../execution_chain/nimbus_desc,
  ./transaction/blobs as tblobs,
   ./shared_data/eip8282data,
   ./test_helpers,
   ./macro_assembler,
   ./test_block_fixture,
   ./proof_helpers

type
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
  revertCode = evmByteCode:
    Push4 "0xDEADBEEF"
    Push1 "0x00"
    Mstore
    Push1 "0x04"
    Push1 "0x1C"
    Revert
  revertAddress = address"0x000000000000000000000000000000000000beef"
  # Reads the balance of the address given as calldata
  balanceOfCode = evmByteCode:
    Push1 "0x00"
    CallDataLoad
    Balance
    Stop
  balanceOfAddress = address"0x00000000000000000000000000000000000000b4"
  # Init code that returns the balance of the zero address as the created code
  zeroBalanceCode = evmByteCode:
    Push1 "0x00"
    Balance
    Push1 "0x00"
    Mstore
    Push1 "0x20"
    Push1 "0x00"
    Return
  # Init code that loads the storage slot numbered by that balance
  zeroBalanceSlotCode = evmByteCode:
    Push1 "0x00"
    Balance
    Sload
    Stop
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
  discard chainDB.put(genericHashKey(header.computeBlockHash).toOpenArray, RlpBuf.encode(header).data())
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

proc close(txPool: TxPoolRef) =
  waitFor txPool.chain.flushBaseLoop()
  txPool.dispose()

proc close(env: TestEnv) =
  waitFor env.client.close()
  waitFor env.server.closeWait()
  env.txPool.close()

proc persistHeader(chainDB: CoreDbTxRef, header: Header) =
  let blockHash = header.computeBlockHash
  discard chainDB.put(genericHashKey(blockHash).toOpenArray, RlpBuf.encode(header).data())
  chainDB.addBlockNumberToHashLookup(header.number, blockHash)

proc persistLoglessParent(chainDB: CoreDbTxRef) =
  ## The header before the fixture block. Its receipts are not stored, but its
  ## empty bloom says that they hold no logs. It has the same transactions as
  ## the fixture block, so its body is stored as long as that one is.
  chainDB.persistHeader(Header(
    number: getBlockHeader4514995().number - 1,
    ommersHash: EMPTY_UNCLE_HASH,
    transactionsRoot: getBlockHeader4514995().txRoot,
    gasLimit: getBlockHeader4514995().gasLimit,
    receiptsRoot: EMPTY_UNCLE_HASH)) # any root but the empty one

proc persistBlockWithoutTxs(chainDB: CoreDbTxRef) =
  ## The header two before the fixture block. It has no transactions, and its
  ## withdrawals are not stored.
  chainDB.persistHeader(Header(
    number: getBlockHeader4514995().number - 2,
    ommersHash: EMPTY_UNCLE_HASH,
    transactionsRoot: EMPTY_ROOT_HASH,
    receiptsRoot: EMPTY_ROOT_HASH,
    baseFeePerGas: Opt.some(0.u256),
    withdrawalsRoot: Opt.some(EMPTY_UNCLE_HASH))) # any root but the empty one

proc setupFixtureNode(pruned = false): (TxPoolRef, RpcHttpServer, RpcHttpClient) =
  ## A node whose base is the fixture block, as era import leaves it. The FC
  ## serves blocks from disk only at or below base. With `pruned`, the body and
  ## receipts of that block are deleted as the background pruner does it.
  let
    com = setupCom(setupConfig().computeNetworkParams())
    txFrame = com.db.baseTxFrame().txFrameBegin()
  txFrame.persistBlockWithoutTxs()
  txFrame.persistLoglessParent()
  txFrame.persistFixtureBlock()
  txFrame.checkpoint(getBlockHeader4514995().number, skipSnapshot = true)
  com.db.persist(txFrame)
  if pruned:
    com.db.kvt.deleteBlockBodyAndReceiptsBe(getBlockHeader4514995())

  let server = newRpcHttpServerWithParams("127.0.0.1:0").valueOr:
    echo "Failed to create rpc server: ", error
    quit(QuitFailure)
  let txPool = TxPoolRef.new(ForkedChainRef.init(com))
  setupServerAPI(newServerAPI(txPool), server, new AccountsManager)
  setupDebugRpc(txPool, server)
  server.start()
  (txPool, server, setupClient(server.localAddress[0].port))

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

func blobTxArgs(data: BlobTxWrapData): TransactionArgs =
  TransactionArgs(
    `from`: Opt.some(signer),
    to: Opt.some(extraAddress),
    gas: Opt.some(w3Qty(21000'u)),
    maxFeePerGas: Opt.some(30_000_000_000.u256),
    maxPriorityFeePerGas: Opt.some(1.u256),
    maxFeePerBlobGas: Opt.some(1000.u256),
    blobVersionedHashes: Opt.some(data.hashes),
    blobs: Opt.some(data.blobs.mapIt(pooled_txs.KzgBlob(it.bytes))),
    commitments: Opt.some(data.commitments.mapIt(pooled_txs.KzgCommitment(it.bytes))),
    proofs: Opt.some(data.proofs.mapIt(pooled_txs.KzgProof(it.bytes))))

proc setupEnv(
    envFork: HardFork = MergeFork,
    gasCap = DEFAULT_RPC_GAS_CAP,
    baseDistance = 128'u64,
    persistBatchSize = 4'u64,
    osakaToAmsterdam = false,
): TestEnv =
  doAssert(envFork >= MergeFork)

  let
    conf  = setupConfig()
    params = conf.computeNetworkParams()

  params.genesis.alloc[contractAddress] = GenesisAccount(code: contractCode)
  params.genesis.alloc[blockNumberAddress] = GenesisAccount(code: blockNumberCode)
  params.genesis.alloc[baseFeeAddress] = GenesisAccount(code: baseFeeCode)
  params.genesis.alloc[gasLeftAddress] = GenesisAccount(code: gasLeftCode)
  params.genesis.alloc[balanceOfAddress] = GenesisAccount(code: balanceOfCode)
  params.genesis.alloc[revertAddress] = GenesisAccount(code: revertCode)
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
    if osakaToAmsterdam:
      params.genesis.alloc[BUILDER_DEPOSIT_CONTRACT_ADDRESS] = GenesisAccount(code: builderDepositRequestCode)
      params.genesis.alloc[BUILDER_EXIT_CONTRACT_ADDRESS] = GenesisAccount(code: builderExitRequestCode)
      params.config.amsterdamTime = Opt.some((params.genesis.timestamp.uint64 + 30'u64).EthTime)

  if envFork >= Amsterdam:
    params.config.amsterdamTime = Opt.some(0.EthTime)
    params.genesis.alloc[BUILDER_DEPOSIT_CONTRACT_ADDRESS] = GenesisAccount(code: builderDepositRequestCode)
    params.genesis.alloc[BUILDER_EXIT_CONTRACT_ADDRESS] = GenesisAccount(code: builderExitRequestCode)

  if envFork >= Bogota:
    params.config.bogotaTime = Opt.some(0.EthTime)

  if envFork >= Bogota2:
    params.config.bogota2Time = Opt.some(0.EthTime)

  let
    com   = setupCom(params)
    chain = ForkedChainRef.init(com, baseDistance, persistBatchSize)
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
  setupDebugRpc(txPool, server)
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

proc generateBlock(env: var TestEnv, parent = Opt.none(Hash32), timestamp = Opt.none(EthTime)) =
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
  xp.timestamp = timestamp.get(max(EthTime.now(), chain.latestHeader.timestamp + 1))

  let
    parentHash = parent.get(chain.latestHash)
    bundle = xp.assembleBlock(parentHash).valueOr:
      debugEcho error
      quit(QuitFailure)

  let blk = bundle.blk
  doAssert(blk.transactions.len == 3)

  # import block
  (waitFor chain.importBlock(blk)).isOkOr:
    debugEcho error.msg
    quit(QuitFailure)

  xp.removeNewBlockTxs(blk)

  env.txHash = computeTxHash(tx1)
  env.contractTxHash = computeTxHash(tx3)
  env.blockHash = blk.header.computeBlockHash
  chain.forkChoice(env.blockHash, zeroHash32, zeroHash32).expect("ok")

proc generateEmptyBlock(env: var TestEnv, parent = Opt.none(Hash32), timestamp = Opt.none(EthTime)) =
  let
    xp  = env.txPool
    chain = env.chain

  # generate block
  xp.prevRandao = prevRandao
  xp.feeRecipient = feeRecipient
  xp.timestamp = timestamp.get(max(EthTime.now(), chain.latestHeader.timestamp + 1))

  let
    parentHash = parent.get(chain.latestHash)
    bundle = xp.assembleBlock(parentHash).valueOr:
      debugEcho error
      quit(QuitFailure)

  let blk = bundle.blk
  doAssert(blk.transactions.len == 0)

  # import block
  (waitFor chain.importBlock(blk)).isOkOr:
    debugEcho error.msg
    quit(QuitFailure)

  env.blockHash = blk.header.computeBlockHash

proc generateTwoTipsBlock(env: var TestEnv, setHead = true, parent = Opt.none(Hash32), timestamp = Opt.none(EthTime)): Block =
  ## A block with one transfer with a low tip and five with a high tip. The
  ## first one creates an account, which costs state gas in Amsterdam.
  let
    acc = env.am[].getAccount(signer).tryGet()
    chain = env.chain

  for i in 0 .. 5:
    let tx = signTransaction(Transaction(
      txType: TxLegacy,
      chainId: env.chainId,
      nonce: AccountNonce(env.nonce),
      gasPrice: (if i == 0: 30_000_000_000 else: 40_000_000_000).u256,
      gasLimit: 400_000.GasInt,
      to: Opt.some(if i == 0: extraAddress else: contractAddress),
      value: 1.u256), acc.privateKey, eip155 = true)
    inc env.nonce
    env.txPool.addTx(tx).expect("transaction added")

  env.txPool.timestamp = timestamp.get(max(EthTime.now(), chain.latestHeader.timestamp + 1))
  let
    parentHash = parent.get(chain.latestHash)
    blk = env.txPool.assembleBlock(parentHash).expect("block").blk
  doAssert blk.transactions.len == 6
  doAssert (waitFor chain.importBlock(blk)).isOk
  if setHead:
    chain.forkChoice(
      blk.header.computeBlockHash, zeroHash32, zeroHash32).expect("ok")
  env.blockHash = blk.header.computeBlockHash
  blk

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
  bogotaSystemContracts = [
    BEACON_ROOTS_ADDRESS,
    DEPOSIT_CONTRACT_ADDRESS,
    CONSOLIDATION_REQUEST_PREDEPLOY_ADDRESS,
    HISTORY_STORAGE_ADDRESS,
    WITHDRAWAL_REQUEST_PREDEPLOY_ADDRESS,
    BUILDER_DEPOSIT_CONTRACT_ADDRESS,
    BUILDER_EXIT_CONTRACT_ADDRESS,
    BUILDER_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS,
    VALIDATOR_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS,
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

# nim-web3 still has the old result of this method, the bare bytes.
createSingleRpcSig(RpcClient, "eth_signTransactionObject", EthJson):
  proc eth_signTransaction(args: TransactionArgs): RpcSignTransactionResult

proc rpcMain*() =
  template checkError(call: untyped, expected: int) =
    try:
      discard await call
      check false
    except RpcResponseError as exc:
      check exc.code == expected

  suite "Remote Procedure Calls":
    var env = setupEnv(Prague)
    env.generateBlock()
    let
      client = env.client
      node = env.node
      com = env.com
      (fixturePool, fixtureServer, fixtureClient) = setupFixtureNode()
      (prunedPool, prunedServer, prunedClient) = setupFixtureNode(pruned = true)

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
      # The listener of this node is not started
      check not (await client.net_listening())

    test "net_listening does not depend on free peer slots":
      proc newNode(maxPeers: int): EthereumNode =
        newEthereumNode(
          KeyPair.random(newRng()[]),
          Opt.some(parseIpAddress("127.0.0.1")),
          Opt.none(Port), Opt.none(Port),
          networkId = com.networkId,
          maxPeers = maxPeers,
          bindUdpPort = Port(0),
          bindTcpPort = Port(0),
          bindIp = parseIpAddress("127.0.0.1"),
          enableDiscV5 = false)

      let
        conf = makeConfig(@["--network:" & genesisFile, "--max-peers:1"])
        listener = newNode(conf.maxPeers)
        dialer = newNode(1)
        listenerWire = listener.addEthHandlerCapability(env.txPool)
        dialerWire = dialer.addEthHandlerCapability(env.txPool)
        server = newRpcHttpServerWithParams("127.0.0.1:0").expect("rpc server")
        client = newRpcHttpClient()
      setupCommonRpc(listener, conf, com, server)
      server.start()
      await client.connect("127.0.0.1", server.localAddress[0].port, false)

      check not (await client.net_listening())

      listener.startListening()
      check await client.net_listening()

      # Take the only peer slot
      let port = listener.listeningServer.localAddress.port
      await dialer.connectToNode(ENode(
        pubkey: listener.keys.pubkey,
        address: enode.Address(
          ip: parseIpAddress("127.0.0.1"), tcpPort: port, udpPort: port)))
      let deadline = Moment.now() + 5.seconds
      while listener.numPeers == 0 and Moment.now() < deadline:
        await sleepAsync(10.milliseconds)
      check:
        listener.numPeers == conf.maxPeers
        await client.net_listening()

      listener.stopListening()
      check not (await client.net_listening())

      await client.close()
      await server.closeWait()
      await dialer.closeWait()
      await listener.closeWait()
      await dialerWire.stop()
      await listenerWire.stop()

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

    test "eth_getStorageValues without storage keys is invalid params":
      try:
        discard await client.call("eth_getStorageValues",
          %[%*{contractAccWithStorage.to0xHex: []}, %"latest"], EthJson)
        check false
      except RpcResponseError as exc:
        check exc.code == -32602

    test "eth_getStorageValues answers an empty key list next to a non-empty one":
      let r = await client.call("eth_getStorageValues",
        %[%*{contractAccWithStorage.to0xHex: [0.u256.to(Bytes32).to0xHex],
             contractAccNoStorage.to0xHex: []}, %"latest"], EthJson)
      let res = EthJson.decode(r.string, StorageValuesResponse)
      check res.list.len == 2
      check res.list[0].data == @[Bytes32(1234.u256.toBytesBE)]
      check res.list[1].address == contractAccNoStorage
      check res.list[1].data.len == 0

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

      env.txPool.removeTx(computeTxHash(tx))

    test "eth_getBlockTransactionCountByHash":
      let res = await client.eth_getBlockTransactionCountByHash(env.blockHash)
      check res == w3Qty(3'u64)

    test "eth_getBlockTransactionCountByHash - Unknown block":
      let res = await client.call("eth_getBlockTransactionCountByHash",
        %[%"0x0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"],
        EthJson)
      check res.string == "null"

    test "eth_getBlockTransactionCountByNumber":
      let res = await client.eth_getBlockTransactionCountByNumber(blockId(1'u64))
      check res == w3Qty(3'u64)

    test "eth_getBlockTransactionCountByNumber - Unknown block":
      let res = await client.call("eth_getBlockTransactionCountByNumber",
        %[%"0xabcdabcd"], EthJson)
      check res.string == "null"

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
      expect RpcResponseError:
        discard await client.eth_sign(contractAddress, "hello world".toBytes)

      # Verify the signatures with the ecrecover precompile, as a contract would.
      const ecRecoverAddress = address"0x0000000000000000000000000000000000000001"
      var vValues: set[byte]
      for msg in ["", "hello world", "gr\u00fc\u00dfe", "a", "b", "c", "d"]:
        let
          res = await client.eth_sign(signer, msg.toBytes)
          msgHash = await client.web3_sha3(
            ("\x19Ethereum Signed Message:\n" & $msg.len & msg).toBytes)
        check res.len == 65
        vValues.incl res[64]
        let
          input = @(msgHash.data) & res[64].u256.toBytesBE.toSeq & res[0 ..< 64]
          output = await client.eth_call(TransactionArgs(
            to: Opt.some(ecRecoverAddress), input: Opt.some(input)), "latest")
        check output == newSeq[byte](12) & @(signer.data)
      check vValues == {27'u8, 28'u8}

    test "eth_signTransaction, eth_sendTransaction":
      let unsignedTx = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(contractAddress),
        gas: Opt.some(w3Qty(100000'u)),
        gasPrice: Opt.none(UInt256),
        value: Opt.some(100.u256),
        nonce: Opt.some(4.Quantity)
        )

      let signedTxBytes = (await client.eth_signTransactionObject(unsignedTx)).raw
      let signedTx = rlp.decode(signedTxBytes, Transaction)
      check signer == signedTx.recoverSender().expect("valid signature") # verified

      let txHash = await client.eth_sendTransaction(unsignedTx)
      check txHash == keccak256(signedTxBytes)

    test "eth_signTransaction returns the raw transaction and its fields":
      let
        base = TransactionArgs(
          `from`: Opt.some(signer),
          to: Opt.some(contractAddress),
          gas: Opt.some(w3Qty(100000'u)),
          value: Opt.some(100.u256),
          nonce: Opt.some(7.Quantity),
          input: Opt.some(@[1'u8, 2, 3]))
        accessList = @[AccessPair(
          address: contractAddress, storageKeys: @[1.u256.to(Bytes32)])]
      var
        create = base
        accessListTx = base
        feeTx = base
        blobTx = base
        codeTx = base
      create.to = Opt.none(addresses.Address)
      accessListTx.accessList = Opt.some(accessList)
      feeTx.maxFeePerGas = Opt.some(30_000_000_000'u64.u256)
      feeTx.maxPriorityFeePerGas = Opt.some(2.u256)
      blobTx.maxFeePerGas = feeTx.maxFeePerGas
      blobTx.maxFeePerBlobGas = Opt.some(5.u256)
      blobTx.blobVersionedHashes = Opt.some(@[hash32"0x0100000000000000000000000000000000000000000000000000000000000001"])
      codeTx.maxFeePerGas = feeTx.maxFeePerGas
      codeTx.authorizationList = Opt.some(@[Authorization(
        chainId: env.chainId, address: contractAddress,
        r: 1.u256, s: 2.u256)])

      for (args, txType) in [(base, TxLegacy), (create, TxLegacy),
          (accessListTx, TxEip2930), (feeTx, TxEip1559),
          (blobTx, TxEip4844), (codeTx, TxEip7702)]:
        let
          signed = await client.eth_signTransactionObject(args)
          signedTx = rlp.decode(signed.raw, Transaction)
        check:
          signedTx.txType == txType
          signedTx.recoverSender().expect("valid signature") == signer
          signed.tx.`from` == signer
          signed.tx.hash == keccak256(signed.raw)
          # The fields are the ones of the raw transaction
          RlpBuf.encode(to(signed.tx, Transaction)) == signed.raw

    test "eth_sendRawTransaction":
      let unsignedTx = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(contractAddress),
        gas: Opt.some(w3Qty(100001'u)),
        gasPrice: Opt.none(UInt256),
        value: Opt.some(100.u256),
        nonce: Opt.some(5.Quantity)
        )

      let signedTxBytes = (await client.eth_signTransactionObject(unsignedTx)).raw
      let signedTx = rlp.decode(signedTxBytes, Transaction)
      check signer == signedTx.recoverSender().expect("valid signature") # verified

      let txHash = await client.eth_sendRawTransaction(signedTxBytes)
      check txHash == keccak256(signedTxBytes)

      let
        blobTx = env.makeBlobTx(3) # the head nonce: blob txs may not leave a gap
        blobTxBytes = RlpBuf.encode(blobTx)
        blobTxHash = await client.eth_sendRawTransaction(blobTxBytes)
        expected = computeTxHash(blobTx.tx) # use inner tx hash
      check expected == blobTxHash # should return inner tx hash

    test "eth_signTransaction, eth_sendTransaction without from":
      let args = TransactionArgs(to: Opt.some(contractAddress))
      expect RpcResponseError:
        discard await client.eth_signTransactionObject(args)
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
        signed = await client.eth_signTransactionObject(args)
      check signed.tx.nonce == pending

    test "eth_signTransaction, eth_sendTransaction with a chainId":
      var args = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(contractAddress),
        gas: Opt.some(w3Qty(100000'u)),
        value: Opt.some(100.u256),
        chainId: Opt.some(env.chainId))
      let signed = await client.eth_signTransactionObject(args)
      check signed.tx.chainId == Opt.some(env.chainId)

      for chainId in [0.u256, env.chainId + 1.u256, env.chainId + (1.u256 shl 64)]:
        args.chainId = Opt.some(chainId)
        let msg = "chainId does not match node's (have=" & $chainId &
          ", want=" & $env.chainId & ")"
        try:
          discard await client.eth_signTransactionObject(args)
          check false
        except RpcResponseError as exc:
          check msg in $exc.data
        try:
          discard await client.eth_sendTransaction(args)
          check false
        except RpcResponseError as exc:
          check msg in $exc.data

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

    test "eth_call, eth_estimateGas, eth_createAccessList with a chainId":
      var args = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(contractAddress))
      let
        output = await client.eth_call(args, "latest")
        gas = await client.eth_estimateGas(args)
        accessList = await client.eth_createAccessList(args, "latest")

      args.chainId = Opt.some(env.chainId)
      check:
        (await client.eth_call(args, "latest")) == output
        (await client.eth_estimateGas(args)) == gas
        (await client.eth_createAccessList(args, "latest")) == accessList

      for chainId in [0.u256, env.chainId + 1.u256, env.chainId + (1.u256 shl 64)]:
        args.chainId = Opt.some(chainId)
        let msg = "chainId does not match node's (have=" & $chainId &
          ", want=" & $env.chainId & ")"
        try:
          discard await client.eth_call(args, "latest")
          check false
        except RpcResponseError as exc:
          check exc.msg == "rpcCallEvm error: " & msg
        try:
          discard await client.eth_estimateGas(args)
          check false
        except RpcResponseError as exc:
          check exc.msg == msg
        try:
          discard await client.eth_createAccessList(args, "latest")
          check false
        except RpcResponseError as exc:
          check exc.msg == msg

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
        `from`: Opt.some(signer),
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

    test "revert without data is error code 3 with empty data":
      # PUSH1 0 PUSH1 0 REVERT
      let ec = TransactionArgs(
        `from`: Opt.some(signer),
        gas: Opt.some(w3Qty(100000'u)),
        input: Opt.some(hexToSeqByte("60006000fd")))
      try:
        discard await client.eth_call(ec, "latest")
        check false
      except RpcResponseError as exc:
        check exc.code == 3
        check exc.msg == "execution reverted"
        check exc.data == JsonString("\"0x\"")
      try:
        discard await client.eth_estimateGas(ec)
        check false
      except RpcResponseError as exc:
        check exc.code == 3
        check exc.msg == "execution reverted"
        check exc.data == JsonString("\"0x\"")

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
        check exc.code == -32000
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

    test "eth_createAccessList returns the access list of a failed call":
      # PUSH1 5 SLOAD, PUSH20 extraAddress BALANCE, PUSH1 0 PUSH1 0, then
      # RETURN or REVERT: both access the same state and use the same gas.
      let
        code = "600554" & "73" & extraAddress.toHex & "31" & "60006000"
        returns = TransactionArgs(
          `from`: Opt.some(signer),
          gas: Opt.some(w3Qty(100000'u)),
          input: Opt.some(hexToSeqByte(code & "f3")))
        reverts = TransactionArgs(
          `from`: Opt.some(signer),
          gas: Opt.some(w3Qty(100000'u)),
          input: Opt.some(hexToSeqByte(code & "fd")))
        expected = await client.eth_createAccessList(returns, "latest")
        res = await client.eth_createAccessList(reverts, "latest")
      check:
        expected.error.isNone
        expected.accessList.len == 2
        res.accessList == expected.accessList
        res.gasUsed == expected.gasUsed
        res.error == Opt.some("execution reverted")

    test "eth_createAccessList runs in the context of the requested block":
      # NUMBER SLOAD: the storage key is the block number
      let
        args = TransactionArgs(input: Opt.some(hexToSeqByte("4354")))
        head = await client.eth_blockNumber()
        latest = await client.eth_createAccessList(args, "latest")
        genesis = await client.eth_createAccessList(args, "earliest")
      check:
        uint64(head) > 0
        latest.accessList[0].storageKeys == @[uint64(head).u256.to(Bytes32)]
        genesis.accessList[0].storageKeys == @[0.u256.to(Bytes32)]

    test "eth_createAccessList base fee depends on the call fees":
      # BASEFEE SLOAD: the storage key is the base fee
      let
        latestBlock = await client.eth_getBlockByNumber("latest", false)
        baseFee = latestBlock.baseFeePerGas.get(0.u256)
      check baseFee > 0.u256

      var args = TransactionArgs(input: Opt.some(hexToSeqByte("4854")))
      let free = await client.eth_createAccessList(args, "latest")
      check free.accessList[0].storageKeys == @[0.u256.to(Bytes32)]

      args.`from` = Opt.some(signer)
      args.gas = Opt.some(w3Qty(100000'u))
      args.maxFeePerGas = Opt.some(baseFee)
      let paid = await client.eth_createAccessList(args, "latest")
      check paid.accessList[0].storageKeys == @[baseFee.to(Bytes32)]

    test "eth_createAccessList leaves out the valid EIP-7702 authorities":
      let
        key = PrivateKey.fromHex(
          "0x0101010101010101010101010101010101010101010101010101010101010101").expect("key")
        authority = key.toPublicKey.to(addresses.Address)

      proc signAuth(chainId: ChainId, nonce: AccountNonce): Authorization =
        result = Authorization(
          chainId: chainId, address: extraAddress, nonce: nonce)
        let sig = key.sign(result.rlpHashForSigning.data.SkMessage).toRaw
        result.r = UInt256.fromBytesBE(sig.toOpenArray(0, 31))
        result.s = UInt256.fromBytesBE(sig.toOpenArray(32, 63))
        result.yParity = sig[64]

      # The call reads the balance of the authority
      proc accessList(auth: Authorization): Future[AccessListResult] {.async.} =
        var calldata: array[32, byte]
        calldata[12..31] = authority.data
        await client.eth_createAccessList(TransactionArgs(
          to: Opt.some(balanceOfAddress),
          input: Opt.some(@calldata),
          authorizationList: Opt.some(@[auth])), "latest")

      # The nonce 5 does not match the state, but the authority is still warm
      for auth in [
          signAuth(env.chainId, 0), signAuth(0.u256, 0), signAuth(env.chainId, 5)]:
        let res = await accessList(auth)
        check:
          res.error.isNone
          res.accessList.len == 0

      # An authorization that is not valid does not warm its authority
      var badSignature = signAuth(env.chainId, 0)
      badSignature.yParity = 2
      for auth in [
          signAuth(env.chainId + 1.u256, 0),
          signAuth(env.chainId, high(AccountNonce)),
          badSignature]:
        let res = await accessList(auth)
        check:
          res.accessList.len == 1
          res.accessList[0].address == authority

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

    test "blob and set code transactions with missing fields are rejected":
      # Init code that returns empty code: PUSH0 PUSH0 RETURN
      let create = TransactionArgs(
        `from`: Opt.some(signer),
        gas: Opt.some(w3Qty(300000'u)),
        input: Opt.some(@[0x5f'u8, 0x5f, 0xf3]))
      check:
        (await client.eth_call(create, "latest")).len == 0
        (await client.eth_createAccessList(create, "latest")).error.isNone

      var blobTx, codeTx = create
      blobTx.blobVersionedHashes = Opt.some(@[
        hash32"0x0100000000000000000000000000000000000000000000000000000000000001"])
      codeTx.authorizationList = Opt.some(@[Authorization(
        chainId: env.chainId, address: contractAddress, r: 1.u256, s: 2.u256)])

      let call = TransactionArgs(
        `from`: Opt.some(signer),
        to: Opt.some(contractAddress),
        gas: Opt.some(w3Qty(300000'u)))
      var noHashesTx, noAuthTx = call
      noHashesTx.blobVersionedHashes = Opt.some(newSeq[VersionedHash]())
      noAuthTx.authorizationList = Opt.some(newSeq[Authorization]())

      for (args, msg) in [
          (blobTx, "blob transaction without a to address"),
          (codeTx, "set code transaction without a to address"),
          (noHashesTx, "blob transaction missing blob hashes"),
          (noAuthTx, "set code transaction missing authorizations")]:
        try:
          discard await client.eth_call(args, "latest")
          check false
        except RpcResponseError as exc:
          check exc.code == -32000
          check exc.msg == "rpcCallEvm error: " & msg
        try:
          discard await client.eth_estimateGas(args)
          check false
        except RpcResponseError as exc:
          check exc.code == -32000
          check exc.msg == msg
        try:
          discard await client.eth_createAccessList(args, "latest")
          check false
        except RpcResponseError as exc:
          check exc.msg == msg
        try:
          discard await client.eth_signTransactionObject(args)
          check false
        except RpcResponseError as exc:
          check msg in $exc.data
        try:
          discard await client.eth_sendTransaction(args)
          check false
        except RpcResponseError as exc:
          check msg in $exc.data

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

    test "eth_call, eth_estimateGas, eth_createAccessList with more value than the balance":
      let balance = await client.eth_getBalance(signer, "latest")
      # The sender has to have the value, also when the call has no fees
      for to in [Opt.some(extraAddress), Opt.none(addresses.Address)]:
        var args = TransactionArgs(
          `from`: Opt.some(signer), to: to, value: Opt.some(balance))
        check:
          (await client.eth_call(args, "latest")).len == 0
          (await client.eth_estimateGas(args)) >= w3Qty(21000'u64)
          (await client.eth_createAccessList(args, "latest")).error.isNone

        args.value = Opt.some(balance + 1.u256)
        let msg = "insufficient funds for transfer: have " & $balance &
          ", want " & $(balance + 1.u256)
        try:
          discard await client.eth_call(args, "latest")
          check false
        except RpcResponseError as exc:
          check exc.msg == "rpcCallEvm error: " & msg
        try:
          discard await client.eth_estimateGas(args)
          check false
        except RpcResponseError as exc:
          check exc.msg == msg
        try:
          discard await client.eth_createAccessList(args, "latest")
          check false
        except RpcResponseError as exc:
          check exc.msg == msg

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
      check res.size == w3Qty(uint64(RlpBuf.encode(blk).len))

      expect RpcResponseError:
        discard await client.eth_getBlockByNumber($1, true)

    test "eth_getHeaderByNumber":
      for tag in ["latest", "0x1"]:
        let res = await client.call("eth_getHeaderByNumber", %[%tag], EthJson)
        check parseJson(res.string){"hash"}.getStr == env.blockHash.to0xHex

      # No pending block, and the case of the tag does not matter
      for tag in ["pending", "Pending"]:
        let res = await client.call("eth_getHeaderByNumber", %[%tag], EthJson)
        check res.string == "null"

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
      let pendingTx = env.makeBlobTx(3)
      discard env.txPool.addTx(pendingTx) # no-op when an earlier test added it
      let pending = await client.eth_getTransactionByHash(computeTxHash(pendingTx.tx))
      check pending.isNil.not
      check pending.blockNumber.isNone
      check pending.gasPrice == (10 ^ 9).u256
      check pending.yParity == Opt.some(w3Qty(uint64(pendingTx.tx.V)))
      check pending.yParity.get.uint64 <= 1

    test "legacy transactions have a chainId only with EIP-155 signatures":
      # The fixture is a mainnet block with both kinds of legacy transactions.
      let
        number = getBlockHeader4514995().number
        blk = await fixtureClient.eth_getBlockByNumber(blockId(number), true)
      check blk.transactions.len == getBlockBody4514995().transactions.len

      var eip155, unprotected = 0
      for i, item in blk.transactions:
        let
          index = w3Qty(uint64(i))
          expected =
            if item.tx.v.uint64 in [27'u64, 28]:
              inc unprotected
              Opt.none(UInt256)
            else:
              inc eip155
              Opt.some(1.u256)
          byHash = await fixtureClient.eth_getTransactionByHash(item.tx.hash)
          byBlockHash = await fixtureClient.eth_getTransactionByBlockHashAndIndex(blk.hash, index)
          byBlockNumber = await fixtureClient.eth_getTransactionByBlockNumberAndIndex(blockId(number), index)
        check item.tx.chainId == expected
        check byHash.chainId == expected
        check byBlockHash.chainId == expected
        check byBlockNumber.chainId == expected
      check eip155 > 0
      check unprotected > 0

      # The signature decides, also when the chainId field is set without EIP-155.
      for tx in [
        Transaction(txType: TxLegacy, chainId: 1.u256, V: 27),
        Transaction(txType: TxLegacy, V: 35), # EIP-155 with chain id 0
      ]:
        check populateTransactionObject(tx).chainId.isNone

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

    test "debug_getRawBlock":
      let
        raw = await client.debug_getRawBlock(blockId(1'u64))
        blk = rlp.decode(seq[byte](raw), EthBlock)
      check:
        blk.header.computeBlockHash == env.blockHash
        blk.transactions.len == 3

    test "receipts and raw blocks that are not stored are pruned history":
      let header = getBlockHeader4514995()
      for id in [
          blockId(header.number),
          BlockTag(kind: bidHash, hash: header.computeBlockHash)]:
        checkError prunedClient.eth_getBlockReceipts(id), 4444
        checkError prunedClient.debug_getRawReceipts(id), 4444
        checkError prunedClient.debug_getRawBlock(id), 4444

      let txHash = computeTxHash(getBlockBody4514995().transactions[0])
      checkError prunedClient.eth_getTransactionReceipt(txHash), 4444

      # The body of the parent is stored, but its receipts are not
      let parent = blockId(header.number - 1)
      checkError fixtureClient.eth_getBlockReceipts(parent), 4444
      checkError fixtureClient.debug_getRawReceipts(parent), 4444
      let raw = await fixtureClient.debug_getRawBlock(parent)
      check rlp.decode(seq[byte](raw), EthBlock).transactions.len ==
        getBlockBody4514995().transactions.len

      # Only the withdrawals of the block without transactions are missing
      checkError fixtureClient.debug_getRawBlock(blockId(header.number - 2)), 4444

    test "blocks and transactions that are not stored are pruned history":
      let
        header = getBlockHeader4514995()
        number = blockId(header.number)
        hash = header.computeBlockHash
        txHash = computeTxHash(getBlockBody4514995().transactions[0])
      checkError prunedClient.eth_getBlockByHash(hash, false), 4444
      checkError prunedClient.eth_getBlockByNumber(number, true), 4444
      checkError prunedClient.eth_getBlockByNumber("latest", false), 4444
      checkError prunedClient.eth_getBlockTransactionCountByHash(hash), 4444
      checkError prunedClient.eth_getBlockTransactionCountByNumber(number), 4444
      checkError prunedClient.eth_getUncleCountByBlockHash(hash), 4444
      checkError prunedClient.eth_getUncleCountByBlockNumber(number), 4444
      checkError prunedClient.eth_getUncleByBlockHashAndIndex(hash, w3Qty(0'u64)), 4444
      checkError prunedClient.eth_getUncleByBlockNumberAndIndex(number, w3Qty(0'u64)), 4444
      checkError prunedClient.eth_getTransactionByBlockHashAndIndex(hash, w3Qty(0'u64)), 4444
      checkError prunedClient.eth_getTransactionByBlockNumberAndIndex(number, w3Qty(0'u64)), 4444
      checkError prunedClient.debug_getRawTransaction(txHash), 4444

      let raw = await fixtureClient.debug_getRawTransaction(txHash)
      check seq[byte](raw).len > 0

    test "a block without transactions whose withdrawals are not stored":
      # Its transactions are known to be none, but the block is not complete
      let number = blockId(getBlockHeader4514995().number - 2)
      checkError fixtureClient.eth_getBlockByNumber(number, false), 4444
      checkError fixtureClient.eth_getUncleCountByBlockNumber(number), 4444
      check:
        (await fixtureClient.eth_getBlockTransactionCountByNumber(number)) == w3Qty(0'u64)
        (await fixtureClient.eth_getTransactionByBlockNumberAndIndex(number, w3Qty(0'u64))).isNil

    test "unknown blocks and transactions are not pruned history":
      # Below the base and above the head
      for number in [1'u64, getBlockHeader4514995().number + 1]:
        let id = blockId(number)
        check:
          (await prunedClient.eth_getBlockByNumber(id, false)).isNil
          (await prunedClient.call("eth_getBlockTransactionCountByNumber",
            %[%("0x" & number.u256.toHex)], EthJson)).string == "null"
          (await prunedClient.call("eth_getUncleCountByBlockNumber",
            %[%("0x" & number.u256.toHex)], EthJson)).string == "null"
          (await prunedClient.eth_getUncleByBlockNumberAndIndex(id, w3Qty(0'u64))).isNil
          (await prunedClient.eth_getTransactionByBlockNumberAndIndex(id, w3Qty(0'u64))).isNil

      let unknown = env.txHash
      check:
        (await prunedClient.eth_getBlockByHash(unknown, false)).isNil
        (await prunedClient.call("eth_getBlockTransactionCountByHash",
          %[%unknown.to0xHex], EthJson)).string == "null"
        (await prunedClient.call("eth_getUncleCountByBlockHash",
          %[%unknown.to0xHex], EthJson)).string == "null"
        (await prunedClient.eth_getTransactionByBlockHashAndIndex(unknown, w3Qty(0'u64))).isNil
      checkError prunedClient.debug_getRawTransaction(unknown), -32000

      # The methods by number do not take a hash, even of a pruned block
      let byHash = BlockTag(
        kind: bidHash, hash: getBlockHeader4514995().computeBlockHash)
      check:
        (await prunedClient.eth_getBlockByNumber(byHash, false)).isNil
        (await prunedClient.call("eth_getUncleCountByBlockNumber",
          %[%byHash.hash.to0xHex], EthJson)).string == "null"

    test "blocks without transactions have no receipts to prune":
      for (c, number) in [
          (client, 0'u64), (prunedClient, getBlockHeader4514995().number - 2)]:
        let receipts = await c.eth_getBlockReceipts(blockId(number))
        check:
          receipts.isSome
          receipts.get(@[]).len == 0
          (await c.debug_getRawReceipts(blockId(number))).len == 0

      let genesis = await client.debug_getRawBlock(blockId(0'u64))
      check rlp.decode(seq[byte](genesis), EthBlock).header.number == 0

    test "receipts and raw blocks of unknown blocks are not pruned history":
      # Below the base, above the head, and an unknown hash
      for id in [
          blockId(1'u64),
          blockId(getBlockHeader4514995().number + 1),
          BlockTag(kind: bidHash, hash: env.txHash)]:
        check (await prunedClient.eth_getBlockReceipts(id)).isNone
        checkError prunedClient.debug_getRawReceipts(id), -32602
        checkError prunedClient.debug_getRawBlock(id), -32602

      check (await prunedClient.eth_getTransactionReceipt(env.txHash)).isNil

    test "eth_feeHistory rewards of a pruned block are pruned history":
      let
        header = getBlockHeader4514995()
        one = w3Qty(1'u64)
        median = Opt.some(@[50.0])
      # The body and the receipts are not stored
      checkError prunedClient.eth_feeHistory(one, blockId(header.number), median), 4444
      # The body of the parent is stored, but its receipts are not
      checkError fixtureClient.eth_feeHistory(one, blockId(header.number - 1), median), 4444
      # One such block in the range is enough
      checkError fixtureClient.eth_feeHistory(w3Qty(2'u64), "latest", median), 4444

      let stored = await fixtureClient.eth_feeHistory(one, "latest", median)
      check stored.reward.get(@[]).mapIt(it.len) == @[1]

      # The fees and the gas used come from the header
      let withoutRewards = await prunedClient.eth_feeHistory(
        one, "latest", Opt.none(seq[float64]))
      check:
        withoutRewards.reward.isNone
        withoutRewards.gasUsedRatio == stored.gasUsedRatio

      # The genesis block has no transactions, so nothing is missing
      let genesis = await client.eth_feeHistory(one, "earliest", median)
      check genesis.reward.get(@[]) == @[@[0.u256]]

    test "eth_feeHistory of zero blocks is empty":
      for percentiles in [%*[], %*[50.0]]:
        let res = await client.call("eth_feeHistory",
          %[%"0x0", %"latest", percentiles], EthJson)
        check parseJson(res.string) == %*{
          "oldestBlock": "0x0",
          "baseFeePerGas": [],
          "baseFeePerBlobGas": [],
          "gasUsedRatio": [],
          "blobGasUsedRatio": []}

    test "debug_getRawBlockAccessList - Block before Amsterdam":
      try:
        discard await client.call("debug_getRawBlockAccessList",
          %[%"latest"], EthJson)
        check false
      except RpcResponseError as exc:
        check:
          exc.code == -32001
          exc.msg == "Resource not found"

    test "eth_getBlockAccessList - Block before Amsterdam":
      try:
        discard await client.call("eth_getBlockAccessList", %[%"latest"], EthJson)
        check false
      except RpcResponseError as exc:
        check:
          exc.code == -32001
          exc.msg == "Resource not found"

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

    test "eth_getLogs over a missing block is pruned history":
      # The fixture node has no blocks between genesis and the fixture block.
      try:
        discard await fixtureClient.eth_getLogs(FilterOptions(
          fromBlock: Opt.some(blockId("earliest")),
          toBlock: Opt.some(blockId("latest"))))
        check false
      except RpcResponseError as exc:
        check:
          exc.code == 4444
          exc.msg == "Pruned history unavailable"

    test "eth_getLogs without the receipts is pruned history":
      let testHeader = getBlockHeader4514995()
      for filterOptions in [
          FilterOptions(blockHash: Opt.some(testHeader.computeBlockHash)),
          FilterOptions(
            fromBlock: Opt.some(blockId(testHeader.number)),
            toBlock: Opt.some(blockId(testHeader.number)))]:
        try:
          discard await prunedClient.eth_getLogs(filterOptions)
          check false
        except RpcResponseError as exc:
          check:
            exc.code == 4444
            exc.msg == "Pruned history unavailable"

    test "eth_getLogs does not need the receipts of blocks without a match":
      let testHeader = getBlockHeader4514995()

      # The bloom of the pruned block rules this address out
      let noMatch = await prunedClient.eth_getLogs(FilterOptions(
        blockHash: Opt.some(testHeader.computeBlockHash),
        address: AddressOrList(kind: slkSingle, single: extraAddress)))
      check noMatch.len == 0

      # The parent has receipts that are not stored, but no logs
      let logs = await fixtureClient.eth_getLogs(FilterOptions(
        fromBlock: Opt.some(blockId(testHeader.number - 1)),
        toBlock: Opt.some(blockId(testHeader.number))))
      check logs.len == 54

      # Neither genesis nor block 1 has logs, and genesis has no receipts
      let none = await client.eth_getLogs(FilterOptions(
        fromBlock: Opt.some(blockId("earliest")),
        toBlock: Opt.some(blockId("latest"))))
      check none.len == 0

    test "getLogsForRange stops at the head":
      let
        head = env.chain.latestNumber
        logs = env.chain.getLogsForRange(head, head + 5, FilterOptions())
      check logs == Opt.some(newSeq[FilterLog]())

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
          proofResponse.codeHash == zeroHash32
          proofResponse.nonce == w3Qty(0.uint64)
          proofResponse.storageHash == zeroHash32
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
    fixturePool.close()
    waitFor prunedClient.close()
    waitFor prunedServer.closeWait()
    prunedPool.close()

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

  suite "Remote Procedure Calls - blocks below the base":
    # Every generated block adds 3 wei to the zero address, so its balance shows
    # which state a call ran on: 3 at block 1, 6 at the base, 12 at the head.
    var env = setupEnv(Prague, baseDistance = 0, persistBatchSize = 1)
    let
      client = env.client
      chain = env.chain
      callArgs = %*{"data": zeroBalanceCode.to0xHex}
      accessListArgs = %*{"data": zeroBalanceSlotCode.to0xHex}
    var hashes: seq[Hash32]
    for _ in 1 .. 3:
      env.generateBlock()
      hashes.add env.blockHash

    # An empty sibling of block 4, left on a fork: the balance there is 9
    env.txPool.timestamp = chain.latestHeader.timestamp + 1
    let forkBlock = env.txPool.assembleBlock(chain.latestHash).expect("fork block").blk
    env.generateBlock()
    doAssert (waitFor chain.importBlock(forkBlock)).isOk
    let forkHash = forkBlock.header.computeBlockHash

    chain.forkChoice(env.blockHash, hashes[1], hashes[1]).expect("finalize block 2")
    waitFor chain.flushBaseLoop()
    doAssert chain.baseNumber == 2

    proc callBalance(blk: JsonNode): Future[UInt256] {.async.} =
      let res = await client.call("eth_call", %[callArgs, blk], EthJson)
      UInt256.fromBytesBE(hexToSeqByte(parseJson(res.string).getStr))

    proc accessListBalance(blk: JsonNode): Future[UInt256] {.async.} =
      let
        res = await client.call("eth_createAccessList", %[accessListArgs, blk], EthJson)
        slot = parseJson(res.string)["accessList"][0]["storageKeys"][0]
      UInt256.fromBytesBE(hexToSeqByte(slot.getStr))

    test "eth_call below the base does not run on the base state":
      for blk in [%"0x1", %(hashes[0].to0xHex)]:
        try:
          check (await callBalance(blk)) == 3.u256
        except RpcResponseError as exc:
          check exc.msg == "Historical data not available"

    test "eth_createAccessList below the base does not run on the base state":
      for blk in [%"0x1", %(hashes[0].to0xHex)]:
        try:
          check (await accessListBalance(blk)) == 3.u256
        except RpcResponseError as exc:
          check exc.msg == "Historical data not available"

    test "eth_call and eth_createAccessList from the base up":
      for (blk, balance) in [
          (%"0x2", 6.u256),
          (%"finalized", 6.u256),
          (%"safe", 6.u256),
          (%(hashes[1].to0xHex), 6.u256),
          (%"0x3", 9.u256),
          (%(forkHash.to0xHex), 9.u256),
          (%"0x4", 12.u256),
          (%"latest", 12.u256),
          (%"pending", 12.u256)]:
        check:
          (await callBalance(blk)) == balance
          (await accessListBalance(blk)) == balance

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

    test "eth_sendTransaction with one proof per blob":
      let
        txHash = await client.eth_sendTransaction(blobTxArgs(blobDataGenerator(1.BlobID, 2)))
        item = env.txPool.getItem(txHash).expect("transaction in the pool")
      check item.pooledTx.blobsBundle.wrapperVersion == WrapperVersionEIP4844

    env.close()

  suite "Remote Procedure Calls - fee history after a reorg":
    var env = setupEnv(Prague)
    let
      client = env.client
      chain = env.chain

    # Two blocks at number 1: an empty one and one with three transactions
    env.txPool.timestamp = EthTime.now()
    let
      emptyBlock = env.txPool.assembleBlock(chain.latestHash).expect("empty block").blk
      emptyHash = emptyBlock.header.computeBlockHash
    env.generateBlock()
    doAssert (waitFor chain.importBlock(emptyBlock)).isOk

    proc feeHistory(): Future[FeeHistoryResult] {.async.} =
      await client.eth_feeHistory(w3Qty(1'u64), blockId(1), Opt.some(@[50.0]))

    test "eth_feeHistory follows the head":
      let full = await feeHistory()
      check:
        full.gasUsedRatio[0] > 0.0
        full.reward.get[0][0] > 0.u256

      check chain.forkChoice(emptyHash, zeroHash32).isOk
      let empty = await feeHistory()
      check:
        empty.gasUsedRatio == @[0.0]
        empty.reward.get[0][0] == 0.u256

      check chain.forkChoice(env.blockHash, zeroHash32).isOk
      check (await feeHistory()) == full

    env.close()

  suite "Remote Procedure Calls - fee history gas":
    # From Amsterdam on, the gas used in the header is not the sum of the gas
    # used by the transactions.
    var
      pragueEnv = setupEnv(Prague)
      amsterdamEnv = setupEnv(Amsterdam)
    let
      pragueBlock = pragueEnv.generateTwoTipsBlock()
      amsterdamBlock = amsterdamEnv.generateTwoTipsBlock()

      londonParams = makeConfig(
        @["--network:tests/trace_compat/genesis.json"]).computeNetworkParams()
      london = londonParams.config.londonBlock.expect("London block")
      londonChain = ForkedChainRef.init(setupCom(londonParams))
    doAssert (waitFor importRlpBlocks(
      "tests/trace_compat/chain.rlp", londonChain, finalize = true)).isOk

    proc checkRewards(env: TestEnv, blk: Block, sameGas: bool) {.async.} =
      let
        receipts = env.chain.receiptsByBlockHash(
          blk.header.computeBlockHash).expect("receipts")
        receiptGas = receipts[^1].cumulativeGasUsed
        baseFee = blk.header.baseFeePerGas
        low = blk.transactions[0].effectiveGasTip(baseFee)
        high = blk.transactions[1].effectiveGasTip(baseFee)
        fees = await env.client.eth_feeHistory(
          w3Qty(1'u64), "latest", Opt.some(@[10.0, 75.0, 100.0]))
      check:
        (blk.header.gasUsed == receiptGas) == sameGas
        # The first transaction used less than three quarters of the gas
        receipts[0].cumulativeGasUsed * 4 < receiptGas * 3
        fees.reward.get(@[]) == @[@[low, high, high]]
        # The ratio is the one of the header
        abs(fees.gasUsedRatio[0] -
          blk.header.gasUsed.float64 / blk.header.gasLimit.float64) < 1e-9

    test "eth_feeHistory reward percentiles before Amsterdam":
      await checkRewards(pragueEnv, pragueBlock, sameGas = true)

    test "eth_feeHistory reward percentiles in Amsterdam use the receipt gas":
      await checkRewards(amsterdamEnv, amsterdamBlock, sameGas = false)

    test "eth_feeHistory next base fee before London":
      let
        header = londonChain.headerByNumber(london).expect("London header")
        oracle = Oracle.new(londonChain)
      check:
        header.baseFeePerGas == Opt.some(EIP1559_INITIAL_BASE_FEE)
        oracle.feeHistory(1, blockId(london - 1), []).expect("fees").
          baseFeePerGas == @[0.u256, EIP1559_INITIAL_BASE_FEE]
        oracle.feeHistory(1, blockId(london - 2), []).expect("fees").
          baseFeePerGas == @[0.u256, 0.u256]

    pragueEnv.close()
    amsterdamEnv.close()
    waitFor londonChain.flushBaseLoop()

  suite "Remote Procedure Calls - uncles":
    proc checkUncle(baseDistance: uint64, onDisk: bool) {.async.} =
      # Block 3 of this chain has one uncle
      let
        params = makeConfig(
          @["--network:tests/trace_compat/genesis.json"]).computeNetworkParams()
        chain = ForkedChainRef.init(
          setupCom(params), baseDistance, persistBatchSize = 1)
        server = newRpcHttpServerWithParams("127.0.0.1:0").expect("server")
      doAssert (await importRlpBlocks(
        "tests/trace_compat/chain.rlp", chain, finalize = true)).isOk
      await chain.flushBaseLoop()
      doAssert (chain.baseNumber >= 3) == onDisk

      let txPool = TxPoolRef.new(chain)
      setupServerAPI(newServerAPI(txPool), server, new AccountsManager)
      server.start()
      let client = newRpcHttpClient()
      await client.connect("127.0.0.1", server.localAddress[0].port, false)

      let
        blk = chain.blockByNumber(3).expect("block 3")
        blockHash = blk.header.computeBlockHash
        uncle = blk.uncles[0]
      for res in [
          await client.eth_getUncleByBlockHashAndIndex(blockHash, w3Qty(0'u64)),
          await client.eth_getUncleByBlockNumberAndIndex(blockId(3), w3Qty(0'u64))]:
        if res.isNil:
          fail()
          continue
        check:
          res.hash == uncle.computeBlockHash
          res.hash != blk.header.parentHash
          res.number == w3Qty(2'u64)
          res.parentHash == uncle.parentHash
          res.miner == uncle.coinbase
          res.stateRoot == uncle.stateRoot
          res.difficulty == uncle.difficulty
          res.size == Quantity(RlpBuf.encode(EthBlock(header: uncle)).len)
          res.transactions.len == 0
          res.uncles.len == 0

      check:
        (await client.eth_getUncleCountByBlockHash(blockHash)) == w3Qty(1'u64)
        (await client.eth_getUncleCountByBlockNumber(blockId(3))) == w3Qty(1'u64)
        (await client.eth_getUncleByBlockHashAndIndex(blockHash, w3Qty(1'u64))).isNil
        (await client.eth_getUncleByBlockNumberAndIndex(blockId(3), w3Qty(1'u64))).isNil

      if onDisk:
        # Missing uncles read back as an empty list
        doAssert chain.baseTxFrame.del(
          genericHashKey(blk.header.ommersHash).toOpenArray).isOk
        checkError client.eth_getUncleCountByBlockHash(blockHash), 4444
        checkError client.eth_getUncleCountByBlockNumber(blockId(3)), 4444
        checkError client.eth_getUncleByBlockHashAndIndex(blockHash, w3Qty(0'u64)), 4444
        checkError client.eth_getUncleByBlockNumberAndIndex(blockId(3), w3Qty(0'u64)), 4444

      await client.close()
      await server.closeWait()
      txPool.dispose()

    test "uncle of a block in memory":
      await checkUncle(baseDistance = 128, onDisk = false)

    test "uncle of a block on disk":
      await checkUncle(baseDistance = 0, onDisk = true)

  suite "Remote Procedure Calls - Osaka":
    var env = setupEnv(Osaka)
    env.generateBlock()
    let client = env.client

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

    test "eth_sendTransaction with cell proofs":
      let
        cellProofs = blobTxArgs(blobDataGenerator7594(1.BlobID, 2))
        blobProofs = blobTxArgs(blobDataGenerator(1.BlobID, 2))
      var missingProof = cellProofs
      missingProof.proofs.get.setLen(2 * CELLS_PER_EXT_BLOB - 1)

      for (args, msg) in [(blobProofs, $txErrorInvalidBlob),
                          (missingProof, "Incorrect number of proofs")]:
        try:
          discard await client.eth_sendTransaction(args)
          check false
        except RpcResponseError as exc:
          check msg in $exc.data

      let
        txHash = await client.eth_sendTransaction(cellProofs)
        item = env.txPool.getItem(txHash).expect("transaction in the pool")
      check item.pooledTx.blobsBundle.wrapperVersion == WrapperVersionEIP7594

    env.close()

  suite "Remote Procedure Calls - fork choice head 1":
    var env = setupEnv(Osaka, osakaToAmsterdam = true)
    let
      client = env.client
      chain = env.chain
      ts = chain.latestHeader().timestamp.uint64
    env.generateEmptyBlock(timestamp = Opt.some((ts + 1).EthTime)) # A1
    let block1Hash = env.blockHash
    env.generateBlock(timestamp = Opt.some((ts + 2).EthTime)) # A2
    env.generateEmptyBlock(parent = Opt.some(block1Hash), timestamp = Opt.some((ts + 3).EthTime)) # B2
    # reset nonce
    env.nonce = 0
    discard env.generateTwoTipsBlock(setHead = false, timestamp = Opt.some((ts + 35).EthTime)) # B3
    let latestHash = env.blockHash

    test "eth_blockNumber follow fcu head A":
      let res = await client.eth_blockNumber()
      check res == w3Qty(0x2'u64)

    test "eth_config follow fcu head A":
      let res = await client.eth_config()
      check res.current.activationTime.uint64 == 0'u64

    test "eth_gasPrice follow fcu head A":
      let res = await client.eth_gasPrice()
      check res.uint64 == 30000000100'u64

    test "eth_maxPriorityFeePerGasfollow fcu head A":
      let res = await client.eth_maxPriorityFeePerGas()
      check res.uint64 == 30000000093'u64

    test "eth_blockNumber follow fcu head B":
      chain.forkChoice(latestHash, zeroHash32, zeroHash32).expect("ok")
      let res = await client.eth_blockNumber()
      check res == w3Qty(0x3'u64)

    test "eth_config follow fcu head B":
      let res = await client.eth_config()
      check res.current.activationTime.uint64 == ts + 30'u64

    test "eth_gasPrice follow fcu head B":
      let res = await client.eth_gasPrice()
      check res.uint64 == 40000000000'u64

    test "eth_maxPriorityFeePerGasfollow fcu head B":
      let res = await client.eth_maxPriorityFeePerGas()
      check res.uint64 == 39999999993'u64

    env.close()

  suite "Remote Procedure Calls - fork choice head 2":
    var env = setupEnv(Prague)
    let
      client = env.client
      chain = env.chain
    env.generateBlock()
    let block1 = chain.headBlock.expect("block 1")
    env.generateBlock()
    let block2 = chain.headBlock.expect("block 2")

    # A sibling of block 1 with the same transactions, imported last
    var sibling = block1
    sibling.header.extraData = toExtraData([1'u8])
    doAssert (waitFor chain.importBlock(sibling)).isOk
    doAssert chain.latestHash == sibling.header.computeBlockHash

    test "transactions are looked up on the head chain":
      for blk in [block1, block2]:
        let
          txHash = computeTxHash(blk.transactions[0])
          blockHash = blk.header.computeBlockHash
          receipt = await client.eth_getTransactionReceipt(txHash)
          tx = await client.eth_getTransactionByHash(txHash)
        check:
          not receipt.isNil and receipt.blockHash == blockHash
          not tx.isNil and tx.blockHash == Opt.some(blockHash)

    test "block ranges reach the head":
      let logs = await client.eth_getLogs(FilterOptions(
        fromBlock: Opt.some(blockId(2)), toBlock: Opt.some(blockId(2))))
      check logs.len == 0

      let fees = await client.eth_feeHistory(w3Qty(1'u64), blockId(2), Opt.none(seq[float64]))
      check fees.oldestBlock == w3Qty(2'u64)

    test "an imported block is not used before the fork choice update":
      let
        acc = env.am[].getAccount(signer).tryGet()
        tx = env.makeTx(acc.privateKey, Opt.some(zeroAddress), 1.u256, 30_000_000_000'u64)
        txHash = computeTxHash(tx)
      check env.txPool.addTx(tx).isOk
      env.txPool.timestamp = block2.header.timestamp + 1
      let
        block3 = env.txPool.assembleBlock(block2.header.computeBlockHash).
          expect("block 3").blk
        blockHash = block3.header.computeBlockHash
      check:
        block3.transactions.len == 1
        (await chain.importBlock(block3)).isOk
      env.txPool.removeNewBlockTxs(block3)

      check:
        chain.latestNumber == 3
        (await client.eth_getTransactionReceipt(txHash)).isNil
        (await client.eth_getTransactionByHash(txHash)).isNil
      try:
        discard await client.eth_getLogs(
          FilterOptions(toBlock: Opt.some(blockId(3))))
        check false
      except RpcResponseError as exc:
        check exc.code == -32602

      check chain.forkChoice(blockHash, zeroHash32).isOk
      let receipt = await client.eth_getTransactionReceipt(txHash)
      check not receipt.isNil and receipt.blockHash == blockHash

    test "a transaction of the head chain that is still in the pool is not pending":
      # Only a new payload removes its transactions from the pool. A block that
      # the syncer imports does not.
      let
        acc = env.am[].getAccount(signer).tryGet()
        tx = env.makeTx(acc.privateKey, Opt.some(zeroAddress), 1.u256, 30_000_000_000'u64)
        txHash = tx.computeTxHash
        parent = chain.headHeader
      check env.txPool.addTx(tx).isOk
      env.txPool.timestamp = parent.timestamp + 1
      let
        blk = env.txPool.assembleBlock(parent.computeBlockHash).expect("block").blk
        blockHash = blk.header.computeBlockHash
      check:
        blk.transactions == @[tx]
        (await chain.importBlock(blk)).isOk

      # Before the fork choice update the block is not on the head chain
      let pending = await client.eth_getTransactionByHash(txHash)
      check not pending.isNil and pending.blockHash.isNone

      check:
        chain.forkChoice(blockHash, zeroHash32).isOk
        env.txPool.contains(txHash)
      let
        mined = await client.eth_getTransactionByHash(txHash)
        receipt = await client.eth_getTransactionReceipt(txHash)
      check:
        not mined.isNil and mined.blockHash == Opt.some(blockHash)
        not receipt.isNil and receipt.blockHash == blockHash

    env.close()

  suite "Remote Procedure Calls - Amsterdam":
    var env = setupEnv(Amsterdam)
    env.generateBlock()
    let
      client = env.client
      com = env.com

    test "debug_getRawBlockAccessList - happy path":
      let r = await client.call("debug_getRawBlockAccessList",
        %[%"latest"], EthJson)
      let raw = EthJson.decode(r.string, seq[byte])
      check raw.len > 0

      let bal = ethBlockAccessList(raw)
      check RlpBuf.encode(bal[]) == raw

    test "debug_getRawBlockAccessList - Unknown block":
      for unknown in [
          "0x0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
          "0xabcdabcd"]:
        try:
          discard await client.call("debug_getRawBlockAccessList",
            %[%unknown], EthJson)
          check false
        except RpcResponseError as exc:
          check:
            exc.code == -32001
            exc.msg == "Resource not found"

    test "eth_getBlockAccessList":
      let r = await client.call("eth_getBlockAccessList", %[%"latest"], EthJson)
      check r.string != "null"
      let bal = EthJson.decode(r.string, BlockAccessList)
      check bal.len > 0

    test "eth_getBlockAccessList - Pending block":
      let r = await client.call("eth_getBlockAccessList", %[%"pending"], EthJson)
      check r.string == "null"

    test "eth_getBlockAccessList - Unknown block":
      let r = await client.call("eth_getBlockAccessList",
        %[%"0x0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"],
        EthJson)
      check r.string == "null"

      let r2 = await client.call("eth_getBlockAccessList", %[%"0xabcdabcd"], EthJson)
      check r2.string == "null"

    test "eth_config":
      let res = await client.eth_config()
      check res.current.chainId == com.chainId
      check res.current.activationTime.uint64 == 0'u64

      check res.current.contractsInConfig(amsterdamSystemContracts)

    # Deletes the access list of the head block, so keep this test last.
    test "debug_getRawBlockAccessList - Missing access list":
      env.chain.txFrame(env.blockHash).del(
        blockHashToBlockAccessListKey(env.blockHash).toOpenArray).expect("ok")

      try:
        discard await client.call("debug_getRawBlockAccessList",
          %[%"latest"], EthJson)
        check false
      except RpcResponseError as exc:
        check:
          exc.code == -32001
          exc.msg == "Resource not found"

      # Once the block is finalized a missing access list means it was pruned.
      env.chain.latestFinalized.number = 1

      try:
        discard await client.call("debug_getRawBlockAccessList",
          %[%"latest"], EthJson)
        check false
      except RpcResponseError as exc:
        check:
          exc.code == 4444
          exc.msg == "Pruned history unavailable"

    env.close()

  suite "Remote Procedure Calls - Bogota":
    var env = setupEnv(Bogota)

    test "eth_config":
      let res = await env.client.eth_config()
      check res.current.chainId == env.com.chainId
      check res.current.contractsInConfig(bogotaSystemContracts)

    env.close()

  suite "Remote Procedure Calls - Bogota2":
    var env = setupEnv(Bogota2)
    let
      com = env.com
      tx = Transaction(
        txType: TxEip8141,
        sender: signer,
        frames: @[TransactionFrame(), TransactionFrame()])
      header = Header(number: 1, baseFeePerGas: Opt.some(7.u256))
      firstLog = Log(address: contractAddress, topics: @[default(Bytes32)])
      secondLog = Log(address: revertAddress, data: @[1'u8])

    proc frameTxReceipt(firstStatus, secondStatus: uint8): StoredReceipt =
      StoredReceipt(
        receiptType: Eip8141Receipt,
        cumulativeGasUsed: 100,
        payer: signer,
        frameReceipts: @[
          FrameReceipt(status: firstStatus, gasUsed: 30, stateGasUsed: 12, logs: @[firstLog]),
          FrameReceipt(status: secondStatus, gasUsed: 20, logs: @[secondLog])])

    test "eth_config":
      let res = await env.client.eth_config()
      check res.current.chainId == com.chainId
      check res.current.contractsInConfig(bogotaSystemContracts)

    test "a frame transaction receipt reports the logs of its frames":
      let res = populateReceipt(frameTxReceipt(1, 1), 100, tx, 0, 5, header, com)
      check res.status == Opt.some(Quantity(1))
      check res.logs.mapIt(it.address) == @[firstLog.address, secondLog.address]
      check res.logs.mapIt(it.logIndex) == @[Opt.some(Quantity(5)), Opt.some(Quantity(6))]
      check res.logsBloom == FixedBytes[256] calcLogsBloom(@[firstLog, secondLog])

    test "a frame transaction fails when one of its frames failed or was skipped":
      for status in [0'u8, 2]:
        let res = populateReceipt(frameTxReceipt(1, status), 100, tx, 0, 0, header, com)
        check res.status == Opt.some(Quantity(0))

    test "a frame receipt reports both gas dimensions and the logs of its frame":
      let frames = populateReceipt(frameTxReceipt(1, 1), 100, tx, 0, 5, header, com).frameReceipts.get
      check frames.mapIt(it.gasUsed) == @[Quantity(42), Quantity(20)]
      check frames.mapIt(it.executionGasUsed) == @[Quantity(30), Quantity(20)]
      check frames.mapIt(it.stateGasUsed) == @[Quantity(12), Quantity(0)]
      check frames.mapIt(it.logs.mapIt(it.logIndex)) ==
        @[@[Opt.some(Quantity(5))], @[Opt.some(Quantity(6))]]

    test "a frame transaction's effective gas price is its GASPRICE":
      var priced = tx
      priced.maxPriorityFeePerGas = 5.u256
      priced.maxFeePerGas = 1.u256
      let noBaseFee = Header(number: 1, baseFeePerGas: Opt.some(0.u256))
      check populateReceipt(frameTxReceipt(1, 1), 100, priced, 0, 0, noBaseFee, com)
        .effectiveGasPrice == 0.u256
      priced.maxFeePerGas = oneETH
      check populateReceipt(frameTxReceipt(1, 1), 100, priced, 0, 0, noBaseFee, com)
        .effectiveGasPrice == 5.u256

    test "a frame transaction carrying blobs reports its blob gas":
      var withBlob = tx
      withBlob.versionedHashes = @[default(VersionedHash)]
      let res = populateReceipt(frameTxReceipt(1, 1), 100, withBlob, 0, 0, header, com)
      check res.blobGasUsed == Opt.some(Quantity(GAS_PER_BLOB.uint64))
      check res.blobGasPrice == Opt.some(1.u256)
      check populateReceipt(frameTxReceipt(1, 1), 100, tx, 0, 0, header, com)
        .blobGasUsed.isNone

    test "a frame transaction object reports its fee budget and frame gas limits":
      var frameTx = tx
      frameTx.maxFeePerGas = 3.u256
      frameTx.frames[1] = TransactionFrame(mode: 2, gasLimit: 4, stateGasLimit: 5)
      frameTx.versionedHashes = @[default(VersionedHash)]
      let obj = populateTransactionObject(frameTx)
      check obj.maxFee == Opt.some(3.u256)
      check obj.frames.get()[1].executionGas == Quantity(4)
      check obj.frames.get()[1].stateGas == Quantity(5)
      check obj.blobVersionedHashes == Opt.some(frameTx.versionedHashes)

    test "frame call arguments carry the fee budget and the frame gas limits":
      let
        head = env.chain.latestHeader
        vmState = BaseVMState.new(head, head, com, env.chain.txFrame(head.computeBlockHash))
        args = TransactionArgs(
          frames: Opt.some(@[TransactionFrameObject(mode: Quantity(2), executionGas: Quantity(4), stateGas: Quantity(5))]),
          maxFee: Opt.some(3.u256),
          maxPriorityFeePerGas: Opt.some(1.u256))
        res = toTransaction(vmState, args, 0)
      defer: vmState.dispose()
      check res.isOk
      check res.value.maxFeePerGas == 3.u256
      check res.value.frames[0].gasLimit == 4
      check res.value.frames[0].stateGasLimit == 5
      # Frames have their own targets, so blobs do not require a `to` here
      var withBlob = args
      withBlob.blobVersionedHashes = Opt.some(@[default(VersionedHash)])
      check toTransaction(vmState, withBlob, 0).isOk
      let outOfRange = TransactionArgs(frames: Opt.some(@[TransactionFrameObject(mode: Quantity(0x102))]))
      check toTransaction(vmState, outOfRange, 0).isErr

    test "frame transaction gas sum wraps 1":
      let
        client = env.client
        args = TransactionArgs(
          `from`: Opt.some(address"0x1111111111111111111111111111111111111111"),
          frames: Opt.some(@[TransactionFrameObject(
            mode: Quantity(0),
            flags: Quantity(0),
            target: Opt.some(address"0x000000000000000000000000000000000000dead"),
            executionGas: Quantity(0x7e5'u64),
            stateGas: Quantity(0xffffffffffffc760'u64))]),
        )

      try:
        let res = await client.eth_call(args, "latest")
        discard res
        check false
      except RpcResponseError as exc:
        check exc.msg == "rpcCallEvm error: invalid tx: Derived gas limit exceeds TX_MAX_TOTAL_GAS_LIMIT"

    test "frame transaction gas sum wraps 2":
      let
        client = env.client
        args = TransactionArgs(
          `from`: Opt.some(address"0x1111111111111111111111111111111111111111"),
          frames: Opt.some(@[TransactionFrameObject(
            mode: Quantity(0),
            flags: Quantity(0),
            target: Opt.some(address"0x000000000000000000000000000000000000dead"),
            executionGas: Quantity(0),
            stateGas: Quantity(0xffffffffffffcf45'u64))]),
        )

      try:
        let res = await client.eth_call(args, "latest")
        discard res
        check false
      except RpcResponseError as exc:
        check exc.msg == "rpcCallEvm error: invalid tx: Derived gas limit exceeds TX_MAX_TOTAL_GAS_LIMIT"

    env.close()

rpcMain()
