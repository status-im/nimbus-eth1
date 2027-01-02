# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except according to those terms.

import
  std/json,
  unittest2,
  stew/[arrayops, byteutils],
  eth/common/[addresses, base, hashes, keys, transactions_rlp],
  macro_assembler,
  ../execution_chain/common/common,
  ../execution_chain/core/eip8141,
  ../execution_chain/crypto/lean_sphincs,
  ../execution_chain/evm/[protocol_verifiers, state, types],
  ../execution_chain/transaction/frame_processing {.all.}

const
  # assets/eip-8141/mixed-signatures.json of ethereum/EIPs at
  # 9d3f9505124460a9c2bfe1b5e3a78b052c1b16c1: a transaction with a secp256k1
  # and a leanSPHINCS proof frame, each with just the gas its claim costs
  mixedSignaturesFile = "tests/fixtures/eip8141/mixed-signatures.json"

proc verify(verifier: Address, data: openArray[byte]): bool =
  getProtocolVerifier(verifier).expect("protocol verifier").verify(data)

func addressKey(address: Address): seq[byte] =
  @(address.to(Bytes32).data)

func secp256k1Input(key: Address, msg: Hash32, sig: openArray[byte]): seq[byte] =
  # 0x2020 || key || msg || v || r || s, with `sig` in `r || s || v` form
  @[32'u8, 32] & addressKey(key) & @(msg.data) & @[sig[64]] & @(sig.toOpenArray(0, 63))

func leanSphincsInput(pk, msg, sig: openArray[byte]): seq[byte] =
  # k || m || pk || msg || signature
  @[byte pk.len, byte msg.len] & @pk & @msg & @sig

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
    for i in 67 .. 98: zeroR[i] = 0
    check not verify(SECP256K1_VERIFIER_ADDRESS, zeroR)

    var zeroS = secp256k1Input(signer, msg, sig)
    for i in 99 .. 130: zeroS[i] = 0
    check not verify(SECP256K1_VERIFIER_ADDRESS, zeroS)

  test "secp256k1 rejects claims whose lengths are not 32 and 32":
    var otherLengths = secp256k1Input(signer, msg, sig)
    otherLengths[0] = 31
    otherLengths[1] = 33
    check not verify(SECP256K1_VERIFIER_ADDRESS, otherLengths)

  let
    mixed = parseFile(mixedSignaturesFile)
    mixedTx = rlp.decode(hexToSeqByte(mixed["rawTransaction"].getStr), Transaction)
    mixedSigHash = array[40, byte].fromHex(mixed["wideSigHash"].getStr)
    # The leanSPHINCS frame's claim, 40 || 40 || pk || msg, then its signature
    lsClaim = hexToSeqByte(mixed["resolvedClaims"][1].getStr)
    lsPk = lsClaim[2 ..< 42]
    lsMsg = lsClaim[42 ..< 82]
    lsSig = mixedTx.frames[1].data[82 .. ^1]

  test "leanSPHINCS claim holds for a signature of its 40-byte msg":
    let input = leanSphincsInput(lsPk, lsMsg, lsSig)
    check:
      input.len == 6854
      input[0 ..< 82] == lsClaim
      lsMsg == @mixedSigHash
      verify(LEANSPHINCS_VERIFIER_ADDRESS, input)

  test "leanSPHINCS claim fails with a bit flipped in key, msg or signature":
    let input = leanSphincsInput(lsPk, lsMsg, lsSig)
    # The first and last byte of each, and the first of msg's last 8
    for i in [2, 41, 42, 74, 81, 82, 6853]:
      checkpoint "byte " & $i
      var flipped = input
      flipped[i] = flipped[i] xor 1
      check not verify(LEANSPHINCS_VERIFIER_ADDRESS, flipped)

  test "leanSPHINCS rejects claims whose lengths are not 40 and 40":
    # The valid input under every pair of length bytes: only its own holds
    var
      input = leanSphincsInput(lsPk, lsMsg, lsSig)
      accepted: seq[(int, int)]
    for k in 0 .. 255:
      for m in 0 .. 255:
        input[0] = byte k
        input[1] = byte m
        if verify(LEANSPHINCS_VERIFIER_ADDRESS, input):
          accepted.add (k, m)
    check accepted == @[(40, 40)]

  test "leanSPHINCS does not pad a 32-byte msg":
    # A signature of the msg followed by zeros, by the vector's key: its seed is
    # all zeros
    let padded = lsMsg[0 ..< 32] & newSeq[byte](8)
    var sig: LeanSphincsSignature
    check:
      sig.sign(LeanSphincsSecretKey(), array[40, byte].initCopyFrom(padded))
      verify(LEANSPHINCS_VERIFIER_ADDRESS, leanSphincsInput(lsPk, padded, sig.raw))
      not verify(LEANSPHINCS_VERIFIER_ADDRESS,
        leanSphincsInput(lsPk, lsMsg[0 ..< 32], sig.raw))

  test "leanSPHINCS rejects proofs of another length":
    for sig in [newSeq[byte](), lsSig[0 ..< 5646], lsSig[0 ..< 6771], lsSig & 0'u8]:
      checkpoint $sig.len & " bytes"
      check not verify(LEANSPHINCS_VERIFIER_ADDRESS, leanSphincsInput(lsPk, lsMsg, sig))

  test "a proof frame holds with the gas of its claim, not with less":
    # A warm access, 100, then the verifier: 3000 for secp256k1, 23500 for
    # leanSPHINCS. The signature hash is the vector's.
    let vmState = initVMEnv("Bogota2")
    defer: vmState.dispose()
    var tx = mixedTx
    vmState.txCtx.tx = addr tx
    vmState.enableFrame()
    vmState.frameCtx.signatureHash = SignatureHash40(mixedSigHash)

    for i, gas in [3_100.GasInt, 23_600.GasInt]:
      checkpoint "frame " & $i
      var frame = tx.frames[i]
      check:
        resolveClaim(frame.data, SignatureHash40(mixedSigHash)) ==
          hexToSeqByte(mixed["resolvedClaims"][i].getStr)
        frame.gasLimit == gas
        vmState.verifyClaim(frame)
      frame.gasLimit = gas - 1
      check not vmState.verifyClaim(frame)
    vmState.txCtx.tx = nil

  test "0x81a2 is not a protocol verifier":
    const address81a2 = address"0x00000000000000000000000000000000000081a2"
    check getProtocolVerifier(address81a2).isNone
    check address81a2 notin PROTOCOL_VERIFIERS
