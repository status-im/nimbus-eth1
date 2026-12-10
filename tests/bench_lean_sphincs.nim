# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## leanSPHINCS benchmark:
## - the standard profile: one key, 64 messages, verify x2000
## - the automated profile: its key on the taskpool, then the same messages
## - the Keccak-256 of the 64 standard signatures, to compare runs
## Each row: the mean time of one operation.
##
## Run: ./env.sh nim c -r -d:release tests/bench_lean_sphincs.nim

import
  std/[cpuinfo, monotimes, strutils, times],
  stew/byteutils,
  taskpools,
  eth/keccak/keccak_xkcp,
  ../execution_chain/crypto/lean_sphincs

const
  NumMessages = 64
    # Signing time varies with the message, through the randomizer's and
    # the counters' searches: every row signs the same messages.
  Avx2 = keccakAvx2 and defined(amd64) and (defined(gcc) or defined(clang))

when Avx2:
  import eth/keccak/keccak_x86_avx2

proc keccakBackend(): string =
  ## How `keccakFx4` permutes its four states, on this machine
  when Avx2:
    if hasAvx2():
      return "four at once, with AVX2"
  if hasSha3(): "two at once, with ARM64's SHA3 instructions" else: "one at a time"

template bench(op: string, iters: int, body: untyped) =
  ## The mean time of `iters` runs of `body`, which sees the run's number as `i`
  block:
    let start = getMonoTime()
    for i {.inject.} in 0 ..< iters:
      body
    let ms = float(inNanoseconds(getMonoTime() - start) div iters) / 1e6
    echo alignLeft(op, 56), align(formatFloat(ms, ffDecimal, 3) & " ms", 14)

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
    threads = ", " & $numThreads & " threads"
  var tp = Taskpool.new(numThreads = numThreads)

  echo "Keccak, groups of four states: ", keccakBackend()
  echo "-".repeat(70)

  # Standard profile

  # Warm-up: lets the CPU reach its top frequency before the first measurement
  var pk: LeanSphincsPublicKey
  for _ in 0 ..< 10:
    pk.keyGen(sk)

  bench("key generation", 10):
    pk.keyGen(sk)

  var
    sigs = newSeq[LeanSphincsSignature](NumMessages)
    signed = true
  bench("sign from the secret key", NumMessages):
    signed = signed and sigs[i].sign(sk, messages[i])
  doAssert signed

  var verified = true
  bench("verify", 2000):
    let m = i mod NumMessages
    verified = verified and verify(pk, messages[m], sigs[m])
  doAssert verified
  echo "-".repeat(70)

  var signingKey: LeanSphincsSigningKey
  bench("signing key (top tree)", 10):
    signingKey.init(sk)
  var withSigningKey = newSeq[LeanSphincsSignature](NumMessages)
  bench("sign with a signing key", NumMessages):
    signed = signed and withSigningKey[i].sign(signingKey, messages[i])
  doAssert signed and withSigningKey == sigs
  echo "-".repeat(70)

  var pkParallel: LeanSphincsPublicKey
  bench("keyGenParallel" & threads, 10):
    tp.keyGenParallel(pkParallel, sk)
  doAssert pkParallel == pk

  var parallelSigs = newSeq[LeanSphincsSignature](NumMessages)
  bench("signParallel from the secret key" & threads, NumMessages):
    signed = signed and tp.signParallel(parallelSigs[i], sk, messages[i])
  doAssert signed and parallelSigs == sigs

  bench("signParallel with a signing key" & threads, NumMessages):
    signed = signed and tp.signParallel(parallelSigs[i], signingKey, messages[i])
  doAssert signed and parallelSigs == sigs
  signingKey.clear()
  echo "-".repeat(70)

  # Automated profile: its key is ~145 million permutations, on the taskpool only

  var automated = sk
  automated.profile = LeanSphincsProfile.automated
  bench("automated: initParallel" & threads, 1):
    tp.initParallel(signingKey, automated)

  var automatedSigs = newSeq[LeanSphincsSignature](NumMessages)
  bench("automated: sign with a signing key", NumMessages):
    signed = signed and automatedSigs[i].sign(signingKey, messages[i])
  doAssert signed

  bench("automated: signParallel with a signing key" & threads, NumMessages):
    signed = signed and tp.signParallel(parallelSigs[i], signingKey, messages[i])
  doAssert signed and parallelSigs == automatedSigs
  tp.shutdown()
  signingKey.clear()
  echo "-".repeat(70)

  var all: seq[byte]
  for sig in sigs:
    all.add sig.raw
  var digest: array[32, byte]
  keccak256Xkcp(all, digest)
  echo "Keccak-256 of the ", NumMessages, " standard signatures: ", digest.toHex()

main()
