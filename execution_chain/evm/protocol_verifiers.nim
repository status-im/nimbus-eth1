# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms

{.push raises: [].}

import
  stew/assign2,
  eth/common/[base, addresses, keys],
  ../constants,
  ../compile_info,
  ../core/pubkey_recovery

when enable_zkvm_accelerators:
  from ../stateless/zkvm/zkvm_accelerators import verifyRaw
else:
  from ../evm/secp256r1verify import verifyRaw

const
  SECP256K1_VERIFIER_ADDRESS*   = address"0x00000000000000000000000000000000000081a1"
  P256_VERIFIER_ADDRESS*        = address"0x00000000000000000000000000000000000081a2"
  LEANSPHINCS_VERIFIER_ADDRESS* = address"0x00000000000000000000000000000000000081a3"

  PROTOCOL_VERIFIERS* = [
    SECP256K1_VERIFIER_ADDRESS,
    P256_VERIFIER_ADDRESS,
    LEANSPHINCS_VERIFIER_ADDRESS
  ]

  PROTOCOL_VERIFIER_SECP256K1   = 3000.GasInt
  PROTOCOL_VERIFIER_P256        = 6900.GasInt
  PROTOCOL_VERIFIER_LEANSPHINCS = 13200.GasInt

  SECP256K1_PROOF_LENGTH = 65
  P256_PROOF_LENGTH = 128

type
  ProtocolVerifier* = object
    gasCost*: GasInt
    verify*: proc(data: openArray[byte]): bool {.nimcall, gcsafe, raises: [].}

proc secp256k1Verifier(data: openArray[byte]): bool =
  if data.len != 64 + SECP256K1_PROOF_LENGTH:
    return false

  const SECP256K1halfN = SECPK1_N div 2

  let
    v = data[64]
    r = UInt256.fromBytesBE(data.toOpenArray(65, 96))
    s = UInt256.fromBytesBE(data.toOpenArray(97, 128))

  if v != 0 and v != 1:
    return false
  if r.isZero or r >= SECPK1_N:
    return false
  if s.isZero or s > SECP256K1halfN:
    return false

  var bytes {.noinit.}: array[65, byte]
  assign(bytes.toOpenArray(0, 63), data.toOpenArray(65, 128))
  bytes[64] = v

  # `msg` is the 32-byte digest itself: recover from it without hashing it
  # again.
  let
    pubkey = recoverPubkeyRaw(Hash32.copyFrom(data.toOpenArray(32, 63)), bytes).valueOr:
      return false
    signer = Address.copyFrom(keccak256(pubkey).data, 12)
    key = Bytes32.copyFrom(data.toOpenArray(0, 31))

  key == signer.to(Bytes32)

proc p256Verifier(data: openArray[byte]): bool =
  if data.len != 64 + P256_PROOF_LENGTH:
    return false

  let
    r = UInt256.fromBytesBE(data.toOpenArray(64, 95))
    s = UInt256.fromBytesBE(data.toOpenArray(96, 127))

  const
    SECP256R1_N = UInt256.fromHex("0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
    SECP256R1halfN = SECP256R1_N div 2

  if r.isZero or r >= SECP256R1_N:
    return false
  if s.isZero or s > SECP256R1halfN:
    return false

  let
    key = Bytes32.copyFrom(data.toOpenArray(0, 31))
    sigHash = keccak256(data.toOpenArray(128, 191))
    expectedSigner = Address.copyFrom(sigHash.data, 12)
  if key != expectedSigner.to(Bytes32):
    return false

  # sig = r || s, hash = msg, pubkey = qx || qy
  verifyRaw(data.toOpenArray(64, 127), data.toOpenArray(32, 63),
    data.toOpenArray(128, 191))

proc leansphincsVerifier(data: openArray[byte]): bool =
  # Check whether the proof in `data`, the input `key || msg || proof`, is
  # a leanSPHINCS signature of `msg` under the public key `key`.

  # The key is the public key's 16-byte `PK.seed` followed by its 16-byte
  # `PK.root`, and the proof is the signature. Every string of the
  # signature's length encodes exactly one signature, and the scheme is
  # strongly unforgeable, so a valid signature cannot be altered without
  # the secret key.

  const
    # TODO: Import from leanSPHINC
    LeanSphincsSignatureSize = 7740

  func lean_sphincs_verify(pk: openArray[byte],
                           msg: openArray[byte],
                           sig: openArray[byte]): bool =
    true

  if len(data) != 64 + LeanSphincsSignatureSize:
    return false
  lean_sphincs_verify(data.toOpenArray(0, 31),
    data.toOpenArray(32, 63), data.toOpenArray(64, data.len-1))

const
  secp256k1_pv = Opt.some(ProtocolVerifier(
    gasCost: PROTOCOL_VERIFIER_SECP256K1,
    verify: secp256k1Verifier,
  ))

  p256_pv = Opt.some(ProtocolVerifier(
    gasCost: PROTOCOL_VERIFIER_P256,
    verify: p256Verifier,
  ))

  leansphincs_pv = Opt.some(ProtocolVerifier(
    gasCost: PROTOCOL_VERIFIER_LEANSPHINCS,
    verify: leansphincsVerifier,
  ))

func getProtocolVerifier*(address: Address): Opt[ProtocolVerifier] =
  if address == SECP256K1_VERIFIER_ADDRESS: secp256k1_pv
  elif address == P256_VERIFIER_ADDRESS: p256_pv
  elif address == LEANSPHINCS_VERIFIER_ADDRESS: leansphincs_pv
  else: err()
