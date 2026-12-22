# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## leanSPHINCS: the stateless hash-based signature of lean Ethereum.
##
## Interface:
## - `keyGen(pk, sk)`: the 40-byte public key of a secret key
## - `sign(sig, sk, msg)`: sign a 40-byte message; true unless signing failed
## - `verify(pk, msg, sig)`: true for a valid signature, of either profile.
##   Also on raw bytes, three `openArray[byte]`: false if a length is wrong.
## - many messages: `init` a `LeanSphincsSigningKey`, `sign` with it, `clear` it
## - on a `Taskpool`: `keyGenParallel`, `initParallel`, `signParallel`, same results
##
## Two kinds of keys, picked by the secret key's `profile`:
## - `standard`, the default: for users who sign now and then.
##   Up to 130 687 signing requests. Quick to create (~45 ms on an M4), 40 KiB.
## - `automated`: for services that sign all the time.
##   Up to 33 981 680 signing requests. Slow to create (~45 s of one M4 core:
##   use a taskpool), 40 MiB.
## - Every signing request counts, repeated ones included. No limit is enforced.
## - The difference: how much of the top tree the key builds.
##   Standard builds 1 024 of its 1 048 576 leaves, placeholders above them;
##   automated builds them all.
## - Both: 159-bit security, the same signatures, the same `verify`.
## - The same seed gives a different public key under each profile.
##
## E.g. `LeanSphincsSecretKey(seed: seed, profile: automated)`.
##
## The scheme:
## - SLH-DSA (FIPS 205) over Keccak-256, truncated to n = 20 bytes;
##   secrets from SHAKE256
## - WOTS+C one-time signatures: 40 digits of 4 bits, of sum 375, with a counter
## - a hypertree of 3 layers, of heights 5, 5 and 20 (bottom first);
##   the top tree pruned to the profile's kept part
## - FORS few-time signatures: 17 trees of height 10
##
## Sizes:
## - public key: 40 bytes
## - signature: 6772 bytes
## - verification: 920 Keccak-f[1600] permutations
##
## Signing is deterministic and stateless.
##
## Timing:
## - `verify`: variable-time. Everything it computes is public.
## - Signing: S and SK.prf only ever go through Keccak. Its branches and memory
##   indices come from values the signature makes public, except one:
##   the number of randomizer tries, i, which its time reveals, roughly.
## - R = R0 + i is in the signature, so that reveals R0, roughly.
##   Harmless: R0 is a keyed hash of the message: unpredictable without SK.prf,
##   and telling nothing of it.
## - Standard profile: ~1 024 tries on average. Automated: always one.
##
## Threads:
## - A prepared `LeanSphincsSigningKey` is read-only while it signs:
##   any number of threads may sign with it at once, with `sign` or `signParallel`.
## - `init`, `initParallel` and `clear` change it: call them only while nothing
##   signs with it. `clear` frees its nodes: a signature still in progress would
##   read freed memory.
##
## The code, in `lean_sphincs/`, each file using the ones before it:
## - `primitives`: constants, types, Keccak on one block, the tweakable hashes
## - `helpers`: the signature layout, addresses, digest fields, digits, tree indices
## - `sphincs`: WOTS+C, the Merkle trees, FORS, and this API on one thread
## - `parallel`: the API on a taskpool
##
## References:
## - the specification: https://github.com/ethereum/lean-sphincs
##   (`formal/Scheme/Spec.lean`, normative; `evm/sphincs.py`, a reference signer)
## - FIPS 205: https://nvlpubs.nist.gov/nistpubs/FIPS/NIST.FIPS.205.pdf

{.push raises: [], gcsafe.}

import
  ./lean_sphincs/[primitives, sphincs, parallel]

export
  LeanSphincsProfile, LeanSphincsSecretKey, LeanSphincsPublicKey, LeanSphincsSignature,
  LeanSphincsSecretKeySize, LeanSphincsPublicKeySize, LeanSphincsMessageSize,
  LeanSphincsSignatureSize, sphincs, parallel

{.pop.}
