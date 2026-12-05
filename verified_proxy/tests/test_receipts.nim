# Nimbus
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed and distributed under either of
#   * MIT license (license terms in the root directory or at https://opensource.org/licenses/MIT).
#   * Apache v2 license (license terms in the root directory or at https://www.apache.org/licenses/LICENSE-2.0).
# at your option. This file may not be copied, modified, or distributed except according to those terms.

{.used.}
{.push raises: [].}

import
  std/sequtils,
  unittest2,
  chronos,
  web3/[eth_api, eth_api_types],
  eth/common/eth_types_rlp,
  ../engine/types,
  ../engine/header_store,
  ../../execution_api/engine_client,
  ./test_utils,
  ./test_api_backend

suite "test receipts verification":
  let
    ts = TestApiState.init(1.u256)
    (engine, frontend) = initTestEngine(ts, 1, 1).valueOr:
      raise newException(TestProxyError, error.errMsg)

  test "get receipts using block tags":
    let
      blk = getBlockFromJson("verified_proxy/tests/data/Paris.json")
      rxs = getReceiptsFromJson("verified_proxy/tests/data/receipts.json")
      numberTag = BlockTag(kind: BlockIdentifierKind.bidNumber, number: blk.number)
      finalTag = BlockTag(kind: BlockIdentifierKind.bidAlias, alias: "finalized")
      earliestTag = BlockTag(kind: BlockIdentifierKind.bidAlias, alias: "earliest")
      latestTag = BlockTag(kind: BlockIdentifierKind.bidAlias, alias: "latest")

    ts.loadBlockReceipts(blk, rxs)
    ts.loadReceipt(rxs[0].transactionHash, rxs[0])
    engine.setAnchor(toBlockHeader(blk).tryGet(), blk.hash, Optimistic)
    engine.setAnchor(toBlockHeader(blk).tryGet(), blk.hash, Finalized)

    var verified = waitFor frontend.eth_getBlockReceipts(numberTag)
    check:
      verified.isOk()
      verified.get().get() == rxs

    verified = waitFor frontend.eth_getBlockReceipts(finalTag)
    check:
      verified.isOk()
      verified.get().get() == rxs

    verified = waitFor frontend.eth_getBlockReceipts(latestTag)
    check:
      verified.isOk()
      verified.get().get() == rxs

    let verifiedReceipt =
      waitFor frontend.eth_getTransactionReceipt(rxs[0].transactionHash)
    check:
      verifiedReceipt.isOk()
      verifiedReceipt.get() == rxs[0]

    ts.clear()
    engine.headerStore.clear()

  test "get logs using tags":
    let
      blk = getBlockFromJson("verified_proxy/tests/data/Paris.json")
      rxs = getReceiptsFromJson("verified_proxy/tests/data/receipts.json")
      logs = getLogsFromJson("verified_proxy/tests/data/logs.json")
      numberTag = BlockTag(kind: BlockIdentifierKind.bidNumber, number: blk.number)
      finalTag = BlockTag(kind: BlockIdentifierKind.bidAlias, alias: "finalized")
      latestTag = BlockTag(kind: BlockIdentifierKind.bidAlias, alias: "latest")
      tags = [numberTag, finalTag, latestTag]

    # update block tags because getLogs (uses)-> getReceipts (uses)-> getHeader
    ts.loadBlockReceipts(blk, rxs)
    ts.loadLogs(logs)
    engine.setAnchor(toBlockHeader(blk).tryGet(), blk.hash, Optimistic)
    engine.setAnchor(toBlockHeader(blk).tryGet(), blk.hash, Finalized)

    for tag in tags:
      let filterOptions = FilterOptions(
        fromBlock: Opt.some(tag),
        toBlock: Opt.some(tag),
          # same tag because we load only one block into the backend
        topics: @[
          TopicOrList(
            kind: SingleOrListKind.slkSingle,
            single:
              bytes32"0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef",
          )
        ],
        blockHash: Opt.none(Hash32),
      )

      let verifiedLogs = waitFor frontend.eth_getLogs(filterOptions)
      check:
        verifiedLogs.isOk()
        verifiedLogs.get().len == logs.len

    ts.clear()
    engine.headerStore.clear()

  test "get logs using address and topic filters":
    let
      blk = getBlockFromJson("verified_proxy/tests/data/Paris.json")
      rxs = getReceiptsFromJson("verified_proxy/tests/data/receipts.json")
      logs = getLogsFromJson("verified_proxy/tests/data/logs.json")
      numberTag = BlockTag(kind: BlockIdentifierKind.bidNumber, number: blk.number)
      transferTopic = TopicOrList(
        kind: SingleOrListKind.slkSingle,
        single:
          bytes32"0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef",
      )
      address = logs[0].address

    ts.loadBlockReceipts(blk, rxs)
    ts.loadLogs(rxs.mapIt(it.logs).concat()) # also load non-Transfer logs
    engine.setAnchor(toBlockHeader(blk).tryGet(), blk.hash, Optimistic)
    engine.setAnchor(toBlockHeader(blk).tryGet(), blk.hash, Finalized)

    block:
      let filterOptions = FilterOptions(
        fromBlock: Opt.some(numberTag),
        toBlock: Opt.some(numberTag),
        topics: @[transferTopic],
      )

      let verifiedLogs = waitFor frontend.eth_getLogs(filterOptions)
      check:
        verifiedLogs.isOk()
        verifiedLogs.get().len == logs.len

    block:
      let filterOptions = FilterOptions(
        fromBlock: Opt.some(numberTag),
        toBlock: Opt.some(numberTag),
        address: AddressOrList(kind: SingleOrListKind.slkSingle, single: address),
        topics: @[transferTopic],
      )

      let verifiedLogs = waitFor frontend.eth_getLogs(filterOptions)
      check:
        verifiedLogs.isOk()
        verifiedLogs.get().len == logs.countIt(it.address == address)
        verifiedLogs.get().allIt(it.address == address)

    ts.clear()
    engine.headerStore.clear()

  test "create filters and uninstall filters":
    # filter options without any tags would test resolving default "latest"
    let filterOptions = FilterOptions(
      topics: @[
        TopicOrList(
          kind: SingleOrListKind.slkSingle,
          single:
            bytes32"0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef",
        )
      ],
      blockHash: Opt.none(Hash32),
    ) # create a filter
    let newFilter = waitFor frontend.eth_newFilter(filterOptions)

    check newFilter.isOk()

    # deleting will prove if the filter was created
    let delStatus = waitFor frontend.eth_uninstallFilter(newFilter.get())

    check:
      delStatus.isOk()
      delStatus.get()

    let
      unknownFilterId = "thisisacorrectfilterid"
      delStatus2 = waitFor frontend.eth_uninstallFilter(newFilter.get())

    check:
      delStatus.isOk()
      not delStatus2.get()

  test "get logs using filter changes":
    let
      blk = getBlockFromJson("verified_proxy/tests/data/Paris.json")
      rxs = getReceiptsFromJson("verified_proxy/tests/data/receipts.json")
      logs = getLogsFromJson("verified_proxy/tests/data/logs.json")

    # update block tags because getLogs (uses)-> getReceipts (uses)-> getHeader
    ts.loadBlockReceipts(blk, rxs)

    engine.setAnchor(toBlockHeader(blk).tryGet(), blk.hash, Optimistic)
    engine.setAnchor(toBlockHeader(blk).tryGet(), blk.hash, Finalized)

    # filter options without any tags would test resolving default "latest"
    let filterOptions = FilterOptions(
      topics: @[
        TopicOrList(
          kind: SingleOrListKind.slkSingle,
          single:
            bytes32"0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef",
        )
      ],
      blockHash: Opt.none(Hash32),
    )

    ts.loadLogs(logs)

    let newFilter = waitFor frontend.eth_newFilter(filterOptions)

    check newFilter.isOk()

    let
      filterLogs = waitFor frontend.eth_getFilterLogs(newFilter.get())
      filterChanges = waitFor frontend.eth_getFilterChanges(newFilter.get())

    check:
      filterLogs.isOk()
      filterLogs.get().len == logs.len
      filterChanges.isOk()
      filterChanges.get().len == logs.len

    let againFilterChanges = waitFor frontend.eth_getFilterChanges(newFilter.get())

    check:
      againFilterChanges.isErr()
      againFilterChanges.error.errType == UnavailableDataError

    ts.clear()
    engine.headerStore.clear()
