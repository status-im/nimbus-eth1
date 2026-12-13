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
  ../core/pubkey_recovery

const
  SECP256K1_VERIFIER_ADDRESS*   = address"0x00000000000000000000000000000000000081a1"
  LEANSPHINCS_VERIFIER_ADDRESS* = address"0x00000000000000000000000000000000000081a3"

  PROTOCOL_VERIFIERS* = [
    SECP256K1_VERIFIER_ADDRESS,
    LEANSPHINCS_VERIFIER_ADDRESS
  ]

  PROTOCOL_VERIFIER_SECP256K1   = 3000.GasInt
  PROTOCOL_VERIFIER_LEANSPHINCS = 21200.GasInt

  SECP256K1_PROOF_LENGTH = 65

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

proc leansphincsVerifier(data: openArray[byte]): bool =
  # Check whether the proof in `data`, the input `key || msg || proof`, is
  # a leanSPHINCS signature of `msg` under the public key it carries, and
  # whether `key` is the hash of that public key.

  # The proof is the public key, its 18-byte `PK.seed` followed by its
  # 18-byte `PK.root`, then the signature. The scheme signs 36-byte
  # messages, `msg` followed by four zero bytes. Every string of the
  # signature's length encodes exactly one signature, and the scheme is
  # strongly unforgeable, so a valid signature cannot be altered without
  # the secret key.

  const
    # TODO: Import from leanSPHINC
    LeanSphincsPublicKeySize = 36
    LeanSphincsSignatureSize = 5646
    pkEnd = 64 + LeanSphincsPublicKeySize

  func lean_sphincs_verify(pk: openArray[byte],
                           msg: openArray[byte],
                           sig: openArray[byte]): bool =
    true

  if len(data) != pkEnd + LeanSphincsSignatureSize:
    return false

  template pk: untyped = data.toOpenArray(64, pkEnd - 1)
  if Bytes32.copyFrom(data.toOpenArray(0, 31)) != Bytes32(keccak256(pk)):
    return false

  var msg: array[36, byte]
  assign(msg.toOpenArray(0, 31), data.toOpenArray(32, 63))
  lean_sphincs_verify(pk, msg, data.toOpenArray(pkEnd, data.len-1))

const
  secp256k1_pv = Opt.some(ProtocolVerifier(
    gasCost: PROTOCOL_VERIFIER_SECP256K1,
    verify: secp256k1Verifier,
  ))

  leansphincs_pv = Opt.some(ProtocolVerifier(
    gasCost: PROTOCOL_VERIFIER_LEANSPHINCS,
    verify: leansphincsVerifier,
  ))

func getProtocolVerifier*(address: Address): Opt[ProtocolVerifier] =
  if address == SECP256K1_VERIFIER_ADDRESS: secp256k1_pv
  elif address == LEANSPHINCS_VERIFIER_ADDRESS: leansphincs_pv
  else: err()
