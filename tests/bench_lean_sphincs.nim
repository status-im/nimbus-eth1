# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## leanSPHINCS benchmark: one seed under each profile, 64 messages, verify x2000.
## 1. Standard profile, one thread: key generation, signing with a signing key,
##    verify
## 2. The same on the taskpool. Verify has no parallel version.
## 3. Automated profile, one thread: the same. Its key alone takes ~10 s.
## 4. Automated profile, on the taskpool
## 5. Other ways to sign: a signing key's build, signing from the secret key
## Then the Keccak-256 of the 64 standard signatures, to compare runs.
## Each row: the mean time of one operation.
##
## Run: ./env.sh nim c -r -d:release tests/bench_lean_sphincs.nim

import
  std/[cpuinfo, monotimes, strutils, times],
  stew/byteutils,
  taskpools,
  eth/keccak/keccak_xkcp,
  ../execution_chain/crypto/lean_sphincs

from std/unicode import runeLen

const
  NumMessages = 64
    # Signing time varies with the message, through the randomizer's and
    # the counters' searches: every row signs the same messages.
  X86Simd = defined(amd64) and (defined(gcc) or defined(clang))
  Avx512 = keccakAvx512 and X86Simd
  Avx2 = keccakAvx2 and X86Simd

when Avx512:
  import
    eth/keccak/keccak_x86_avx512

when Avx2:
  import
    eth/keccak/keccak_x86_avx2

proc keccakBackend(): string =
  ## How `keccakFx4` permutes its four states, on this machine
  when Avx512:
    if hasAvx512():
      return "four at once, with AVX-512"
  when Avx2:
    if hasAvx2():
      return "four at once, with AVX2"
  if hasSha3(): "two at once, with ARM64's SHA3 instructions" else: "one at a time"

type Unit = enum
  ## How a row shows its time
  micros = "µs"
  millis = "ms"
  secs = "s"

func inUnit(ns: float, unit: Unit): float =
  case unit
  of micros: ns / 1e3
  of millis: ns / 1e6
  of secs: ns / 1e9

template bench(op: string, iters: int, unit: Unit, body: untyped) =
  ## The mean time of `iters` runs of `body`, which sees the run's number as `i`
  block:
    let start = getMonoTime()
    for i {.inject.} in 0 ..< iters:
      body
    let
      ns = float(inNanoseconds(getMonoTime() - start)) / float(iters)
      shown = formatFloat(ns.inUnit(unit), ffDecimal, 3) & " " & $unit
    # `runeLen`: "µ" is two bytes but one column
    echo alignLeft(op, 56), " ".repeat(14 - shown.runeLen), shown

proc section(title: string) =
  echo "-".repeat(70)
  echo title

proc main() {.raises: [CatchableError].} =
  var sk: LeanSphincsSecretKey
  for i in 0 ..< sk.seed.len:
    sk.seed[i] = byte((37 * i + 11) and 0xFF)
  var messages = newSeq[array[LeanSphincsMessageSize, byte]](NumMessages)
  for k in 0 ..< NumMessages:
    for i in 0 ..< LeanSphincsMessageSize:
      messages[k][i] = byte((7 * i + 3 + k) and 0xFF)

  let
    numThreads = countProcessors()
    threads = $numThreads & " threads"
  var tp = Taskpool.new(numThreads = numThreads)

  echo "Keccak, groups of four states: ", keccakBackend()

  # Warm-up: lets the CPU reach its top frequency before the first measurement
  var pk: LeanSphincsPublicKey
  for _ in 0 ..< 10:
    pk.keyGen(sk)

  # 1. Standard profile, one thread

  section("Standard profile, one thread")
  bench("key generation", 10, millis):
    pk.keyGen(sk)

  var
    signingKey: LeanSphincsSigningKey
    sigs = newSeq[LeanSphincsSignature](NumMessages)
    signed = true
    verified = true
  signingKey.init(sk) # timed in "Other ways to sign"
  bench("sign with a signing key", NumMessages, millis):
    signed = signed and sigs[i].sign(signingKey, messages[i])
  doAssert signed

  bench("verify", 2000, micros):
    let m = i mod NumMessages
    verified = verified and verify(pk, messages[m], sigs[m])
  doAssert verified

  # 2. Standard profile, on the taskpool

  section("Standard profile, " & threads)
  var pkParallel: LeanSphincsPublicKey
  bench("keyGenParallel", 10, millis):
    tp.keyGenParallel(pkParallel, sk)
  doAssert pkParallel == pk

  var parallelSigs = newSeq[LeanSphincsSignature](NumMessages)
  bench("signParallel with a signing key", NumMessages, millis):
    signed = signed and tp.signParallel(parallelSigs[i], signingKey, messages[i])
  doAssert signed and parallelSigs == sigs
  signingKey.clear()

  # 3. Automated profile, one thread: its key is ~145 million permutations

  var
    automated = sk
    automatedPk, automatedPkParallel: LeanSphincsPublicKey
    automatedSigs = newSeq[LeanSphincsSignature](NumMessages)
  automated.profile = LeanSphincsProfile.automated

  section("Automated profile, one thread")
  bench("key generation", 1, secs):
    automatedPk.keyGen(automated)

  tp.initParallel(signingKey, automated) # untimed: as costly as keyGenParallel
  bench("sign with a signing key", NumMessages, millis):
    signed = signed and automatedSigs[i].sign(signingKey, messages[i])
  doAssert signed

  bench("verify", 2000, micros):
    let m = i mod NumMessages
    verified = verified and verify(automatedPk, messages[m], automatedSigs[m])
  doAssert verified

  # 4. Automated profile, on the taskpool

  section("Automated profile, " & threads)
  bench("keyGenParallel", 1, millis):
    tp.keyGenParallel(automatedPkParallel, automated)
  doAssert automatedPkParallel == automatedPk

  bench("signParallel with a signing key", NumMessages, millis):
    signed = signed and tp.signParallel(parallelSigs[i], signingKey, messages[i])
  doAssert signed and parallelSigs == automatedSigs
  signingKey.clear()

  # 5. Other ways to sign, standard profile

  section("Other ways to sign, standard profile")
  bench("init: build a signing key, one thread", 10, millis):
    signingKey.init(sk)
  signingKey.clear()

  var fromSecretKey = newSeq[LeanSphincsSignature](NumMessages)
  bench("sign from the secret key, one thread", NumMessages, millis):
    signed = signed and fromSecretKey[i].sign(sk, messages[i])
  doAssert signed and fromSecretKey == sigs

  bench("signParallel from the secret key, " & threads, NumMessages, millis):
    signed = signed and tp.signParallel(parallelSigs[i], sk, messages[i])
  doAssert signed and parallelSigs == sigs
  tp.shutdown()
  echo "-".repeat(70)

  var all: seq[byte]
  for sig in sigs:
    all.add sig.raw
  var digest: array[32, byte]
  keccak256Xkcp(all, digest)
  echo "Keccak-256 of the ", NumMessages, " standard signatures: ", digest.toHex()

main()
