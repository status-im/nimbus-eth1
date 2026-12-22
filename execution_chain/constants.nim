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
{.used.}

import
  stint,
  eth/common/[addresses, hashes, base]

const
  UINT_256_MAX*: UInt256 =                  high(UInt256)
  INT_256_MAX_AS_UINT256* =                 high(UInt256) shr 1
  UINT160CEILING*: UInt256 =                2.u256.pow(160)

  # Transactions to ZERO_ADDRESS are legitimate transfers to that account, not
  # contract creations.  They are used to "burn" Eth.  People also send Eth to
  # address zero by accident, unrecoverably, due to poor user interface issues.
  ZERO_ADDRESS* =                           default(Address)

  # ZERO_HASH32 is the parent hash of genesis blocks.
  ZERO_HASH32* =                            default(Hash32)

  GAS_LIMIT_ADJUSTMENT_FACTOR* =            1_024

  BLOCK_REWARD* =                           5.u256 * 2.u256 # denoms.ether

  MAX_UNCLE_DEPTH* =                        6
  MAX_UNCLES* =                             2

  GENESIS_DIFFICULTY* =                     131_072.u256
  GENESIS_GAS_LIMIT* =                      3_141_592
  GENESIS_PARENT_HASH* =                    ZERO_HASH32

  GAS_LIMIT_MINIMUM* =                      5000
  GAS_LIMIT_MAXIMUM* =                      int64.high.GasInt # Maximum the gas limit (2^63-1).
  DEFAULT_GAS_LIMIT* =                      60_000_000

  # https://eips.ethereum.org/EIPS/eip-7825
  TX_MAX_GAS_LIMIT* =                       1 shl 24 # 2^24
  TX_MAX_TOTAL_GAS_LIMIT* =                 (1 shl 32) - 1

  EMPTY_SHA3* =                             EMPTY_KECCAK256_HASH

  GAS_MOD_EXP_QUADRATIC_DENOMINATOR* =      20.u256

  MAX_PREV_HEADER_DEPTH* =                  256'u64
  MaxCallDepth* =                           1024

  SECPK1_N* =                               UInt256.fromHex("fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141")

  ## Fork specific constants

  # See EIP-170 (https://eips.ethereum.org/EIPS/eip-170).  Maximum code size
  # that can be stored for a new contract.  Init code when creating a new
  # contract is not subject to this limit.
  EIP170_MAX_CODE_SIZE* =                   0x6000

  # See EIP-3860 (https://eips.ethereum.org/EIPS/eip-3860). Maximum initcode
  # size when creating a new contract.
  EIP3860_MAX_INITCODE_SIZE* =              2 * EIP170_MAX_CODE_SIZE

  # See https://eips.ethereum.org/EIPS/eip-7954.
  # - Update contract code size limit of 24KiB(0x6000 bytes) to 64KiB(0x10000 bytes).
  # - Update initcode size limit of 48KiB(0xC000 bytes) to 128KiB(0x20000 bytes).
  EIP7954_MAX_CODE_SIZE* =                  0x10000
  EIP7954_MAX_INITCODE_SIZE* =              2 * EIP7954_MAX_CODE_SIZE

  # See EIP-7702 (https://eips.ethereum.org/EIPS/eip-7702). When an EOA delegates
  # via a SETCODE transaction its code is set to a "delegation designator": the
  # 3-byte prefix 0xef0100 followed by the 20-byte delegate address (23 bytes).
  EIP7702_DELEGATION_PREFIX* =              [0xEF.byte, 0x01, 0x00]
  EIP7702_DELEGATION_SIZE* =                23

  EIP7851_DELEGATION_PREFIX* =              [0xEF.byte, 0x01, 0x01]

  # EIP
  MaxPrecompilesAddr* =                     0xFFFF

  EXTRA_SEAL* = ##\
    ## Fixed number of suffix bytes reserved for signer seal of the `extraData`
    ## header field. The 65 bytes constant value is for signatures based on the
    ## standard secp256k1 curve.
    65

  DEFAULT_RPC_GAS_CAP* =                    200_000_000.GasInt

  # EIP-4844 constants
  MAX_CALLDATA_SIZE* = 1 shl 24 # 2^24
  MAX_ACCESS_LIST_SIZE* = 1 shl 24 # 2^24
  MAX_ACCESS_LIST_STORAGE_KEYS* = 1 shl 24 # 2^24
  MAX_TX_WRAP_COMMITMENTS* = 1 shl 12 # 2^12
  VERSIONED_HASH_VERSION_KZG* = 0x01.byte
  FIELD_ELEMENTS_PER_BLOB* = 4096
  GAS_PER_BLOB* = (1 shl 17).uint64 # 2^17
  TARGET_BLOB_GAS_PER_BLOCK* = 393216
  MIN_BLOB_GASPRICE* = 1'u64
  MAX_BLOB_GAS_PER_BLOCK* = 786432
  MAX_BLOBS_PER_BLOCK* = int(MAX_BLOB_GAS_PER_BLOCK div GAS_PER_BLOB)
  BLOB_BASE_COST* = (1 shl 13).uint64 # 2^14
  MAX_BLOBS_PER_TX* = 6.uint64 # Maximum number of blobs per transaction

  # EIP-4788 addresses
  # BEACON_ROOTS_ADDRESS is the address where historical beacon roots are stored as per EIP-4788
  BEACON_ROOTS_ADDRESS* = address"0x000F3df6D732807Ef1319fB7B8bB8522d0Beac02"
  # SYSTEM_ADDRESS is where the system-transaction is sent from as per EIP-4788
  SYSTEM_ADDRESS* = address"0xfffffffffffffffffffffffffffffffffffffffe"

  RIPEMD_ADDR* = block:
    proc initAddress(x: int): Address {.compileTime.} =
      result.data[19] = x.byte
    initAddress(3)

  HISTORY_STORAGE_ADDRESS* = address"0x0000F90827F1C53a10cb7A02335B175320002935"
  WITHDRAWAL_REQUEST_PREDEPLOY_ADDRESS* = address"0x00000961Ef480Eb55e80D19ad83579A64c007002"
  CONSOLIDATION_REQUEST_PREDEPLOY_ADDRESS* = address"0x0000BBdDc7CE488642fb579F8B00f3a590007251"
  BUILDER_DEPOSIT_CONTRACT_ADDRESS* = address"0x0000BFF46984E3725691FA540A8C7589300D8282"
  BUILDER_EXIT_CONTRACT_ADDRESS* = address"0x000064D678505AD48F8CCB093BC65613800E8282"

  VALIDATOR_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS* = address"0x8874C93c00294137fc7f76089058d1cdf40A8483"
  BUILDER_PQ_REGISTRATION_REQUEST_PREDEPLOY_ADDRESS* = address"0xB02e5E352e1aBbD14eBB6968110CAc90270b8483"

  MAX_BLOCK_SIZE* = 10_485_760  # 10 MiB
  SAFETY_MARGIN* = 2_097_152  # 2 MiB
  MAX_RLP_BLOCK_SIZE* = MAX_BLOCK_SIZE - SAFETY_MARGIN

  # EIP-8141 constants begin
  MAX_FRAMES* = 64
  MAX_VERIFY_GAS* = 100_000.GasInt
  MIN_CLAIM_FIELD_LENGTH* = 32
  MAX_CLAIM_FIELD_LENGTH* = 64
  CLAIM_LENGTHS_SIZE* = 2

  APPROVE_PAYMENT_FLAG*   = 0x1
  APPROVE_EXECUTION_FLAG* = 0x2
  ATOMIC_BATCH_FLAG*      = 0x4
  APPROVE_SCOPE_MASK*     = APPROVE_PAYMENT_FLAG + APPROVE_EXECUTION_FLAG

  DEFAULT_MODE* = 0
  VERIFY_MODE*  = 1
  SENDER_MODE*  = 2
  PROOF_MODE*   = 3

  FRAME_ENTRY_POINT*      = address"0x00000000000000000000000000000000000000aa"
  EXPIRY_VERIFIER_ADDRESS* = address"0x81413F0CF12E9B6A49B1D0439E081C577D57FFFF"
  EXPIRY_DATA_LENGTH*      = 8

  # Stands for the protocol default code. It holds no code.
  DEFAULT_ACCOUNT*        = address"0x0000000000000000000000000000000000008141"
  # First storage slot of the key of an account delegated to `DEFAULT_ACCOUNT`
  KEY_SLOT*               = UInt256.fromHex(
    "0x4CF110AF0614B7ABFDF5BFD60516D2AF6541BC1D8BEA938B4179B8D8C495C500")
  # EIP-8141 constants end

# End
