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
  std/[math, times, importutils, sequtils, tables],
  eth/common/keys,
  results,
  unittest2,
  chronos,
  ./transaction/tx_sender,
  ./transaction/blobs,
  ./transaction/frame_proofs,
  ../execution_chain/db/core_db/memory_only,
  ../execution_chain/db/ledger,
  ../execution_chain/db/storage_types,
  ../execution_chain/core/chain,
  ../execution_chain/core/[eip4844, eip7702, eip8141, pooled_txs_rlp],
  ../execution_chain/core/validate,
  ../execution_chain/core/executor/process_transaction,
  ../execution_chain/[conf, transaction, constants],
  ../execution_chain/core/tx_pool,
  ../execution_chain/core/tx_pool/tx_desc {.all.},
  ../execution_chain/core/tx_pool/[tx_evictor, tx_item],
  ../execution_chain/transaction/call_types,
  ../execution_chain/core/pooled_txs,
  ../execution_chain/common/common,
  ../execution_chain/utils/utils,
  ./shared_data/eip8282data,
  ./macro_assembler


const
  genesisFile = "tests/customgenesis/merge.json"
  feeRecipient = address"0000000000000000000000000000000000000212"
  recipient = address"0000000000000000000000000000000000000213"
  recipient214 = address"0000000000000000000000000000000000000214"
  prevRandao = Bytes32 EMPTY_UNCLE_HASH
  contractCode = evmByteCode:
    PrevRandao   # VAL
    Push1 "0x11" # KEY
    Sstore       # OP
    Stop
  slot = 0x11.u256
  amount = 1000.u256
  withdrawalTriggerContract = address"00000961Ef480Eb55e80D19ad83579A64c007002"
  consolidationWithdrawalTrigger = address"0000BBdDc7CE488642fb579F8B00f3a590007251"
  triggerCode = hexToSeqByte(
    "0x3373fffffffffffffffffffffffffffffffffffffffe1460cb5760115f54807fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff146101f457600182026001905f5b5f82111560685781019083028483029004916001019190604d565b909390049250505036603814608857366101f457346101f4575f5260205ff35b34106101f457600154600101600155600354806003026004013381556001015f35815560010160203590553360601b5f5260385f601437604c5fa0600101600355005b6003546002548082038060101160df575060105b5f5b8181146101835782810160030260040181604c02815460601b8152601401816001015481526020019060020154807fffffffffffffffffffffffffffffffff00000000000000000000000000000000168252906010019060401c908160381c81600701538160301c81600601538160281c81600501538160201c81600401538160181c81600301538160101c81600201538160081c81600101535360010160e1565b910180921461019557906002556101a0565b90505f6002555f6003555b5f54807fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff14156101cd57505f5b6001546002828201116101e25750505f6101e8565b01600290035b5f555f600155604c025ff35b5f5ffd"
  )
  AccountEOA = 28
  AccountEOAInvalid = 17

type
  TestEnv = object
    com   : CommonRef
    chain : ForkedChainRef
    xp    : TxPoolRef
    sender: TxSender

  CustomTx = CustomTransactionData

proc initState(sender: TxSender, params: NetworkParams, envFork: HardFork) =
  doAssert envFork >= MergeFork

  let cc = params.config
  if envFork >= MergeFork:
    cc.mergeNetsplitBlock = Opt.some(0'u64)

  if envFork >= Shanghai:
    cc.shanghaiTime = Opt.some(0.EthTime)

  if envFork >= Cancun:
    cc.cancunTime = Opt.some(0.EthTime)
    let
      account = sender.getAccount(AccountEOA).address
      delegated = address"000000000000000000000000000000000000aaaa"

    params.genesis.alloc[account] = GenesisAccount(
      balance: 1000000000000000000.u256, # 1 ether
      nonce: 0,
      code: @(addressToDelegation(delegated)),
    )

  if envFork >= Prague:
    cc.pragueTime = Opt.some(0.EthTime)
    params.genesis.alloc[withdrawalTriggerContract] = GenesisAccount(
      balance: 0.u256,
      code: triggerCode
    )
    params.genesis.alloc[consolidationWithdrawalTrigger] = GenesisAccount(
      balance: 0.u256,
      code: triggerCode
    )

    let
      account = sender.getAccount(AccountEOA).address
      delegated = address"000000000000000000000000000000000000aaaa"

    params.genesis.alloc[account] = GenesisAccount(
      balance: 1000000000000000000.u256, # 1 ether
      nonce: 0,
      code: @(addressToDelegation(delegated)),
    )

    let
      invalidAccount = sender.getAccount(AccountEOAInvalid).address

    params.genesis.alloc[invalidAccount] = GenesisAccount(
      balance: 1000000000000000000.u256, # 1 ether
      nonce: 0,
      code: contractCode,
    )

  if envFork >= Osaka:
    cc.osakaTime = Opt.some(0.EthTime)

  if envFork >= Amsterdam:
    cc.amsterdamTime = Opt.some(0.EthTime)
    params.genesis.alloc[BUILDER_DEPOSIT_CONTRACT_ADDRESS] = GenesisAccount(code: builderDepositRequestCode)
    params.genesis.alloc[BUILDER_EXIT_CONTRACT_ADDRESS] = GenesisAccount(code: builderExitRequestCode)

  params.genesis.alloc[recipient] = GenesisAccount(code: contractCode)

proc initEnv(sender: TxSender, params: NetworkParams): TestEnv =
  let
    com    = CommonRef.new(newCoreDbRef DefaultDbMemory, params)
    chain  = ForkedChainRef.init(com)

  TestEnv(
    com   : com,
    chain : chain,
    xp    : TxPoolRef.new(chain),
    sender: sender
  )

proc close(env: TestEnv) =
  env.xp.dispose()
  waitFor env.chain.flushBaseLoop()

proc initParams(): NetworkParams =
  var
    config = makeConfig(
      @["--network:" & genesisFile]
    )

  config.computeNetworkParams()

proc initEnv(envFork: HardFork): TestEnv =
  let
    params = initParams()
    sender = TxSender.new(params, 30)

  initState(sender, params, envFork)
  initEnv(sender, params)

proc getBalance(txFrame: CoreDbTxRef, address: Address): UInt256 =
  let ledger = LedgerRef.init(txFrame)
  defer: ledger.dispose()
  ledger.getBalance(address)

template checkAddTx(xp, tx, errorCode) =
  let prevCount = xp.len
  let rc = xp.addTx(tx)
  check rc.isErr == true
  if rc.isErr:
    check rc.error == errorCode
  check xp.len == prevCount

template checkAddTx(xp, tx) =
  let expCount = xp.len + 1
  let rc = xp.addTx(tx)
  check rc.isOk == true
  if rc.isErr:
    debugEcho "ADD TX: ", rc.error
  check xp.len == expCount

template checkAddTxSupersede(xp, tx) =
  let prevCount = xp.len
  let rc = xp.addTx(tx)
  check rc.isOk == true
  if rc.isErr:
    debugEcho "ADD TX SUPERSEDE: ", rc.error
  check xp.len == prevCount

template checkAssembleBlock(xp, expCount: typed, optTxs = Opt.none(seq[TxItemRef])): auto =
  xp.timestamp = xp.timestamp + 1
  let rc = xp.assembleBlock(xp.chain.latestHash, txs = optTxs)
  check rc.isOk == true
  if rc.isErr:
    debugEcho "ASSEMBLE BLOCK: ", rc.error
  if rc.isOk:
    check rc.value.blk.transactions.len == expCount
  rc.get

template checkImportBlock(xp: TxPoolRef, bundle: AssembledBlock) =
  let rc = waitFor xp.chain.importBlock(bundle.blk)
  check rc.isOk == true
  if rc.isErr:
    debugEcho "IMPORT BLOCK: ", rc.error.msg

template checkImportBlock(xp: TxPoolRef, expCount: int, expRem: int) =
  let bundle = checkAssembleBlock(xp, expCount)
  checkImportBlock(xp, bundle)
  xp.removeNewBlockTxs(bundle.blk)
  check xp.len == expRem

template checkImportBlock(xp: TxPoolRef, expCount: int) =
  let bundle = checkAssembleBlock(xp, expCount)
  checkImportBlock(xp, bundle)

template checkImportBlock(xp: TxPoolRef, bundle: AssembledBlock, expRem: int) =
  checkImportBlock(xp, bundle)
  xp.removeNewBlockTxs(bundle.blk)
  check xp.len == expRem

proc createPooledTransactionWithBlob(
    mx: TxSender,
    acc: TestAccount,
    recipient: Address,
    amount: UInt256,
    nonce: AccountNonce
): PooledTransaction =
  # Create the transaction
  let
    tc = BlobTx(
      recipient: Opt.some(recipient),
      gasLimit: 100000.GasInt,
      gasTip: GasInt(10 ^ 9),
      gasFee: GasInt(10 ^ 9),
      blobGasFee: u256(1),
      blobCount: 1,
      blobID: 1,
    )

  let params = MakeTxParams(
    chainId: mx.chainId,
    key: acc.key,
    nonce: nonce,
  )

  makeTx(params, tc)

proc createPooledTransactionWithBlob7594(
    mx: TxSender,
    acc: TestAccount,
    recipient: Address,
    amount: UInt256,
    nonce: AccountNonce
): PooledTransaction =
  # Create the transaction
  let
    tc = BlobTx7594(
      recipient: Opt.some(recipient),
      gasLimit: 100000.GasInt,
      gasTip: GasInt(10 ^ 9),
      gasFee: GasInt(10 ^ 9),
      blobGasFee: u256(1),
      blobCount: 1,
      blobID: 2,
    )

  let params = MakeTxParams(
    chainId: mx.chainId,
    key: acc.key,
    nonce: nonce,
  )

  makeTx(params, tc)

proc makeTx(
  mx: TxSender,
  acc: TestAccount,
  recipient: Address,
  amount: UInt256,
  nonce: AccountNonce): PooledTransaction =
  let
    tc = BaseTx(
      gasLimit: 75000,
      recipient: Opt.some(recipient),
      amount: amount,
    )
  mx.makeTx(tc, acc, nonce)

suite "TxPool test suite":
  let
    env = initEnv(Cancun)
    xp = env.xp
    mx = env.sender
    chain = env.chain

  suiteTeardown:
    env.close()

  xp.prevRandao = prevRandao
  xp.feeRecipient = feeRecipient
  xp.timestamp = EthTime.now()

  test "Bad blob tx":
    let acc = mx.getAccount(7)
    let tc = BlobTx(
      txType: Opt.some(TxEip4844),
      gasLimit: 75000,
      recipient: Opt.some(acc.address),
      blobID: 0.BlobID
    )
    var ptx = mx.makeTx(tc, 0)
    var z = ptx.blobsBundle.blobs[0].data
    z[0] = not z[0]
    ptx.blobsBundle.blobs[0] = pooled_txs.KzgBlob z
    xp.checkAddTx(ptx, txErrorInvalidBlob)

  test "Bad chainId":
    let acc = mx.getAccount(1)
    let tc = BaseTx(
      gasLimit: 75000
    )
    var ptx = mx.makeTx(tc, 0)
    let ccid = ptx.tx.chainId
    let cid = Opt.some(ccid.not)
    ptx.tx = mx.customizeTransaction(acc, ptx.tx, CustomTx(chainId: cid))
    xp.checkAddTx(ptx, txErrorChainIdMismatch)

  test "Basic validation error, gas limit too low":
    let tc = BaseTx(
      gasLimit: 18000
    )
    let ptx = mx.makeTx(tc, 0)
    xp.checkAddTx(ptx, txErrorBasicValidation)

  test "EIP-2681 nonce at maximum rejected":
    let acc = mx.getAccount(23)
    let tc = BaseTx(
      gasLimit: 75000
    )
    var ptx = mx.makeTx(tc, acc, 0)
    ptx.tx = mx.customizeTransaction(acc, ptx.tx,
      CustomTx(nonce: Opt.some(high(uint64))))
    xp.checkAddTx(ptx, txErrorBasicValidation)

  test "Known tx":
    let tc = BaseTx(
      gasLimit: 75000
    )
    let ptx = mx.makeNextTx(tc)
    xp.checkAddTx(ptx)
    xp.checkAddTx(ptx, txErrorAlreadyKnown)
    # Peers identify it by its transaction hash
    check ptx.tx.computeWireHash == computeTxHash(ptx.tx)
    check xp.containsWireHash(computeTxHash(ptx.tx))
    xp.checkImportBlock(1, 0)
    check not xp.containsWireHash(computeTxHash(ptx.tx))

  test "nonce too small":
    let tc = BaseTx(
      gasLimit: 75000
    )
    let ptx = mx.makeNextTx(tc)
    xp.checkAddTx(ptx)
    xp.checkImportBlock(1, 0)
    xp.checkAddTx(ptx, txErrorNonceTooSmall)

  test "nonce gap after account nonce":
    let acc = mx.getAccount(13)
    let tc = BaseTx(
      gasLimit: 75000
    )
    let ptx1 = mx.makeTx(tc, acc, 1)
    xp.checkAddTx(ptx1)

    xp.checkImportBlock(0)

    let ptx0 = mx.makeTx(tc, acc, 0)
    xp.checkAddTx(ptx0)

    xp.checkImportBlock(2, 0)

  test "nonce gap in the middle of nonces":
    let acc = mx.getAccount(14)
    let tc = BaseTx(
      gasLimit: 75000
    )

    let ptx0 = mx.makeTx(tc, acc, 0)
    xp.checkAddTx(ptx0)

    let ptx2 = mx.makeTx(tc, acc, 2)
    xp.checkAddTx(ptx2)

    xp.checkImportBlock(1, 1)

    let ptx1 = mx.makeTx(tc, acc, 1)
    xp.checkAddTx(ptx1)

    xp.checkImportBlock(2, 0)

  test "supersede existing tx":
    let acc = mx.getAccount(15)
    let tc = BaseTx(
      txType: Opt.some(TxLegacy),
      gasLimit: 75000
    )

    var ptx = mx.makeTx(tc, acc, 0)
    xp.checkAddTx(ptx)

    let oldPrice = ptx.tx.gasPrice
    ptx.tx = mx.customizeTransaction(acc, ptx.tx,
      CustomTx(gasPriceOrGasFeeCap: Opt.some(oldPrice*2.u256)))
    xp.checkAddTxSupersede(ptx)

    let bundle = xp.checkAssembleBlock(1)
    check bundle.blk.transactions[0].gasPrice == oldPrice*2.u256
    xp.checkImportBlock(bundle, 0)

  test "removeNewBlockTxs after two blocks":
    let tc = BaseTx(
      gasLimit: 75000
    )

    var ptx = mx.makeNextTx(tc)
    xp.checkAddTx(ptx)

    xp.checkImportBlock(1)

    ptx = mx.makeNextTx(tc)
    xp.checkAddTx(ptx)

    xp.checkImportBlock(1, 0)

  test "max transactions per account":
    # Shadow the suite env with an isolated one: draining MAX_TXS_PER_ACCOUNT
    # txs imports enough full blocks to compound the baseFee toward the
    # sender's 30 gwei fee cap, which would make later admissions in the
    # shared env fail `maxFeePerGas < baseFee`.
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      chain = env.chain
    defer: env.close()

    xp.prevRandao = prevRandao
    xp.feeRecipient = feeRecipient
    xp.timestamp = EthTime.now()

    let acc = mx.getAccount(16)
    let tc = BaseTx(
      txType: Opt.some(TxLegacy),
      gasLimit: 75000
    )

    const MAX_TXS_GENERATED = MAX_TXS_PER_ACCOUNT
    for i in 0..MAX_TXS_GENERATED-2:
      let ptx = mx.makeTx(tc, acc, i.AccountNonce)
      xp.checkAddTx(ptx)

    var ptx = mx.makeTx(tc, acc, MAX_TXS_GENERATED-1)
    xp.checkAddTx(ptx)

    let ptxMax = mx.makeTx(tc, acc, MAX_TXS_GENERATED)
    xp.checkAddTx(ptxMax, txErrorSenderMaxTxs)

    # superseding not hit sender max txs
    let oldPrice = ptx.tx.gasPrice
    ptx.tx = mx.customizeTransaction(acc, ptx.tx,
      CustomTx(gasPriceOrGasFeeCap: Opt.some(oldPrice*2.u256)))
    xp.checkAddTxSupersede(ptx)

    var numTxsPacked = 0
    while numTxsPacked < MAX_TXS_GENERATED:
      xp.timestamp = xp.timestamp + 1
      let bundle = xp.assembleBlock(xp.chain.latestHash).valueOr:
        debugEcho error
        check false
        return

      numTxsPacked += bundle.blk.transactions.len

      (waitFor chain.importBlock(bundle.blk)).isOkOr:
        check false
        debugEcho error.msg
        return

      xp.removeNewBlockTxs(bundle.blk)

    check xp.len == 0

  test "auto remove lower nonces":
    let xp2 = TxPoolRef.new(chain)
    defer: xp2.dispose()
    let acc = mx.getAccount(17)
    let tc = BaseTx(
      gasLimit: 75000
    )

    let ptx0 = mx.makeTx(tc, acc, 0)
    xp.checkAddTx(ptx0)
    xp2.checkAddTx(ptx0)

    let ptx1 = mx.makeTx(tc, acc, 1)
    xp.checkAddTx(ptx1)
    xp2.checkAddTx(ptx1)

    let ptx2 = mx.makeTx(tc, acc, 2)
    xp.checkAddTx(ptx2)

    xp2.checkImportBlock(2, 0)

    xp.timestamp = xp2.timestamp + 1
    xp.checkImportBlock(1, 0)

  test "mixed type of transactions":
    let acc = mx.getAccount(18)
    let
      tc1 = BaseTx(
        txType: Opt.some(TxLegacy),
        gasLimit: 75000
      )
      tc2 = BaseTx(
        txType: Opt.some(TxEip1559),
        gasLimit: 75000
      )
      tc3 = BaseTx(
        txType: Opt.some(TxEip4844),
        recipient: Opt.some(recipient),
        gasLimit: 75000
      )

    let ptx0 = mx.makeTx(tc1, acc, 0)
    let ptx1 = mx.makeTx(tc2, acc, 1)
    let ptx2 = mx.makeTx(tc3, acc, 2)

    xp.checkAddTx(ptx0)
    xp.checkAddTx(ptx1)
    xp.checkAddTx(ptx2)
    xp.checkImportBlock(3, 0)

  test "replacement gas too low":
    let acc = mx.getAccount(19)
    let
      tc1 = BaseTx(
        txType: Opt.some(TxLegacy),
        gasLimit: 75000
      )
      tc2 = BaseTx(
        txType: Opt.some(TxEip4844),
        recipient: Opt.some(recipient),
        gasLimit: 75000
      )

    var ptx0 = mx.makeTx(tc1, acc, 0)
    var ptx1 = mx.makeTx(tc2, acc, 1)

    xp.checkAddTx(ptx0)
    xp.checkAddTx(ptx1)

    var oldPrice = ptx0.tx.gasPrice
    ptx0.tx = mx.customizeTransaction(acc, ptx0.tx,
      CustomTx(gasPriceOrGasFeeCap: Opt.some(oldPrice+1.u256)
    ))
    xp.checkAddTx(ptx0, txErrorReplacementGasTooLow)

    let oldGas = ptx1.tx.maxFeePerBlobGas
    let oldTip = ptx1.tx.maxPriorityFeePerGas
    oldPrice = ptx1.tx.maxFeePerGas
    ptx1.tx = mx.customizeTransaction(acc, ptx1.tx,
      CustomTx(blobGas: Opt.some(oldGas+1),
      gasTipCap: Opt.some(oldTip*2.u256),
      gasPriceOrGasFeeCap: Opt.some(oldPrice*2.u256)
    ))
    xp.checkAddTx(ptx1, txErrorReplacementBlobGasTooLow)
    xp.checkImportBlock(2, 0)

  test "Test TxPool with PoS block":
    let
      acc = mx.getAccount(20)
      tc = BaseTx(
        txType: Opt.some(TxLegacy),
        recipient: Opt.some(recipient),
        gasLimit: 75000,
        amount: amount,
      )
      ptx = mx.makeTx(tc, acc, 0)

    xp.checkAddTx(ptx)
    let bundle = xp.checkAssembleBlock(1)
    xp.checkImportBlock(bundle, 0)

    let
      sdb = LedgerRef.init(chain.latestTxFrame)
      val = sdb.getStorage(recipient, slot)
      randao = Bytes32(val.toBytesBE)
      fee = sdb.getBalance(feeRecipient)
      bal = sdb.getBalance(recipient)
    defer: sdb.dispose()

    check randao == prevRandao
    check bundle.blk.header.coinbase == feeRecipient
    check not fee.isZero
    check bal >= 1000.u256

  test "Test TxPool with blobhash block":
    # Skip here until bug on arm64 is resolved.
    # bundle.blockValue is incorrect (zero) only on arm64 linux
    when defined(linux) and defined(arm64):
      skip()
    else:
      let
        acc = mx.getAccount(21)
        tx1 = mx.createPooledTransactionWithBlob(acc, recipient, amount, 0)
        tx2 = mx.createPooledTransactionWithBlob(acc, recipient, amount, 1)

      xp.checkAddTx(tx1)
      xp.checkAddTx(tx2)

      template header(): Header =
        bundle.blk.header

      let
        bundle = xp.checkAssembleBlock(2)
        gasUsed1 = xp.vmState.receipts[0].cumulativeGasUsed
        gasUsed2 = xp.vmState.receipts[1].cumulativeGasUsed - gasUsed1
        totalBlobGasUsed = tx1.tx.getTotalBlobGas + tx2.tx.getTotalBlobGas
        blockValue =
          gasUsed1.u256 * tx1.tx.effectiveGasTip(header.baseFeePerGas) +
          gasUsed2.u256 * tx2.tx.effectiveGasTip(header.baseFeePerGas)

      check blockValue == bundle.blockValue
      check totalBlobGasUsed == header.blobGasUsed.get()

      xp.checkImportBlock(bundle, 0)

      let
        sdb = LedgerRef.init(chain.latestTxFrame)
        val = sdb.getStorage(recipient, slot)
        randao = Bytes32(val.toBytesBE)
        bal = sdb.getBalance(feeRecipient)
      defer: sdb.dispose()

      check randao == prevRandao
      check header.coinbase == feeRecipient
      check not bal.isZero

  ## see github.com/status-im/nimbus-eth1/issues/1031
  test "TxPool: Synthesising blocks (covers issue #1031)":
    const
      txPerblock = 20
      numBlocks = 10

    let
      lastNumber = chain.latestNumber
      tc = BaseTx(
        gasLimit: 75000,
        recipient: Opt.some(recipient214),
        amount: amount,
      )

    for n in 0 ..< numBlocks:
      for tn in 0 ..< txPerblock:
        let tx = mx.makeNextTx(tc)
        xp.checkAddTx(tx)

      xp.checkImportBlock(txPerblock, 0)

    # headerByNumber can only find the number if the
    # fcu head is set ahead of the wanted number
    chain.forkChoice(chain.latestHash, zeroHash32, zeroHash32).expect("ok")
    let
      syncCurrent = lastNumber + numBlocks
      head = chain.headerByNumber(syncCurrent).expect("block header exists")
      sdb = LedgerRef.init(chain.latestTxFrame)
      expected = u256(txPerblock * numBlocks) * amount
      balance = sdb.getBalance(recipient214)
    defer: sdb.dispose()
    check balance == expected
    discard head

  test "Test get parent transactions after persistBlock":
    let
      acc = mx.getAccount(22)
      tx1 = mx.makeTx(acc, recipient, 1.u256, 0)
      tx2 = mx.makeTx(acc, recipient, 2.u256, 1)

    xp.checkAddTx(tx1)
    xp.checkAddTx(tx2)

    xp.checkImportBlock(2, 0)

    let
      tx3 = mx.makeTx(acc, recipient, 3.u256, 2)
      tx4 = mx.makeTx(acc, recipient, 4.u256, 3)
      tx5 = mx.makeTx(acc, recipient, 5.u256, 4)

    xp.checkAddTx(tx3)
    xp.checkAddTx(tx4)
    xp.checkAddTx(tx5)

    xp.checkImportBlock(3, 0)
    let latestHash = chain.latestHash
    check (env.chain.forkChoice(latestHash, latestHash)).isOk

    let hs = [
      computeTxHash(tx1),
      computeTxHash(tx2),
      computeTxHash(tx3),
      computeTxHash(tx4),
      computeTxHash(tx5),
    ]

    let res = chain.blockByNumber(chain.latestHeader.number - 1)
    if res.isErr:
      debugEcho res.error
      check false

    let parent = res.get
    var count = 0
    for txh in chain.txHashInRange(latestHash, parent.header.parentHash):
      check txh in hs
      inc count
    check count == hs.len

  test "EIP-7702 transaction before Prague":
    let
      acc = mx.getAccount(24)
      auth = mx.makeAuth(acc, 0)
      tc = BaseTx(
        txType: Opt.some(TxEip7702),
        gasLimit: 75000,
        recipient: Opt.some(recipient214),
        amount: amount,
        authorizationList: @[auth],
      )
      tx = mx.makeTx(tc, 0)

    xp.checkAddTx(tx, txErrorBasicValidation)

  test "EIP-8141 transaction before Bogota":
    # Otherwise valid for validateTxBasic, so only the fork check rejects it
    let
      sender = mx.getAccount(25).address
      tx = Transaction(
        txType: TxEip8141,
        chainId: mx.chainId,
        gasLimit: 75000,
        maxFeePerGas: 1000.gwei.u256,
        maxPriorityFeePerGas: 1.gwei.u256,
        S: 1.u256,
        sender: sender,
      )

    check validateTxBasic(env.com, tx, sender, Amsterdam).isErr

  test "good tx followed by oog tx, receipt status=[true, false]":
    let
      env = initEnv(Amsterdam)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(24)
      auth = mx.makeAuth(acc, 0)
      tc = BaseTx(
        txType: Opt.some(TxEip7702),
        gasLimit: 28816 + 8000 - 1, # intrinsic + ACCOUNT_WRITE_8038 - 1
        recipient: Opt.some(recipient214),
        amount: amount,
        authorizationList: @[auth],
      )
      tc1 = BaseTx(
        txType: Opt.some(TxLegacy),
        gasLimit: 75000,
        recipient: Opt.some(recipient214),
        amount: 0.u256,
      )
      tx = mx.makeTx(tc, 1)
      tx1 = mx.makeTx(tc1, 0)
    defer: env.close()

    var items: seq[TxItemRef]
    # 1st tx ok
    items.add(tx1.tx.toItem().expect("ok"))
    # 2nd tx OOG at first frame preExecComputation
    items.add(tx.tx.toItem().expect("ok"))
    # both txs included in block
    let bundle = checkAssembleBlock(xp, 2, Opt.some(items))
    checkImportBlock(xp, bundle)

    let
      blockHash = xp.chain.latestHash
      rec1 = xp.chain.receiptByBlockHashAndIndex(blockHash, 0).expect("ok")
      rec2 = xp.chain.receiptByBlockHashAndIndex(blockHash, 1).expect("ok")
    # https://github.com/status-im/nimbus-eth1/pull/4559
    check rec1.status == true
    check rec2.status == false

  test "EIP-7702 transaction invalid auth signature":
    let
      env = initEnv(Prague)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(25)
      auth = mx.makeAuth(acc, 0)
      tc = BaseTx(
        txType: Opt.some(TxEip7702),
        gasLimit: 75000,
        recipient: Opt.some(recipient214),
        amount: amount,
        authorizationList: @[auth],
      )
      ptx = mx.makeTx(tc, 0)
    defer: env.close()

    # invalid auth
    var invauth = auth
    invauth.yParity = 3.uint8
    let
      ctx = CustomTx(auth: Opt.some(invauth))
      tx  = mx.customizeTransaction(acc, ptx.tx, ctx)

    xp.checkAddTx(tx)
    # invalid auth, but the tx itself still valid
    xp.checkImportBlock(1, 0)

  test "Blobschedule":
    privateAccess(CommonRef)
    let
      cc = env.com.config
      acc = mx.getAccount(26)
      tc = BlobTx(
        txType: Opt.some(TxEip4844),
        gasLimit: 75000,
        recipient: Opt.some(acc.address),
        blobID: 0.BlobID,
        blobCount: 1
      )
      tx1 = mx.makeTx(tc, acc, 0)
      tx2 = mx.makeTx(tc, acc, 1)
      tx3 = mx.makeTx(tc, acc, 2)
      tx4 = mx.makeTx(tc, acc, 3)

    xp.checkAddTx(tx1)
    xp.checkAddTx(tx2)
    xp.checkAddTx(tx3)
    xp.checkAddTx(tx4)

    # override current blobSchedule
    let bs = cc.blobSchedule[Cancun]
    cc.blobSchedule[Cancun] = Opt.some(
      BlobSchedule(target: 2, max: 3, baseFeeUpdateFraction: 3338477)
    )

    # allow 3 blobs
    xp.checkImportBlock(3, 1)

    # consume the rest of blobs
    xp.checkImportBlock(1, 0)

    # restore blobSchedule
    cc.blobSchedule[Cancun] = bs

  test "non blob tx size limit":
    proc dataTx(nonce: AccountNonce, env: TestEnv, btx: BaseTx): (PooledTransaction, PooledTransaction) =
      const largeDataLength = TX_MAX_SIZE - 200 # enough to have a 5 bytes RLP encoding of the data length number
      var tc = btx
      tc.payload = newSeq[byte](largeDataLength)

      let
        mx = env.sender
        acc = mx.getAccount(27)
        ptx = mx.makeTx(tc, 0)
        txSize = RlpBuf.len(ptx.tx)
        maxTxLengthWithoutData = txSize - largeDataLength
        maxTxDataLength = TX_MAX_SIZE - maxTxLengthWithoutData

      tc.payload = newSeq[byte](maxTxDataLength)
      let ptx1 = mx.makeTx(tc, acc, nonce)
      tc.payload = newSeq[byte](maxTxDataLength + 1)
      let ptx2 = mx.makeTx(tc, acc, nonce)
      (ptx1, ptx2)

    let
      env = initEnv(Prague)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(27)
    defer: env.close()

    let
      auth = mx.makeAuth(acc, 0)

      (tx1ok, tx1bad) = dataTx(0, env, BaseTx(
        txType: Opt.some(TxEip7702),
        gasLimit: 3_000_000,
        recipient: Opt.some(recipient214),
        amount: amount,
        authorizationList: @[auth],
      ))

      (tx2ok, tx2bad) = dataTx(1, env, BaseTx(
        txType: Opt.some(TxLegacy),
        recipient: Opt.some(recipient214),
        gasLimit: 3_000_000
      ))

      (tx3ok, tx3bad) = dataTx(2, env, BaseTx(
        txType: Opt.some(TxEip1559),
        recipient: Opt.some(recipient214),
        gasLimit: 3_000_000
      ))

      (tx4init, tx4bad) = dataTx(3, env, BaseTx(
        txType: Opt.some(TxLegacy),
        gasLimit: 3_000_000
      ))

    xp.checkAddTx(tx1ok)
    xp.checkAddTx(tx2ok)
    xp.checkAddTx(tx3ok)

    xp.checkAddTx(tx1bad, txErrorOversized)
    xp.checkAddTx(tx2bad, txErrorOversized)
    xp.checkAddTx(tx3bad, txErrorOversized)

    # exceeds max init code size
    xp.checkAddTx(tx4init, txErrorBasicValidation)
    xp.checkAddTx(tx4bad, txErrorOversized)

    xp.checkImportBlock(1, 2)
    xp.checkImportBlock(1, 1)
    xp.checkImportBlock(1, 0)

  test "blob tx size limit excludes the sidecar":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(0)
    defer: env.close()
    var tc = BaseTx(
      txType: Opt.some(TxEip4844),
      recipient: Opt.some(recipient),
      gasLimit: 3_000_000)

    tc.payload = newSeq[byte](TX_MAX_SIZE - 1024)
    let fits = mx.makeTx(tc, acc, 0)
    tc.payload = newSeq[byte](TX_MAX_SIZE)
    let tooBig = mx.makeTx(tc, acc, 0)

    check RlpBuf.len(fits) > TX_MAX_SIZE # with the sidecar
    xp.checkAddTx(tooBig, txErrorOversized)
    xp.checkAddTx(fits)

  test "blob txs must not leave a nonce gap":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(0)
      blobTx = BaseTx(
        txType: Opt.some(TxEip4844),
        recipient: Opt.some(recipient),
        gasLimit: 75000)
    defer: env.close()

    xp.checkAddTx(mx.makeTx(blobTx, acc, 1), txErrorNonceGap)
    xp.checkAddTx(mx.makeTx(BaseTx(gasLimit: 75000), acc, 0))
    xp.checkAddTx(mx.makeTx(blobTx, acc, 1))
    xp.checkAddTx(mx.makeTx(blobTx, acc, 3), txErrorNonceGap)

  test "blob txs per sender are limited":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(0)
      blobTx = BaseTx(
        txType: Opt.some(TxEip4844),
        recipient: Opt.some(recipient),
        gasLimit: 75000)
    defer: env.close()

    for n in 0 ..< MAX_BLOB_TXS_PER_ACCOUNT:
      xp.checkAddTx(mx.makeTx(blobTx, acc, AccountNonce(n)))

    const next = AccountNonce(MAX_BLOB_TXS_PER_ACCOUNT)
    xp.checkAddTx(mx.makeTx(blobTx, acc, next), txErrorSenderMaxTxs)

    # Other txs are not limited by it, and a blob tx can still be replaced
    xp.checkAddTx(mx.makeTx(BaseTx(gasLimit: 75000), acc, next))
    var ptx = mx.makeTx(blobTx, acc, 0)
    ptx.tx = mx.customizeTransaction(acc, ptx.tx, CustomTx(
      blobGas: Opt.some(ptx.tx.maxFeePerBlobGas * 2.u256),
      gasTipCap: Opt.some(ptx.tx.maxPriorityFeePerGas * 2.u256),
      gasPriceOrGasFeeCap: Opt.some(ptx.tx.maxFeePerGas * 2.u256)))
    xp.checkAddTxSupersede(ptx)

  test "mined blob txs not yet removed do not count against the limit":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(0)
      blobTx = BaseTx(
        txType: Opt.some(TxEip4844),
        recipient: Opt.some(recipient),
        gasLimit: 75000)
    defer: env.close()

    for n in 0 ..< MAX_BLOB_TXS_PER_ACCOUNT:
      xp.checkAddTx(mx.makeTx(blobTx, acc, AccountNonce(n)))

    # Each tx has a block's worth of blobs: the block takes nonce 0, which
    # stays in the pool as the block's txs are not removed
    xp.checkImportBlock(1)
    xp.checkAddTx(mx.makeTx(blobTx, acc, AccountNonce(MAX_BLOB_TXS_PER_ACCOUNT)))

  test "EIP-7702 transaction invalid zero auth":
    let
      env = initEnv(Prague)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(29)
      tc = BaseTx(
        txType: Opt.some(TxEip7702),
        gasLimit: 75000,
        recipient: Opt.some(recipient214),
        amount: amount,
      )
      tx = mx.makeTx(tc, acc, 0)
    defer: env.close()

    xp.checkAddTx(tx, txErrorBasicValidation)

  test "EIP-7594 BlobsBundle on Prague":
    let
      env = initEnv(Prague)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(0)
      tx = mx.createPooledTransactionWithBlob7594(acc, recipient, amount, 0)
    defer: env.close()

    check tx.blobsBundle.wrapperVersion == WrapperVersionEIP7594
    xp.checkAddTx(tx)
    xp.checkImportBlock(0, 1)

  test "EIP-4844 BlobsBundle on Osaka":
    let
      env = initEnv(Osaka)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(0)
      tx = mx.createPooledTransactionWithBlob(acc, recipient, amount, 0)
    defer: env.close()

    check tx.blobsBundle.wrapperVersion == WrapperVersionEIP4844
    xp.checkAddTx(tx, txErrorInvalidBlob)

  test "EIP-7594 BlobsBundle on Osaka":
    let
      env = initEnv(Osaka)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(0)
      tx = mx.createPooledTransactionWithBlob7594(acc, recipient, amount, 0)
    defer: env.close()

    check tx.blobsBundle.wrapperVersion == WrapperVersionEIP7594
    xp.checkAddTx(tx)
    xp.checkImportBlock(1, 0)

  test "blob sidecar is verified after the cheaper admission checks":
    # The KZG checks of a sidecar take tens of milliseconds. A tx the pool
    # rejects anyway must be rejected before them; an invalid sidecar shows
    # which check ran first.
    let
      env = initEnv(Osaka)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(0)
    defer: env.close()

    template badSidecarTx(txNonce: AccountNonce, feeCap: GasInt): PooledTransaction =
      var ptx = makeTx(
        MakeTxParams(chainId: mx.chainId, key: acc.key, nonce: txNonce),
        BlobTx7594(recipient: Opt.some(recipient), gasLimit: 100000.GasInt,
          gasTip: 1.GasInt, gasFee: feeCap, blobGasFee: 1.u256,
          blobCount: 1, blobID: 2))
      ptx.blobsBundle.proofs[0].data[0] = ptx.blobsBundle.proofs[0].data[0] xor 1
      ptx

    # maxFeePerGas below the base fee
    xp.checkAddTx(badSidecarTx(0, 1.GasInt), txErrorTxInvalid)

    # Replacement without a fee bump
    xp.checkAddTx(mx.createPooledTransactionWithBlob7594(acc, recipient, amount, 0))
    xp.checkAddTx(badSidecarTx(0, GasInt(10 ^ 9)), txErrorReplacementGasTooLow)

    # Pool full
    var filler = Transaction(
      txType: TxEip1559,
      chainId: mx.chainId,
      maxPriorityFeePerGas: 1.u256,
      maxFeePerGas: (10 ^ 9).u256,
      gasLimit: 21000,
      to: Opt.some(recipient))
    for k in 1 .. 5:
      let key = mx.getAccount(k).key
      for n in 1 .. MAX_TXS_PER_ACCOUNT:
        if xp.len >= MAX_POOL_SIZE:
          break
        filler.nonce = n.AccountNonce
        check xp.addTx(signTransaction(filler, key)).isOk
    check xp.len == MAX_POOL_SIZE
    xp.checkAddTx(badSidecarTx(1, GasInt(10 ^ 9)), txErrorPoolIsFull)

  test "fee and pool-full rejections come before the signature check":
    # They need neither the sender nor any state. The txs are unsigned, so
    # a signature check run first would reject them as invalid signature.
    let
      env = initEnv(Osaka)
      xp = env.xp
      mx = env.sender
    defer: env.close()

    proc unsignedTx(feeCap: GasInt): Transaction =
      Transaction(
        txType: TxEip1559,
        chainId: mx.chainId,
        maxPriorityFeePerGas: 1.u256,
        maxFeePerGas: feeCap.u256,
        gasLimit: 21000,
        to: Opt.some(recipient))

    # maxFeePerGas below the base fee
    xp.checkAddTx(unsignedTx(1.GasInt), txErrorTxInvalid)

    # Pool full
    var filler = unsignedTx(GasInt(10 ^ 9))
    for k in 1 .. 5:
      let key = mx.getAccount(k).key
      for n in 1 .. MAX_TXS_PER_ACCOUNT:
        if xp.len >= MAX_POOL_SIZE:
          break
        filler.nonce = n.AccountNonce
        check xp.addTx(signTransaction(filler, key)).isOk
    check xp.len == MAX_POOL_SIZE
    xp.checkAddTx(unsignedTx(GasInt(10 ^ 9)), txErrorPoolIsFull)

  test "a full pool removes expired transactions to make room":
    privateAccess(TxItemRef)
    let
      env = initEnv(Osaka)
      xp = env.xp
      mx = env.sender
    defer: env.close()
    var
      filler = Transaction(
        txType: TxEip1559,
        chainId: mx.chainId,
        maxPriorityFeePerGas: 1.u256,
        maxFeePerGas: (10 ^ 9).u256,
        gasLimit: 21000,
        to: Opt.some(recipient))
      last: Hash32
    for k in 1 .. 5:
      let key = mx.getAccount(k).key
      for n in 1 .. MAX_TXS_PER_ACCOUNT:
        if xp.len >= MAX_POOL_SIZE:
          break
        filler.nonce = n.AccountNonce
        let tx = signTransaction(filler, key)
        check xp.addTx(tx).isOk
        last = computeTxHash(tx)
    check xp.len == MAX_POOL_SIZE

    # Added longer ago than its lifetime
    xp.getItem(last).expect("pooled").time =
      utcNow() - TX_ITEM_LIFETIME - initDuration(minutes = 1)

    filler.nonce = 0
    check:
      xp.addTx(signTransaction(filler, mx.getAccount(6).key)).isOk
      xp.getItem(last).isErr
      xp.len == MAX_POOL_SIZE

  test "EIP-7594 BlobsBundle transition from Prague to Osaka":
    privateAccess(CommonRef)
    let
      params = initParams()
      timestamp = EthTime.now()
      sender = TxSender.new(params, 30)

    initState(sender, params, Prague)
    # set osaka transition time
    params.config.osakaTime = Opt.some(timestamp + 2)

    let
      env = initEnv(sender, params)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(0)
      acc1 = mx.getAccount(1)
      tx0 = mx.createPooledTransactionWithBlob(acc, recipient, amount, 0)
      tx1 = mx.createPooledTransactionWithBlob(acc, recipient, amount, 1)
      cc = env.com.config
    defer: env.close()

    let bs = cc.blobSchedule[Prague]
    cc.blobSchedule[Prague] = Opt.some(
      BlobSchedule(target: 1, max: 1, baseFeeUpdateFraction: 5_007_716'u64)
    )

    xp.timestamp = timestamp
    xp.checkAddTx(tx0)
    xp.checkAddTx(tx1)

    # allow 1 blob tx, remaining 1
    xp.checkImportBlock(1, 1)

    let tx2 = mx.createPooledTransactionWithBlob7594(acc1, recipient, amount, 0)
    xp.checkAddTx(tx2)

    # still 2 txs in pool
    check xp.len == 2

    # only allow 1 blob tx, the other one removed automatically
    xp.checkImportBlock(1, 0)

    check xp.vmState.fork >= FkOsaka

    # restore blobSchedule
    cc.blobSchedule[Prague] = bs

  test "Tip ordering: higher per-gas tip is prioritized":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
    defer: env.close()

    xp.prevRandao = prevRandao
    xp.feeRecipient = feeRecipient
    xp.timestamp = EthTime.now()

    let
      accLow = mx.getAccount(0)
      accHigh = mx.getAccount(1)
      tcLow = BaseTx(
        txType: Opt.some(TxEip1559),
        gasLimit: 75000,
        gasTip: 2.gwei,
        gasFee: 30.gwei,
        recipient: Opt.some(recipient),
        amount: 1.u256,
      )
      tcHigh = BaseTx(
        txType: Opt.some(TxEip1559),
        gasLimit: 75000,
        gasTip: 10.gwei,
        gasFee: 30.gwei,
        recipient: Opt.some(recipient),
        amount: 1.u256,
      )
      ptxLow = mx.makeTx(tcLow, accLow, 0)
      ptxHigh = mx.makeTx(tcHigh, accHigh, 0)

    xp.checkAddTx(ptxLow)
    xp.checkAddTx(ptxHigh)

    let bundle = xp.checkAssembleBlock(2)
    let txs = bundle.blk.transactions

    # Higher tip tx should come first
    let
      baseFee = bundle.blk.header.baseFeePerGas
      tip0 = txs[0].effectiveGasTip(baseFee)
      tip1 = txs[1].effectiveGasTip(baseFee)
    check tip0 >= tip1

  test "Tip ordering: gasLimit does not affect priority":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
    defer: env.close()

    xp.prevRandao = prevRandao
    xp.feeRecipient = feeRecipient
    xp.timestamp = EthTime.now()

    let
      accHighGas = mx.getAccount(0)
      accHighTip = mx.getAccount(1)
      # High gasLimit, low tip
      tcHighGas = BaseTx(
        txType: Opt.some(TxEip1559),
        gasLimit: 500000,
        gasTip: 2.gwei,
        gasFee: 30.gwei,
        recipient: Opt.some(recipient),
        amount: 1.u256,
      )
      # Low gasLimit, high tip
      tcHighTip = BaseTx(
        txType: Opt.some(TxEip1559),
        gasLimit: 75000,
        gasTip: 10.gwei,
        gasFee: 30.gwei,
        recipient: Opt.some(recipient),
        amount: 1.u256,
      )
      ptxHighGas = mx.makeTx(tcHighGas, accHighGas, 0)
      ptxHighTip = mx.makeTx(tcHighTip, accHighTip, 0)

    xp.checkAddTx(ptxHighGas)
    xp.checkAddTx(ptxHighTip)

    let bundle = xp.checkAssembleBlock(2)
    let txs = bundle.blk.transactions

    # Higher per-gas tip tx should come first, regardless of gasLimit
    let
      baseFee = bundle.blk.header.baseFeePerGas
      tip0 = txs[0].effectiveGasTip(baseFee)
      tip1 = txs[1].effectiveGasTip(baseFee)
    check tip0 >= tip1

  test "Pre-Amsterdam tx gas limit is checked against floor-inclusive block gas used":
    let
      env = initEnv(Prague)
      xp = env.xp
      mx = env.sender
    defer: env.close()

    xp.prevRandao = prevRandao
    xp.feeRecipient = feeRecipient
    xp.timestamp = EthTime.now()

    let
      floorTxCount = 3
      blockGasLimit = xp.vmState.blockCtx.gasLimit
      sample = mx.makeTx(BaseTx(
        txType: Opt.some(TxEip1559),
        gasLimit: 1_000_000,
        recipient: Opt.some(recipient214),
        payload: newSeqWith(20_000, 0xff'u8),
      ), mx.getAccount(0), 0)
      intrinsic = sample.tx.intrinsicGas(Prague, mx.getAccount(0).address)
      floorBlockGas = floorTxCount.GasInt * intrinsic.floorDataGas
      executionBlockGas = floorTxCount.GasInt * intrinsic.execution
      probeGasLimit = blockGasLimit - floorBlockGas + 1

    check probeGasLimit <= blockGasLimit - executionBlockGas

    for i in 0 ..< floorTxCount:
      xp.checkAddTx(mx.makeTx(BaseTx(
        txType: Opt.some(TxEip1559),
        gasLimit: intrinsic.floorDataGas,
        gasTip: 10.gwei,
        gasFee: 30.gwei,
        recipient: Opt.some(recipient214),
        payload: newSeqWith(20_000, 0xff'u8),
      ), mx.getAccount(i), 0))

    let probe = mx.makeTx(BaseTx(
      txType: Opt.some(TxEip1559),
      gasLimit: probeGasLimit,
      gasTip: 2.gwei,
      gasFee: 30.gwei,
      recipient: Opt.some(recipient214),
    ), mx.getAccount(floorTxCount), 0)
    xp.checkAddTx(probe)

    let bundle = xp.checkAssembleBlock(floorTxCount)
    check bundle.blk.header.gasUsed == floorBlockGas
    check probe.tx notin bundle.blk.transactions
    xp.checkImportBlock(bundle, 1)

    let next = xp.checkAssembleBlock(1)
    check next.blk.transactions[0] == probe.tx
    xp.checkImportBlock(next, 0)

  test "blob tx whose maximum cost does not fit in 256 bits is not packed":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(0)
      # GAS_PER_BLOB * 2^239 = 2^256: the sender would need more than
      # high(UInt256) wei to cover the maximum blob fee
      ptx = MakeTxParams(chainId: mx.chainId, key: acc.key, nonce: 0).makeTx(
        BlobTx(
          recipient: Opt.some(recipient),
          gasLimit: 75000,
          blobGasFee: 1.u256 shl 239,
          blobCount: 1,
          blobID: 0.BlobID,
        ))
    defer: env.close()

    xp.prevRandao = prevRandao
    xp.feeRecipient = feeRecipient
    xp.timestamp = EthTime.now()

    check xp.vmState.validateTransaction(ptx.tx, acc.address).isErr
    discard xp.addTx(ptx)
    discard xp.checkAssembleBlock(0)

  test "tx with a fee cap above 64 bits is packed, imported and pays the effective price":
    # A fee cap only has to be covered by the balance, not paid, so a valid
    # tx can carry one that doesn't fit in 64 bits. Test accounts hold
    # 0x12345 * 2^64 wei, so 50000 gas at 2^64 per gas is covered.
    let
      env = initEnv(Prague)
      xp = env.xp
      mx = env.sender
      chain = env.chain
      acc = mx.getAccount(0)
      feeCap = 1.u256 shl 64
    defer: env.close()
    var ptx = mx.makeTx(BaseTx(
      txType: Opt.some(TxEip1559),
      gasLimit: 50000,
      recipient: Opt.some(recipient),
      amount: amount,
    ), acc, 0)
    ptx.tx = mx.customizeTransaction(acc, ptx.tx,
      CustomTx(gasPriceOrGasFeeCap: Opt.some(feeCap)))

    xp.prevRandao = prevRandao
    xp.feeRecipient = feeRecipient
    xp.timestamp = EthTime.now()
    xp.checkAddTx(ptx)

    let
      balanceBefore = chain.latestTxFrame.getBalance(acc.address)
      bundle = xp.checkAssembleBlock(1)
      gasUsed = xp.vmState.receipts[0].cumulativeGasUsed
      baseFee = bundle.blk.header.baseFeePerGas.get(0.u256).truncate(GasInt)
      paid = gasUsed.u256 * ptx.tx.effectiveGasPrice(baseFee)
    check bundle.blk.transactions[0].maxFeePerGas == feeCap
    xp.checkImportBlock(bundle, 0)
    check paid < feeCap
    check chain.latestTxFrame.getBalance(acc.address) ==
      balanceBefore - paid - amount

  test "Cancun EOA Check":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(AccountEOA)
    defer: env.close()

    let ptx = mx.makeTx(BaseTx(
      txType: Opt.some(TxEip1559),
      gasLimit: 55000,
      recipient: Opt.none(Address),
      amount: 0.u256,
    ), acc, 0)

    xp.checkAddTx(ptx)
    xp.checkImportBlock(0, 1)

  test "Prague EOA Check":
    let
      env = initEnv(Prague)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(AccountEOA)
      accInvalid = mx.getAccount(AccountEOAInvalid)
    defer: env.close()

    let ptx = mx.makeTx(BaseTx(
      txType: Opt.some(TxEip1559),
      gasLimit: 55000,
      recipient: Opt.none(Address),
      amount: 0.u256,
    ), acc, 0)

    xp.checkAddTx(ptx)
    xp.checkImportBlock(1, 0)

    let ptxInvalid = mx.makeTx(BaseTx(
      txType: Opt.some(TxEip1559),
      gasLimit: 55000,
      recipient: Opt.none(Address),
      amount: 0.u256,
    ), accInvalid, 0)

    xp.checkAddTx(ptxInvalid)
    xp.checkImportBlock(0, 1)

  test "tx whose sender cannot pay for it is rejected":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      # `initEnv` funds accounts 0 ..< 30 only
      unfunded = TxSender.new(initParams(), 31)
      tc = BaseTx(txType: Opt.some(TxLegacy), gasLimit: 75000)
    defer: env.close()

    xp.checkAddTx(unfunded.makeTx(tc, unfunded.getAccount(30), 0), txErrorTxInvalid)
    xp.checkAddTx(mx.makeTx(tc, mx.getAccount(0), 0))

suite "TxPool BAL post-Amsterdam":
  # Regression test for PR #4148: tx_packer left an outer beginCallFrame in
  # vmExecGrabItem with no matching commit/rollback, so per-tx BAL changes
  # never reached the builder. Build-side BAL diverged from the validate-side
  # BAL, peers (and our own validator) rejected the produced block.

  let
    env = initEnv(Amsterdam)
    xp = env.xp
    mx = env.sender

  suiteTeardown:
    env.close()

  xp.prevRandao = prevRandao
  xp.feeRecipient = feeRecipient
  xp.timestamp = EthTime.now()
  xp.slotNumber = 1

  test "produced block validates: BAL hash from build matches validate":
    let tc = BaseTx(gasLimit: 500000)  # post-Amsterdam intrinsic includes state gas

    # Need >= 1 successful tx to trigger the bug. Use three different senders
    # so each leaves its own per-tx BAL entries.
    xp.checkAddTx(mx.makeTx(tc, mx.getAccount(1), 0))
    xp.checkAddTx(mx.makeTx(tc, mx.getAccount(2), 0))
    xp.checkAddTx(mx.makeTx(tc, mx.getAccount(3), 0))

    let bundle = xp.checkAssembleBlock(3)

    # Sanity: build path produced a non-empty BAL.
    check bundle.blockAccessList.isSome
    let buildBal = bundle.blockAccessList.get
    check bundle.blk.header.blockAccessListHash.isSome
    check bundle.blk.header.blockAccessListHash.get ==
          buildBal[].computeBlockAccessListHash

    # The actual regression check. With the bug, importBlock fails the
    # BAL-hash check inside procBlkEpilogue ("wrong blockAccessListHash...")
    # because the validate path computes a different BAL than what build
    # stamped into the header.
    xp.checkImportBlock(bundle, 0)

  test "BAL contains the four post-Amsterdam system contracts":
    let tc = BaseTx(gasLimit: 500000)  # post-Amsterdam intrinsic includes state gas
    xp.checkAddTx(mx.makeNextTx(tc))

    let bundle = xp.checkAssembleBlock(1)
    check bundle.blockAccessList.isSome
    let bal = bundle.blockAccessList.get

    # With the bug, only the pre-execution system calls (BEACON_ROOTS_ADDRESS,
    # HISTORY_STORAGE_ADDRESS) reach the builder — the post-execution system
    # calls (WITHDRAWAL_REQUEST_PREDEPLOY_ADDRESS,
    # CONSOLIDATION_REQUEST_PREDEPLOY_ADDRESS) get stuck in a dangling per-tx
    # frame. So a buggy build produces 2 entries; a correct one produces at
    # least 4 (the system contracts) plus per-tx touched accounts.
    check bal[].len >= 4

    xp.checkImportBlock(bundle, 0)

suite "TxPool EIP-7934 block RLP size limit":
  # Regression test: when the pending tx set exceeds MAX_RLP_BLOCK_SIZE,
  # assembleBlock used to truncate the body *after* the packer had executed
  # the full set, leaving header gasUsed / receiptsRoot / stateRoot and the
  # EIP-7928 BAL committed to transactions that are not in the block. Such
  # blocks fail re-execution and are rejected by every peer.

  let
    params = initParams()
    sender = TxSender.new(params, 30)

  initState(sender, params, Amsterdam)
  # The RLP cap (~8 MiB) only binds if the block gas limit allows more
  # calldata than fits; post-Amsterdam the EIP-7976 floor cost is
  # ~64 gas per calldata byte, so that takes ~540M+ block gas.
  params.genesis.gasLimit = 1_000_000_000

  let
    env = initEnv(sender, params)
    xp = env.xp
    mx = env.sender

  suiteTeardown:
    env.close()

  xp.prevRandao = prevRandao
  xp.feeRecipient = feeRecipient
  xp.timestamp = EthTime.now()
  xp.slotNumber = 1

  test "oversized tx set: body, header and BAL stay consistent":
    const
      numAccounts = 30
      txCount = 70                        # ~70 * ~130 KiB > MAX_RLP_BLOCK_SIZE
      payloadSize = TX_MAX_SIZE - 1024

    var tc = BaseTx(
      recipient: Opt.some(recipient214),
      # ~130 KiB of zero calldata floors at ~8.35M gas post-Amsterdam
      gasLimit: 12_000_000,
    )
    tc.payload = newSeq[byte](payloadSize)

    var nonces: array[numAccounts, AccountNonce]
    for i in 0 ..< txCount:
      let accIdx = i mod numAccounts
      xp.checkAddTx(mx.makeTx(tc, mx.getAccount(accIdx), nonces[accIdx]))
      inc nonces[accIdx]

    xp.timestamp = xp.timestamp + 1
    let rc = xp.assembleBlock(xp.chain.latestHash)
    require rc.isOk
    let bundle = rc.get

    # The cap must actually bind, otherwise this test exercises nothing
    check bundle.blk.transactions.len < txCount
    check bundle.blk.transactions.len > 0

    # EIP-7934: the produced block must fit the cap
    check RlpBuf.len(bundle.blk) <= MAX_RLP_BLOCK_SIZE

    # The produced block must survive re-execution — the same validation
    # peers apply (gasUsed, receiptsRoot, stateRoot, BAL hash vs the body)
    let ic = waitFor env.chain.importBlock(bundle.blk)
    check ic.isOk
    if ic.isErr:
      debugEcho "IMPORT BLOCK: ", ic.error.msg

  test "size-bound build of typed txs fits the cap":
    let
      params = initParams()
      sender = TxSender.new(params, 30)
    initState(sender, params, Osaka)
    # Own Osaka env rather than the suite's: at 10 gas per zero calldata byte,
    # about 84M gas of calldata reaches the cap
    params.genesis.gasLimit = 200_000_000
    let
      env = initEnv(sender, params)
      xp = env.xp
      mx = env.sender
    defer: env.close()

    xp.prevRandao = prevRandao
    xp.feeRecipient = feeRecipient
    xp.timestamp = EthTime.now()

    # Big txs are packed first (higher tip), small ones fill up the rest
    var big = BaseTx(
      recipient: Opt.some(recipient214),
      gasLimit: 2_000_000,
      txType: Opt.some(TxEip1559),
      gasTip: 10.gwei,
      gasFee: 40.gwei)
    big.payload = newSeq[byte](130_048)
    let small = BaseTx(
      recipient: Opt.some(recipient214),
      gasLimit: 21_000,
      txType: Opt.some(TxEip1559),
      gasTip: 1.gwei,
      gasFee: 40.gwei)

    for acc in 0 ..< 16:
      for nonce in 0'u64 ..< 4'u64:
        xp.checkAddTx(mx.makeTx(big, mx.getAccount(acc), nonce))
    for acc in 16 ..< 30:
      for nonce in 0'u64 ..< 40'u64:
        xp.checkAddTx(mx.makeTx(small, mx.getAccount(acc), nonce))

    xp.timestamp = xp.timestamp + 1
    check xp.assembleBlock(xp.chain.latestHash).isOk

suite "TxPool payload rebuild consistency":
  # Regression: forkchoiceUpdated rebuilds the payload for the same slot
  # (same timestamp) arbitrarily many times. assembleBlock only reset the
  # packing vmState when the timestamp changed, so a second build at the same
  # timestamp reused the first pack's persisted ledger (tx nonces bumped) and
  # its stale blobGasUsed accumulator. Every pooled tx then failed the nonce
  # check, leaving an empty body while the header still committed to the first
  # pack's blobGasUsed -- a block every peer rejects as
  # "blob gas used mismatch (header N, calculated 0)".
  let
    env = initEnv(Cancun)
    xp = env.xp
    mx = env.sender

  suiteTeardown:
    env.close()

  xp.prevRandao = prevRandao
  xp.feeRecipient = feeRecipient
  xp.timestamp = EthTime.now()

  test "repeated build at same timestamp keeps header consistent with body":
    let
      acc = mx.getAccount(0)
      tx1 = mx.createPooledTransactionWithBlob(acc, recipient, amount, 0)
      tx2 = mx.createPooledTransactionWithBlob(acc, recipient, amount, 1)
    xp.checkAddTx(tx1)
    xp.checkAddTx(tx2)

    let expectedBlobGas = tx1.tx.getTotalBlobGas + tx2.tx.getTotalBlobGas

    # advance to a new slot timestamp: first payload build
    xp.timestamp = xp.timestamp + 1
    let rc1 = xp.assembleBlock(xp.chain.latestHash)
    require rc1.isOk
    let b1 = rc1.get
    check b1.blk.transactions.len == 2
    check b1.blk.header.blobGasUsed.get(0'u64) == expectedBlobGas

    # rebuild for the SAME slot/timestamp (mimics a repeated forkchoiceUpdated).
    # It must not collapse to an empty body with a stale header.
    let rc2 = xp.assembleBlock(xp.chain.latestHash)
    require rc2.isOk
    let b2 = rc2.get
    check b2.blk.transactions.len == 2
    check b2.blk.header.blobGasUsed.get(0'u64) == expectedBlobGas

    # header blobGasUsed must equal the blob gas actually present in the body
    var bodyBlobGas = 0'u64
    for tx in b2.blk.transactions:
      bodyBlobGas += tx.getTotalBlobGas
    check b2.blk.header.blobGasUsed.get(0'u64) == bodyBlobGas

    # the rebuilt block must survive re-execution (what every peer does)
    xp.checkImportBlock(b2)

suite "TxPool expiry":
  let
    env = initEnv(Cancun)
    xp = env.xp
    mx = env.sender

  suiteTeardown:
    env.close()

  xp.prevRandao = prevRandao
  xp.feeRecipient = feeRecipient
  xp.timestamp = EthTime.now()

  test "removeExpiredTxs only removes txs older than lifetime":
    let tc = BaseTx(gasLimit: 75000)
    xp.checkAddTx(mx.makeTx(tc, mx.getAccount(1), 0))
    xp.checkAddTx(mx.makeTx(tc, mx.getAccount(2), 0))

    # Fresh txs survive a sweep
    xp.removeExpiredTxs(initDuration(hours = 1))
    check xp.len == 2

    # Expiry uses a strict `now - time > lifeTime` comparison, so a negative
    # lifetime expires everything without having to sleep past a deadline
    xp.removeExpiredTxs(initDuration(milliseconds = -1))
    check xp.len == 0

  test "evictor loop sweeps expired txs and stops cleanly":
    let tc = BaseTx(gasLimit: 75000)
    xp.checkAddTx(mx.makeTx(tc, mx.getAccount(3), 0))
    check xp.len == 1

    let ev = TxEvictorRef.init(xp,
      interval = chronos.milliseconds(1),
      lifeTime = initDuration(milliseconds = -1))
    ev.start()
    waitFor sleepAsync(chronos.milliseconds(50))
    check xp.len == 0
    waitFor ev.stop()

suite "TxPool validation state follows chain head":
  ## Repro for the hive devp2p `eth/Transaction` failure: the pool used to
  ## validate incoming txs against the state captured when the pool was
  ## created (or when it last built a block). A node that never builds
  ## blocks - hive's devp2p client, or any non-validating node - kept
  ## judging txs against that birth state: stale base fee, nonces and
  ## balances.

  test "tx nonce is checked against the moved head, not the pool birth state":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      builder = TxPoolRef.new(env.chain)
      acc = mx.getAccount(20)
      tc = BaseTx(gasLimit: 75000, recipient: Opt.some(recipient), amount: amount)
    defer: env.close()
    defer: builder.dispose()

    builder.prevRandao = prevRandao
    builder.feeRecipient = feeRecipient
    builder.timestamp = EthTime.now()

    # The "network" (builder pool) mines acc's nonce-0 tx; the pool under
    # test never assembles a block, so nothing else re-anchors it.
    builder.checkAddTx(mx.makeTx(tc, acc, 0))
    builder.checkImportBlock(1, 0)

    # A different nonce-0 tx from the same sender must be rejected: the
    # account nonce is 1 at the new head. Against the stale birth state
    # it would be accepted.
    var tc2 = tc
    tc2.amount = amount * 2
    xp.checkAddTx(mx.makeTx(tc2, acc, 0), txErrorNonceTooSmall)

  test "base fee is checked against the moved head (hive eth/Transaction)":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      builder = TxPoolRef.new(env.chain)
      acc = mx.getAccount(21)
    defer: env.close()
    defer: builder.dispose()

    builder.prevRandao = prevRandao
    builder.feeRecipient = feeRecipient
    builder.timestamp = EthTime.now()

    # Advance the head with empty blocks: the base fee decays by 1/8 per
    # block, well below what the pool's birth state predicts.
    for _ in 0 ..< 4:
      builder.checkImportBlock(0, 0)

    # Ground truth: a pool created NOW anchors on the current head.
    let probe = TxPoolRef.new(env.chain)
    defer: probe.dispose()
    check xp.baseFee > probe.baseFee

    # Pay exactly the real next-block base fee, like hive's simulator does
    # (GasFeeCap = head base fee). Against the stale anchor this fails
    # "maxFeePerGas lower than baseFee" and the tx never enters the pool.
    let ptx = mx.makeTx(BaseTx(
      txType: Opt.some(TxEip1559),
      gasLimit: 75000,
      recipient: Opt.some(recipient),
      amount: amount,
      gasFee: probe.baseFee,
      gasTip: 1.GasInt,
    ), acc, 0)
    xp.checkAddTx(ptx)

    # The add re-anchored the pool on the live head.
    check xp.baseFee == probe.baseFee

  test "account nonce is read after latest's snapshot is evicted":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      builder = TxPoolRef.new(env.chain)
      acc = mx.getAccount(22)
      other = mx.getAccount(21)
      tc = BaseTx(gasLimit: 75000, recipient: Opt.some(recipient), amount: amount)
    defer: env.close()
    defer: builder.dispose()

    builder.prevRandao = prevRandao
    builder.feeRecipient = feeRecipient
    builder.timestamp = EthTime.now()

    builder.checkAddTx(mx.makeTx(tc, acc, 0))
    builder.checkImportBlock(1, 0)
    let older = env.chain.latestHash
    builder.checkAddTx(mx.makeTx(tc, acc, 1))
    builder.checkImportBlock(1, 0)
    check xp.getNonce(acc.address) == 2
    check xp.getPendingNonce(acc.address) == 2

    # A state read on the older block takes the only snapshot slot from latest
    env.chain.com.db.mpt.maxSnapshots = 1
    check env.chain.txFrame(older).getStateRoot().isOk
    check xp.getNonce(other.address) == 0

suite "TxPool blob retention":
  ## A superseded blob tx must leave no reference behind. `blobTab` is not
  ## covered by MAX_POOL_SIZE or the expiry sweep, so a stale entry there
  ## pins the whole BlobsBundle for good.

  test "superseded blob tx is not retained by the blob lookup table":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(24)
      params = MakeTxParams(chainId: mx.chainId, key: acc.key, nonce: 0)
    defer: env.close()

    xp.prevRandao = prevRandao
    xp.feeRecipient = feeRecipient
    xp.timestamp = EthTime.now()

    let tc = BlobTx(
      recipient: Opt.some(recipient),
      gasLimit: 100000.GasInt,
      gasTip: GasInt(10 ^ 9),
      gasFee: GasInt(10 ^ 9),
      blobGasFee: u256(1),
      blobCount: 1,
      blobID: 700.BlobID,
    )
    let
      ptx = makeTx(params, tc)
      oldHash = ptx.tx.versionedHashes[0]
    xp.checkAddTx(ptx)
    check xp.getBlobAndProofV1(oldHash).isSome

    # Same sender/nonce, different blob, fees bumped past the 10% threshold
    var tc2 = tc
    tc2.gasTip = GasInt(10 ^ 9) * 2
    tc2.gasFee = GasInt(10 ^ 9) * 2
    tc2.blobGasFee = u256(2)
    tc2.blobID = 701.BlobID
    let
      ptx2 = makeTx(params, tc2)
      newHash = ptx2.tx.versionedHashes[0]
    xp.checkAddTxSupersede(ptx2)

    check newHash != oldHash
    check xp.getBlobAndProofV1(newHash).isSome

    # Old blob still served => the replaced item is still alive in blobTab.
    check xp.getBlobAndProofV1(oldHash).isNone

suite "TxPool packing order":
  test "a sender's next tx is only offered once the previous one is in":
    let
      env = initEnv(Cancun)
      xp = env.xp
      mx = env.sender
      tc = BaseTx(
        txType: Opt.some(TxEip1559),
        gasLimit: 75000,
        recipient: Opt.some(recipient214),
        amount: 1.u256,
      )
    defer: env.close()

    for i in 0 ..< 2:
      let acc = mx.getAccount(i)
      for n in 0 ..< 3:
        xp.checkAddTx(mx.makeTx(tc, acc, n.AccountNonce))

    # Nothing gets executed here, so no account nonce moves: only the first tx
    # of each sender is offered, the later ones could never be included
    var offered: seq[AccountNonce]
    for item in xp.byPriceAndNonce:
      offered.add item.nonce
    check offered == @[0'u64, 0]

  test "nonce bumped by an EIP-7702 authorization moves on to the next tx":
    let
      env = initEnv(Prague)
      xp = env.xp
      mx = env.sender
      accA = mx.getAccount(0)
      accB = mx.getAccount(1)
      tcA = BaseTx(
        txType: Opt.some(TxEip1559),
        gasLimit: 75000,
        gasTip: 1.gwei,
        recipient: Opt.some(recipient214),
        amount: 1.u256,
      )
      # Higher tip, so it is packed first. Its authorization is signed by A
      # for A's current nonce, which bumps A's nonce to 1.
      tcB = BaseTx(
        txType: Opt.some(TxEip7702),
        gasLimit: 75000,
        gasTip: 10.gwei,
        recipient: Opt.some(recipient214),
        amount: 1.u256,
        authorizationList: @[mx.makeAuth(accA, 0)],
      )
    defer: env.close()

    xp.prevRandao = prevRandao
    xp.feeRecipient = feeRecipient
    xp.timestamp = EthTime.now()

    xp.checkAddTx(mx.makeTx(tcA, accA, 0))
    xp.checkAddTx(mx.makeTx(tcA, accA, 1))
    xp.checkAddTx(mx.makeTx(tcB, accB, 0))

    # A's nonce-0 tx went stale when B's tx landed, A's nonce-1 tx did not
    let bundle = xp.checkAssembleBlock(2)
    check bundle.blk.transactions[0].txType == TxEip7702
    check bundle.blk.transactions[1].nonce == 1
    xp.checkImportBlock(bundle)

suite "TxPool contract code storage":
  let
    env = initEnv(Cancun)
    xp = env.xp
    mx = env.sender
    db = env.com.db.baseTxFrame()

  suiteTeardown:
    env.close()

  xp.prevRandao = prevRandao
  xp.feeRecipient = feeRecipient
  xp.timestamp = EthTime.now()

  test "contract code reaches the database only with an accepted block":
    const
      # PUSH1 0x2a PUSH1 0 SSTORE STOP
      runtimeCode = hexToSeqByte("0x602a60005500")
      # Store the runtime code in memory and return it
      initCode = hexToSeqByte("0x65602a600055006000526006601af3")
    let
      codeKey = contractCodeKey(keccak256(runtimeCode))
      tc = BaseTx(gasLimit: 200000, payload: initCode)

    xp.checkAddTx(mx.makeTx(tc, mx.getAccount(5), 0))
    let bundle = xp.checkAssembleBlock(1)
    # The built block may never be imported
    check not db.hasKey(codeKey.toOpenArray)

    var badBlk = bundle.blk
    badBlk.header.stateRoot = default(Hash32)
    check (waitFor xp.chain.importBlock(badBlk)).isErr
    check not db.hasKey(codeKey.toOpenArray)

    xp.checkImportBlock(bundle, 0)
    check db.hasKey(codeKey.toOpenArray)

suite "TxPool EIP-8141 MAX_VERIFY_GAS":
  let
    params = initParams()
    sender = TxSender.new(params, 30)

  initState(sender, params, Amsterdam)
  params.config.bogotaTime = Opt.some(0.EthTime)
  let
    env = initEnv(sender, params)
    xp = env.xp

  suiteTeardown:
    env.close()

  proc frameTx(verifyGas: GasInt, senderGas = 0.GasInt): Transaction =
    let payer = address"0x0000000000000000000000000000000000008141"
    result = Transaction(
      txType: TxEip8141,
      chainId: env.com.chainId,
      maxFeePerGas: 10.gwei.u256,
      maxPriorityFeePerGas: 1.gwei.u256,
      sender: payer,
      frames: @[TransactionFrame(
        mode: VERIFY_MODE,
        flags: APPROVE_PAYMENT_FLAG + APPROVE_EXECUTION_FLAG,
        target: Opt.some(payer),
        gasLimit: verifyGas)])
    if senderGas > 0:
      result.frames.add TransactionFrame(
        mode: SENDER_MODE,
        target: Opt.some(payer),
        gasLimit: senderGas)

  test "a frame transaction's intrinsic cost starts at 12000":
    # FRAME_TX_INTRINSIC_COST and FRAME_TX_PER_FRAME_COST for one frame
    # without data or value
    let tx = frameTx(50_000)
    check tx.intrinsicGas(Bogota, tx.sender).execution == GasInt(12_000 + 475)

  test "a protocol verifier's proof costs 48 gas per byte in the floor":
    proc floorWithProof(verifier: Address): GasInt =
      # A secp256k1 claim and its 65-byte proof
      var tx = frameTx(50_000)
      tx.frames.insert(TransactionFrame(
        mode: PROOF_MODE,
        target: Opt.some(verifier),
        gasLimit: 3_000,
        data: @[32'u8, 32] & newSeqWith(32, 1'u8) & newSeq[byte](32 + 65)), 0)
      tx.intrinsicGas(Bogota, tx.sender).floorDataGas

    let
      protocolVerifier = address"0x00000000000000000000000000000000000081a1"
      contractVerifier = address"0x0000000000000000000000000000000000001234"
    check floorWithProof(contractVerifier) - floorWithProof(protocolVerifier) ==
      GasInt(65 * (64 - 48))

  test "a proof frame shorter than its claim is rejected before its intrinsic gas is computed":
    let shortProof = TransactionFrame(
      mode: PROOF_MODE,
      target: Opt.some(address"0x00000000000000000000000000000000000081a1"), # secp256k1
      gasLimit: 3_000,
      data: newSeqWith(10, 5'u8))
    var tx = frameTx(50_000)
    tx.frames.insert(shortProof, 0)

    check validateTxBasic(env.com, tx, tx.sender, Bogota).isErr
    xp.checkAddTx(tx, txErrorBasicValidation)
    check xp.vmState.processTransaction(tx, tx.sender).isErr

  test "claim fields are 32 to 64 bytes long and the key is not zero":
    proc validClaim(data: seq[byte]): bool =
      var tx = frameTx(50_000)
      tx.frames.insert(TransactionFrame(
        mode: PROOF_MODE,
        target: Opt.some(address"0x00000000000000000000000000000000000081a1"), # secp256k1
        gasLimit: 3_000,
        data: data), 0)
      validateTxBasic(env.com, tx, tx.sender, Bogota).isOk

    let key = newSeqWith(65, 1'u8)
    check validClaim(@[64'u8, 64] & key[0 ..< 64] & newSeq[byte](64))
    for data in [
        @[31'u8, 32] & key[0 ..< 31] & newSeq[byte](32),
        @[65'u8, 32] & key & newSeq[byte](32),
        @[32'u8, 65] & key[0 ..< 32] & newSeq[byte](65),
        @[32'u8, 32] & newSeq[byte](64),
        @[32'u8, 32] & key[0 ..< 32] & newSeq[byte](31)]:
      check not validClaim(data)

  test "validation prefix at MAX_VERIFY_GAS is admitted, one gas over is rejected":
    let
      atCap = frameTx(MAX_VERIFY_GAS)
      overCap = frameTx(MAX_VERIFY_GAS + 1)
    check not atCap.exceedsVerifyGas()
    check overCap.exceedsVerifyGas()

    let rc = xp.addTx(atCap)
    check rc.isOk or rc.error != txErrorVerifyGasExceeded
    xp.checkAddTx(overCap, txErrorVerifyGasExceeded)

  test "proof frames count against MAX_VERIFY_GAS":
    proc withProof(verifyGas: GasInt): Transaction =
      let proof = TransactionFrame(
        mode: PROOF_MODE,
        target: Opt.some(address"0x00000000000000000000000000000000000081a1"), # secp256k1
        gasLimit: 3_000)
      var tx = frameTx(verifyGas)
      tx.frames.insert(proof, 0)
      tx

    check not withProof(MAX_VERIFY_GAS - 3_000).exceedsVerifyGas()
    check withProof(MAX_VERIFY_GAS - 3_000 + 1).exceedsVerifyGas()

  test "frame execution gas summing to 2^64-1 exceeds TX_MAX_GAS_LIMIT":
    # With the intrinsic gas added, the sum wraps uint64 to a small number
    let tx = frameTx(20_000, senderGas = GasInt.high - 20_000)
    xp.checkAddTx(tx, txErrorBasicValidation)

  test "the total gas limit may not exceed TX_MAX_TOTAL_GAS_LIMIT":
    var tx = frameTx(20_000)
    let maxExecutionGas = tx.intrinsicGas(Bogota, tx.sender).execution + 20_000
    tx.frames[0].stateGasLimit = TX_MAX_TOTAL_GAS_LIMIT.GasInt - maxExecutionGas
    check validateTxBasic(env.com, tx, tx.sender, Bogota).isOk
    # One gas more, and then sums that wrap uint64
    for excess in [1.GasInt, GasInt.high - tx.frames[0].stateGasLimit]:
      var invalid = tx
      invalid.frames[0].stateGasLimit += excess
      check validateTxBasic(env.com, invalid, tx.sender, Bogota).isErr

  test "both fee fields fit 128 bits":
    const limit = 1.u256 shl 128
    var tx = frameTx(20_000)
    tx.maxFeePerGas = limit - 1
    tx.maxPriorityFeePerGas = limit - 1
    check validateTxBasic(env.com, tx, tx.sender, Bogota).isOk
    var invalid = tx
    invalid.maxFeePerGas = limit
    check validateTxBasic(env.com, invalid, tx.sender, Bogota).isErr
    invalid = tx
    invalid.maxPriorityFeePerGas = limit
    check validateTxBasic(env.com, invalid, tx.sender, Bogota).isErr

  test "the pool admits only the frame shapes of the public mempool":
    const sponsor = address"0x0000000000000000000000000000000000001234"
    let
      proof = TransactionFrame(mode: PROOF_MODE,
        target: Opt.some(address"0x00000000000000000000000000000000000081a3"))
      contractProof = TransactionFrame(mode: PROOF_MODE, target: Opt.some(sponsor))
      expiry = TransactionFrame(mode: VERIFY_MODE,
        target: Opt.some(EXPIRY_VERIFIER_ADDRESS), data: newSeq[byte](8))
      verify = TransactionFrame(mode: VERIFY_MODE, flags: APPROVE_SCOPE_MASK)
      senderOnly = TransactionFrame(mode: VERIFY_MODE, flags: APPROVE_EXECUTION_FLAG)
      sponsored = TransactionFrame(mode: VERIFY_MODE, flags: APPROVE_PAYMENT_FLAG,
        target: Opt.some(sponsor))
      body = TransactionFrame(mode: SENDER_MODE, target: Opt.some(sponsor))
      entry = TransactionFrame(mode: DEFAULT_MODE, target: Opt.some(sponsor))

    proc admitted(frames: varargs[TransactionFrame]): bool =
      var tx = frameTx(20_000)
      tx.frames = @frames
      tx.hasPublicMempoolShape()

    check:
      admitted(verify)
      admitted(proof, proof, expiry, verify, body, entry)
      not admitted()
      not admitted(proof)
      not admitted(contractProof, verify)
      not admitted(expiry, expiry, verify)
      not admitted(expiry, proof, verify)
      not admitted(entry, verify) # such as a deployment
      not admitted(senderOnly, sponsored, body) # a paymaster
      not admitted(verify, body, expiry) # a later `VERIFY` frame

    var tx = frameTx(20_000)
    tx.frames[0].flags = APPROVE_EXECUTION_FLAG
    tx.frames.add sponsored
    xp.checkAddTx(tx, txErrorFramesNotAdmitted)

  test "frames after the payment approval do not count":
    check not frameTx(100_000, senderGas = 1_000_000).exceedsVerifyGas()

suite "TxPool EIP-8141 nonce":
  const
    payer = address"0x0000000000000000000000000000000000008142"
    # PUSH1 3 PUSH1 0 PUSH1 0 APPROVE: approves payment and execution
    approveCode = @[0x60'u8, 0x03, 0x60, 0x00, 0x60, 0x00, 0xaa]
  let
    params = initParams()
    sender = TxSender.new(params, 30)

  initState(sender, params, Amsterdam)
  params.config.bogotaTime = Opt.some(0.EthTime)
  params.genesis.alloc[payer] = GenesisAccount(
    balance: 1000000000000000000.u256, # 1 ether
    nonce: 1,
    code: approveCode,
  )
  params.genesis.alloc[VALIDATOR_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS] =
    GenesisAccount(code: @[0x00'u8])
  params.genesis.alloc[BUILDER_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS] =
    GenesisAccount(code: @[0x00'u8])
  let
    env = initEnv(sender, params)
    xp = env.xp

  suiteTeardown:
    env.close()

  proc frameTx(nonce: AccountNonce): Transaction =
    Transaction(
      txType: TxEip8141,
      chainId: env.com.chainId,
      nonce: nonce,
      maxFeePerGas: 10.gwei.u256,
      maxPriorityFeePerGas: 1.gwei.u256,
      sender: payer,
      frames: @[TransactionFrame(
        mode: VERIFY_MODE,
        flags: APPROVE_PAYMENT_FLAG + APPROVE_EXECUTION_FLAG,
        target: Opt.some(payer),
        gasLimit: 50_000)])

  test "a block frame transaction must carry the sender's account nonce":
    check xp.vmState.validateTransaction(frameTx(1), payer).isOk
    check xp.vmState.validateTransaction(frameTx(0), payer).isErr
    check xp.vmState.validateTransaction(frameTx(2), payer).isErr
    check xp.vmState.validateTransaction(frameTx(0), payer, skipNonceCheck = true).isOk

  test "nonce 2^64-1 is invalid":
    check validateTxBasic(env.com, frameTx(high(AccountNonce)), payer, Bogota).isErr

  test "a frame transaction carries a valid sidecar exactly when it has blobs":
    let
      blobTx = makeTx(
        MakeTxParams(chainId: env.com.chainId, key: sender.getAccount(0).key),
        BlobTx7594(recipient: Opt.some(recipient), gasLimit: 100000.GasInt,
          gasTip: 1.GasInt, gasFee: 1.GasInt, blobGasFee: 1.u256,
          blobCount: 1, blobID: 2))
      sidecar = blobTx.blobsBundle
    var tx = frameTx(1)
    tx.versionedHashes = blobTx.tx.versionedHashes
    var badSidecar = BlobsBundle(
      wrapperVersion: sidecar.wrapperVersion,
      blobs: sidecar.blobs,
      commitments: sidecar.commitments,
      proofs: sidecar.proofs)
    badSidecar.proofs[0].data[0] = badSidecar.proofs[0].data[0] xor 1

    xp.checkAddTx(PooledTransaction(tx: tx), txErrorInvalidBlob)
    xp.checkAddTx(PooledTransaction(tx: tx,
      blobsBundle: BlobsBundle(wrapperVersion: WrapperVersionEIP4844)),
      txErrorInvalidBlob)
    xp.checkAddTx(PooledTransaction(tx: tx, blobsBundle: badSidecar),
      txErrorInvalidBlob)
    xp.checkAddTx(PooledTransaction(tx: frameTx(1), blobsBundle: sidecar),
      txErrorInvalidBlob)
    xp.checkAddTx(PooledTransaction(tx: tx, blobsBundle: sidecar))
    xp.removeTx(computeTxHash(tx))

  test "peers identify a frame transaction by its payload hash":
    let
      key = sender.getAccount(1).key
      tx = frameTx(1).withSecp256k1Proofs([key], variant = 1)
      variant = frameTx(1).withSecp256k1Proofs([key], variant = 2)
      txHash = computeTxHash(tx)
      payloadHash = tx.computeWireHash
    # The variant differs only in a proof of the same length.
    check:
      computeTxHash(variant) == txHash
      variant.computeWireHash != payloadHash
      payloadHash != txHash

    xp.checkAddTx(tx)
    check:
      txHash in xp
      xp.containsWireHash(payloadHash)
      xp.getItemByWireHash(payloadHash).expect("pooled").id == txHash
      xp.getItem(txHash).expect("pooled").wireId == payloadHash
      # The transaction hash does not tell the variants apart.
      not xp.containsWireHash(txHash)
      not xp.containsWireHash(variant.computeWireHash)

    # The pool holds a transaction with the same transaction hash.
    xp.checkAddTx(variant, txErrorAlreadyKnown)
    check not xp.containsWireHash(variant.computeWireHash)

    xp.removeTx(txHash)
    check:
      txHash notin xp
      not xp.containsWireHash(payloadHash)

    # Once the first one is gone, the variant is admitted.
    xp.checkAddTx(variant)
    check xp.containsWireHash(variant.computeWireHash)
    xp.removeTx(txHash)
    check not xp.containsWireHash(variant.computeWireHash)

  test "a frame transaction with a proof that fails does not get into the pool":
    let
      tx = frameTx(1).withSecp256k1Proofs([sender.getAccount(1).key])
      txHash = computeTxHash(tx)
    var forged = tx
    forged.frames[0].data[^1] = forged.frames[0].data[^1] xor 1
    check computeTxHash(forged) == txHash
    xp.checkAddTx(forged, txErrorInvalidProof)

    # So it does not keep out the valid one.
    xp.checkAddTx(tx)
    xp.removeTx(txHash)

  test "a proof frame's gas must cover the verifier":
    let key = sender.getAccount(1).key
    xp.checkAddTx(
      frameTx(1).withSecp256k1Proofs([key], gasLimit = secp256k1ProofGas - 1),
      txErrorInvalidProof)

  test "the sender's balance must cover the fee budget":
    var tx = frameTx(1)
    tx.maxFeePerGas = env.chain.latestTxFrame.getBalance(payer)
    xp.checkAddTx(tx)
    xp.removeTx(computeTxHash(tx))
    tx.maxFeePerGas += 1.u256
    xp.checkAddTx(tx, txErrorTxInvalid)

  test "the pool rejects a frame transaction whose nonce is already used":
    xp.checkAddTx(frameTx(0), txErrorNonceTooSmall)

  test "the priority fee is capped by the fee budget":
    var tx = frameTx(1)
    tx.maxFeePerGas = 1_000_000.gwei.u256
    tx.maxPriorityFeePerGas = high(UInt128).stuint(256)
    let balance = env.chain.latestTxFrame.getBalance(payer)

    xp.checkAddTx(tx)
    let bundle = xp.checkAssembleBlock(1)
    xp.checkImportBlock(bundle, 0)

    check env.chain.latestTxFrame.getBalance(payer) ==
      balance - tx.maxFeePerGas

suite "TxPool EIP-7851 ECDSA-disabled delegation":
  proc initBogotaEnv(): TestEnv =
    let
      params = initParams()
      sender = TxSender.new(params, 30)

    initState(sender, params, Amsterdam)
    params.config.bogotaTime = Opt.some(0.EthTime)
    params.genesis.alloc[VALIDATOR_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS] =
      GenesisAccount(code: @[0x00'u8])
    params.genesis.alloc[BUILDER_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS] =
      GenesisAccount(code: @[0x00'u8])
    initEnv(sender, params)

  test "addTx rejects ECDSA tx from 0xef0101 sender":
    let
      env = initBogotaEnv()
      xp = env.xp
      mx = env.sender
      acc = mx.getAccount(0)
      delegate = address"000000000000000000000000000000000000dEaD"
      tc = BaseTx(txType: Opt.some(TxEip1559), gasLimit: 75000)

    xp.vmState.ledger.setCode(acc.address, @(addressToDisabledDelegation(delegate)))

    let ecdsaTx = mx.makeTx(tc, acc, 0)
    xp.checkAddTx(ecdsaTx, txErrorTxInvalid)

  test "removeNewBlockTxs evicts parked ECDSA txs after sender transitions to 0xef0101":
    let
      env = initBogotaEnv()
      xp = env.xp
      mx = env.sender
      victim = mx.getAccount(1)
      sponsor = mx.getAccount(2)
      delegate = address"000000000000000000000000000000000000dEaD"
      tc = BaseTx(txType: Opt.some(TxEip1559), gasLimit: 75000)
      parked0 = mx.makeTx(tc, victim, 0)
      parked1 = mx.makeTx(tc, victim, 1)
      sponsorTx = mx.makeTx(tc, sponsor, 0)

    xp.checkAddTx(parked0)
    xp.checkAddTx(parked1)
    xp.checkAddTx(sponsorTx)

    let
      sponsorItem = xp.getItem(computeTxHash(sponsorTx.tx)).expect("ok")
      bundle = checkAssembleBlock(xp, 1, Opt.some(@[sponsorItem]))

    checkImportBlock(xp, bundle)
    xp.followLatest()
    xp.vmState.ledger.setCode(victim.address, @(addressToDisabledDelegation(delegate)))

    xp.removeNewBlockTxs(bundle.blk)

    check not xp.contains(computeTxHash(parked0.tx))
    check not xp.contains(computeTxHash(parked1.tx))
    check xp.len == 0

  test "removeNewBlockTxs preserves EIP-8141 frame tx for 0xef0101 sender":
    let
      env = initBogotaEnv()
      xp = env.xp
      mx = env.sender
      victim = mx.getAccount(3)
      sponsor = mx.getAccount(4)
      delegate = address"000000000000000000000000000000000000dEaD"
      tc = BaseTx(txType: Opt.some(TxEip1559), gasLimit: 75000)
      parkedEcdsa = mx.makeTx(tc, victim, 0)
      frameTx = Transaction(
        txType: TxEip8141,
        chainId: env.com.chainId,
        nonce: 1,
        maxFeePerGas: 10.gwei.u256,
        maxPriorityFeePerGas: 1.gwei.u256,
        sender: victim.address,
        frames: @[TransactionFrame(
          mode: VERIFY_MODE,
          flags: APPROVE_PAYMENT_FLAG + APPROVE_EXECUTION_FLAG,
          target: Opt.some(victim.address),
          gasLimit: 50_000)])
      sponsorTx = mx.makeTx(tc, sponsor, 0)

    xp.checkAddTx(parkedEcdsa)
    xp.checkAddTx(frameTx)
    xp.checkAddTx(sponsorTx)

    let
      sponsorItem = xp.getItem(computeTxHash(sponsorTx.tx)).expect("ok")
      bundle = checkAssembleBlock(xp, 1, Opt.some(@[sponsorItem]))

    checkImportBlock(xp, bundle)
    xp.followLatest()
    xp.vmState.ledger.setCode(victim.address, @(addressToDisabledDelegation(delegate)))

    xp.removeNewBlockTxs(bundle.blk)

    check not xp.contains(computeTxHash(parkedEcdsa.tx))
    check xp.contains(computeTxHash(frameTx))
    check xp.len == 1

  test "removeEcdsaDisabledTxs skips TxEip8141-only contract senders without code lookup":
    let
      env = initBogotaEnv()
      xp = env.xp
      mx = env.sender
      frameSender = mx.getAccount(5)
      victim = mx.getAccount(6)
      sponsor = mx.getAccount(7)
      delegate = address"000000000000000000000000000000000000dEaD"
      tc = BaseTx(txType: Opt.some(TxEip1559), gasLimit: 75000)
      frameOnlyTx = Transaction(
        txType: TxEip8141,
        chainId: env.com.chainId,
        nonce: 0,
        maxFeePerGas: 10.gwei.u256,
        maxPriorityFeePerGas: 1.gwei.u256,
        sender: frameSender.address,
        frames: @[TransactionFrame(
          mode: VERIFY_MODE,
          flags: APPROVE_PAYMENT_FLAG + APPROVE_EXECUTION_FLAG,
          target: Opt.some(frameSender.address),
          gasLimit: 50_000)])
      parkedEcdsa = mx.makeTx(tc, victim, 0)
      sponsorTx = mx.makeTx(tc, sponsor, 0)

    xp.checkAddTx(frameOnlyTx)
    xp.checkAddTx(parkedEcdsa)
    xp.checkAddTx(sponsorTx)

    let
      sponsorItem = xp.getItem(computeTxHash(sponsorTx.tx)).expect("ok")
      bundle = checkAssembleBlock(xp, 1, Opt.some(@[sponsorItem]))

    checkImportBlock(xp, bundle)
    xp.followLatest()
    xp.vmState.ledger.setCode(frameSender.address, @[0x60'u8, 0x00, 0x60, 0x00, 0xf3])
    xp.vmState.ledger.setCode(victim.address, @(addressToDisabledDelegation(delegate)))
    xp.vmState.ledger.clearWrittenCode()
    xp.vmState.ledger.clearWitnessKeys()
    xp.vmState.ledger.collectWitness = true

    xp.removeNewBlockTxs(bundle.blk)

    let witnessKeys = xp.vmState.ledger.getWitnessKeys()
    check not witnessKeys.contains((frameSender.address, Opt.none(UInt256)))
    check witnessKeys.getOrDefault((victim.address, Opt.none(UInt256))) == true
    check xp.contains(computeTxHash(frameOnlyTx))
    check not xp.contains(computeTxHash(parkedEcdsa.tx))
    check xp.len == 1
