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
## - `keyGen(pk, sk)`: the 32-byte public key of a 32-byte secret key
## - `sign(sig, sk, msg)`: sign a 32-byte message; true unless signing failed
## - `verify(pk, msg, sig)`: true for a valid signature
## - many messages: `init` a `LeanSphincsSigningKey`, `sign` with it, `clear` it
## - on a `Taskpool`: `keyGenParallel`, `initParallel`, `signParallel`, same results
##
## The scheme:
## - SLH-DSA (FIPS 205) over Keccak-256, truncated to n = 16 bytes
## - WOTS+C one-time signatures: a counter replaces the checksum
## - a hypertree of 3 layers, of heights 8, 8 and 10 (bottom first)
## - FORS few-time signatures: 24 trees of height 10
##
## Sizes:
## - public key: 32 bytes
## - signature: 7740 bytes
## - verification: 515 Keccak-f[1600] permutations
##
## Signing is deterministic and stateless.
## A key signs at most 2^30 messages.
##
## Keys and signatures are byte-identical to leanVM's `crates/lean_sphincs`
## and to Constantine's `lean_sphincs`.
##
## The code, in `lean_sphincs/`, each file using the ones before it:
## - `primitives`: constants, types, Keccak on one block, the tweakable hashes
## - `helpers`: the signature layout, addresses, digest fields, tree indices
## - `sphincs`: WOTS+C, the Merkle trees, FORS, and this API on one thread
## - `parallel`: the API on a taskpool
##
## References:
## - leanVM: https://github.com/leanEthereum/leanVM
##   (`crates/lean_sphincs`, `doc/lean_sphincs/main.tex`, `formal/lean_sphincs`)
## - FIPS 205: https://nvlpubs.nist.gov/nistpubs/FIPS/NIST.FIPS.205.pdf

{.push raises: [], gcsafe.}

import ./lean_sphincs/[primitives, sphincs, parallel]

export
  LeanSphincsSecretKey, LeanSphincsPublicKey, LeanSphincsSignature,
  LeanSphincsSecretKeySize, LeanSphincsPublicKeySize, LeanSphincsMessageSize,
  LeanSphincsSignatureSize, sphincs, parallel

{.pop.}
