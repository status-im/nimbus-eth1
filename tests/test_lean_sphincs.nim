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
  std/[importutils, os, random, strutils, tables],
  stew/[byteutils, objects],
  stint,
  unittest2,
  taskpools,
  results,
  ../execution_chain/crypto/lean_sphincs,
  ../execution_chain/crypto/lean_sphincs/[helpers, primitives]

# `sphincs`' private steps, for the specification's intermediate values
import
  ../execution_chain/crypto/lean_sphincs/sphincs {.all.}
privateAccess(LeanSphincsSigningKey)

# Known answers
# ------------------------------------------------------------
#
# From the specification, https://github.com/ethereum/lean-sphincs at 28e21de:
# - formal/Tests/Derivations.lean: every hash, on P = 00 01 .. 11, S = 80 81 .. 9f
# - formal/Tests/Spec.lean: the key of seed 80 81 .. 9f, the message a0 a1 .. c3
# - the vectors file: whole keys and signatures, with their origin

const VectorsFile =
  currentSourcePath.parentDir / "fixtures" / "lean_sphincs_vectors.yaml"

func ramp(n: static int, first: int): array[n, byte] =
  ## first, first + 1, ..
  var bytes: array[n, byte]
  for i in 0 ..< n:
    bytes[i] = byte(first + i)
  bytes

func digest(hex: string): Digest =
  toArray(N, hexToSeqByte(hex))

func constants(count: int): seq[Digest] =
  ## Hash values i, of 18 bytes equal to i
  var values = newSeq[Digest](count)
  for i in 0 ..< count:
    for b in values[i].mitems:
      b = byte(i)
  values

func inputOf(s: State, len: int): string =
  ## The first `len` bytes of a state: the input it holds, in hex
  let bytes = cast[ptr UncheckedArray[byte]](s[0].addr)
  bytes.toOpenArray(0, len - 1).toHex()

func specSecretKey(profile = standard): LeanSphincsSecretKey =
  LeanSphincsSecretKey(seed: ramp(32, 0x80), profile: profile)

func expanded(sk: LeanSphincsSecretKey): ExpandedKey =
  var key: ExpandedKey
  key.expand(sk)
  key

const
  # Derivations.lean
  P = ramp(N, 0x00)
  S = ramp(32, 0x80)
  Value = ramp(N, 0x20) # a chain value, a secret, a left node, a root
  Right = ramp(N, 0x40) # a right node, a randomizer
  Prf = ramp(32, 0x60)
  SpecMessage = ramp(LeanSphincsMessageSize, 0xa0)
  Key = OtsKey(layer: 1, tree: 0x123456, leaf: 5)
  Idx = 0x123456'u64 * 32 + 5 # bottom leaf 5 of tree 0x123456: a FORS instance
  AdrsHex = "0000000000123456" # layer 0 or 1, then the tree

# The vectors file
# ------------------------------------------------------------

type Case = object
  name: string
  input: Table[string, seq[byte]]
  output: string # '0x…' bytes, true or false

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
  doAssert found.len > 0, "no case for " & handler
  found

proc known(handler, name: string): Case =
  ## The case of that name
  for c in cases(handler):
    if c.name == name:
      return c
  doAssert false, "no case " & name & " for " & handler

func sameKey(a, b: LeanSphincsSigningKey): bool =
  ## Every field equal: what a fresh `init` would give.
  ## `kept`'s last slot is unused, never written: 2^(b+1) - 1 nodes in 2^(b+1).
  a.sk == b.sk and a.keptHeight == b.keptHeight and a.kept.len == b.kept.len and
    a.kept.toOpenArray(0, a.kept.len - 2) == b.kept.toOpenArray(0, b.kept.len - 2) and
    a.surrogates == b.surrogates and a.root == b.root

# Threads signing with one key
# ------------------------------------------------------------

type SignJob = object
  ## One thread's share: sign `messages[first ..< first + count]`
  signingKey: ptr LeanSphincsSigningKey
  messages: ptr UncheckedArray[Message]
  signatures: ptr UncheckedArray[LeanSphincsSignature]
  first, count: int
  signed: bool

proc signJob(job: ptr SignJob) {.thread.} =
  job.signed = true
  for k in job.first ..< job.first + job.count:
    job.signed =
      job.signatures[k].sign(job.signingKey[], job.messages[k]) and job.signed

# Tests
# ------------------------------------------------------------

suite "leanSPHINCS hashes, against the specification's known answers":
  test "SHAKE256 reads: a one-time key's secrets, a FORS tree's, the surrogates":
    var
      states: array[Width, State]
      chains: array[Width, ChainValues]
    states[0] = seeded(P, Key.adrs(WotsPrf), S)
    check states[0].inputOf(SecretsLen) ==
      "000102030405060708090a0b0c0d0e0f1011" & "01" & AdrsHex & "05" & "00000005" &
      "00000000" & "00000000" & S.toHex()
    states.shakeGroup(1, chains)
    check:
      chains[0][0].toHex() & chains[0][1].toHex() & chains[0][2][0 ..< 4].toHex() ==
        "801eb8ebd5ba20f916ef0e3970955260d46bb5f042a78aed7d73b11b771d1fee95e88d7966443ee7"
      chains[0][3].toHex() == "72a628094ceab9587fbe9a902fbce5ee7cbf"
      chains[0][35].toHex() == "39764ca1caca8f0bf59ecf6e6962f46fdc78"

    # Tree 3 of FORS instance Idx: the address of its first leaf
    var forsSecrets: array[Width, ForsSecrets]
    states[0] = seeded(P, forsNodeAdrs(forsAdrs(Idx, ForsPrf), 3, 0, 0), S)
    check states[0].inputOf(SecretsLen) ==
      "000102030405060708090a0b0c0d0e0f1011" & "00" & AdrsHex & "06" & "00000005" &
      "00000000" & "00000c00" & S.toHex()
    states.shakeGroup(1, forsSecrets)
    check:
      forsSecrets[0][0].toHex() & forsSecrets[0][1].toHex() &
        forsSecrets[0][2][0 ..< 4].toHex() ==
        "f080c9fb60a88a72468fa18a91dcfc3a388c43d5660bf7d2d35c9e5213d38b79235030279abc8b2d"
      forsSecrets[0][1023].toHex() == "d88aa5f0a6de4c3a3b6db20b78657092cb49"

    var surrogates: array[Width, array[8, Digest]]
    states[0] = seeded(P, initAdrs(2, 0).withType(Surrogate), S)
    check states[0].inputOf(SecretsLen) ==
      "000102030405060708090a0b0c0d0e0f1011" & "02" & "0000000000000000" & "08" &
      "00000000" & "00000000" & "00000000" & S.toHex()
    states.shakeGroup(1, surrogates)
    check:
      surrogates[0][0].toHex() & surrogates[0][1].toHex() &
        surrogates[0][2][0 ..< 4].toHex() ==
        "e08b2a124115c3dac0f85c65bcb5f6e116a1a534de8e965d068954075b54054de19fac735196abf0"
      surrogates[0][7].toHex() == "098a44bb6f08ed8e06bd9ccbe53e74403b65"

  test "The key derivation: P and SK.prf, a key per profile":
    let
      standardKey = specSecretKey(standard).expanded()
      automatedKey = specSecretKey(automated).expanded()
    check:
      standardKey.pkSeed.toHex() & standardKey.skPrf.toHex() ==
        "44912ee3d24337b15f6a4a72f5a7660a524989f1985296e949e2cd2783c6ead777b8769ece6e0eb048610f24ea5ec9563a55"
      # From evm/sphincs.py: shake256(TAG | 0^6 | 18 | A(0, 0, KEYS) | S, 50)
      automatedKey.pkSeed.toHex() & automatedKey.skPrf.toHex() ==
        "9c99d534eebe14f9440fb164ff8dd2d28bca80125228dfb38b87e731124ec96c6d939241b934a3bb9cb36ef4278083197547"
      standardKey.skSeed == S

  test "Tweakable hashes: a chain step, a one-time key, tree and FORS nodes, the FORS key":
    # Step 7 of chain 3
    var s = seeded(P, Key.adrs(Chain).withChain(3).withHash(7), Value)
    check:
      s.inputOf(FLen) ==
        "000102030405060708090a0b0c0d0e0f1011" & "01" & AdrsHex & "00" & "00000005" &
        "00000003" & "00000007" & Value.toHex()
      s.hashOne(FLen).toHex() == "f6481e231ce955fcef8bd1a82f90eb9f2174"

    # T_v over chain ends 0 .. 35, and T_k over roots 0 .. 15
    check:
      hashT(P, Key.adrs(WotsPk), constants(V)).toHex() ==
        "85950c2ca5fd340063e15254b9ed3198cc38"
      hashT(P, forsAdrs(Idx, ForsRoots), constants(ForsTrees)).toHex() ==
        "cbcb5de7d3c337a212c25a8e1d1f6e53c464"

    # Node 5 at height 3 of a hypertree tree
    s =
      hInput(P, treeAdrs(1, 0x123456).withTreeHeight(3).withTreeIndex(5), Value, Right)
    check:
      s.inputOf(HLen) ==
        "000102030405060708090a0b0c0d0e0f1011" & "01" & AdrsHex & "02" & "00000000" &
        "00000003" & "00000005" & Value.toHex() & Right.toHex()
      s.hashOne(HLen).toHex() == "7c3f144df7c87c0c60793ec79c4330f1b3d4"

    # Leaf 7 of FORS tree 3, then node 1 at height 2
    let forsBase = forsAdrs(Idx, ForsTree)
    s = seeded(P, forsNodeAdrs(forsBase, 3, 0, 7), Value)
    check:
      s.inputOf(FLen) ==
        "000102030405060708090a0b0c0d0e0f1011" & "00" & AdrsHex & "03" & "00000005" &
        "00000000" & "00000c07" & Value.toHex()
      s.hashOne(FLen).toHex() == "d9228a7f5ac2f1a058f6a32a7185db2c8bc2"
    s = hInput(P, forsNodeAdrs(forsBase, 3, 2, 1), Value, Right)
    check:
      s.inputOf(HLen) ==
        "000102030405060708090a0b0c0d0e0f1011" & "00" & AdrsHex & "03" & "00000005" &
        "00000002" & "00000301" & Value.toHex() & Right.toHex()
      s.hashOne(HLen).toHex() == "3cbd5037e6d92e7a2ba7bcf0a48a4eca7537"

  test "WOTS+C digits: the first 36 hexadecimal digits of the digest":
    let enc = encoder(P, Key, Value)
    check enc.withCounter(0x01020304).inputOf(EncLen) ==
      "000102030405060708090a0b0c0d0e0f1011" & "01" & AdrsHex & "07" & "00000005" &
      "00000000" & "00000000" & Value.toHex() & "01020304"

    let value = encode(enc, 0x01020304)
    check:
      value.toHex() == "18d72b7a6bcc7797deb9e424fb62aacba5d1" # its first 18 bytes
      value.digits() == [
        1, 8, 13, 7, 2, 11, 7, 10, 6, 11, 12, 12, 7, 7, 9, 7, 13, 14, 11, 9, 14, 4, 2,
        4, 15, 11, 6, 2, 10, 10, 12, 11, 10, 5, 13, 1,
      ]
      value.digitSum() == 307 # not T: this counter does not encode

  test "The digest, its fields, and the randomizer's base":
    check Frame.toHex() ==
      "0028" &
      "6c65616e535048494e43533a6e31383a68352e352e31383a6b313661313077313676333654333430"

    var input = digestInput(P, Value, SpecMessage).withRandomizer(Right)
    check input.inputOf(DigestLen) ==
      Right.toHex() & P.toHex() & Value.toHex() & Frame.toHex() & SpecMessage.toHex()

    let d = input.digestOf()
    check:
      d.toHex() == "3c51ab136583d65c044c3ab071c168cfc5f168bacfba91b1878a0e5aa673633d"
      d.digestLeaves() ==
        [241, 282, 708, 869, 527, 357, 769, 76, 234, 775, 112, 360, 831, 95, 90, 186]
      d.digestIndex() == 0x4fba91'u64 * 32 + 17
      randomizerBase(Prf, P, SpecMessage).toHex() ==
        "006e259043afba025668e7f573b83f6848e3" # the first 18 bytes

suite "leanSPHINCS layout, against plain definitions":
  test "An address: every field in its place":
    let adrs = initAdrs(2, 0x0102030405060708'u64).withType(Keys)
    check:
      adrs.withKeyPair(0x0a0b0c0d).withChain(0x0e0f1011).withHash(0x12131415).raw.toHex() ==
        "02" & "0102030405060708" & "09" & "0a0b0c0d" & "0e0f1011" & "12131415"
      # A tree node's words are the chain's
      adrs.withTreeHeight(0x0e0f1011).withTreeIndex(0x12131415).raw.toHex() ==
        "02" & "0102030405060708" & "09" & "00000000" & "0e0f1011" & "12131415"
      # A new type clears the three words
      adrs.withKeyPair(1).withChain(2).withHash(3).withType(Chain).raw.toHex() ==
        "02" & "0102030405060708" & "00" & "00000000" & "00000000" & "00000000"

  test "The signature layout: where each part starts":
    # R (18 bytes), 16 FORS openings of 11 values (3168),
    # then each layer: counter (4), 36 chain values (648), path (5, 5, 18 values)
    check:
      ForsStart == 18
      ForsEnd == 3186
      layerOffset(0) == 3186
      chainsOffset(0) == 3190
      pathOffset(0) == 3838
      layerOffset(1) == 3928
      layerOffset(2) == 4670
      pathOffset(2) == 5322
      layerOffset(3) == 5646
      LeanSphincsSignatureSize == 5646

  test "Digest fields and tree positions: 1000 random digests, all zeros, all ones":
    var
      digests = @[default(MessageDigest)]
      ones: MessageDigest
      rng = initRand(18)
    for b in ones.mitems:
      b = 0xFF
    digests.add ones
    for _ in 0 ..< 1000:
      var d: MessageDigest
      for b in d.mitems:
        b = byte(rng.rand(255))
      digests.add d

    for d in digests:
      let
        x = UInt256.fromBytesBE(d) # the digest as one big-endian number
        leaves = d.digestLeaves()
        idx = d.digestIndex()
      checkpoint "digest " & d.toHex()

      # FORS tree c's leaf: bits 10c ..< 10c + 10, from the top
      for c in 0 ..< ForsTrees:
        check leaves[c] == ((x shr (256 - 10 * (c + 1))) and 1023.u256).truncate(int)

      # The index: BE(d[20 .. 22]) mod 2^23, then d[23] mod 2^5
      let
        high = (x shr (256 - 184)).truncate(uint64) and 0xFFFFFF'u64
        low = (x shr (256 - 192)).truncate(uint64) and 0xFF'u64
      check:
        idx == (high mod (1'u64 shl 23)) * 32 + low mod 32
        idx < 1'u64 shl H

      # Each layer's tree and leaf: index bits 0 ..< 5, 5 ..< 10, 10 ..< 28
      let positions = [
        (tree: idx div 32, leaf: idx mod 32),
        (tree: idx div 1024, leaf: (idx div 32) mod 32),
        (tree: 0'u64, leaf: (idx div 1024) mod (1'u64 shl 18)), # one top tree
      ]
      for layer in 0 ..< Layers:
        let key = otsKey(layer, idx)
        check:
          key.layer == layer
          key.tree == positions[layer].tree
          uint64(key.leaf) == positions[layer].leaf

suite "leanSPHINCS keys and signatures":
  test "The specification's key: its top tree, surrogates and randomizer":
    var signingKey: LeanSphincsSigningKey
    signingKey.init(specSecretKey())
    check:
      signingKey.sk.pkSeed.toHex() == "44912ee3d24337b15f6a4a72f5a7660a5249"
      signingKey.root.toHex() == "8f47d487be44cb276ae40de787f98b48a2d3"
      signingKey.kept.root(10).toHex() == "a10a3b0e279796ea5eb9f4977d8c250abfe8"
      # The one-time public keys of top leaves 0 and 1023
      signingKey.kept[0].toHex() == "e000a8268afc25e89d2dfd971bfd840fa1b5"
      signingKey.kept[1023].toHex() == "8828d49ff38233509258f446181093684bee"
    check signingKey.surrogates[0 ..< 8] ==
      @[
        digest "b03aee7d7bc132c8d30ea75bae35091633f8",
        digest "2b89531db8ff40d6af607349f12a9c50fd6f",
        digest "0ec50823c5d1b0130446e06a3782236f4b73",
        digest "ad0beff6d59174d718b0369c00554dd3992f",
        digest "94fc507bb5f8b43d0371660a0867772faf45",
        digest "c5016e52d79a8274f2eff4c67c5ef13c616b",
        digest "5c933ac5274ba099b6cd76ba4303c100abac",
        digest "594599ea0daddd3a29dd2680c977823dc0b0",
      ]

    # The first chain start of top leaf 0
    var
      states: array[Width, State]
      chains: array[Width, ChainValues]
    states[0] = seeded(
      signingKey.sk.pkSeed,
      OtsKey(layer: 2, tree: 0, leaf: 0).adrs(WotsPrf),
      signingKey.sk.skSeed,
    )
    states.shakeGroup(1, chains)
    check chains[0][0].toHex() == "17b9a5ceeeac399574f3d02b7108b19d3eb2"

    # The randomizer: the first from R0 on that lands in the kept leaves, at R0 + 52
    let
      sk = signingKey.sk
      r0 = randomizerBase(sk.skPrf, sk.pkSeed, SpecMessage)
      found =
        findRandomizer(digestInput(sk.pkSeed, signingKey.root, SpecMessage), r0, 10)
    check:
      r0.toHex() == "7ae0291285c9a798a61f90bf65f48c9ad05b"
      found.isSome()
      found.get().r.toHex() == "7ae0291285c9a798a61f90bf65f48c9ad08f"
      found.get().r == r0.plus(52)
    signingKey.clear()

    # R counts big-endian, modulo 2^144
    check:
      digest("0000000000000000000000000000000000ff").plus(1) ==
        digest("000000000000000000000000000000000100")
      digest("ffffffffffffffffffffffffffffffffffff").plus(2) ==
        digest("000000000000000000000000000000000001")

  test "Known answers: key_gen":
    for c in cases("key_gen"):
      checkpoint c.name
      var pk: LeanSphincsPublicKey
      pk.keyGen(
        LeanSphincsSecretKey(seed: toArray(LeanSphincsSecretKeySize, c.input["seed"]))
      )
      check pk.raw.to0xHex() == c.output

  test "Known answers: sign":
    for c in cases("sign"):
      checkpoint c.name
      var sig: LeanSphincsSignature
      check sig.sign(
        LeanSphincsSecretKey(seed: toArray(LeanSphincsSecretKeySize, c.input["seed"])),
        toArray(LeanSphincsMessageSize, c.input["message"]),
      )
      check sig.raw.to0xHex() == c.output

  test "Signing writes every byte: over 0xFF, the known answers, serial and parallel":
    # The other tests sign over zeros: a byte left unwritten could hide there
    var tp = Taskpool.new(numThreads = 2)
    for c in cases("sign"):
      checkpoint c.name
      var
        signingKey: LeanSphincsSigningKey
        serial, parallel: LeanSphincsSignature
      signingKey.init(
        LeanSphincsSecretKey(seed: toArray(LeanSphincsSecretKeySize, c.input["seed"]))
      )
      for b in serial.raw.mitems:
        b = 0xFF
      parallel = serial

      let message = toArray(LeanSphincsMessageSize, c.input["message"])
      check:
        serial.sign(signingKey, message)
        tp.signParallel(parallel, signingKey, message)
        serial.raw.to0xHex() == c.output
        parallel.raw.to0xHex() == c.output
      signingKey.clear()
    tp.shutdown()

  test "Known answers: verify, on raw bytes and on the typed values":
    for c in cases("verify"):
      checkpoint c.name
      let
        pk = c.input["public_key"]
        message = c.input["message"]
        sig = c.input["signature"]
        valid = verifyRaw(pk, message, sig) # raw bytes: false for other lengths
        lengthsOk =
          (pk.len, message.len, sig.len) ==
          (LeanSphincsPublicKeySize, LeanSphincsMessageSize, LeanSphincsSignatureSize)
      check $valid == c.output

      if lengthsOk:
        check valid ==
          verify(
            LeanSphincsPublicKey(raw: toArray(LeanSphincsPublicKeySize, pk)),
            toArray(LeanSphincsMessageSize, message),
            LeanSphincsSignature(raw: toArray(LeanSphincsSignatureSize, sig)),
          )

  test "Raw bytes: slices of one buffer, and every wrong length refused":
    let sk = specSecretKey()
    var
      pk: LeanSphincsPublicKey
      sig: LeanSphincsSignature
    pk.keyGen(sk)
    check sig.sign(sk, SpecMessage)

    # pk | message | signature in one buffer, as a precompile's input
    let
      input = @(pk.raw) & @SpecMessage & @(sig.raw)
      msgAt = LeanSphincsPublicKeySize
      sigAt = msgAt + LeanSphincsMessageSize
    check verifyRaw(
      input.toOpenArray(0, msgAt - 1),
      input.toOpenArray(msgAt, sigAt - 1),
      input.toOpenArray(sigAt, input.len - 1),
    )

    # Each of the three one byte short, one byte long (a valid one, then 0), empty
    func wrongLengths(x: seq[byte]): array[3, seq[byte]] =
      [x[0 ..^ 2], x & 0'u8, newSeq[byte]()]

    let
      pkBytes = @(pk.raw)
      msgBytes = @SpecMessage
      sigBytes = @(sig.raw)
    check verifyRaw(pkBytes, msgBytes, sigBytes)
    for wrong in pkBytes.wrongLengths():
      checkpoint "public key of " & $wrong.len & " bytes"
      check not verifyRaw(wrong, msgBytes, sigBytes)
    for wrong in msgBytes.wrongLengths():
      checkpoint "message of " & $wrong.len & " bytes"
      check not verifyRaw(pkBytes, wrong, sigBytes)
    for wrong in sigBytes.wrongLengths():
      checkpoint "signature of " & $wrong.len & " bytes"
      check not verifyRaw(pkBytes, msgBytes, wrong)

  test "A signing key gives the public key and signatures of its secret key":
    let sk = specSecretKey()
    var
      signingKey: LeanSphincsSigningKey
      pk, fromSigningKey: LeanSphincsPublicKey
    signingKey.init(sk)
    pk.keyGen(sk)
    fromSigningKey.publicKey(signingKey)
    check fromSigningKey.raw == pk.raw

    for k in 0 ..< 2:
      var
        message = SpecMessage
        fromSecretKey, fromSigningKeySig: LeanSphincsSignature
      message[0] = message[0] xor byte(k)
      check:
        fromSecretKey.sign(sk, message)
        fromSigningKeySig.sign(signingKey, message)
        fromSigningKeySig.raw == fromSecretKey.raw
        verify(pk, message, fromSigningKeySig)
    signingKey.clear()

  test "A flipped bit in any value or counter, or in the message or key, is refused":
    let sk = specSecretKey()
    var
      pk: LeanSphincsPublicKey
      sig: LeanSphincsSignature
    pk.keyGen(sk)
    check:
      sig.sign(sk, SpecMessage)
      verify(pk, SpecMessage, sig)

    var
      otherMessage = SpecMessage
      otherSeed = pk
      otherRoot = pk
    otherMessage[^1] = otherMessage[^1] xor 1
    otherSeed.raw[0] = otherSeed.raw[0] xor 1
    otherRoot.raw[^1] = otherRoot.raw[^1] xor 1
    check:
      not verify(pk, otherMessage, sig)
      not verify(otherSeed, SpecMessage, sig)
      not verify(otherRoot, SpecMessage, sig)

    # The first byte of every value:
    # - R, the FORS secrets and paths
    # - each layer's 4 counter bytes, chain values and path, the surrogates last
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
      check not verify(pk, SpecMessage, flipped)

    # Random bits: 8 in each part (R, FORS, each layer), and the public key's
    var rng = initRand(36)
    let starts =
      [0, ForsStart, layerOffset(0), layerOffset(1), layerOffset(2), layerOffset(3)]
    for part in 0 ..< starts.len - 1:
      for _ in 0 ..< 8:
        let
          p = rng.rand(starts[part] ..< starts[part + 1])
          bit = rng.rand(7)
        var flipped = sig
        flipped.raw[p] = flipped.raw[p] xor byte(1 shl bit)
        checkpoint "byte " & $p & ", bit " & $bit & " flipped"
        check not verify(pk, SpecMessage, flipped)
    for i in countup(0, LeanSphincsPublicKeySize - 1, 7):
      var flipped = pk
      flipped.raw[i] = flipped.raw[i] xor 0x80
      checkpoint "public key byte " & $i & " flipped"
      check not verify(flipped, SpecMessage, sig)

  test "Random input is refused, and verify stays in its bounds":
    # verify runs with checks off: every index it uses must come from its masks.
    # Run under AddressSanitizer too: an out-of-bounds read may not crash.
    let sk = specSecretKey()
    var
      pk: LeanSphincsPublicKey
      sig: LeanSphincsSignature
      rng = initRand(0x6c65616e)
    pk.keyGen(sk)
    check sig.sign(sk, SpecMessage)

    # All random: it stops at the first layer's digit sum, mostly
    for _ in 0 ..< 300:
      var
        randomPk: LeanSphincsPublicKey
        message: Message
        randomSig: LeanSphincsSignature
      for b in randomPk.raw.mitems:
        b = byte(rng.rand(255))
      for b in message.mitems:
        b = byte(rng.rand(255))
      for b in randomSig.raw.mitems:
        b = byte(rng.rand(255))
      check not verify(randomPk, message, randomSig)

    # The valid signature with one part random: the parts before it pass,
    # so each check meets garbage. The chains and paths walk it to the end.
    var parts = @[("R", 0, ForsStart), ("FORS", ForsStart, ForsEnd)]
    for layer in 0 ..< Layers:
      let name = "layer " & $layer
      parts.add (name & " counter", layerOffset(layer), chainsOffset(layer))
      parts.add (name & " chains", chainsOffset(layer), pathOffset(layer))
      parts.add (name & " path", pathOffset(layer), layerOffset(layer + 1))
    for (name, first, last) in parts:
      checkpoint name & " random"
      for _ in 0 ..< 30:
        var changed = sig
        for p in first ..< last:
          changed.raw[p] = byte(rng.rand(255))
        check not verify(pk, SpecMessage, changed)

  test "A cleared or never prepared signing key signs nothing":
    var
      tp = Taskpool.new(numThreads = 2)
      signingKey: LeanSphincsSigningKey
      signature: LeanSphincsSignature
    check:
      not signature.sign(signingKey, SpecMessage)
      not tp.signParallel(signature, signingKey, SpecMessage)

    signingKey.init(specSecretKey())
    check signature.sign(signingKey, SpecMessage)
    signingKey.clear()
    check:
      signingKey.sk == ExpandedKey() # S, SK.prf and P are gone
      signingKey.kept.len == 0 # and the nodes, freed
      not signature.sign(signingKey, SpecMessage)
      not tp.signParallel(signature, signingKey, SpecMessage)
    tp.shutdown()

  test "Wiping zeroes every byte, at any address":
    var words: array[8, uint64] # 8-byte aligned
    let buffer = cast[ptr array[64, byte]](words.addr)
    for first in [0, 1, 8]: # 8 bytes at a time, one at a time, 8 at a time
      for b in buffer[].mitems:
        b = 0xFF
      cast[ptr array[37, byte]](buffer[first].addr)[].wipe()
      for i in 0 ..< buffer[].len:
        check buffer[i] == (if i in first ..< first + 37: 0'u8 else: 0xFF'u8)

suite "leanSPHINCS on a taskpool":
  test "The taskpool gives the serial keys and signatures":
    var tp = Taskpool.new(numThreads = 4)
    for k in 0 ..< 2:
      var sk = specSecretKey()
      sk.seed[0] = sk.seed[0] xor byte(k)
      var
        pk, pkParallel, pkSigningKey: LeanSphincsPublicKey
        signingKey: LeanSphincsSigningKey
      pk.keyGen(sk)
      tp.keyGenParallel(pkParallel, sk)
      tp.initParallel(signingKey, sk)
      pkSigningKey.publicKey(signingKey)
      check:
        pkParallel.raw == pk.raw
        pkSigningKey.raw == pk.raw

      for m in 0 ..< 3:
        var
          message = SpecMessage
          serial, parallel: LeanSphincsSignature
        message[1] = message[1] xor byte(m)
        check:
          serial.sign(signingKey, message)
          tp.signParallel(parallel, signingKey, message)
          parallel.raw == serial.raw
          verify(pk, message, parallel)
        if m == 0:
          var fromSecretKey: LeanSphincsSignature
          check:
            tp.signParallel(fromSecretKey, sk, message)
            fromSecretKey.raw == serial.raw
      signingKey.clear()
    tp.shutdown()

  test "A taskpool of one thread: the same keys and signatures, all run by its caller":
    # No worker: every task waits for `sync` to run it
    var
      tp = Taskpool.new(numThreads = 1)
      signingKey, fromParallel: LeanSphincsSigningKey
      pk, pkParallel: LeanSphincsPublicKey
      serial, withKey, fromSecretKey: LeanSphincsSignature
    let sk = specSecretKey()
    signingKey.init(sk)
    pk.publicKey(signingKey)
    tp.keyGenParallel(pkParallel, sk)
    tp.initParallel(fromParallel, sk)
    check:
      pkParallel.raw == pk.raw
      sameKey(fromParallel, signingKey)
      serial.sign(signingKey, SpecMessage)
      tp.signParallel(withKey, signingKey, SpecMessage)
      tp.signParallel(fromSecretKey, sk, SpecMessage)
      withKey.raw == serial.raw
      fromSecretKey.raw == serial.raw
    signingKey.clear()
    fromParallel.clear()
    tp.shutdown()

  test "Threads sign with one signing key at once: sign and signParallel":
    # The facade's promise: a prepared key is read-only while it signs
    const
      NumThreads = 4
      PerThread = 2
      Count = NumThreads * PerThread + 2 # the last two: signParallel, meanwhile
    var
      tp = Taskpool.new(numThreads = 2)
      signingKey: LeanSphincsSigningKey
      messages = newSeq[Message](Count)
      serial = newSeq[LeanSphincsSignature](Count)
      concurrent = newSeq[LeanSphincsSignature](Count)
      jobs: array[NumThreads, SignJob]
      threads: array[NumThreads, Thread[ptr SignJob]]
    signingKey.init(specSecretKey())
    for k in 0 ..< Count:
      messages[k] = SpecMessage
      messages[k][3] = byte(k)
      check serial[k].sign(signingKey, messages[k])

    for t in 0 ..< NumThreads:
      jobs[t] = SignJob(
        signingKey: signingKey.addr,
        messages: cast[ptr UncheckedArray[Message]](messages[0].addr),
        signatures: cast[ptr UncheckedArray[LeanSphincsSignature]](concurrent[0].addr),
        first: t * PerThread,
        count: PerThread,
      )
      createThread(threads[t], signJob, jobs[t].addr)
    for k in NumThreads * PerThread ..< Count:
      check tp.signParallel(concurrent[k], signingKey, messages[k])
    joinThreads(threads)

    for t in 0 ..< NumThreads:
      check jobs[t].signed
    for k in 0 ..< Count:
      checkpoint "message " & $k
      check concurrent[k].raw == serial[k].raw
    signingKey.clear()
    tp.shutdown()

  test "Preparing a prepared key: the same as a fresh one":
    # Another seed, by init then initParallel: nothing of the old key is left
    var
      tp = Taskpool.new(numThreads = 2)
      signingKey, fresh: LeanSphincsSigningKey
      sk = specSecretKey()
    signingKey.init(sk)
    sk.seed[0] = sk.seed[0] xor 1
    fresh.init(sk)
    signingKey.init(sk)
    check sameKey(signingKey, fresh)

    sk.seed[0] = sk.seed[0] xor 2
    fresh.init(sk)
    tp.initParallel(signingKey, sk)
    check sameKey(signingKey, fresh)
    signingKey.clear()
    fresh.clear()
    tp.shutdown()

  test "The automated profile: its known answer, its signatures, and the standard one":
    # Its key is ~145 million permutations: a few seconds on 4 threads
    let kat = known("automated", "nimbus_automated")
    var
      tp = Taskpool.new(numThreads = 4)
      signingKey, standardKey: LeanSphincsSigningKey
      pk, standardPk: LeanSphincsPublicKey
      signature: LeanSphincsSignature
    standardKey.init(specSecretKey())
    standardPk.publicKey(standardKey)

    # Prepared for the standard profile first: initParallel replaces all of it
    signingKey.init(specSecretKey())
    tp.initParallel(signingKey, specSecretKey(automated))
    pk.publicKey(signingKey)
    check:
      kat.input["seed"] == @(specSecretKey().seed)
      pk.raw.to0xHex() == kat.input["public_key"].to0xHex()
      signingKey.kept.len == 2 shl TopHeight
      signingKey.surrogates == default(typeof(signingKey.surrogates)) # it has none
      signature.sign(signingKey, toArray(LeanSphincsMessageSize, kat.input["message"]))
      signature.raw.to0xHex() == kat.output

    for m in 0 ..< 3:
      var
        message = SpecMessage
        serial, parallel: LeanSphincsSignature
      message[2] = message[2] xor byte(m)
      check:
        serial.sign(signingKey, message)
        tp.signParallel(parallel, signingKey, message)
        parallel.raw == serial.raw
        verify(pk, message, serial)
        not verify(standardPk, message, serial) # another profile, another key

      # The top path: all kept nodes, its first and its last byte changed
      for p in [pathOffset(Layers - 1), LeanSphincsSignatureSize - 1]:
        var changed = serial
        changed.raw[p] = changed.raw[p] xor 1
        checkpoint "top path byte " & $p & " changed"
        check not verify(pk, message, changed)

    # Back to the standard profile: the same as a fresh key, its signatures
    # refused by the automated key
    signingKey.init(specSecretKey())
    check:
      sameKey(signingKey, standardKey)
      signature.sign(signingKey, SpecMessage)
      verify(standardPk, SpecMessage, signature)
      not verify(pk, SpecMessage, signature)
    signingKey.clear()
    standardKey.clear()
    tp.shutdown()
