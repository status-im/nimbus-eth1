# Nimbus
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

import
  std/[atomics, strformat, strutils, importutils, sequtils, tables],
  eth/common/[keys, transaction_utils],
  stew/[byteutils, endians2],
  minilru,
  results,
  chronos,
  ../execution_chain/conf,
  ../execution_chain/db/[code_cache, storage_types],
  ../execution_chain/common/common,
  ../execution_chain/core/chain,
  ../execution_chain/core/tx_pool,
  ../execution_chain/db/core_db/memory_only,
  ../execution_chain/transaction,
  ../execution_chain/constants,
  ../execution_chain/db/ledger {.all.}, # import all private symbols
  unittest2

const
  genesisFile = "tests/customgenesis/cancun123.json"
  hexPrivKey  = "af1a9be9f1a54421cac82943820a0fe0f601bb5f4f6d0bccc81c613f0ce6ae22"

# The above privKey will generate this address
# senderAddr  = hexToByteArray[20]("73cf19657412508833f618a15e8251306b3e6ee5")

type
  TestEnv = object
    com: CommonRef
    xdb: CoreDbRef
    txs: seq[Transaction]
    txi: seq[int] # selected index into txs[] (crashable sender addresses)
    vaultKey: PrivateKey
    nonce   : uint64
    chainId : ChainId
    xp      : TxPoolRef
    chain   : ForkedChainRef

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------

proc pp*(a: Address): string =
  a.toHex[32 .. 39].toLowerAscii

proc pp*(tx: Transaction): string =
  "(" & tx.recoverSender().value().pp & "," & $tx.nonce & ")"

proc pp*(h: Hash32): string =
  h.data.toHex[52 .. 63].toLowerAscii

proc pp*(tx: Transaction; ledger: LedgerRef): string =
  let address = tx.recoverSender().value()
  "(" & address.pp &
    "," & $tx.nonce &
    ";" & $ledger.getNonce(address) &
    "," & $ledger.getBalance(address) &
    ")"

when isMainModule:
  import chronicles

  proc setTraceLevel =
    discard
    when defined(chronicles_runtime_filtering) and loggingEnabled:
      setLogLevel(LogLevel.TRACE)

  proc setErrorLevel =
    discard
    when defined(chronicles_runtime_filtering) and loggingEnabled:
      setLogLevel(LogLevel.ERROR)

# ------------------------------------------------------------------------------
# Private functions
# ------------------------------------------------------------------------------
proc privKey(keyHex: string): PrivateKey =
  let kRes = PrivateKey.fromHex(keyHex)
  if kRes.isErr:
    echo kRes.error
    quit(QuitFailure)

  kRes.get()

proc initEnv(): TestEnv =
  let
    conf = makeConfig(@[
      "--network:" & genesisFile
    ])
    params = conf.computeNetworkParams()

  let
    com = CommonRef.new(
      newCoreDbRef DefaultDbMemory,
      params
    )
    chain = ForkedChainRef.init(com)

  TestEnv(
    com     : com,
    xdb     : com.db,
    vaultKey: privKey(hexPrivKey),
    nonce   : 0'u64,
    chainId : params.config.chainId,
    xp      : TxPoolRef.new(chain),
    chain   : chain,
  )

func makeTx(
    env: var TestEnv,
    recipient: Address,
    amount: UInt256,
    payload: openArray[byte] = []): Transaction =
  const
    gasLimit = 75000.GasInt
    gasPrice = 30.gwei

  let tx = Transaction(
    txType  : TxLegacy,
    chainId : env.chainId,
    nonce   : AccountNonce(env.nonce),
    gasPrice: gasPrice.u256,
    gasLimit: gasLimit,
    to      : Opt.some(recipient),
    value   : amount,
    payload : @payload
  )

  inc env.nonce
  signTransaction(tx, env.vaultKey, eip155 = true)

func initAddr(z: int): Address =
  const L = sizeof(result)
  result.data[L-sizeof(uint32)..^1] = toBytesBE(z.uint32)

proc importBlock(env: TestEnv; blk: Block) =
  (waitFor env.chain.importBlock(blk)).isOkOr:
    raiseAssert "persistBlocks() failed at block #" &
      $blk.header.number & " msg: " & error.msg

proc getLedger(txFrame: CoreDbTxRef): LedgerRef =
  LedgerRef.init(txFrame)

func getRecipient(tx: Transaction): Address =
  tx.to.expect("transaction have no recipient")

# ------------------------------------------------------------------------------
# Crash test function, finding out about how the transaction framework works ..
# ------------------------------------------------------------------------------

proc modBalance(ledger: LedgerRef, address: Address) =
  ## This function is crucial for profucing the crash. If must
  ## modify the balance so that the database gets written.
  # ledger.blindBalanceSetter(address)
  ledger.addBalance(address, 1.u256, checkEmptyAccount = false)


proc runTrial2ok(env: TestEnv, ledger: LedgerRef; inx: int) =
  ## Run two blocks, the first one with *rollback*.
  let eAddr = env.txs[inx].getRecipient

  block:
    let savePoint = ledger.beginSavePoint
    ledger.modBalance(eAddr)
    ledger.rollback(savePoint)

  block:
    let savePoint = ledger.beginSavePoint
    ledger.modBalance(eAddr)
    ledger.commit(savePoint)

  ledger.persist(clearEmptyAccounts = false)


proc runTrial3(env: TestEnv, ledger: LedgerRef; inx: int; rollback: bool) =
  ## Run three blocks, the second one optionally with *rollback*.
  let eAddr = env.txs[inx].getRecipient

  block:
    let savePoint = ledger.beginSavePoint
    ledger.modBalance(eAddr)
    ledger.commit(savePoint)
    ledger.persist(clearEmptyAccounts = false)

  block body2:
    let savePoint = ledger.beginSavePoint
    ledger.modBalance(eAddr)

    if rollback:
      ledger.rollback(savePoint)
      break body2

    ledger.commit(savePoint)
    ledger.persist(clearEmptyAccounts = false)

  block:
    let savePoint = ledger.beginSavePoint
    ledger.modBalance(eAddr)
    ledger.commit(savePoint)
    ledger.persist(clearEmptyAccounts = false)


proc runTrial3Survive(env: TestEnv, ledger: LedgerRef; inx: int; noisy = false) =
  ## Run three blocks with extra db frames and *rollback*.
  let eAddr = env.txs[inx].getRecipient

  block:
    block:
      let savePoint = ledger.beginSavePoint
      ledger.modBalance(eAddr)
      ledger.commit(savePoint)
      ledger.persist(clearEmptyAccounts = false)

    block:
      let savePoint = ledger.beginSavePoint
      ledger.modBalance(eAddr)
      ledger.rollback(savePoint)

  block:
    block:
      let savePoint = ledger.beginSavePoint
      ledger.modBalance(eAddr)
      ledger.commit(savePoint)

      ledger.persist(clearEmptyAccounts = false)

      ledger.persist(clearEmptyAccounts = false)

proc runTrial4(env: TestEnv, ledger: LedgerRef; inx: int; rollback: bool) =
  ## Like `runTrial3()` but with four blocks and extra db transaction frames.
  let eAddr = env.txs[inx].getRecipient

  block:
    block:
      let savePoint = ledger.beginSavePoint
      ledger.modBalance(eAddr)
      ledger.commit(savePoint)
      ledger.persist(clearEmptyAccounts = false)

    block:
      let savePoint = ledger.beginSavePoint
      ledger.modBalance(eAddr)
      ledger.commit(savePoint)
      ledger.persist(clearEmptyAccounts = false)

    block body3:
      let savePoint = ledger.beginSavePoint
      ledger.modBalance(eAddr)

      if rollback:
        ledger.rollback(savePoint)
        break body3

      ledger.commit(savePoint)
      ledger.persist(clearEmptyAccounts = false)

  block:
    block:
      let savePoint = ledger.beginSavePoint
      ledger.modBalance(eAddr)
      ledger.commit(savePoint)
      ledger.persist(clearEmptyAccounts = false)

# ------------------------------------------------------------------------------
# Test Runner
# ------------------------------------------------------------------------------

const
  NumTransactions = 17
  NumBlocks = 13
  feeRecipient = initAddr(401)
  prevRandao = Bytes32 EMPTY_UNCLE_HASH # it can be any valid hash

proc runLedgerTransactionTests(noisy = true) =
  suite "Ledger nesting scenarios":
    var env = initEnv()

    suiteTeardown:
      env.xp.dispose()
      waitFor env.chain.flushBaseLoop()

    test "Create transactions and blocks":
      var
        recipientSeed = 501
        blockTime = EthTime.now()

      for _ in 0..<NumBlocks:
        for _ in 0..<NumTransactions:
          let recipient = initAddr(recipientSeed)
          let tx = env.makeTx(recipient, 1.u256)
          check env.xp.addTx(tx).isOk
          inc recipientSeed

        check env.xp.len == NumTransactions
        env.xp.prevRandao = prevRandao
        env.xp.feeRecipient = feeRecipient
        env.xp.timestamp = blockTime

        blockTime = EthTime(blockTime.uint64 + 1'u64)

        let r = env.xp.assembleBlock(env.xp.chain.latestHash)
        if r.isErr:
          debugEcho r.error
          check false
          return

        let blk = r.get.blk
        env.importBlock(blk)

        check blk.transactions.len == NumTransactions
        env.xp.removeNewBlockTxs(blk)
        for tx in blk.transactions:
          env.txs.add tx

    let head = env.chain.latestHeader
    test &"Collect unique recipient addresses from {env.txs.len} txs," &
        &" head=#{head.number}":
      # since we generate our own transactions instead of replaying
      # from testnet blocks, the recipients already unique.
      for n,tx in env.txs:
        #let a = tx.getRecipient
        env.txi.add n

    test &"Run {env.txi.len} two-step trials with rollback":
      for n in env.txi:
        let dbTx = env.xdb.txFrameBegin()
        defer: dbTx.dispose()
        let ledger = dbTx.getLedger()
        defer: ledger.dispose()
        env.runTrial2ok(ledger, n)

    test &"Run {env.txi.len} three-step trials with rollback":
      for n in env.txi:
        let dbTx = env.xdb.txFrameBegin()
        defer: dbTx.dispose()
        let ledger = dbTx.getLedger()
        defer: ledger.dispose()
        env.runTrial3(ledger, n, rollback = true)

    test &"Run {env.txi.len} three-step trials with extra db frame rollback" &
        " throwing Exceptions":
      for n in env.txi:
        let dbTx = env.xdb.txFrameBegin()
        defer: dbTx.dispose()
        let ledger = dbTx.getLedger()
        defer: ledger.dispose()
        env.runTrial3Survive(ledger, n, noisy)

    test &"Run {env.txi.len} tree-step trials without rollback":
      for n in env.txi:
        let dbTx = env.xdb.txFrameBegin()
        defer: dbTx.dispose()
        let ledger = dbTx.getLedger()
        defer: ledger.dispose()
        env.runTrial3(ledger, n, rollback = false)

    test &"Run {env.txi.len} four-step trials with rollback and db frames":
      for n in env.txi:
        let dbTx = env.xdb.txFrameBegin()
        defer: dbTx.dispose()
        let ledger = dbTx.getLedger()
        defer: ledger.dispose()
        env.runTrial4(ledger, n, rollback = true)

proc runLedgerBasicOperationsTests() =
  privateAccess(LedgerRef)
  privateAccess(LedgerSpRef)
  privateAccess(CodeBytes)
  privateAccess(typeof(default(CodeBytes).p[]))
  suite "Ledger basic operations tests":
    setup:
      const emptyAcc {.used.} = Account.init()

      var
        memDB = newCoreDbRef DefaultDbMemory
        ledger {.used.} = LedgerRef.init(memDB.baseTxFrame())
        address {.used.} = address"0x0f572e5295c57f15886f9b263e2f6d2d6c7b5ec6"
        code {.used.} = hexToSeqByte("0x0f572e5295c57f15886f9b263e2f6d2d6c7b5ec6")
        stateRoot {.used.} : Hash32

    teardown:
      ledger.dispose()

    test "initcode cache admission waits for the outermost commit":
      let
        codeHash = keccak256(code)
        executed = CodeBytes.init(code)
        outer = ledger.beginSavePoint()
        inner = ledger.beginSavePoint()
      ledger.cacheCodeOnCommit(codeHash, executed.share())
      check ledger.peekCode(codeHash).isNil
      ledger.commit(inner)
      check ledger.peekCode(codeHash).isNil
      ledger.commit(outer)
      check:
        ledger.peekCode(codeHash).p == executed.p
        not executed.persisted
        inner.pendingCode.len == 0
        outer.pendingCode.len == 0
        ledger.savePoint.pendingCode.len == 0

    test "initcode cache peek and rollback preserve LRU entries and order":
      ledger.code.dispose()
      reset(ledger.code)
      ledger.code.init(2)
      let
        codeHash = keccak256(code)
        executed = CodeBytes.init(code)
        other = CodeBytes.init(@[0x00.byte])
        otherHash = keccak256(other.bytes)
      ledger.code.put(codeHash, executed)
      ledger.code.put(otherHash, other)
      check ledger.peekCode(codeHash).p == executed.p
      let
        outer = ledger.beginSavePoint()
        inner = ledger.beginSavePoint()
      ledger.cacheCodeOnCommit(codeHash, executed.share())
      ledger.cacheCodeOnCommit(keccak256([0xfe.byte]), CodeBytes.init(@[0xfe.byte]))
      ledger.commit(inner)
      ledger.rollback(outer)
      check:
        not ledger.peekCode(codeHash).isNil
        not ledger.peekCode(otherHash).isNil
        outer.pendingCode.len == 0

      let successful = ledger.beginSavePoint()
      ledger.cacheCodeOnCommit(codeHash, executed.share())
      ledger.commit(successful)
      ledger.code.put(keccak256([0xfd.byte]), other)
      check:
        not ledger.peekCode(codeHash).isNil
        ledger.peekCode(otherHash).isNil

    test "peeked and rolled back initcode is evicted first":
      ledger.code.dispose()
      reset(ledger.code)
      ledger.code.init(2)
      let
        codeHash = keccak256(code)
        executed = CodeBytes.init(code)
        other = CodeBytes.init([0x00.byte])
        otherHash = keccak256(other.bytes)
      ledger.code.put(codeHash, executed)
      ledger.code.put(otherHash, other)
      check ledger.peekCode(codeHash).p == executed.p
      let outer = ledger.beginSavePoint()
      ledger.cacheCodeOnCommit(codeHash, executed.share())
      ledger.rollback(outer)
      ledger.code.put(keccak256([0xfd.byte]), other)
      check:
        ledger.peekCode(codeHash).isNil
        not ledger.peekCode(otherHash).isNil

    test "code cache releases replaced, evicted and remaining code":
      let
        first = CodeBytes.init([0x01.byte])
        second = CodeBytes.init([0x02.byte])
        hash1 = keccak256([0x01.byte])
        hash2 = keccak256([0x02.byte])
      template refs(c: CodeBytes): int = c.p.refs.load()

      var disabled: CodeCache
      disabled.put(hash1, first)
      check:
        disabled.get(hash1).isNil
        first.refs == 1

      var cache: CodeCache
      cache.init(1)
      cache.put(hash1, first)
      cache.put(hash1, first)
      check first.refs == 2
      cache.put(hash2, second)
      check:
        first.refs == 1
        second.refs == 2
      var hit = cache.get(hash2)
      check second.refs == 3
      hit.dispose()
      hit.dispose()
      cache.dispose()
      check second.refs == 1

    test "disposing the ledger releases all code":
      template refs(c: CodeBytes): int = c.p.refs.load()
      let addr2 = address"0x00000000000000000000000000000000000000aa"
      ledger.setCode(address, code)
      ledger.persist(clearEmptyAccounts = false)
      let
        held = ledger.getCode(address).share()
        original = ledger.getOriginalCode(address).share()
      let committed = ledger.beginSavePoint()
      ledger.setCode(address, @[0x01.byte])
      ledger.setCode(addr2, code)
      ledger.commit(committed)
      let reverted = ledger.beginSavePoint()
      ledger.setCode(address, @[0x02.byte])
      ledger.cacheCodeOnCommit(keccak256(code), held.share())
      ledger.rollback(reverted)
      check @(ledger.getCode(address).bytes) == [0x01.byte]
      let current = ledger.getCode(address).share()
      ledger.persist(clearEmptyAccounts = false, clearCache = true)
      ledger.persist(clearEmptyAccounts = false, clearCache = true)
      check current.refs == 1
      let reloaded = ledger.getCode(address).share()
      check reloaded.refs == 3
      discard ledger.beginSavePoint()
      ledger.cacheCodeOnCommit(keccak256(code), held.share())
      ledger.dispose()
      check:
        reloaded.refs == 1
        held.refs == (if held.p == original.p: 2 else: 1)

    test "rolled back child initcode is excluded from a successful parent":
      let
        codeHash = keccak256(code)
        outer = ledger.beginSavePoint()
        inner = ledger.beginSavePoint()
      ledger.cacheCodeOnCommit(codeHash, CodeBytes.init(code))
      ledger.rollback(inner)
      ledger.commit(outer)
      check ledger.peekCode(codeHash).isNil

    test "accountExists and isAccountEmpty":
      check ledger.accountExists(address) == false
      check ledger.isAccountEmpty(address) == true

      ledger.setBalance(address, 1000.u256)

      check ledger.accountExists(address) == true
      check ledger.isAccountEmpty(address) == false

      ledger.setBalance(address, 0.u256)
      ledger.setNonce(address, 1)
      check ledger.isAccountEmpty(address) == false

      ledger.setCode(address, code)
      ledger.setNonce(address, 0)
      check ledger.isAccountEmpty(address) == false

      ledger.setCode(address, newSeq[byte]())
      check ledger.isAccountEmpty(address) == true
      check ledger.accountExists(address) == true

    test "Ledger various operations":
      var ledger = LedgerRef.init(memDB.baseTxFrame())
      defer: ledger.dispose()
      var addr1 = initAddr(1)

      check ledger.isAccountEmpty(addr1) == true
      check ledger.accountExists(addr1) == false
      check ledger.contractCollision(addr1) == false

      ledger.setBalance(addr1, 1000.u256)
      check ledger.getBalance(addr1) == 1000.u256
      ledger.subBalance(addr1, 100.u256)
      check ledger.getBalance(addr1) == 900.u256
      ledger.addBalance(addr1, 200.u256, checkEmptyAccount = false)
      check ledger.getBalance(addr1) == 1100.u256

      ledger.setNonce(addr1, 1)
      check ledger.getNonce(addr1) == 1
      ledger.incNonce(addr1)
      check ledger.getNonce(addr1) == 2

      ledger.setCode(addr1, code)
      check @(ledger.getCode(addr1).bytes) == code

      ledger.setStorage(addr1, 1.u256, 10.u256)
      check ledger.getStorage(addr1, 1.u256) == 10.u256
      check ledger.getCommittedStorage(addr1, 1.u256) == 0.u256

      check ledger.contractCollision(addr1) == true
      check ledger.getCodeSize(addr1) == code.len

      ledger.persist(clearEmptyAccounts = false)
      stateRoot = ledger.getStateRoot()

      var db = LedgerRef.init(memDB.baseTxFrame())
      defer: db.dispose()
      db.setBalance(addr1, 1100.u256)
      db.setNonce(addr1, 2)
      db.setCode(addr1, code)
      db.setStorage(addr1, 1.u256, 10.u256)
      check stateRoot == db.getStateRoot()

      # Ledger readonly operations using previous hash
      var ac2 = LedgerRef.init(memDB.baseTxFrame())
      defer: ac2.dispose()
      var addr2 = initAddr(2)

      check ac2.getCodeHash(addr2) == default(Hash32) # All-zeroes for non-existant account
      check ac2.getBalance(addr2) == emptyAcc.balance
      check ac2.getNonce(addr2) == emptyAcc.nonce
      check ac2.getCode(addr2).len == 0
      check ac2.getCodeSize(addr2) == 0
      check ac2.getCommittedStorage(addr2, 1.u256) == 0.u256
      check ac2.getStorage(addr2, 1.u256) == 0.u256
      check ac2.contractCollision(addr2) == false
      check ac2.accountExists(addr2) == false
      check ac2.isAccountEmpty(addr2) == true

      ac2.persist(clearEmptyAccounts = false)
      # readonly operations should not modify
      # state trie at all
      check ac2.getStateRoot() == stateRoot

    test "Ledger code retrieval after persist called":
      var ledger = LedgerRef.init(memDB.baseTxFrame())
      defer: ledger.dispose()
      var addr2 = initAddr(2)
      ledger.setCode(addr2, code)
      ledger.persist(clearEmptyAccounts = false)
      check @(ledger.getCode(addr2).bytes) == code
      let val = memDB.baseTxFrame().getCodeByHash(keccak256(code)).valueOr: EmptyBlob
      check val == code

    test "Stateless: code written earlier in the block serves reads by hash":
      let
        bob = initAddr(2)
        alice = initAddr(3)
      block:
        # Pre-state: bob holds code that is not in the database, as when a
        # witness omits it
        let frame = memDB.baseTxFrame()
        frame
          .mergeAccount(
            bob.computeAccPath, CoreDbAccount(codeHash: keccak256(code)), true
          )
          .expect("ok")

      # A rolled back write must not serve the code
      let reverted = LedgerRef.init(memDB.baseTxFrame(), false, stateless = true)
      defer: reverted.dispose()
      let sp = reverted.beginSavePoint()
      reverted.setCode(alice, code)
      reverted.rollback(sp)
      check:
        reverted.getCodeSize(bob) == 0
        reverted.fatalError.isSome

      # A committed write serves it, even when cleared again (never persisted)
      let ledger = LedgerRef.init(memDB.baseTxFrame(), false, stateless = true)
      defer: ledger.dispose()
      let sp2 = ledger.beginSavePoint()
      ledger.setCode(alice, code)
      ledger.setCode(alice, @[])
      ledger.commit(sp2)
      ledger.persist(clearEmptyAccounts = false)
      check:
        ledger.getCodeSize(bob) == code.len
        @(ledger.getCode(bob).bytes) == code
        @(ledger.getOriginalCode(bob).bytes) == code
        ledger.fatalError.isNone

    test "accessList operations":
      proc verifyAddrs(ledger: LedgerRef, addrs: varargs[int]): bool =
        for c in addrs:
          if not ledger.inAccessList(c.initAddr):
            return false
        true

      proc verifySlots(ledger: LedgerRef, address: int, slots: varargs[int]): bool =      
        let a = address.initAddr
        for c in slots:
          if not ledger.inAccessList(a, c.u256):
            return false
        true

      proc accessList(ledger: LedgerRef, address: int) {.inline.} =
        ledger.accessList(address.initAddr)

      proc accessList(ledger: LedgerRef, address, slot: int) {.inline.} =
        ledger.accessList(address.initAddr, slot.u256)

      var ledger = LedgerRef.init(memDB.baseTxFrame())
      defer: ledger.dispose()

      ledger.accessList(0xaa)
      ledger.accessList(0xbb, 0x01)
      ledger.accessList(0xbb, 0x02)
      
      check ledger.verifyAddrs(0xaa)
      # 0xaa and 0xbb located in different set
      check ledger.verifyAddrs(0xbb) == false            
      check ledger.verifySlots(0xbb, 0x01, 0x02)
      check ledger.verifySlots(0xaa, 0x01) == false
      check ledger.verifySlots(0xaa, 0x02) == false

      var sp = ledger.beginSavePoint
      # some new ones
      ledger.accessList(0xbb, 0x03)
      ledger.accessList(0xaa, 0x01)
      ledger.accessList(0xcc, 0x01)
      ledger.accessList(0xcc)
      ledger.accessList(0xbb)

      check ledger.verifyAddrs(0xaa)
      check ledger.verifyAddrs(0xbb)
      # only 0xcc available in both set
      check ledger.verifyAddrs(0xcc)
      check ledger.verifySlots(0xaa, 0x01)
      check ledger.verifySlots(0xbb, 0x01, 0x02, 0x03)
      check ledger.verifySlots(0xcc, 0x01)

      ledger.rollback(sp)
      check ledger.verifyAddrs(0xaa)
      check ledger.verifyAddrs(0xbb) == false
      check ledger.verifyAddrs(0xcc) == false
      check ledger.verifySlots(0xcc, 0x01) == false

      sp = ledger.beginSavePoint
      ledger.accessList(0xbb, 0x03)
      ledger.accessList(0xaa, 0x01)
      ledger.accessList(0xcc, 0x01)
      ledger.accessList(0xcc)
      ledger.accessList(0xdd, 0x04)
      ledger.commit(sp)

      check ledger.verifyAddrs(0xaa, 0xcc)
      check ledger.verifyAddrs(0xbb) == false
      check ledger.verifySlots(0xaa, 0x01)
      check ledger.verifySlots(0xbb, 0x01, 0x02, 0x03)
      check ledger.verifySlots(0xcc, 0x01)
      check ledger.verifySlots(0xdd, 0x04)

    test "getAccessList sorts addresses and storage keys":
      const
        slots = [0x07, 0x0100, 0x03, 0xff, 0x00, 0x1234, 0x02, 0x10]
        sortedSlots = [0x00, 0x02, 0x03, 0x07, 0x10, 0xff, 0x0100, 0x1234]

      # Only the odd addresses have storage keys
      var ledger = LedgerRef.init(memDB.baseTxFrame())
      defer: ledger.dispose()
      for address in [0xdd, 0x0100, 0xaa, 0xff, 0x02, 0xcc, 0x1235, 0xbb]:
        ledger.accessList(address.initAddr)
        if address mod 2 == 1:
          for slot in slots:
            ledger.accessList(address.initAddr, slot.u256)

      var expected: transactions.AccessList
      for address in [0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0xff, 0x0100, 0x1235]:
        expected.add AccessPair(
          address: address.initAddr,
          storageKeys:
            if address mod 2 == 1: sortedSlots.mapIt(it.u256.to(Bytes32))
            else: @[])
      check ledger.getAccessList() == expected

    test "ReadOnlyLedger accessList slot check":
      var ledger = LedgerRef.init(memDB.baseTxFrame())
      defer: ledger.dispose()
      let
        a = initAddr(0xee)
        b = initAddr(0xef)
      ledger.accessList(a)
      ledger.accessList(b, 1.u256)
      let ro = ReadOnlyLedger(ledger)
      # warm address, cold slot
      check ro.inAccessList(a)
      check ro.inAccessList(a, 1.u256) == false
      # warm slot, address itself not in the address set
      check ro.inAccessList(b) == false
      check ro.inAccessList(b, 1.u256)

    test "ledger contractCollision":
      # use previous hash
      var ledger = LedgerRef.init(memDB.baseTxFrame())
      defer: ledger.dispose()
      let addr2 = initAddr(2)
      check ledger.contractCollision(addr2) == false

      ledger.setStorage(addr2, 1.u256, 1.u256)
      check ledger.contractCollision(addr2) == false

      ledger.persist(clearEmptyAccounts = false)
      check ledger.contractCollision(addr2) == true

      let addr3 = initAddr(3)
      check ledger.contractCollision(addr3) == false
      ledger.setCode(addr3, @[0xaa.byte, 0xbb])
      check ledger.contractCollision(addr3) == true

      let addr4 = initAddr(4)
      check ledger.contractCollision(addr4) == false
      ledger.setNonce(addr4, 1)
      check ledger.contractCollision(addr4) == true

    test "clearStorage flag does not leak into the next block":
      var ledger = LedgerRef.init(memDB.baseTxFrame())
      defer: ledger.dispose()
      let target = initAddr(0x99)

      # Block 1: create the account (NewlyCreated) with a committed storage value.
      ledger.clearStorage(target) # marks the account NewlyCreated
      ledger.setStorage(target, 1.u256, 100.u256)
      ledger.persist(clearEmptyAccounts = false, hold = true)
      ledger.persist(clearEmptyAccounts = false) # end of block -> persistHeld

      # Block 2: the account is served from the warm cache. A new slot is
      # written (as by a system call) and the slot committed in block 1 must
      # still be readable.
      ledger.setStorage(target, 2.u256, 200.u256)
      check ledger.getStorage(target, 1.u256) == 100.u256
      check ledger.getStorage(target, 2.u256) == 200.u256
      ledger.persist(clearEmptyAccounts = false)

      # A third block: the committed values are stable and the state root is
      # unaffected by the flag having been consumed.
      let stateRoot = ledger.getStateRoot()
      let fresh = LedgerRef.init(memDB.baseTxFrame())
      defer: fresh.dispose()
      check: fresh.getStateRoot() == stateRoot
      check: ledger.getStorage(target, 1.u256) == 100.u256
      check: ledger.getStorage(target, 2.u256) == 200.u256

    test "RIPEMD160 touch survives the rollback of a failed call":
      let frame = memDB.baseTxFrame()
      var ledger = LedgerRef.init(frame)
      defer: ledger.dispose()
      ledger.touch(RIPEMD_ADDR)
      ledger.persist(clearEmptyAccounts = false)

      ledger.dispose()
      ledger = LedgerRef.init(frame)
      var sp = ledger.beginSavePoint()
      ledger.addBalance(RIPEMD_ADDR, 0.u256, checkEmptyAccount = true)
      ledger.rollback(sp)
      ledger.persist(clearEmptyAccounts = true)
      check ledger.accountExists(RIPEMD_ADDR)

      ledger.dispose()
      ledger = LedgerRef.init(frame)
      sp = ledger.beginSavePoint()
      ledger.addBalance(RIPEMD_ADDR, 0.u256, checkEmptyAccount = true)
      ledger.ripemdSpecial()
      ledger.rollback(sp)
      ledger.persist(clearEmptyAccounts = true)
      let fresh = LedgerRef.init(frame)
      defer: fresh.dispose()
      check:
        not ledger.accountExists(RIPEMD_ADDR)
        not fresh.accountExists(RIPEMD_ADDR)

    test "RIPEMD160 touch does not outlive reinit":
      let
        frame = memDB.baseTxFrame()
        ledger = LedgerRef.init(frame)
      defer: ledger.dispose()
      ledger.touch(RIPEMD_ADDR)
      ledger.persist(clearEmptyAccounts = false)

      ledger.ripemdSpecial()
      ledger.reinit(frame.txFrameBegin())
      ledger.persist(clearEmptyAccounts = true)
      check ledger.accountExists(RIPEMD_ADDR)

    test "RIPEMD160 touch does not outlive its transaction":
      let
        frame = memDB.baseTxFrame()
        ledger = LedgerRef.init(frame)
      defer: ledger.dispose()
      ledger.touch(RIPEMD_ADDR)
      ledger.persist(clearEmptyAccounts = false)

      ledger.ripemdSpecial()
      ledger.persist(clearEmptyAccounts = false)
      ledger.persist(clearEmptyAccounts = true)
      check ledger.accountExists(RIPEMD_ADDR)

    test "Ledger storage iterator":
      var ledger = LedgerRef.init(memDB.baseTxFrame(), storeSlotHash = true)
      defer: ledger.dispose()
      let addr2 = initAddr(2)
      ledger.setStorage(addr2, 1.u256, 2.u256)
      ledger.setStorage(addr2, 2.u256, 3.u256)

      var keys: seq[UInt256]
      var vals: seq[UInt256]
      for k, v in ledger.cachedStorage(addr2):
        keys.add k
        vals.add v

      # no cache for new accounts
      check keys.len == 0
      check vals.len == 0

      keys.reset
      vals.reset

      for k, v in ledger.storage(addr2):
        keys.add k
        vals.add k

      # before persist, there are no storages in db
      check keys.len == 0
      check vals.len == 0

      ledger.persist(clearEmptyAccounts = false)
      for k, v in ledger.cachedStorage(addr2):
        keys.add k
        vals.add v

      # after persist, there are storages in cache
      check keys.len == 2
      check vals.len == 2

      check 1.u256 in keys
      check 2.u256 in keys

      # after persist, the values are what we put into
      check 2.u256 in vals
      check 3.u256 in vals

      keys.reset
      vals.reset

      for k, v in ledger.storage(addr2):
        keys.add k
        vals.add v

      # after persist, there are storages in db
      check keys.len == 2
      check vals.len == 2

      check 1.u256 in keys
      check 2.u256 in keys

      check 2.u256 in vals
      check 3.u256 in vals


    test "Witness keys - Get account":
      var
        ledger = LedgerRef.init(memDB.baseTxFrame(), false, collectWitness = true)
        addr1 = initAddr(1)
      defer: ledger.dispose()

      discard ledger.getAccount(addr1)

      let
        witnessKeys = ledger.getWitnessKeys()
        key = (addr1, Opt.none(UInt256))
      check:
        witnessKeys.len() == 1
        witnessKeys.contains(key)
        witnessKeys.getOrDefault(key) == false

    test "Witness keys - Get code":
      let
        addr1 = initAddr(1)
        addr2 = initAddr(2)
        addr3 = initAddr(3)
      block: # Only a read of non-empty pre-state code marks the code touched
        let pre = LedgerRef.init(memDB.baseTxFrame(), false)
        defer: pre.dispose()
        pre.setCode(addr1, @[0x00'u8])
        pre.setCode(addr3, @[0x01'u8])
        pre.persist(clearEmptyAccounts = false)

      var ledger = LedgerRef.init(memDB.baseTxFrame(), false, collectWitness = true)
      defer: ledger.dispose()
      ledger.setCode(addr3, @[]) # cleared before it is read
      discard ledger.getCode(addr1)
      discard ledger.getCode(addr2)
      discard ledger.getCode(addr3)

      let
        witnessKeys = ledger.getWitnessKeys()
        key = (addr1, Opt.none(UInt256))
      check:
        witnessKeys.len() == 3
        witnessKeys.contains(key)
        witnessKeys.getOrDefault(key) == true
        witnessKeys.getOrDefault((addr2, Opt.none(UInt256))) == false
        witnessKeys.getOrDefault((addr3, Opt.none(UInt256))) == false

    test "Witness keys - Get storage":
      var
        ledger = LedgerRef.init(memDB.baseTxFrame(), false, collectWitness = true)
        addr1 = initAddr(1)
        slot1 = 1.u256
      defer: ledger.dispose()

      discard ledger.getStorage(addr1, slot1)

      let
        witnessKeys = ledger.getWitnessKeys()
        key = (addr1, Opt.some(slot1))
      check:
        witnessKeys.len() == 2
        witnessKeys.contains(key)
        witnessKeys.getOrDefault(key) == false

    test "Witness keys - Set storage":
      var
        ledger = LedgerRef.init(memDB.baseTxFrame(), false, collectWitness = true)
        addr1 = initAddr(1)
        slot1 = 1.u256
      defer: ledger.dispose()

      ledger.setStorage(addr1, slot1, slot1)

      let
        witnessKeys = ledger.getWitnessKeys()
        key = (addr1, Opt.some(slot1))
      check:
        witnessKeys.len() == 2
        witnessKeys.contains(key)
        witnessKeys.getOrDefault(key) == false

    test "Witness keys - Get account, code and storage":
      var
        addr1 = initAddr(1)
        addr2 = initAddr(2)
        addr3 = initAddr(3)
        slot1 = 1.u256
      block:
        let pre = LedgerRef.init(memDB.baseTxFrame(), false)
        defer: pre.dispose()
        pre.setCode(addr1, @[0x00'u8])
        pre.setCode(addr2, @[0x01'u8])
        pre.persist(clearEmptyAccounts = false)

      var ledger = LedgerRef.init(memDB.baseTxFrame(), false, collectWitness = true)
      defer: ledger.dispose()

      discard ledger.getAccount(addr1)
      discard ledger.getCode(addr2)
      discard ledger.getCode(addr1)
      discard ledger.getStorage(addr2, slot1)
      discard ledger.getStorage(addr1, slot1)
      discard ledger.getStorage(addr2, slot1)
      discard ledger.getAccount(addr3)

      let witnessKeys = ledger.getWitnessKeys()
      check witnessKeys.len() == 5

      var keysList = newSeq[(WitnessKey, bool)]()
      for k, v in witnessKeys:
        keysList.add((k, v))

      check:
        keysList[0][0].address == addr1
        keysList[0][0].slot == Opt.none(UInt256)
        keysList[0][1] == true

        keysList[1][0].address == addr2
        keysList[1][0].slot == Opt.none(UInt256)
        keysList[1][1] == true

        keysList[2][0].address == addr2
        keysList[2][0].slot == Opt.some(slot1)
        keysList[2][1] == false

        keysList[3][0].address == addr1
        keysList[3][0].slot == Opt.some(slot1)
        keysList[3][1] == false

        keysList[4][0].address == addr3
        keysList[4][0].slot == Opt.none(UInt256)
        keysList[4][1] == false

    test "Witness keys - Clear cache":
      var
        ledger = LedgerRef.init(memDB.baseTxFrame(), false, collectWitness = true)
        addr1 = initAddr(1)
        addr2 = initAddr(2)
        addr3 = initAddr(3)
        slot1 = 1.u256
      defer: ledger.dispose()

      discard ledger.getAccount(addr1)
      discard ledger.getCode(addr2)
      discard ledger.getCode(addr1)
      discard ledger.getStorage(addr2, slot1)
      discard ledger.getStorage(addr1, slot1)
      discard ledger.getStorage(addr2, slot1)
      discard ledger.getAccount(addr3)

      check ledger.getWitnessKeys().len() == 5

      ledger.persist(clearEmptyAccounts = false) # persist should not clear the witness keys by default
      check ledger.getWitnessKeys().len() == 5

      ledger.persist(clearEmptyAccounts = false, clearWitness = true)
      check ledger.getWitnessKeys().len() == 0

    test "Get block hash":
      let
        db = memDB.baseTxFrame().txFrameBegin()
        header = Header(number: 1)
        blockHash = header.computeBlockHash()
      db.persistHeader(blockHash, header).expect("success")

      let ledger = LedgerRef.init(db, false)
      defer: ledger.dispose()
      check:
        ledger.getBlockHash(BlockNumber(1)) == blockHash
        ledger.getBlockHash(BlockNumber(2)) == default(Hash32)

    test "Get earliest cached block number":
      let
        db = memDB.baseTxFrame().txFrameBegin()
        header1 = Header(number: 1)
        header2 = Header(number: 2)
        header3 = Header(number: 3)
      db.persistHeader(header1.computeBlockHash(), header1).expect("success")
      db.persistHeader(header2.computeBlockHash(), header2).expect("success")
      db.persistHeader(header3.computeBlockHash(), header3).expect("success")

      let ledger = LedgerRef.init(db, false)
      defer: ledger.dispose()
      check ledger.getBlockHashesCache().len() == 0

      discard ledger.getBlockHash(header3.number)
      discard ledger.getBlockHash(header1.number)

      check:
        ledger.getBlockHashesCache().len() > 0
        ledger.getBlockHashesCache().get(header1.number).isSome()

      ledger.clearBlockHashesCache()
      check ledger.getBlockHashesCache().len() == 0

  test "Verify stateRoot and storageRoot for large storage trie":
    # We use a small slot value and a large number of iterations so that
    # the test also covers the scenario when the NodeKey type contains
    # an embedded trie node (when the data length is less than 32 bytes) which,
    # when rlp encoded impacts the stateRoot and storageRoot calculation.
    const
      iterations = 110000
      address = Address.fromHex("0x123456cf1046e68e36E1aA2E0E07105eDDD1f08E")
      slotValue = u256(1)

    let
      coreDb = newCoreDbRef(DefaultDbMemory)
      ledger = LedgerRef.init(coreDb.baseTxFrame())
    defer: ledger.dispose()

    for i in 1..iterations:
      ledger.setStorage(address, u256(i), slotValue)
    ledger.persist(clearEmptyAccounts = false)

    let
      stateRoot = ledger.getStateRoot()
      storageRoot = ledger.getStorageRoot(address)
    check:
      stateRoot == Hash32.fromHex("0xc70266a02ed1531d8e2c47c7ead2a6e8b1f01bf7dbee3b36f8d5dc543ad09658")
      storageRoot == Hash32.fromHex("0x619034bd7de60f9f8a08cdf277dc55da1984aae08c79e190faeafba27bc3c9d2")

suite "Ledger pending EIP-7851 delegations":
  setup:
    var
      memDB = newCoreDbRef DefaultDbMemory
      ledger = LedgerRef.init(memDB.baseTxFrame())
    let
      authority = address"0x0f572e5295c57f15886f9b263e2f6d2d6c7b5ec6"
      oldIndicator =
        @[0xef'u8, 0x01, 0x00] & @(address"0x00000000000000000000000000000000000000aa".data)
      newIndicator =
        @[0xef'u8, 0x01, 0x01] & @(address"0x00000000000000000000000000000000000000bb".data)
    ledger.setCode(authority, oldIndicator)

  teardown:
    ledger.dispose()

  template writePending(ledger: LedgerRef) =
    for _ in ledger.writePendingDelegations: discard

  test "pending indicator is written at the end of the top-level frame, inside the transaction":
    let
      txSp = ledger.beginSavePoint()
      frameSp = ledger.beginSavePoint()
    ledger.setPendingDelegation(authority, newIndicator)
    check @(ledger.getCode(authority).bytes) == oldIndicator
    ledger.commit(frameSp)
    ledger.writePending()
    check @(ledger.getCode(authority).bytes) == newIndicator
    ledger.commit(txSp)
    check @(ledger.getCode(authority).bytes) == newIndicator

  test "rolling back the transaction undoes the written indicator":
    let
      txSp = ledger.beginSavePoint()
      frameSp = ledger.beginSavePoint()
    ledger.setPendingDelegation(authority, newIndicator)
    ledger.commit(frameSp)
    ledger.writePending()
    ledger.rollback(txSp)
    check @(ledger.getCode(authority).bytes) == oldIndicator

  test "a reverted frame leaves no pending indicator":
    let
      txSp = ledger.beginSavePoint()
      frameSp = ledger.beginSavePoint()
    ledger.setPendingDelegation(authority, newIndicator)
    ledger.rollback(frameSp)
    ledger.writePending()
    ledger.commit(txSp)
    check @(ledger.getCode(authority).bytes) == oldIndicator

# ------------------------------------------------------------------------------
# Main function(s)
# ------------------------------------------------------------------------------

proc ledgerMain*(noisy = defined(debug)) =
  noisy.runLedgerTransactionTests
  runLedgerBasicOperationsTests()

ledgerMain()

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
