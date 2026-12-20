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

proc verify(verifier: Address, data: openArray[byte]): bool =
  getProtocolVerifier(verifier).expect("protocol verifier").verify(data)

func addressKey(address: Address): seq[byte] =
  @(address.to(Bytes32).data)

func secp256k1Input(key: Address, msg: Hash32, sig: openArray[byte]): seq[byte] =
  # key || msg || v || r || s, with `sig` in `r || s || v` form
  addressKey(key) & @(msg.data) & @[sig[64]] & @(sig.toOpenArray(0, 63))

func leanSphincsInput(key: Bytes32, pk: openArray[byte], sigLen = 5646): seq[byte] =
  # key || msg || pk || signature
  @(key.data) & newSeq[byte](32) & @pk & newSeq[byte](sigLen)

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

  let pk = newSeq[byte](36)

  test "leanSPHINCS claim fails when the key is not the hash of the public key":
    var key = Bytes32(keccak256(pk))
    key.data[31] = key.data[31] xor 1
    check not verify(LEANSPHINCS_VERIFIER_ADDRESS, leanSphincsInput(key, pk))

  test "leanSPHINCS rejects proofs of another length":
    let key = Bytes32(keccak256(pk))
    check not verify(LEANSPHINCS_VERIFIER_ADDRESS, leanSphincsInput(key, pk, 5645))
    check not verify(LEANSPHINCS_VERIFIER_ADDRESS, leanSphincsInput(key, pk, 5647))

  test "0x81a2 is not a protocol verifier":
    const address81a2 = address"0x00000000000000000000000000000000000081a2"
    check getProtocolVerifier(address81a2).isNone
    check address81a2 notin PROTOCOL_VERIFIERS
