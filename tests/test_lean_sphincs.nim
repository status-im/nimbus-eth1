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
  std/[os, strutils, tables],
  stew/[byteutils, objects],
  unittest2,
  taskpools,
  eth/keccak/keccak_xkcp,
  ../execution_chain/crypto/lean_sphincs,
  ../execution_chain/crypto/lean_sphincs/primitives

# Test vectors: EthLib's leanSPHINCS cases, in one file with their origin.
# Their known-answer cases are leanVM's known answer.
const VectorsFile =
  currentSourcePath.parentDir / "fixtures" / "lean_sphincs_vectors.yaml"

func keccak(data: openArray[byte]): array[32, byte] =
  var digest: array[32, byte]
  keccak256Xkcp(data, digest)
  digest

func knownAnswerKey(): LeanSphincsSecretKey =
  ## SK.seed[i] = 37 i + 11
  var sk: LeanSphincsSecretKey
  for i in 0 ..< sk.seed.len:
    sk.seed[i] = byte((37 * i + 11) and 0xFF)
  sk

func knownAnswerMessage(k = 0): array[LeanSphincsMessageSize, byte] =
  ## m[i] = 7 i + 3 + k
  var message: array[LeanSphincsMessageSize, byte]
  for i in 0 ..< message.len:
    message[i] = byte((7 * i + 3 + k) and 0xFF)
  message

# EthLib cases
# ------------------------------------------------------------

type Case = object
  name: string
  input: Table[string, seq[byte]]
  output: string # '0x…' bytes, true, false, or null: an input of the wrong length

proc loadCases(): Table[string, seq[Case]] {.raises: [IOError, ValueError].} =
  ## The cases of the vectors file, by handler: key_gen, sign, verify.
  ## - A handler is a `handler:` line.
  ## - A case is a `- name: …` line, then `key: value` lines, `output` last.
  var handler = ""
  for line in lines(VectorsFile):
    var s = line.strip()
    if s.len == 0 or s.startsWith("#"):
      continue
    if not line.startsWith(" "):
      handler = s.strip(chars = {':'})
      result[handler] = @[]
      continue
    if s.startsWith("- "):
      result[handler].add Case()
      s = s[2 .. ^1]
    let
      colon = s.find(':')
      key = s[0 ..< colon]
      value = s[colon + 1 .. ^1].strip().strip(chars = {'\''})
    case key
    of "name":
      result[handler][^1].name = value
    of "output":
      result[handler][^1].output = value
    else:
      result[handler][^1].input[key] = hexToSeqByte(value)

let vectors = loadCases()

proc cases(handler: string): seq[Case] =
  let found = vectors.getOrDefault(handler)
  doAssert found.len > 0, "no EthLib case for " & handler
  found

# Checks that build signing keys
# ------------------------------------------------------------
#
# They run in procs: a 32 KiB signing key as a global
# trips the macOS linker's alignment.

proc signingKeyMatchesSecretKey() =
  let sk = knownAnswerKey()
  var signingKey: LeanSphincsSigningKey
  signingKey.init(sk)
  var pk, fromSigningKey: LeanSphincsPublicKey
  pk.keyGen(sk)
  fromSigningKey.publicKey(signingKey)
  check fromSigningKey.raw == pk.raw

  for k in 0 ..< 3:
    let message = knownAnswerMessage(k)
    var fromSecretKey, fromSigningKeySig: LeanSphincsSignature
    check fromSecretKey.sign(sk, message)
    check fromSigningKeySig.sign(signingKey, message)
    check fromSigningKeySig.raw == fromSecretKey.raw
    check verify(pk, message, fromSigningKeySig)

proc signaturesOfOtherImplementations() =
  ## The benchmarks' 16 signatures: Constantine and leanVM print this Keccak-256
  var signingKey: LeanSphincsSigningKey
  signingKey.init(knownAnswerKey())
  var all: seq[byte]
  for k in 0 ..< 16:
    var sig: LeanSphincsSignature
    check sig.sign(signingKey, knownAnswerMessage(k))
    all.add sig.raw
  check keccak(all).toHex() ==
    "3ec3bf0725a4f588c65854e0bbb1f917c05a823dd6ff06234c229fd564877890"

proc clearZeroesTheSecrets() =
  var signingKey, zero: LeanSphincsSigningKey
  signingKey.init(knownAnswerKey())
  signingKey.clear()
  zero.init(LeanSphincsSecretKey())
  var pkCleared, pkOfZero: LeanSphincsPublicKey
  pkCleared.publicKey(signingKey)
  pkOfZero.publicKey(zero)
  check pkCleared.raw[0 ..< N] == newSeq[byte](N) # PK.seed is gone
  check pkCleared.raw[N ..< 2 * N] != pkOfZero.raw[N ..< 2 * N] # the tree is kept

proc taskpoolMatchesSerial(tp: Taskpool, k: int) =
  var sk = knownAnswerKey()
  sk.seed[0] = sk.seed[0] xor byte(k)
  var pk, pkParallel, pkSigningKey: LeanSphincsPublicKey
  pk.keyGen(sk)
  tp.keyGenParallel(pkParallel, sk)
  check pkParallel.raw == pk.raw

  var signingKey: LeanSphincsSigningKey
  tp.initParallel(signingKey, sk)
  pkSigningKey.publicKey(signingKey)
  check pkSigningKey.raw == pk.raw

  for m in 0 ..< 3:
    let message = knownAnswerMessage(m)
    var serial, parallel: LeanSphincsSignature
    check serial.sign(signingKey, message)
    check tp.signParallel(parallel, signingKey, message)
    check parallel.raw == serial.raw
    check verify(pk, message, parallel)
    if m == 0:
      var fromSecretKey: LeanSphincsSignature
      check tp.signParallel(fromSecretKey, sk, message)
      check fromSecretKey.raw == serial.raw

# Tests
# ------------------------------------------------------------

suite "leanSPHINCS signatures":
  test "PK.seed, SK.prf and the randomizer are derived as specified":
    let
      sk = knownAnswerKey()
      message = knownAnswerMessage()
    var pk: LeanSphincsPublicKey
    pk.keyGen(sk)
    var sig: LeanSphincsSignature
    check sig.sign(sk, message)

    # PK.seed = Trunc_16(Keccak-256("leanSPHINCS" | SK.seed | 0))
    let tag = "leanSPHINCS".toBytes()
    check pk.raw[0 ..< N] == keccak(tag & @(sk.seed) & @[0'u8])[0 ..< N]

    # SK.prf = Keccak-256("leanSPHINCS" | SK.seed | 1)
    # R = Trunc_16(Keccak-256(SK.prf | PK.seed | 0x00 | len(ctx) | ctx | M))
    let skPrf = keccak(tag & @(sk.seed) & @[1'u8])
    proc randomizer(context: string): seq[byte] =
      let framed = @[0'u8, byte context.len] & context.toBytes() & @message
      keccak(@skPrf & pk.raw[0 ..< N] & framed)[0 ..< N]

    check randomizer("leanSPHINCS") == sig.raw[0 ..< N]
    check randomizer("LeanSPHINCS") != sig.raw[0 ..< N]

  test "Signatures verify, and a flipped bit in any value or counter is refused":
    var sk: LeanSphincsSecretKey
    for i in 0 ..< sk.seed.len:
      sk.seed[i] = byte((3 * 31 + i) and 0xFF)
    var message: array[LeanSphincsMessageSize, byte]
    for i in 0 ..< message.len:
      message[i] = byte(3 + i)

    var pk: LeanSphincsPublicKey
    pk.keyGen(sk)
    var sig: LeanSphincsSignature
    check sig.sign(sk, message)
    check verify(pk, message, sig)

    var otherMessage = message
    otherMessage[0] = otherMessage[0] xor 1
    check not verify(pk, otherMessage, sig)

    var otherKey = pk
    otherKey.raw[0] = otherKey.raw[0] xor 1
    check not verify(otherKey, message, sig)

    # The first byte of every value:
    # - the randomizer, the FORS secrets and paths
    # - each layer's 4 counter bytes, chain values and path
    var positions: seq[int]
    for p in countup(0, ForsEnd - 1, N):
      positions.add p
    var at = ForsEnd
    for height in LayerHeights:
      for i in 0 ..< CounterLen:
        positions.add at + i
      let layerEnd = at + CounterLen + V * N + height * N
      for p in countup(at + CounterLen, layerEnd - 1, N):
        positions.add p
      at = layerEnd
    check at == LeanSphincsSignatureSize

    for p in positions:
      var flipped = sig
      flipped.raw[p] = flipped.raw[p] xor 1
      checkpoint "byte " & $p & " flipped"
      check not verify(pk, message, flipped)

  test "A signing key gives the public key and signatures of its secret key":
    signingKeyMatchesSecretKey()

  test "The same signatures as Constantine and leanVM":
    signaturesOfOtherImplementations()

  test "Clearing a signing key zeroes its secrets":
    clearZeroesTheSecrets()

  test "EthLib key_gen cases, with the known answer":
    for c in cases("key_gen"):
      checkpoint c.name
      let seed = c.input["seed"]
      var output = "null"
      if seed.len == LeanSphincsSecretKeySize:
        var pk: LeanSphincsPublicKey
        pk.keyGen(LeanSphincsSecretKey(seed: toArray(LeanSphincsSecretKeySize, seed)))
        output = pk.raw.to0xHex()
      check output == c.output

  test "EthLib sign cases, with the known answer":
    for c in cases("sign"):
      checkpoint c.name
      let (seed, message) = (c.input["seed"], c.input["message"])
      var output = "null"
      if seed.len == LeanSphincsSecretKeySize and message.len == LeanSphincsMessageSize:
        var sig: LeanSphincsSignature
        check sig.sign(
          LeanSphincsSecretKey(seed: toArray(LeanSphincsSecretKeySize, seed)),
          toArray(LeanSphincsMessageSize, message),
        )
        output = sig.raw.to0xHex()
      check output == c.output

  test "EthLib verify cases":
    for c in cases("verify"):
      checkpoint c.name
      let
        pk = c.input["public_key"]
        message = c.input["message"]
        sig = c.input["signature"]
        lengthsOk =
          (pk.len, message.len, sig.len) ==
          (LeanSphincsPublicKeySize, LeanSphincsMessageSize, LeanSphincsSignatureSize)
      var output = "null"
      if lengthsOk:
        let valid = verify(
          LeanSphincsPublicKey(raw: toArray(LeanSphincsPublicKeySize, pk)),
          toArray(LeanSphincsMessageSize, message),
          LeanSphincsSignature(raw: toArray(LeanSphincsSignatureSize, sig)),
        )
        output = $valid
      check output == c.output

suite "leanSPHINCS signatures on a taskpool":
  test "The taskpool gives the serial keys and signatures":
    var tp = Taskpool.new(numThreads = 4)
    for k in 0 ..< 2:
      tp.taskpoolMatchesSerial(k)
    tp.shutdown()
