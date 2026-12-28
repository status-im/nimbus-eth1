# Nimbus
# Copyright (c) 2024-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.push raises: [].}

import
  ../common/evmforks,
  ../evm/code_bytes,
  ../constants,
  ./pubkey_recovery,
  results,
  stew/assign2,
  eth/common/eth_types,
  eth/common/eth_types_rlp,
  eth/common/keys

const
  PER_AUTH_BASE_COST* = 12500
  PER_EMPTY_ACCOUNT_COST* = 25000

func authority*(auth: Authorization): Opt[Address] =
  const SECP256K1halfN = SECPK1_N div 2

  if auth.yParity > 1'u8:
    # auth.yParity must be 0 or 1
    return Opt.none(Address)

  if auth.s > SECP256K1halfN:
    # auth.s must be <= SECP256K1N/2
    return Opt.none(Address)

  let sigHash = rlpHashForSigning(auth)

  var bytes: array[65, byte]
  assign(bytes.toOpenArray(0, 31), auth.r.toBytesBE())
  assign(bytes.toOpenArray(32, 63), auth.s.toBytesBE())
  bytes[64] = auth.yParity.byte

  let pubkey = recoverPubkeyRaw(sigHash, bytes).valueOr:
    return Opt.none(Address)

  ok(keccak256(pubkey).to(Address))

func validAuthority*(auth: Authorization, chainId: ChainId): Opt[Address] =
  ## The authority of an authorization that passes the checks which do not
  ## depend on the state. These are the steps 1 to 3 of EIP-7702.

  # 1. Verify the chain id is either 0 or the chain's current ID.
  if not(auth.chainId == 0.u256 or auth.chainId == chainId):
    return Opt.none(Address)

  # 2. Verify the nonce is less than 2**64 - 1.
  if auth.nonce+1 < auth.nonce:
    return Opt.none(Address)

  # 3. authority = ecrecover(keccak(MAGIC || rlp([chain_id, address, nonce])), y_parity, r, s]
  auth.authority()

export isDelegation, isEcdsaDisabledDelegation, isExact7702Delegation

func addressToDelegation*(auth: Address): array[EIP7702_DELEGATION_SIZE, byte] =
  assign(result.toOpenArray(0, 2), EIP7702_DELEGATION_PREFIX)
  assign(result.toOpenArray(3, 22), auth.data)

func parseDelegationAddress*(code: CodeBytesRef, fork: EVMFork): Opt[Address] =
  if not isDelegation(code.bytes(), fork):
    return Opt.none(Address)

  Opt.some(Address(slice[20](code, 3, 22)))

func addressToDisabledDelegation*(auth: Address): array[EIP7702_DELEGATION_SIZE, byte] =
  assign(result.toOpenArray(0, 2), EIP7851_DELEGATION_PREFIX)
  assign(result.toOpenArray(3, 22), auth.data)
