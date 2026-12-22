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
  ../core/pubkey_recovery,
  ../crypto/lean_sphincs/[primitives, sphincs]

const
  SECP256K1_VERIFIER_ADDRESS*   = address"0x00000000000000000000000000000000000081a1"
  LEANSPHINCS_VERIFIER_ADDRESS* = address"0x00000000000000000000000000000000000081a3"

  PROTOCOL_VERIFIERS* = [
    SECP256K1_VERIFIER_ADDRESS,
    LEANSPHINCS_VERIFIER_ADDRESS
  ]

  PROTOCOL_VERIFIER_SECP256K1   = 3000.GasInt
  PROTOCOL_VERIFIER_LEANSPHINCS = 23500.GasInt

  SECP256K1_INPUT_LENGTH = 2 + 32 + 32 + 65
  LEANSPHINCS_INPUT_LENGTH =
    2 + LeanSphincsPublicKeySize + LeanSphincsMessageSize + LeanSphincsSignatureSize

static:
  doAssert LEANSPHINCS_INPUT_LENGTH == 6854

type
  ProtocolVerifier* = object
    gasCost*: GasInt
    verify*: proc(data: openArray[byte]): bool {.nimcall, gcsafe, raises: [].}

proc secp256k1Verifier(data: openArray[byte]): bool =
  ## Check whether the proof in `data`, the input `k || m || key || msg ||
  ## proof`, is a secp256k1 signature of `msg` by the address `key`.
  ##
  ## The verifier accepts only a 32-byte `key`, the address left-padded,
  ## and a 32-byte `msg`. The proof is `v || r || s`: `v` is the recovery
  ## id, 0 or 1, and `r` and `s` must be canonical, with low `s` per
  ## EIP-2, so each signature has one encoding.
  if data.len != SECP256K1_INPUT_LENGTH or data[0] != 32 or data[1] != 32:
    return false

  const SECP256K1halfN = SECPK1_N div 2

  let
    v = data[66]
    r = UInt256.fromBytesBE(data.toOpenArray(67, 98))
    s = UInt256.fromBytesBE(data.toOpenArray(99, 130))

  if v != 0 and v != 1:
    return false
  if r.isZero or r >= SECPK1_N:
    return false
  if s.isZero or s > SECP256K1halfN:
    return false

  var bytes {.noinit.}: array[65, byte]
  assign(bytes.toOpenArray(0, 63), data.toOpenArray(67, 130))
  bytes[64] = v

  # `msg` is the 32-byte digest itself: recover from it without hashing it
  # again.
  let
    pubkey = recoverPubkeyRaw(Hash32.copyFrom(data.toOpenArray(34, 65)), bytes).valueOr:
      return false
    signer = Address.copyFrom(keccak256(pubkey).data, 12)
    key = Bytes32.copyFrom(data.toOpenArray(2, 33))

  key == signer.to(Bytes32)

proc leansphincsVerifier(data: openArray[byte]): bool =
  ## Check whether the proof in `data`, the input `k || m || key || msg ||
  ## proof`, is a leanSPHINCS signature of `msg` by the public key `key`.
  ##
  ## The verifier accepts only a 40-byte `key` that is a public key, the
  ## scheme's `PK.seed || PK.root`, and a 40-byte `msg`, which is the message
  ## the scheme signs, unchanged. The proof is the signature. Every string
  ## of the signature's length encodes exactly one signature, and the scheme
  ## is strongly unforgeable, so a valid signature cannot be altered without
  ## the secret key.
  if data.len != LEANSPHINCS_INPUT_LENGTH or
     data[0].int != LeanSphincsPublicKeySize or
     data[1].int != LeanSphincsMessageSize:
    return false

  const
    pkEnd = 2 + LeanSphincsPublicKeySize
    msgEnd = pkEnd + LeanSphincsMessageSize

  verifyRaw(
    data.toOpenArray(2, pkEnd - 1),
    data.toOpenArray(pkEnd, msgEnd - 1),
    data.toOpenArray(msgEnd, data.high))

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
