# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [], gcsafe.}

import eth/common/hashes_rlp, eth/rlp, results

export hashes_rlp, results

type
  Witness* = object
    state*: seq[seq[byte]] # MPT trie nodes accessed while executing the block.
    codeHashes*: seq[Hash32] # Code hashes of the bytecode required by the witness.
    keys*: seq[seq[byte]]
      # Ordered list of access keys (address bytes or storage slots bytes).
    headerHashes*: seq[Hash32]
      # Hashes of block headers which are required by the witness.

  # Note: Currently used only for the JSON-RPC debug_executionWitness API.
  # May be removed if that API gets dropped in the future.
  ExecutionWitnessWithKeys* = object
    state*: seq[seq[byte]] # MPT trie nodes accessed while executing the block.
    codes*: seq[seq[byte]] # Contract bytecodes read while executing the block.
    keys*: seq[seq[byte]]
      # Ordered list of access keys (address bytes or storage slots bytes).
    headers*: seq[seq[byte]]
      # Block headers required for proving correctness of stateless execution.
      # Stores the parent block headers needed to verify that the state reads are correct with respect
      # to the pre-state root.

func init*(
    T: type Witness,
    state = newSeq[seq[byte]](),
    codeHashes = newSeq[Hash32](),
    keys = newSeq[seq[byte]](),
    headerHashes = newSeq[Hash32](),
): T =
  Witness(state: state, codeHashes: codeHashes, keys: keys, headerHashes: headerHashes)

template isRlpObject*(_: type[ExecutionWitnessWithKeys | Witness]): bool =
  true

template addState*(witness: var Witness, trieNode: seq[byte]) =
  witness.state.add(trieNode)

template addCodeHash*(witness: var Witness, codeHash: Hash32) =
  witness.codeHashes.add(codeHash)

template addKey*(witness: var Witness, key: openArray[byte]) =
  witness.keys.add(@key)

template addHeaderHash*(witness: var Witness, headerHash: Hash32) =
  witness.headerHashes.add(headerHash)

func encode*(witness: Witness): seq[byte] =
  RlpBuf.encode(witness)

func decode*(T: type Witness, witnessBytes: openArray[byte]): Result[T, string] =
  try:
    ok(rlp.decode(witnessBytes, T))
  except RlpError as e:
    err(e.msg)

func init*(
    T: type ExecutionWitnessWithKeys,
    state = newSeq[seq[byte]](),
    codes = newSeq[seq[byte]](),
    keys = newSeq[seq[byte]](),
    headers = newSeq[seq[byte]](),
): T =
  ExecutionWitnessWithKeys(state: state, codes: codes, keys: keys, headers: headers)

template addState*(witness: var ExecutionWitnessWithKeys, trieNode: seq[byte]) =
  witness.state.add(trieNode)

template addCode*(witness: var ExecutionWitnessWithKeys, code: seq[byte]) =
  witness.codes.add(code)

template addKey*(witness: var ExecutionWitnessWithKeys, key: seq[byte]) =
  witness.keys.add(key)

template addHeader*(witness: var ExecutionWitnessWithKeys, header: seq[byte]) =
  witness.headers.add(header)

func encode*(witness: ExecutionWitnessWithKeys): seq[byte] =
  RlpBuf.encode(witness)

func decode*(
    T: type ExecutionWitnessWithKeys, witnessBytes: openArray[byte]
): Result[T, string] =
  try:
    ok(rlp.decode(witnessBytes, T))
  except RlpError as e:
    err(e.msg)
