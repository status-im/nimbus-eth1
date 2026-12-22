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
  std/[cpuinfo, importutils, os, random, strutils, tables],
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
# From the specification, https://github.com/ethereum/lean-sphincs at 27c690a:
# - formal/Tests/Derivations.lean: every hash, on P = 00 01 .. 13, S = 80 81 .. 9f
# - formal/Tests/Spec.lean: the key of seed 80 81 .. 9f, the message a0 a1 .. c7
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
  ## Hash values i, of 20 bytes equal to i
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
      "000102030405060708090a0b0c0d0e0f10111213" & "01" & AdrsHex & "05" & "00000005" &
      "00000000" & "00000000" & S.toHex()
    states.shakeGroup(1, chains)
    check:
      chains[0][0].toHex() & chains[0][1].toHex() ==
        "d3f5fcb8c8a7fa209f3c78b2c8724168c3185c101eee0de36574138b599ea230f58125499fb20692"
      chains[0][3].toHex() == "8b1b326281f498b0b353dafdbaa297a38d6a3dbe"
      chains[0][39].toHex() == "01f19c5c6f51321adf293bb986ed434c0adad457"

    # Tree 3 of FORS instance Idx: the address of its first leaf
    var forsSecrets: array[Width, ForsSecrets]
    states[0] = seeded(P, forsNodeAdrs(forsAdrs(Idx, ForsPrf), 3, 0, 0), S)
    check states[0].inputOf(SecretsLen) ==
      "000102030405060708090a0b0c0d0e0f10111213" & "00" & AdrsHex & "06" & "00000005" &
      "00000000" & "00000c00" & S.toHex()
    states.shakeGroup(1, forsSecrets)
    check:
      forsSecrets[0][0].toHex() & forsSecrets[0][1].toHex() ==
        "7e15d865173028f23d8c546160c41aaf54d80e3c2778298cdc242bdeed4eee7b0140eabb9edba09b"
      forsSecrets[0][1023].toHex() == "bd35b81600e453917e6f72ee7b7310a5fc99becd"

    var surrogates: array[Width, array[10, Digest]]
    states[0] = seeded(P, initAdrs(2, 0).withType(Surrogate), S)
    check states[0].inputOf(SecretsLen) ==
      "000102030405060708090a0b0c0d0e0f10111213" & "02" & "0000000000000000" & "08" &
      "00000000" & "00000000" & "00000000" & S.toHex()
    states.shakeGroup(1, surrogates)
    check:
      surrogates[0][0].toHex() & surrogates[0][1].toHex() ==
        "d5a90f605e7c3705dc273a499ec49a3600d0520ac1aa70cfad1c5194ffe779ac3ef48259a69b8200"
      surrogates[0][9].toHex() == "1bb4ef610c4d01110824f636e041500c34b0ffc9"

  test "The key derivation: P and SK.prf, a key per profile":
    let
      standardKey = specSecretKey(standard).expanded()
      automatedKey = specSecretKey(automated).expanded()
    check:
      standardKey.pkSeed.toHex() & standardKey.skPrf.toHex() ==
        "4b63438300850703518aa350eae47e8f786ec3f688f06ece5d103c156af8b2c5ad6c676de958f253ac020d1a4927b9d1ee5a51d8"
      # From Python's hashlib: shake256(TAG | 0^8 | 20 | A(0, 0, KEYS) | S, 52)
      automatedKey.pkSeed.toHex() & automatedKey.skPrf.toHex() ==
        "b20d6e71ba51b0689e34ba5f912d0d3400bc0fb62ccf98178acecd4dcd7f2e3a941f131c7e4d72fa4ddb768974e25f3b8c009662"
      standardKey.skSeed == S

  test "Tweakable hashes: a chain step, a one-time key, tree and FORS nodes, the FORS key":
    # Step 7 of chain 3
    var s = seeded(P, Key.adrs(Chain).withChain(3).withHash(7), Value)
    check:
      s.inputOf(FLen) ==
        "000102030405060708090a0b0c0d0e0f10111213" & "01" & AdrsHex & "00" & "00000005" &
        "00000003" & "00000007" & Value.toHex()
      s.hashOne(FLen).toHex() == "de3af0239c3f5258107102a35fb2ab5042e4213d"

    # T_v over chain ends 0 .. 39, and T_k over roots 0 .. 16
    check:
      hashT(P, Key.adrs(WotsPk), constants(V)).toHex() ==
        "85cbe803c27e3ffdb8b6fc3e51bbf20ac93031cc"
      hashT(P, forsAdrs(Idx, ForsRoots), constants(ForsTrees)).toHex() ==
        "605510f37474a346a7c5cb728a3542baa5cd8873"

    # Node 5 at height 3 of a hypertree tree
    s =
      hInput(P, treeAdrs(1, 0x123456).withTreeHeight(3).withTreeIndex(5), Value, Right)
    check:
      s.inputOf(HLen) ==
        "000102030405060708090a0b0c0d0e0f10111213" & "01" & AdrsHex & "02" & "00000000" &
        "00000003" & "00000005" & Value.toHex() & Right.toHex()
      s.hashOne(HLen).toHex() == "967449cd71ec500c6e61b6031bb9e9c0b7641d49"

    # Leaf 7 of FORS tree 3, then node 1 at height 2
    let forsBase = forsAdrs(Idx, ForsTree)
    s = seeded(P, forsNodeAdrs(forsBase, 3, 0, 7), Value)
    check:
      s.inputOf(FLen) ==
        "000102030405060708090a0b0c0d0e0f10111213" & "00" & AdrsHex & "03" & "00000005" &
        "00000000" & "00000c07" & Value.toHex()
      s.hashOne(FLen).toHex() == "711a4195a41748f6ea55077770c48a2faed4ea0c"
    s = hInput(P, forsNodeAdrs(forsBase, 3, 2, 1), Value, Right)
    check:
      s.inputOf(HLen) ==
        "000102030405060708090a0b0c0d0e0f10111213" & "00" & AdrsHex & "03" & "00000005" &
        "00000002" & "00000301" & Value.toHex() & Right.toHex()
      s.hashOne(HLen).toHex() == "d5ebefc044db67613202edc49f1e6d22466e60de"

  test "WOTS+C digits: the first 40 hexadecimal digits of the digest":
    let enc = encoder(P, Key, Value)
    check enc.withCounter(0x01020304).inputOf(EncLen) ==
      "000102030405060708090a0b0c0d0e0f10111213" & "01" & AdrsHex & "07" & "00000005" &
      "00000000" & "00000000" & Value.toHex() & "01020304"

    let value = encode(enc, 0x01020304)
    check:
      value.toHex() == "fa797b35a6651d047c366649ecbb9bc1bf06eb2d" # its first 20 bytes
      value.digits() == [
        15, 10, 7, 9, 7, 11, 3, 5, 10, 6, 6, 5, 1, 13, 0, 4, 7, 12, 3, 6, 6, 6, 4, 9,
        14, 12, 11, 11, 9, 11, 12, 1, 11, 15, 0, 6, 14, 11, 2, 13,
      ]
      value.digitSum() == 318 # not T: this counter does not encode

  test "The digest, its fields, and the randomizer's base":
    check Frame.toHex() == "0012" & "6c65616e535048494e43533a3136302d7631"

    var input = digestInput(P, Value, SpecMessage).withRandomizer(Right)
    check input.inputOf(DigestLen) ==
      Right.toHex() & P.toHex() & Value.toHex() & Frame.toHex() & SpecMessage.toHex()

    let d = input.digestOf()
    check:
      d.toHex() == "904acdeaf1d1f90929ffac9683c71399ab9d4f18dd9c19cad18669fb527bee2d"
      d.digestLeaves() == [
        577, 172, 890, 753, 839, 912, 586, 511, 690, 360, 241, 787, 614, 697, 851, 792,
        886,
      ]
      d.digestIndex() == 0x1cad186'u64 * 32 + 9
      randomizerBase(Prf, P, SpecMessage).toHex() ==
        "afbddefcf2ad06f8abd15fc870fd60f5ba8d09c4" # the first 20 bytes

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
    # R (20 bytes), 17 FORS openings of 11 values (3740),
    # then each layer: counter (4), 40 chain values (800), path (5, 5, 20 values)
    check:
      ForsStart == 20
      ForsEnd == 3760
      layerOffset(0) == 3760
      chainsOffset(0) == 3764
      pathOffset(0) == 4564
      layerOffset(1) == 4664
      layerOffset(2) == 5568
      pathOffset(2) == 6372
      layerOffset(3) == 6772
      LeanSphincsSignatureSize == 6772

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

      # The index: BE(d[22 .. 25]) mod 2^25, then d[26] mod 2^5.
      # The last 6 bits of d[21] are unused.
      let
        high = (x shr (256 - 208)).truncate(uint64) and 0xFFFFFFFF'u64
        low = (x shr (256 - 216)).truncate(uint64) and 0xFF'u64
      check:
        idx == (high mod (1'u64 shl 25)) * 32 + low mod 32
        idx < 1'u64 shl H

      # Each layer's tree and leaf: index bits 0 ..< 5, 5 ..< 10, 10 ..< 30
      let positions = [
        (tree: idx div 32, leaf: idx mod 32),
        (tree: idx div 1024, leaf: (idx div 32) mod 32),
        (tree: 0'u64, leaf: (idx div 1024) mod (1'u64 shl 20)), # one top tree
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
      signingKey.sk.pkSeed.toHex() == "4b63438300850703518aa350eae47e8f786ec3f6"
      signingKey.root.toHex() == "759fa3bee2fadfab29a18c6a067d5ec9a48c4e48"
      signingKey.kept.root(10).toHex() == "aea3fe3d3aececff65f87a86da1a609501d5e5f7"
      # The one-time public keys of top leaves 0 and 1023
      signingKey.kept[0].toHex() == "d3f9c678163b8cb3e67c18d34dc2675ab061167b"
      signingKey.kept[1023].toHex() == "718687abdfddc26207c8aa2024251dcead1c3e8d"
    check signingKey.surrogates[0 ..< 10] ==
      @[
        digest "35801e2c887e3facd276911c51500793bc9d72be",
        digest "5873cb7bdadbe2c9b29c7828c8e6efc90c0ed071",
        digest "f229af6c892cf1f42514b3c1df93465013598b45",
        digest "fea941df7366cd1905e38be6dd88ef52260905eb",
        digest "e51c75a309ef0a9b97fff7f7a1081bb75a72f130",
        digest "62fd59a29cfd806e0b71b85c897b70f156874d29",
        digest "7f082f7fa58f1f329c916b679c867d1c5375cde0",
        digest "cdf6fcc1b17cd02279dd4ce85a7711a1b09a9ff1",
        digest "925bb78bc9b539804c617aceef136456152f7647",
        digest "efee214ca03d88594f2f9ca3c54a411f958fada7",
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
    check chains[0][0].toHex() == "642408f4f01a12555fa5dfed98b6d5eed4a2dbc1"

    # The randomizer: the first from R0 on that lands in the kept leaves, at R0 + 876
    let
      sk = signingKey.sk
      r0 = randomizerBase(sk.skPrf, sk.pkSeed, SpecMessage)
      found =
        findRandomizer(digestInput(sk.pkSeed, signingKey.root, SpecMessage), r0, 10)
    check:
      r0.toHex() == "c469a3c866d8b9174ff3d1bebc9a4e63aaff435d"
      found.isSome()
      found.get().r.toHex() == "c469a3c866d8b9174ff3d1bebc9a4e63aaff46c9"
      found.get().r == r0.plus(876)
    signingKey.clear()

    # R counts big-endian, modulo 2^160
    check:
      digest("00000000000000000000000000000000000000ff").plus(1) ==
        digest("0000000000000000000000000000000000000100")
      digest("ffffffffffffffffffffffffffffffffffffffff").plus(2) ==
        digest("0000000000000000000000000000000000000001")

  test "The last group of FORS trees is one tree: nothing is written past it":
    # 17 trees in groups of up to 4. Checks are off: a whole group there would
    # overwrite what follows the caller's buffer.
    const Last = ForsTrees - 1
    let sk = specSecretKey().expanded()
    var group, last: array[Width, ForsSecrets]
    for tree in last.mitems:
      for secret in tree.mitems:
        for b in secret.mitems:
          b = 0xFF
    let untouched = last[1]

    group.forsSecrets(sk, Idx, Last - Width + 1) # a whole group, the same tree last
    last.toOpenArray(0, 0).forsSecrets(sk, Idx, Last)
    let
      sameSecrets = last[0] == group[Width - 1]
      restUntouched =
        last[1] == untouched and last[2] == untouched and last[3] == untouched
    check:
      ForsTrees mod Width == 1
      sameSecrets
      restUntouched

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
    # Its key is ~644 million permutations, ~45 s of one M4 core: on every core
    let kat = known("automated", "nimbus_automated")
    var
      tp = Taskpool.new(numThreads = max(4, countProcessors()))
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
