# Nimbus
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.push raises: [], gcsafe.}

import
  std/strformat,
  pkg/blscurve, # Kludge: needed to compile `eip4844` -- sometimes :)
  ../db/ledger,
  ../common/common,
  ../transaction/call_types,
  ../[transaction, constants],
  ../utils/utils,
  ../block_access_list/bal_validation,
  ./[dao, eip4844, eip7702, eip7691, gaslimit, withdrawals, eip8141],
  ./pow/difficulty,
  stew/objects,
  results

export
  results

# ------------------------------------------------------------------------------
# Private validator functions
# ------------------------------------------------------------------------------

# https://eips.ethereum.org/EIPS/eip-7928
func validateBlockAccessList(
    com: CommonRef,
    header: Header,
    blockAccessList: Opt[BlockAccessListRef],
    skipPreExecBalCheck: bool,
): Result[void, string] =
  if com.isAmsterdamOrLater(header.timestamp):
    if header.blockAccessListHash.isNone:
      return err("Post-Amsterdam block header must have blockAccessListHash")
    if header.slotNumber.isNone:
      return err("Post-Amsterdam block header must have slotNumber")
    if not skipPreExecBalCheck:
      if blockAccessList.isNone:
        return err("Post-Amsterdam block must have blockAccessList")
      let fork = com.toEVMFork(header.timestamp)
      blockAccessList.get.validate(header.blockAccessListHash.get, fork, header.gasLimit).isOkOr:
        return err("blockAccessList failed pre-execution validation: " & $error)
  else:
    if header.blockAccessListHash.isSome:
      return err("Pre-Amsterdam block header must not have blockAccessListHash")
    if header.slotNumber.isSome:
      return err("Pre-Amsterdam block header must not have slotNumber")
    if blockAccessList.isSome:
      return err("Pre-Amsterdam block must not have blockAccessList")

  return ok()

proc validateHeader(
    com: CommonRef, header: Header, parent: Header, txFrame: CoreDbTxRef
): Result[void, string] =
  ## Validate that the header is structurally sound: all checks that do not
  ## require block bodies, blobs etc
  if header.isGenesis():
    return ok()

  template inDAOExtraRange(blockNumber: BlockNumber): bool =
    # EIP-799
    # Blocks with block numbers in the range [1_920_000, 1_920_009]
    # MUST have DAOForkBlockExtra
    let daoForkBlock = com.daoForkBlock.get
    let DAOHigh = daoForkBlock + DAOForkExtraRange
    daoForkBlock <= blockNumber and
      blockNumber < DAOHigh

  if header.gasUsed < 0 or header.gasUsed > header.gasLimit:
    return err("gasUsed should be non negative and smaller or equal gasLimit")

  if header.number != parent.number + 1:
    return err("Blocks must be numbered consecutively")

  if header.timestamp <= parent.timestamp:
    return err("timestamp must be strictly later than parent")

  if header.gasLimit > GAS_LIMIT_MAXIMUM:
    return err("gasLimit exceeds GAS_LIMIT_MAXIMUM")

  if com.daoForkSupport and inDAOExtraRange(header.number) and not com.isShanghaiOrLater(header.timestamp):
    if header.extraData != DAOForkBlockExtra:
      return err("header extra data should be marked DAO")

  if com.proofOfStake(header, txFrame):
    # EIP-4399 and EIP-3675
    # no need to check mixHash because EIP-4399 override this field
    # checking rule

    if not header.difficulty.isZero:
      return err("Non-zero difficulty in a post-merge block")

    if not header.nonce.isZeroMemory:
      return err("Non-zero nonce in a post-merge block")

    if header.ommersHash != EMPTY_UNCLE_HASH:
      return err("Invalid ommers hash in a post-merge block")
  else:
    let calcDiffc = com.calcDifficulty(header.timestamp, parent)
    if header.difficulty < calcDiffc:
      return err("provided header difficulty is too low")

  if com.isCancunOrLater(header.timestamp):
    if header.parentBeaconBlockRoot.isNone:
      return err("Post-Cancun block header must have parentBeaconBlockRoot")
  else:
    if header.parentBeaconBlockRoot.isSome:
      return err("Pre-Cancun block header must not have parentBeaconBlockRoot")

  if com.isPragueOrLater(header.timestamp):
    if header.requestsHash.isNone:
      return err("Post-Prague block header must have requestsHash")
  else:
    if header.requestsHash.isSome:
      return err("Pre-Prague block header must not have requestsHash")

  ?com.validateGasLimitOrBaseFee(header, parent)

  ok()

proc validateUncles(
    com: CommonRef,
    blockHash: Hash32,
    header: Header,
    txFrame: CoreDbTxRef,
    uncles: openArray[Header],
): Result[void, string] =
  if header.ommersHash == EMPTY_UNCLE_HASH:
    if uncles.len > 0:
      return err("Block has uncles but header suggests uncles should be empty")
    return ok()

  if uncles.len == 0:
    return err("Header suggests block should have uncles but block has none")

  if uncles.len > MAX_UNCLES:
    return err("Number of uncles exceed limit.")

  let
    recentAncestorHashes = ?txFrame.getAncestorsHashes(MAX_UNCLE_DEPTH + 1, header)
    recentUncleHashes = ?txFrame.getUncleHashes(recentAncestorHashes)

  # Capped to MAX_UNCLES == 2
  var uncleHashes: ArrayBuf[MAX_UNCLES, Hash32]
  for uncle in uncles:
    let uncleHash = uncle.computeBlockHash

    if uncleHash in uncleHashes.data():
      return err("Block contains duplicate uncles")
    uncleHashes.add uncleHash

    if uncleHash == blockHash:
      return err("Uncle has same hash as block")

    # ensure the uncle has not already been included.
    if uncleHash in recentUncleHashes:
      return err("Duplicate uncle")

    # ensure that the uncle is not one of the canonical chain blocks.
    if uncleHash in recentAncestorHashes:
      return err("Uncle cannot be an ancestor")

    # ensure that the uncle was built off of one of the canonical chain
    # blocks.
    if (uncle.parentHash notin recentAncestorHashes) or
        (uncle.parentHash == header.parentHash):
      return err("Uncle's parent is not an ancestor")

    if uncle.number >= header.number:
      return err("uncle block number larger than current block number")

    # check uncle against own parent
    let parent = ?txFrame.getBlockHeader(uncle.parentHash)
    if uncle.timestamp <= parent.timestamp:
      return err("Uncle's parent must me older")

    let uncleParent = ?txFrame.getBlockHeader(uncle.parentHash)
    ?com.validateHeader(uncle, uncleParent, txFrame)

  if computeOmmersHash(uncles) != header.ommersHash:
    return err("Uncles do not match ommersHash")

  ok()

proc validateBlock(
    com: CommonRef,
    blockHash: Hash32,
    blk: Block,
    blockAccessList: Opt[BlockAccessListRef],
    skipPreExecBalCheck: bool,
    skipUncles: bool,
    parent: Header,
    txFrame: CoreDbTxRef,
): Result[void, string] =
  ## Validate that the block body conforms to the header: txRoot, withdrawals,
  ## blob gas, RLP size, and structural consistency. Assumes `validateHeader`
  ## has already passed.
  template header(): Header =
    blk.header

  if blk.transactions.calcTxRoot != header.txRoot:
    return err("Mismatched txRoot")

  if not skipUncles: # Uncles check needs access to parent history of uncles
    ?com.validateUncles(blockHash, header, txFrame, blk.uncles)

  ?com.validateWithdrawals(header, blk.withdrawals)
  ?com.validateEip4844Header(header, parent, blk.transactions)

  if com.isOsakaOrLater(header.timestamp):
    if RlpBuf.len(blk) > MAX_RLP_BLOCK_SIZE:
      return err("Post-Osaka block exceeded MAX_RLP_BLOCK_SIZE")

  ?com.validateBlockAccessList(header, blockAccessList, skipPreExecBalCheck)

  ok()

# ------------------------------------------------------------------------------
# Public function, extracted from executor
# ------------------------------------------------------------------------------

func validateLegacySignatureForm(tx: Transaction, fork: HardFork): bool =
  var
    vMin = 27'u64
    vMax = 28'u64

  if tx.V >= EIP155_CHAIN_ID_OFFSET:
    # EIP-155 signatures are valid from Spurious Dragon on
    if fork < Spurious:
      return false
    let chainId = (tx.V - EIP155_CHAIN_ID_OFFSET) div 2
    vMin = 35 + (2 * chainId)
    vMax = vMin + 1

  var isValid = tx.R >= UInt256.one
  isValid = isValid and tx.S >= UInt256.one
  isValid = isValid and tx.V >= vMin
  isValid = isValid and tx.V <= vMax
  isValid = isValid and tx.S < SECPK1_N
  isValid = isValid and tx.R < SECPK1_N

  # EIP-2: s <= secp256k1n/2
  if fork >= Homestead:
    isValid = isValid and tx.S <= SECPK1_N div 2

  isValid

func validateEip2930SignatureForm(tx: Transaction): bool =
  var isValid = tx.V == 0'u64 or tx.V == 1'u64
  isValid = isValid and tx.S >= UInt256.one
  # https://eips.ethereum.org/EIPS/eip-2#specification
  isValid = isValid and tx.S <= SECPK1_N div 2
  isValid = isValid and tx.R < SECPK1_N
  isValid

func gasCost*(tx: Transaction): Opt[UInt256] =
  ## Maximum gas and blob gas fee of `tx`, none if it does not fit in 256 bits
  # The fee caps are full UInt256 values, so the products and the total can
  # exceed 256 bits. UInt256 arithmetic would wrap; the spec uses unbounded
  # integers, where such a cost is more than any balance.
  func mulFee(gas, fee: UInt256): Opt[UInt256] =
    if gas.isZero.not and fee > high(UInt256) div gas:
      return Opt.none(UInt256)
    Opt.some(gas * fee)

  if tx.txType == TxEip8141:
    # `max_fee` is the budget for the whole transaction, not a price per gas
    Opt.some(tx.maxFeePerGas)
  elif tx.txType >= TxEip4844:
    let
      gasFee = ? mulFee(tx.gasLimit.u256, tx.maxFeePerGas)
      blobFee = ? mulFee(tx.getTotalBlobGas.u256, tx.maxFeePerBlobGas)
    if blobFee > high(UInt256) - gasFee:
      return Opt.none(UInt256)
    Opt.some(gasFee + blobFee)
  elif tx.txType >= TxEip1559:
    mulFee(tx.gasLimit.u256, tx.maxFeePerGas)
  else:
    mulFee(tx.gasLimit.u256, tx.gasPrice)

func validateTxBasic*(
    com:      CommonRef,
    tx:       Transaction;     ## tx to validate
    sender:   Address;         ## tx.recoverSender
    fork:     HardFork,
    validateFork: bool = true): Result[IntrinsicGas, string] =
  let (validChainId, derivedChainId) = tx.validateChainId(com.chainId)
  if not validChainId:
    return err("invalid tx: chain id mismatch, got: " &
      $derivedChainId & " expected: " & $com.chainId)

  if validateFork:
    if tx.txType == TxEip2930 and fork < Berlin:
      return err("invalid tx: EIP-2930 Tx type detected before Berlin")

    if tx.txType == TxEip1559 and fork < London:
      return err("invalid tx: EIP-1559 Tx type detected before London")

    if tx.txType == TxEip4844 and fork < Cancun:
      return err("invalid tx: EIP-4844 Tx type detected before Cancun")

    if tx.txType == TxEip7702 and fork < Prague:
      return err("invalid tx: EIP-7702 Tx type detected before Prague")

    if tx.txType == TxEip8141 and fork < Bogota:
      return err("invalid tx: EIP-8141 Tx type detected before Bogota")

  if fork >= Shanghai and tx.contractCreation:
    if fork >= Amsterdam:
      if tx.payload.len > EIP7954_MAX_INITCODE_SIZE:
        return err("invalid tx: initcode size exceeds EIP-7954 maximum")
    elif tx.payload.len > EIP3860_MAX_INITCODE_SIZE:
      return err("invalid tx: initcode size exceeds EIP-3860 maximum")

  if tx.txType == TxEip8141:
    if tx.nonceKeys.len != 0:
      return err("invalid tx: nonce keys must be empty")
    if tx.nonce == high(uint64):
      return err("invalid tx: nonce at maximum")
    return validateTxEip8141(tx, fork, sender)

  # The total must be the larger of the two
  if tx.maxFeePerGasNorm < tx.maxPriorityFeePerGasNorm:
    return err(&"invalid tx: maxFee is smaller than maxPriorityFee. maxFee={tx.maxFeePerGas}, maxPriorityFee={tx.maxPriorityFeePerGasNorm}")

  # EIP-2681: a nonce of 2^64-1 can never be included since executing the
  # transaction would overflow the account nonce.
  if tx.nonce >= high(uint64):
    return err("invalid tx: nonce at maximum")

  let
    intrinsic = tx.intrinsicGas(fork, sender)
    minGasLimit = intrinsic.minGasLimit

  if minGasLimit > tx.gasLimit:
    return err(&"invalid tx: not enough gas to perform calculation. avail={tx.gasLimit}, require={minGasLimit}")

  # The fee cap is a full UInt256. A cost of 2^256 or more can never be
  # covered by a balance, so such a tx is invalid regardless of state.
  if tx.gasLimit > 0 and tx.maxFeePerGasNorm > high(UInt256) div tx.gasLimit.u256:
    return err("invalid tx: not enough cash for gas. gasLimit * maxFeePerGas exceeds 256 bits")

  if fork >= Osaka:
    if fork >= Amsterdam:
      if minGasLimit > TX_MAX_GAS_LIMIT:
        return err(&"invalid tx: Intrinsic execution or calldata floor exceeds TX_MAX_GAS_LIMIT={TX_MAX_GAS_LIMIT}, require={minGasLimit}")

      if tx.gasLimit > TX_MAX_TOTAL_GAS_LIMIT:
        return err("invalid tx: gas limit exceeds TX_MAX_TOTAL_GAS_LIMIT 1^32 - 1")
    else:
      # https://eips.ethereum.org/EIPS/eip-7825
      if tx.gasLimit > TX_MAX_GAS_LIMIT:
        return err("tx.gasLimit " & $tx.gasLimit & " exceeds maximum " & $TX_MAX_GAS_LIMIT)

  if fork >= Cancun:
    if tx.payload.len > MAX_CALLDATA_SIZE:
      return err(&"invalid tx: payload len exceeds MAX_CALLDATA_SIZE. len={tx.payload.len}")

    if tx.accessList.len > MAX_ACCESS_LIST_SIZE:
      return err("invalid tx: access list len exceeds MAX_ACCESS_LIST_SIZE. len=" &
        $tx.accessList.len)

    for i, acl in tx.accessList:
      if acl.storageKeys.len > MAX_ACCESS_LIST_STORAGE_KEYS:
        return err("invalid tx: access list storage keys len exceeds MAX_ACCESS_LIST_STORAGE_KEYS. " &
          &"index={i}, len={acl.storageKeys.len}")

  if tx.txType == TxLegacy:
    if not validateLegacySignatureForm(tx, fork):
      return err("invalid tx: invalid legacy signature form")
  else:
    if not validateEip2930SignatureForm(tx):
      return err("invalid tx: invalid post EIP-2930 signature form")

  if tx.txType == TxEip4844:
    if tx.to.isNone:
      return err("invalid tx: destination must be not empty")

    if tx.versionedHashes.len == 0:
      return err("invalid tx: there must be at least one blob")

    # Before Osaka the maxBlobsPerBlock is also the limit for blobs per transaction.
    # After Osaka the blob counts per block is increased with BPO, but
    # the blobs per transaction is capped at MAX_BLOBS_PER_TX=6.
    let maxBlobsPerTx =
      if fork >= Osaka:
        MAX_BLOBS_PER_TX
      else:
        getMaxBlobsPerBlock(com, fork)

    # Checking of the blobs per transaction
    if tx.versionedHashes.len.uint64 > maxBlobsPerTx:
      return err(&"invalid tx: versioned hashes len exceeds MAX_BLOBS_PER_TX={maxBlobsPerTx}, get={tx.versionedHashes.len}")

    for i, bv in tx.versionedHashes:
      if bv.data[0] != VERSIONED_HASH_VERSION_KZG:
        return err("invalid tx: one of blobVersionedHash has invalid version. " &
          &"get={bv.data[0].int}, expect={VERSIONED_HASH_VERSION_KZG.int}")

  if tx.txType == TxEip7702:
    if tx.to.isNone:
      return err("invalid tx: destination must be not empty")

    if tx.authorizationList.len == 0:
      return err("invalid tx: authorization list must not empty")

  ok(intrinsic)

proc validateTransaction*(
    vmState: BaseVMState;
    tx:      Transaction;     ## tx to validate
    sender:  Address;         ## tx.recoverSender
    skipNonceCheck = false
    ): Result[void, string] =

  if tx.txType == TxEip8141:
    # EIP-8141: the frames authorize the transaction, but replay protection
    # still comes from the sender's account nonce.
    if not skipNonceCheck:
      let nonce = vmState.ledger.getNonce(tx.sender)
      if tx.nonce != nonce:
        return err(&"invalid tx: account nonce mismatch. txNonce={tx.nonce}, accNonce={nonce}")
    return ok()

  let
    ledger  = vmState.ledger
    baseFee = vmState.blockCtx.baseFeePerGas
    balance = ledger.getBalance(sender)

  # ensure that the user was willing to at least pay the base fee
  if tx.maxFeePerGasNorm < baseFee.u256:
    return err(&"invalid tx: maxFee is smaller than baseFee. maxFee={tx.maxFeePerGas}, baseFee={baseFee}")

  # Note that the following check bears some plausibility but is _not_
  # covered by the EIP-1559 reference (sort of) pseudo code, for details
  # see `https://eips.ethereum.org/EIPS/eip-1559#specification`_
  #
  # Rather this check is needed for surviving the post-London unit test
  # eest/state_tests/stEIP1559/lowGasLimit.json
  #
  # Interestingly, the hive tests do not use this particular test but rather
  # eest/blockchain_tests/stEIP1559/lowGasLimit.json
  # from a parallel tests series which look like somehow expanded versions.
  #
  # The parallel lowGasLimit.json test never triggers the case checked below
  # as the paricular transaction is omitted (the txs list is just set empty.)
  if vmState.blockCtx.gasLimit < tx.gasLimit:
    return err(&"invalid tx: block header gasLimit exceeded. maxLimit={vmState.blockCtx.gasLimit}, gasLimit={tx.gasLimit}")

  # the signer must be able to fully afford the transaction
  let gasCost = tx.gasCost().valueOr:
    return err("invalid tx: not enough cash for gas. required balance exceeds 256 bits")

  if balance < gasCost:
    return err(&"invalid tx: not enough cash for gas. avail={balance}, require={gasCost}")

  if balance - gasCost < tx.value:
    return err(&"invalid tx: not enough cash to send. avail={balance}, availMinusGas={balance-gasCost}, require={tx.value}")

  # EIP-3607 Reject transactions from senders with deployed code
  # The EIP spec claims this attack never happened before
  # Clients might choose to disable this rule for RPC calls like
  # `eth_call` and `eth_estimateGas`
  # EOA = Externally Owned Account
  let
    code {.cursor.} = ledger.getCode(sender)
    delegated = code.isDelegation(vmState.fork)
  if code.len > 0 and not (delegated and vmState.hardFork >= Prague):
    return err(&"invalid tx: sender is not an EOA. sender={sender.toHex}, codeLen={code.len}")

  if vmState.hardFork >= Bogota and isEcdsaDisabledDelegation(code):
    return err("invalid tx: ECDSA-disabled delegation")

  if not skipNonceCheck:
    let
      nonce = ledger.getNonce(sender)
    if tx.nonce != nonce:
      return err(&"invalid tx: account nonce mismatch. txNonce={tx.nonce}, accNonce={nonce}")

  if tx.nonce == high(uint64):
    return err(&"invalid tx: nonce at maximum")

  if tx.txType == TxEip4844:
    # ensure that the user was willing to at least pay the current data gasprice
    let
      excessBlobGas = vmState.blockCtx.excessBlobGas
      blobGasPrice = getBlobBaseFee(excessBlobGas, vmState.com, vmState.hardFork)
    if tx.maxFeePerBlobGas < blobGasPrice:
      return err("invalid tx: maxFeePerBlobGas smaller than blobGasPrice. " &
        &"maxFeePerBlobGas={tx.maxFeePerBlobGas}, blobGasPrice={blobGasPrice}")

  ok()

proc validateHeaderAndBlock*(
    com: CommonRef,
    blockHash: Hash32,
    blk: Block,
    blockAccessList: Opt[BlockAccessListRef],
    skipPreExecBalCheck: bool,
    skipUncles: bool,
    parent: Header,
    txFrame: CoreDbTxRef,
): Result[void, string] =
  ?com.validateHeader(blk.header, parent, txFrame)
  ?com.validateBlock(
    blockHash, blk, blockAccessList, skipPreExecBalCheck, skipUncles, parent, txFrame
  )

  ok()

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
