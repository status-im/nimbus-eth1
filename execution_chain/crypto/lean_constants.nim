# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

## The constants of leanSPHINCS, lean Ethereum's hash-based signature:
## - its parameters, with FIPS 205's names (n, w, v, d, h, k, a, m)
## - its address types and its domain tag
## - the fixed parts of the signature layout
## - the sizes of keys, messages and signatures
##
## Source: leanVM's `doc/lean_sphincs/main.tex`,
## https://github.com/leanEthereum/leanVM

{.push raises: [], gcsafe.}

const
  N* = 16 # n: bytes of every hash value, PK.seed and tree node
  AdrsLen* = 32 # bytes of an address (FIPS 205 §4.2)

  # WOTS+C, the one-time signature
  W* = 2 # w: bits per chunk
  ChainLen* = 1 shl W # positions on a hash chain: 0 .. ChainLen-1
  V* = 64 # v: chunks, one hash chain each
  TargetSum* = 128 # T: every codeword's chunks sum to this
  CounterLen* = 4 # bytes of an encoding counter

  # The hypertree
  Layers* = 3 # d
  LayerHeights* = [8, 8, 10] # tree height of each layer, bottom first
  H* = 26 # h: bits of an index, a bottom leaf and its FORS instance
  MaxTreeHeight* = 10

  # FORS, the few-time signature
  ForsTrees* = 24 # k
  ForsHeight* = 10 # a
  ForsOpeningSize* = N + ForsHeight * N # a tree's opening: secret | path

  # The message digest (FIPS 205 Algorithm 19)
  MdBytes* = (ForsTrees * ForsHeight + 7) div 8 # the FORS leaves
  TreeIndexBytes* = (H - LayerHeights[0] + 7) div 8
  LeafIndexBytes* = (LayerHeights[0] + 7) div 8
  DigestBytes* = MdBytes + TreeIndexBytes + LeafIndexBytes # m
  DigestCalls* = (DigestBytes + 31) div 32 # Keccak-256 calls for m bytes

  SeedTag* = block:
    # The scheme's tag:
    # - hashed before SK.seed, so no other scheme derives the same keys
    # - the context that frames the message in PRF_msg
    const tag = "leanSPHINCS"
    var bytes: array[tag.len, byte]
    for i in 0 ..< tag.len:
      bytes[i] = byte(tag[i])

    bytes

  # Address types (FIPS 205 §4.2), plus WOTS+C's encoding
  WotsHash* = 0'u32
  WotsPk* = 1'u32
  Tree* = 2'u32
  ForsTree* = 3'u32
  ForsRoots* = 4'u32
  WotsPrf* = 5'u32
  ForsPrf* = 6'u32
  WotsEnc* = 7'u32

  # Signature layout: R | 24 FORS openings | 3 layers, bottom first
  # - FORS opening: secret | 10 path nodes
  # - layer: counter BE_32(c) | 64 chain values | h path nodes
  ForsStart* = N # the FORS openings, after R
  ForsEnd* = ForsStart + ForsTrees * ForsOpeningSize

  # Sizes
  LeanSphincsSecretKeySize* = 32
  LeanSphincsPublicKeySize* = 2 * N
  LeanSphincsMessageSize* = 32
  LeanSphincsSignatureSize* = ForsEnd + Layers * (CounterLen + V * N) + H * N

static:
  doAssert W * V == 8 * N
  doAssert TargetSum < V * (ChainLen - 1)
  doAssert H == LayerHeights[0] + LayerHeights[1] + LayerHeights[2]
  doAssert MaxTreeHeight >= max(ForsHeight, max(LayerHeights))
  doAssert DigestBytes == 34 and DigestCalls == 2
  doAssert LeanSphincsSignatureSize == 7740
