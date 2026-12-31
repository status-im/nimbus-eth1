# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or
# distributed except according to those terms.

{.used.}

import
  std/[os, paths, sequtils, streams, typetraits],
  pkg/[eth/rlp, unittest2],
  ../../execution_chain/sync/snap/worker/[
    mpt_build, mpt_build/build_file_io, worker_desc]

const
  baseDir = [".", "..", ".."/"..", $DirSep]
  repoDir = [".", "tests"]
  subDir = ["test_snap"]

proc findFilePath*(
    file: string;
    baseDir: openArray[string] = baseDir;
    repoDir: openArray[string] = repoDir;
    subDir: openArray[string] = subDir;
      ): Result[string,void] =
  for dir in baseDir:
    if dir.dirExists:
      for repo in repoDir:
        if (dir / repo).dirExists:
          for sub in subDir:
            if (dir / repo / sub).dirExists:
              let path = dir / repo / sub / file
              if path.fileExists:
                return ok(path)
  echo "*** File not found \"", file, "\"."
  err()

const
  testFileList = @["sample1.txt.gz"]
  testPathList = block:
    var w: seq[string]
    for f in testFileList:
      let p = f.findFilePath.valueOr:
        raiseAssert "No path for \"" & f & "\""
      w.add p
    w

suite "Snap Data Validator":
  for sample in testPathList:
    let name = sample.splitFile.name
    let (stm,gz) = sample.initUnzip().valueOr:
      raiseAssert "Cannot open \"" & name & "\" for unzip: " & error
    let p = gz.accountRangeFromUnzip()
    if 0 < p.error.len:
      raiseAssert "Error while reading from \"" &  name & "\": " & p.error
    var db: NodeTrieRef

    test name:
      let validated = p.root.validate(p.start, p.pck.accounts, p.pck.proof)
      check validated.isOk
      if validated.isOk:
        db = validated.value

    test name & ", proof node chopped in the middle must fail":
      # This test assumes that the proof nodes have a certain sort order.
      # Sometimes, there are some redundant nodes on the list wich wold
      # rightly not produce an error.
      var proof = p.pck.proof
      proof.delete(proof.len div 2)
      check p.root.validate(p.start, p.pck.accounts, proof).isErr

    test name & ", last two accounts chopped must also work":
      # The last account is typically part of the proof, as well. So chopping
      # it would not change anything.
      var accounts = p.pck.accounts
      accounts.setLen(p.pck.accounts.len-2)
      check p.root.validate(p.start, accounts, p.pck.proof).isOk

    test name & ", full tree dump as proof nodes":
      block needDb:
        if db.isNil:
          db = p.root.validate(p.start, p.pck.accounts, p.pck.proof).valueOr:
            skip()
            break needDb
        let proof = db.knPairs.mapIt(ProofNode it[1])
        check p.root.validate(p.start, p.pck.accounts, proof).isOk

    test name & ", curbed tree dump as proof nodes must fail":
      block needDb:
        if db.isNil:
          db = p.root.validate(p.start, p.pck.accounts, p.pck.proof).valueOr:
            skip()
            break needDb
        var proof = db.knPairs.mapIt(ProofNode it[1])
        proof.setLen(p.pck.proof.len - 1)
        check p.root.validate(p.start, p.pck.accounts, proof).isErr

    test name & ", modified last account (a proof leaf) must fail":
      var accounts = p.pck.accounts
      accounts[^1].accBody.balance += 1.u256
      check p.root.validate(p.start, accounts, p.pck.proof).isErr

    test name & ", extra proof nodes must not hide a modified account":
      # For each hash link of a branch proof node, add a node linking to the
      # same sub-MPT. These nodes are not part of the MPT.
      var
        accounts = p.pck.accounts
        proof = p.pck.proof
      accounts[accounts.len div 2].accBody.nonce += 1
      for node in p.pck.proof:
        var rlp = node.distinctBase.rlpFromBytes
        if rlp.listLen == 17:
          for w in rlp.items:
            if w.isBlob and w.blobLen == 32:
              var items = newSeqOfCap[seq[byte]](17)
              items.add w.toBytes
              for _ in 1 .. 16:
                items.add newSeq[byte]()
              proof.add ProofNode(RlpBuf.encode(items))
      check p.root.validate(p.start, accounts, proof).isErr

    test name & ", missing accounts after start must fail":
      # Drop the accounts with prefix `0x10015d` which follow `start`, and
      # one proof node at a time. The proof must still cover `start`, so
      # none of these is accepted.
      let accounts = p.pck.accounts.filterIt(it.accHash.data[2] != 0x5d)
      check accounts.len < p.pck.accounts.len
      for n in 0 ..< p.pck.proof.len:
        var proof = p.pck.proof
        proof.delete n
        check p.root.validate(p.start, accounts, proof).isErr

    stm.close()

# End
