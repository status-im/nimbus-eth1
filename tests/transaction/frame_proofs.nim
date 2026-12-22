# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

import
  eth/common/[keys, transactions],
  secp256k1/abi,
  ../../execution_chain/constants,
  ../../execution_chain/core/eip8141,
  ../../execution_chain/evm/protocol_verifiers

const
  secp256k1ProofLen = 65
  secp256k1ProofGas* = 3_100.GasInt # a warm access and the verifier

proc signSecp256k1Proof(key: PrivateKey, msg: Hash32, variant: byte): seq[byte] =
  ## The proof `v || r || s`. The signature is deterministic, and valid for
  ## every `variant`, which goes into the choice of its nonce.
  let
    ctx = secp256k1_context_create(SECP256K1_CONTEXT_NONE)
    seckey = key.toRaw()
    extraEntropy = [variant, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
  defer: secp256k1_context_destroy(ctx)
  var
    sig: secp256k1_ecdsa_recoverable_signature
    rs: array[64, byte]
    recid: cint
  doAssert secp256k1_ecdsa_sign_recoverable(ctx, addr sig, unsafeAddr msg.data[0],
    unsafeAddr seckey[0], nil, unsafeAddr extraEntropy[0]) == 1
  doAssert secp256k1_ecdsa_recoverable_signature_serialize_compact(
    ctx, addr rs[0], addr recid, addr sig) == 1
  @[recid.byte] & @rs

proc withSecp256k1Proofs*(
    tx: Transaction, keys: openArray[PrivateKey], variant = 0'u8,
    gasLimit = secp256k1ProofGas): Transaction =
  ## `tx` with a proof frame in front for each of `keys`, which proves its
  ## signature of the transaction's signature hash. Every `variant` has other
  ## valid proofs, which the transaction hash does not cover.
  var proofs: seq[TransactionFrame]
  for key in keys:
    let signer = key.toPublicKey().toCanonicalAddress()
    proofs.add TransactionFrame(
      mode: PROOF_MODE,
      target: Opt.some(SECP256K1_VERIFIER_ADDRESS),
      gasLimit: gasLimit,
      # A zero `msg` stands for the signature hash.
      data: encodeClaim(signer.to(Bytes32).data, default(array[32, byte])) &
        newSeq[byte](secp256k1ProofLen))
  result = tx
  result.frames = proofs & tx.frames
  let sigHash = computeFrameSignatureHash(result)
  for i, key in keys:
    result.frames[i].data[^secp256k1ProofLen .. ^1] =
      signSecp256k1Proof(key, sigHash, variant)
