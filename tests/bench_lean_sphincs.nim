# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## leanSPHINCS benchmark, the same as Constantine's `bench_lean_sphincs`:
## - the same key, and 16 messages signed round-robin
## - verify x2000
## - its Keccak-256 of the 16 signatures is the one Constantine and leanVM print
##
## Run: ./env.sh nim c -r -d:release tests/bench_lean_sphincs.nim

import
  std/[cpuinfo, monotimes, strutils, times],
  stew/byteutils,
  taskpools,
  eth/keccak/keccak_xkcp,
  ../execution_chain/crypto/lean_sphincs

const
  NumMessages = 16
    # Signing time varies with the message, through the WOTS+C counter search:
    # every run signs the same messages.
  Sha3 = keccakSha3 and defined(arm64) and defined(macosx)
  Avx2 = keccakAvx2 and defined(amd64) and (defined(gcc) or defined(clang))

when Avx2:
  import eth/keccak/keccak_x86_avx2

proc keccakBackend(): string =
  ## How `keccakFx4` permutes its four states, on this machine
  when Sha3:
    "two at once, with ARM64's SHA3 instructions"
  elif Avx2:
    if hasAvx2(): "four at once, with AVX2" else: "one at a time: this CPU has no AVX2"
  else:
    "one at a time"

template bench(op: string, iters: int, body: untyped) =
  block:
    let start = getMonoTime()
    for _ in 0 ..< iters:
      body
    let us = float(inNanoseconds(getMonoTime() - start) div iters) / 1e3
    echo alignLeft(op, 50), align(formatFloat(us, ffDecimal, 1) & " µs", 13)

proc main() {.raises: [CatchableError].} =
  var sk: LeanSphincsSecretKey
  for i in 0 ..< sk.seed.len:
    sk.seed[i] = byte((37 * i + 11) and 0xFF)
  var messages = newSeq[array[LeanSphincsMessageSize, byte]](NumMessages)
  for k in 0 ..< NumMessages:
    for i in 0 ..< LeanSphincsMessageSize:
      messages[k][i] = byte((7 * i + 3 + k) and 0xFF)

  echo "Keccak, groups of four states: ", keccakBackend()
  echo "-".repeat(64)

  # Warm-up: lets the CPU reach its top frequency before the first measurement
  var pk: LeanSphincsPublicKey
  for _ in 0 ..< 20:
    pk.keyGen(sk)

  bench("key generation", 10):
    pk.keyGen(sk)

  var
    sigs = newSeq[LeanSphincsSignature](NumMessages)
    k = 0
    signed = true
  bench("sign (" & $NumMessages & " messages)", NumMessages):
    signed = signed and sigs[k].sign(sk, messages[k])
    k += 1
  doAssert signed

  var verified = true
  k = 0
  bench("verify", 2000):
    let m = k mod NumMessages
    verified = verified and verify(pk, messages[m], sigs[m])
    k += 1
  doAssert verified
  echo "-".repeat(64)

  let signingKey = new LeanSphincsSigningKey # 32 KiB, on the heap
  bench("signing key (top tree)", 10):
    signingKey[].init(sk)
  var withSigningKey = newSeq[LeanSphincsSignature](NumMessages)
  k = 0
  bench("sign with a signing key", NumMessages):
    signed = signed and withSigningKey[k].sign(signingKey[], messages[k])
    k += 1
  doAssert signed and withSigningKey == sigs
  echo "-".repeat(64)

  let
    numThreads = countProcessors()
    threads = ", " & $numThreads & " threads"
  var
    tp = Taskpool.new(numThreads = numThreads)
    pkParallel: LeanSphincsPublicKey
  bench("keyGenParallel" & threads, 10):
    tp.keyGenParallel(pkParallel, sk)
  doAssert pkParallel == pk

  var parallelSigs = newSeq[LeanSphincsSignature](NumMessages)
  k = 0
  bench("signParallel" & threads, NumMessages):
    signed = signed and tp.signParallel(parallelSigs[k], sk, messages[k])
    k += 1
  doAssert signed and parallelSigs == sigs

  k = 0
  bench("signParallel with a signing key" & threads, NumMessages):
    signed = signed and tp.signParallel(parallelSigs[k], signingKey[], messages[k])
    k += 1
  doAssert signed and parallelSigs == sigs
  tp.shutdown()
  signingKey[].clear()
  echo "-".repeat(64)

  var all: seq[byte]
  for sig in sigs:
    all.add sig.raw
  var digest: array[32, byte]
  keccak256Xkcp(all, digest)
  echo "Keccak-256 of the ", NumMessages, " signatures: ", digest.toHex()

main()
