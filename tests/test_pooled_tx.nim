# nimbus-execution-client
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.
{.used.}

import
  std/strutils,
  stew/byteutils,
  unittest2,
  eth/common/transaction_utils,
  ../execution_chain/core/pooled_txs_rlp

const
  recipient = address"095e7baea6a6c7c4c2dfeb977efac326af552d87"
  zeroG1    = bytes48"0xc00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
  source    = address"0x0000000000000000000000000000000000000001"
  storageKey= default(Bytes32)
  accesses  = @[AccessPair(address: source, storageKeys: @[storageKey])]
  blob      = default(KzgBlob)
  abcdef    = hexToSeqByte("abcdef")
  digest    = hash32"010657f37554c781402a22917dee2f75def7ab966d7b770905398eba3c444014"
  authList  = @[Authorization(
    chainID: chainId(1),
    address: source,
    nonce: 2.AccountNonce,
    yParity: 3,
    r: 4.u256,
    s: 5.u256
  )]

proc tx0(i: int): PooledTransaction =
  PooledTransaction(
    tx: Transaction(
      txType:   TxLegacy,
      nonce:    i.AccountNonce,
      to:       Opt.some recipient,
      gasLimit: 1.GasInt,
      gasPrice: 2.u256,
      payload:  abcdef))

proc tx1(i: int): PooledTransaction =
  PooledTransaction(
    tx: Transaction(
      # Legacy tx contract creation.
      txType:   TxLegacy,
      nonce:    i.AccountNonce,
      gasLimit: 1.GasInt,
      gasPrice: 2.u256,
      payload:  abcdef))

proc tx2(i: int): PooledTransaction =
  PooledTransaction(
    tx: Transaction(
      # Tx with non-zero access list.
      txType:     TxEip2930,
      chainId:    chainId(1),
      nonce:      i.AccountNonce,
      to:         Opt.some recipient,
      gasLimit:   123457.GasInt,
      gasPrice:   10.u256,
      accessList: accesses,
      payload:    abcdef))

proc tx3(i: int): PooledTransaction =
  PooledTransaction(
    tx: Transaction(
      # Tx with empty access list.
      txType:   TxEip2930,
      chainId:  chainId(1),
      nonce:    i.AccountNonce,
      to:       Opt.some recipient,
      gasLimit: 123457.GasInt,
      gasPrice: 10.u256,
      payload:  abcdef))

proc tx4(i: int): PooledTransaction =
  PooledTransaction(
    tx: Transaction(
      # Contract creation with access list.
      txType:     TxEip2930,
      chainId:    chainId(1),
      nonce:      i.AccountNonce,
      gasLimit:   123457.GasInt,
      gasPrice:   10.u256,
      accessList: accesses))

proc tx5(i: int): PooledTransaction =
  PooledTransaction(
    tx: Transaction(
      txType:     TxEip1559,
      chainId:    chainId(1),
      nonce:      i.AccountNonce,
      gasLimit:   123457.GasInt,
      maxPriorityFeePerGas: 42.u256,
      maxFeePerGas: 10.u256,
      accessList: accesses))

proc tx6(i: int): PooledTransaction =
  const
    digest = hash32"010657f37554c781402a22917dee2f75def7ab966d7b770905398eba3c444014"

  PooledTransaction(
    tx: Transaction(
      txType:              TxEip4844,
      chainId:             chainId(1),
      nonce:               i.AccountNonce,
      to:                  Opt.some(recipient),
      gasLimit:            123457.GasInt,
      maxPriorityFeePerGas:42.u256,
      maxFeePerGas:        10.u256,
      accessList:          accesses,
      versionedHashes:     @[digest]),
    blobsBundle: BlobsBundle(
      blobs: @[blob],
      commitments: @[zeroG1],
      proofs: @[zeroG1]))

proc tx7(i: int): PooledTransaction =
  const
    digest = hash32"01624652859a6e98ffc1608e2af0147ca4e86e1ce27672d8d3f3c9d4ffd6ef7e"

  PooledTransaction(
    tx: Transaction(
      txType:              TxEip4844,
      chainID:             chainId(1),
      nonce:               i.AccountNonce,
      to:                  Opt.some(recipient),
      gasLimit:            123457.GasInt,
      maxPriorityFeePerGas:42.u256,
      maxFeePerGas:        10.u256,
      accessList:          accesses,
      versionedHashes:     @[digest],
      maxFeePerBlobGas:    10000000.u256))

proc tx8(i: int): PooledTransaction =
  const
    digest = hash32"01624652859a6e98ffc1608e2af0147ca4e86e1ce27672d8d3f3c9d4ffd6ef7e"

  PooledTransaction(
    tx: Transaction(
      txType:              TxEip4844,
      chainID:             chainId(1),
      nonce:               i.AccountNonce,
      to:                  Opt.some(recipient),
      gasLimit:            123457.GasInt,
      maxPriorityFeePerGas:42.u256,
      maxFeePerGas:        10.u256,
      accessList:          accesses,
      versionedHashes:     @[digest],
      maxFeePerBlobGas:    10000000.u256))

func txLegacy(i: int): Transaction =
  Transaction(
    txType: TxLegacy,
    nonce: i.AccountNonce,
    to: Opt.some recipient,
    gasLimit: 1.GasInt,
    gasPrice: 2.u256,
    payload: abcdef,
    V: 27,
    R: 1234567890.u256,
    S: 9876543210.u256,
  )

func tx2930(i: int): Transaction =
  Transaction(
    txType: TxEip2930,
    chainId: chainId(1),
    nonce: i.AccountNonce,
    to: Opt.some recipient,
    gasLimit: 123457.GasInt,
    gasPrice: 10.u256,
    accessList: accesses,
    payload: abcdef,
    V: 28,
    R: 1234567890.u256,
    S: 9876543210.u256,
  )

func tx1559(i: int): Transaction =
  Transaction(
    txType: TxEip1559,
    chainId: chainId(1),
    nonce: i.AccountNonce,
    to: Opt.some recipient,
    gasLimit: 123457.GasInt,
    maxPriorityFeePerGas: 42.u256,
    maxFeePerGas: 10.u256,
    accessList: accesses,
    payload: abcdef,
    V: 28,
    R: 1234567890.u256,
    S: 9876543210.u256,
  )

func tx4844(i: int): Transaction =
  Transaction(
    txType: TxEip4844,
    chainId: chainId(1),
    nonce: i.AccountNonce,
    to: Opt.some recipient,
    gasLimit: 123457.GasInt,
    maxPriorityFeePerGas: 42.u256,
    maxFeePerGas: 10.u256,
    accessList: accesses,
    payload: abcdef,
    maxFeePerBlobGas: 10000000.u256,
    versionedHashes: @[digest],
    V: 28,
    R: 1234567890.u256,
    S: 9876543210.u256,
  )

proc tx7702(i: int): PooledTransaction =
  PooledTransaction(
    tx: Transaction(
      txType:   TxEip7702,
      chainId:  chainId(1),
      nonce:    i.AccountNonce,
      maxPriorityFeePerGas: 2.u256,
      maxFeePerGas: 3.u256,
      gasLimit: 4.GasInt,
      to:       Opt.some recipient,
      value:    5.u256,
      payload:  abcdef,
      accessList: accesses,
      authorizationList: authList
    )
  )

func tx8141(i: int): Transaction =
  Transaction(
    txType: TxEip8141,
    chainId: chainId(1),
    nonceKeys: @[],
    nonce: 7'u64,
    sender: source,
    frames: @[
      TransactionFrame(
        mode: 1,
        flags: 2,
        target: Opt.some recipient,
        gasLimit: 100.GasInt,
        stateGasLimit: 200.GasInt,
        value: 5.u256,
        data: abcdef,
      )
    ],
    maxFeePerGas: 10.u256,
    maxPriorityFeePerGas: 42.u256,
    versionedHashes: @[digest],
  )

template roundTrip(txFunc: untyped, i: int, checkTrailing: static[bool] = false) =
  let tx = txFunc(i)
  let bytes = RlpBuf.encode(tx)
  let tx2 = rlp.decode(bytes, PooledTransaction)
  let bytes2 = RlpBuf.encode(tx2)
  check bytes == bytes2
  when checkTrailing:
    let bytesWithTrailing = bytes & @[1.byte, 0, 0]
    try:
      let txp = rlp.decode(bytesWithTrailing, PooledTransaction)
      discard txp
      check false
    except MalformedRlpError as exc:
      check "has trailing bytes" in exc.msg

const
  rlpBytes0 = hexToSeqByte(slurp("pooled_tx/ptx0.rlp"))
  rlpBytes1 = hexToSeqByte(slurp("pooled_tx/ptx1.rlp"))
  rlpBytes2 = hexToSeqByte(slurp("pooled_tx/ptx2.rlp"))
  rlpBytes3 = hexToSeqByte(slurp("pooled_tx/ptx3.rlp"))
  rlpBytes4 = hexToSeqByte(slurp("pooled_tx/ptx4.rlp"))
  rlpBytes5 = hexToSeqByte(slurp("pooled_tx/ptx5.rlp"))
  rlpBytes6 = hexToSeqByte(slurp("pooled_tx/ptx6.rlp"))
  rlpBytes7 = hexToSeqByte(slurp("pooled_tx/ptx7.rlp"))
  rlpBytes8 = hexToSeqByte(slurp("pooled_tx/ptx8.rlp"))
  rlpBytesInvalid = hexToSeqByte(slurp("pooled_tx/invalid_blobsbundle_type.rlp"))

suite "Pooled Transactions":
  test "Legacy Tx Call":
    roundTrip(tx0, 1)

  test "Legacy tx contract creation":
    roundTrip(tx1, 2)

  test "Tx with non-zero access list":
    roundTrip(tx2, 3)

  test "Tx with empty access list":
    roundTrip(tx3, 4)

  test "Contract creation with access list":
    roundTrip(tx4, 5)

  test "Dynamic Fee Tx":
    roundTrip(tx5, 6)

  test "NetworkBlob Tx":
    roundTrip(tx6, 7)

  test "Minimal Blob Tx":
    roundTrip(tx7, 8)

  test "EIP 7702":
    roundTrip(tx7702, 9)

  test "Network payload survive encode decode":
    let tx = tx6(10)
    let bytes = RlpBuf.encode(tx)
    let zz = rlp.decode(bytes, PooledTransaction)
    check not zz.blobsBundle.isNil
    check zz.blobsBundle.proofs == tx.blobsBundle.proofs
    check zz.blobsBundle.blobs == tx.blobsBundle.blobs
    check zz.blobsBundle.commitments == tx.blobsBundle.commitments

  test "No Network payload still no network payload":
    let tx = tx7(11)
    let bytes = RlpBuf.encode(tx)
    let zz = rlp.decode(bytes, PooledTransaction)
    check zz.blobsBundle.isNil

  test "Minimal Blob tx recipient survive encode decode":
    let tx = tx8(12)
    let bytes = RlpBuf.encode(tx)
    let zz = rlp.decode(bytes, PooledTransaction)
    check zz.tx.to.isSome

  test "Tx List 0,1,2,3,4,5,6,7,8":
    let txs = @[tx0(3), tx1(3), tx2(3), tx3(3), tx4(3),
                tx5(3), tx6(3), tx7(3), tx8(3)]

    let bytes = RlpBuf.encode(txs)
    let zz = rlp.decode(bytes, seq[PooledTransaction])
    let bytes2 = RlpBuf.encode(zz)
    check bytes2 == bytes

  test "Tx List 8,7,6,5,4,3,2,1,0":
    let txs = @[tx8(3), tx7(3) , tx6(3), tx5(3), tx4(3),
                tx3(3), tx2(3), tx1(3), tx0(3)]

    let bytes = RlpBuf.encode(txs)
    let zz = rlp.decode(bytes, seq[PooledTransaction])
    let bytes2 = RlpBuf.encode(zz)
    check bytes2 == bytes

  test "Tx List 0,5,8,7,6,4,3,2,1":
    let txs = @[tx0(3), tx5(3), tx8(3), tx7(3), tx6(3),
                tx4(3), tx3(3), tx2(3), tx1(3)]

    let bytes = RlpBuf.encode(txs)
    let zz = rlp.decode(bytes, seq[PooledTransaction])
    let bytes2 = RlpBuf.encode(zz)
    check bytes2 == bytes

  test "EIP-155 signature":
    # https://github.com/ethereum/EIPs/blob/master/EIPS/eip-155.md#example
    var
      tx = Transaction(
        txType: TxLegacy,
        chainId: chainId(1),
        nonce: 9,
        gasPrice: 20000000000.u256,
        gasLimit: 21000'u64,
        to: Opt.some address"0x3535353535353535353535353535353535353535",
        value: u256"1000000000000000000",
      )
      txEnc = tx.encodeForSigning(true)
      txHash = tx.rlpHashForSigning(true)
      key = PrivateKey.fromHex("0x4646464646464646464646464646464646464646464646464646464646464646").expect(
          "working key"
        )

    tx.signature = tx.sign(key, true)

    check:
      txEnc.to0xHex == "0xec098504a817c800825208943535353535353535353535353535353535353535880de0b6b3a764000080018080"
      txHash == hash32"0xdaf5a779ae972f972197303d7b574746c7ef83eadac0f2791ad23db92e4c8e53"
      tx.V == 37
      tx.R ==
        u256"18515461264373351373200002665853028612451056578545711640558177340181847433846"
      tx.S ==
        u256"46948507304638947509940763649030358759909902576025900602547168820602576006531"

  test "sign transaction":
    let
      txs = @[
        tx0(3).tx, tx1(3).tx, tx2(3).tx, tx3(3).tx, tx4(3).tx,
        tx5(3).tx, tx6(3).tx, tx7(3).tx, tx8(3).tx, tx7702(3).tx]

      privKey = PrivateKey.fromHex("63b508a03c3b5937ceb903af8b1b0c191012ef6eb7e9c3fb7afa94e5d214d376").expect("valid key")
      sender = privKey.toPublicKey().to(Address)

    for tx in txs:
      var tx = tx
      tx.signature = tx.sign(privKey, true)

      check:
        tx.recoverKey().expect("valid key").to(Address) == sender

  test "encode compare from hex":
    let
      ptx0 = tx0(4)
      ptx1 = tx1(4)
      ptx2 = tx2(4)
      ptx3 = tx3(4)
      ptx4 = tx4(4)
      ptx5 = tx5(4)
      ptx6 = tx6(4)
      ptx7 = tx7(4)
      ptx8 = tx8(4)

    check RlpBuf.encode(ptx0) == rlpBytes0
    check RlpBuf.encode(ptx1) == rlpBytes1
    check RlpBuf.encode(ptx2) == rlpBytes2
    check RlpBuf.encode(ptx3) == rlpBytes3
    check RlpBuf.encode(ptx4) == rlpBytes4
    check RlpBuf.encode(ptx5) == rlpBytes5
    check RlpBuf.encode(ptx6) == rlpBytes6
    check RlpBuf.encode(ptx7) == rlpBytes7
    check RlpBuf.encode(ptx8) == rlpBytes8

  test "PooledTransaction types":
    var ptx = rlp.decode(rlpBytes6, PooledTransaction)
    check RlpBuf.encode(ptx) == rlpBytes6

    ptx.blobsBundle.wrapperVersion = WrapperVersionEIP7594
    let rlpBytes = RlpBuf.encode(ptx)
    let tx = rlp.decode(rlpBytes, PooledTransaction)
    check tx.tx == ptx.tx
    check tx.blobsBundle.wrapperVersion == WrapperVersionEIP7594
    check tx.blobsBundle.blobs == ptx.blobsBundle.blobs
    check tx.blobsBundle.proofs == ptx.blobsBundle.proofs
    check tx.blobsBundle.commitments == ptx.blobsBundle.commitments

  test "PooledTransaction invalid blobsBundle types":
    expect UnsupportedRlpError:
      let ptx = rlp.decode(rlpBytesInvalid, PooledTransaction)
      discard ptx

  test "PooledTransaction trailing bytes":
    roundTrip(txLegacy, 1, checkTrailing = true)
    roundTrip(tx2930, 2, checkTrailing = true)
    roundTrip(tx1559, 3, checkTrailing = true)
    roundTrip(tx4844, 4, checkTrailing = true)
    roundTrip(tx7702, 5, checkTrailing = true)
    roundTrip(tx8141, 6, checkTrailing = true)
