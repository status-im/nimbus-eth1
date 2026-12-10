# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except according to those terms.

import
  unittest2,
  stew/byteutils,
  eth/common/[addresses, base, hashes, keys],
  ../execution_chain/evm/protocol_verifiers

const
  SECP256R1_N = UInt256.fromHex(
    "0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")

  # hash || r || s || qx || qy, a valid low-s P-256 signature from
  # wycheproof/ecdsa_secp256r1_sha256_p1363_test.json #1
  # (tests/fixtures/PrecompileTests/P256Verify.json).
  p256Vector = hexToSeqByte(
    "bb5a52f42f9c9261ed4361f59422a1e30036e7c32b270c8807a419feca605023" &
    "2ba3a8be6b94d5ec80a6d9d1190a436effe50d85a1eee859b8cc6af9bd5c2e18" &
    "4cd60b855d442f5b3c7b11eb6c4e0ae7525fe710fab9aa7c77a67f79e6fadd76" &
    "2927b10512bae3eddcfe467828128bad2903269919f7086069c8c4df6c732838" &
    "c7787964eaac00e5921fb1498a60f4606766b3d9685001558d1a974e7341513e")

proc verify(verifier: Address, data: openArray[byte]): bool =
  getProtocolVerifier(verifier).expect("protocol verifier").verify(data)

func addressKey(address: Address): seq[byte] =
  @(address.to(Bytes32).data)

func secp256k1Input(key: Address, msg: Hash32, sig: openArray[byte]): seq[byte] =
  # key || msg || v || r || s, with `sig` in `r || s || v` form
  addressKey(key) & @(msg.data) & @[sig[64]] & @(sig.toOpenArray(0, 63))

func p256Input(msg, r, s, qx, qy: openArray[byte]): seq[byte] =
  # key || msg || r || s || qx || qy
  let key = addressKey(Address.copyFrom(keccak256(@qx & @qy).data, 12))
  key & @msg & @r & @s & @qx & @qy

suite "EIP-8141 protocol verifiers":
  let
    seckey = PrivateKey.fromHex(
      "45a915e4d060149eb4365960e6a7a45f334393093061116b197e3240065ff2d8").expect("valid key")
    signer = seckey.toPublicKey().toCanonicalAddress()
    msg = keccak256("frame transaction signature hash".toBytes)
    sig = seckey.sign(SkMessage(msg.data)).toRaw()

  test "secp256k1 claim holds for the signer of msg":
    check verify(SECP256K1_VERIFIER_ADDRESS, secp256k1Input(signer, msg, sig))

  test "secp256k1 claim fails for any other key":
    var other = signer
    other.data[19] = other.data[19] xor 1
    check not verify(SECP256K1_VERIFIER_ADDRESS, secp256k1Input(other, msg, sig))

  test "secp256k1 recovers from msg itself, not from its hash":
    let hashedSig = seckey.sign(msg.data).toRaw() # signs keccak256(msg)
    check not verify(SECP256K1_VERIFIER_ADDRESS, secp256k1Input(signer, msg, hashedSig))

  test "secp256k1 rejects zero r and zero s":
    var zeroR = secp256k1Input(signer, msg, sig)
    for i in 65 .. 96: zeroR[i] = 0
    check not verify(SECP256K1_VERIFIER_ADDRESS, zeroR)

    var zeroS = secp256k1Input(signer, msg, sig)
    for i in 97 .. 128: zeroS[i] = 0
    check not verify(SECP256K1_VERIFIER_ADDRESS, zeroS)

  let
    p256Msg = p256Vector[0 ..< 32]
    p256R = p256Vector[32 ..< 64]
    p256S = p256Vector[64 ..< 96]
    p256Qx = p256Vector[96 ..< 128]
    p256Qy = p256Vector[128 ..< 160]

  test "P256 claim holds for a valid low-s signature":
    check verify(P256_VERIFIER_ADDRESS,
      p256Input(p256Msg, p256R, p256S, p256Qx, p256Qy))

  test "P256 claim fails for another message":
    var otherMsg = p256Msg
    otherMsg[31] = otherMsg[31] xor 1
    check not verify(P256_VERIFIER_ADDRESS,
      p256Input(otherMsg, p256R, p256S, p256Qx, p256Qy))

  test "P256 claim fails when the key is not the address of qx || qy":
    var input = p256Input(p256Msg, p256R, p256S, p256Qx, p256Qy)
    input[31] = input[31] xor 1
    check not verify(P256_VERIFIER_ADDRESS, input)

  test "P256 rejects the high-s form of a valid signature":
    let highS = (SECP256R1_N - UInt256.fromBytesBE(p256S)).toBytesBE()
    check not verify(P256_VERIFIER_ADDRESS,
      p256Input(p256Msg, p256R, highS, p256Qx, p256Qy))

  test "P256 rejects zero r and zero s":
    let zero = newSeq[byte](32)
    check not verify(P256_VERIFIER_ADDRESS,
      p256Input(p256Msg, zero, p256S, p256Qx, p256Qy))
    check not verify(P256_VERIFIER_ADDRESS,
      p256Input(p256Msg, p256R, zero, p256Qx, p256Qy))
