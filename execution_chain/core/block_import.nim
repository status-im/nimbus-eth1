# Nimbus
# Copyright (c) 2021-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [], gcsafe.}

import
  chronicles,
  eth/rlp,
  stew/io2,
  chronos,
  ./chain,
  ../conf,
  beacon_chain/process_state

# Only parse the RLP data and feed blocks into the ForkedChainRef.
# Optionally finalize via fork-choice when requested.
proc importRlpBlocks*(
    blocksRlp: seq[byte], chain: ForkedChainRef, finalize: bool
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  var
    # the encoded rlp can contain one or more blocks
    rlp = rlpFromBytes(blocksRlp)
    blk: Block
    printBanner = false
    firstSkip = Opt.none(uint64)
    imported = false

  template updateHead() =
    # Without a consensus client, the latest imported block is the head.
    if finalize:
      ?chain.forkChoice(chain.latestHash, chain.latestHash)
    elif imported:
      ?chain.forkChoice(chain.latestHash, zeroHash32)

  chain.com.balPostExecValidation = true

  defer:
    chain.com.balPostExecValidation = false

  while not ProcessState.stopIt(notice("Shutting down", reason = it)) and rlp.hasData:
    blk =
      try:
        rlp.read(Block)
      except RlpError as e:
        # terminate if there was a decoding error
        return err($e.name & ": " & e.msg)

    if blk.header.number <= chain.baseNumber:
      if firstSkip.isNone:
        firstSkip = Opt.some(blk.header.number)
      continue

    if firstSkip.isSome:
      if firstSkip.get == blk.header.number - 1:
        info "Block number smaller than base", skip = firstSkip.get
      else:
        info "Block number smaller than base",
          startSkip = firstSkip.get, skipTo = blk.header.number - 1
      firstSkip.reset()

    if not printBanner:
      info "Start importing block",
        hash = blk.header.computeBlockHash.short, number = blk.header.number
      printBanner = true

    (await chain.importBlock(blk, finalized = true, immediate = true)).isOkOr:
      error "Error occurred when importing block",
        hash = blk.header.computeBlockHash.short,
        number = blk.header.number,
        msg = error.msg
      updateHead()
      return err(error.msg)
    imported = true

  updateHead()

  ok()

proc importRlpBlocks*(
    importFile: string, chain: ForkedChainRef, finalize: bool
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  let bytes = io2.readAllBytes(importFile).valueOr:
    return err($error)
  await importRlpBlocks(bytes, chain, finalize)

proc importRlpBlocks*(
    config: ExecutionClientConf, com: CommonRef, chain: ForkedChainRef
): Future[void] {.async: (raises: [CancelledError]).} =
  if config.bootstrapBlocksFile.len == 0:
    return

  for blocksFile in config.bootstrapBlocksFile:
    let filePath = string(blocksFile)
    (await importRlpBlocks(filePath, chain, config.bootstrapBlocksFinalized)).isOkOr:
      warn "Error when importing blocks", msg = error
      if config.bootstrapBlocksFinalized:
        chain.forkChoice(chain.latestHash, chain.latestHash).isOkOr:
          error "Error when finalizing chain", msg = error
