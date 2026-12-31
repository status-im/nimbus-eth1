# Nimbus
# Copyright (c) 2025-2026 Status Research & Development GmbH
# Licensed and distributed under either of
#   * MIT license (license terms in the root directory or at https://opensource.org/licenses/MIT).
#   * Apache v2 license (license terms in the root directory or at https://www.apache.org/licenses/LICENSE-2.0).
# at your option. This file may not be copied, modified, or distributed except according to those terms.

{.used.}
{.push raises: [].}

import
  unittest2,
  chronos,
  web3/[eth_api, eth_api_types],
  stew/byteutils,
  eth/common/[base, eth_types_rlp],
  ../engine/types,
  ../engine/engine,
  ../engine/header_store,
  ../op/op_frontend,
  ../../execution_api/engine_client,
  ./test_utils,
  ./test_api_backend

suite "test state verification":
  let
    ts = TestApiState.init(1.u256)
    (engine, frontend) = initTestEngine(ts, 1, 1).valueOr:
      raise newException(TestProxyError, error.errMsg)

  test "test EVM-based methods":
    let
      blk = getBlockFromJson("verified_proxy/tests/data/proof_block.json")
      proof = getProofFromJson("verified_proxy/tests/data/storage_proof.json")
      accessList = getAccessListFromJson("verified_proxy/tests/data/access_list.json")
      contractCode = getCodeFromJson("verified_proxy/tests/data/code.json")

      address = address"0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"
      slot = UInt256.fromHex(
        "0x4de9be9d9a5197eea999984bec8d41aac923403f95449eaf16641fbc3a942711"
      )

      tx = TransactionArgs(
        to: Opt.some(address),
        input: Opt.some(
          "0x70a08231000000000000000000000000De5ae63A348C4d63343C8E20Fb6286909418c8A4".hexToSeqByte()
        ),
      )

      txSameChain =
        TransactionArgs(to: tx.to, input: tx.input, chainId: Opt.some(1.u256))

      latestTag = BlockTag(kind: BlockIdentifierKind.bidAlias, alias: "latest")

    # load proof also loads the block
    ts.loadProof(address, @[slot.toStorageKey()], blk, proof)
    # upload the same proof to resolve for accounts
    ts.loadProof(address, newSeq[Bytes32](), blk, proof)
    ts.loadCode(address, blk, contractCode)
    # this is for optimistic state fetch
    ts.loadAccessList(tx, blk, accessList)
    ts.loadAccessList(txSameChain, blk, accessList)

    engine.setAnchor(toBlockHeader(blk).tryGet(), blk.hash, Optimistic)
    engine.setAnchor(toBlockHeader(blk).tryGet(), blk.hash, Finalized)

    let
      verifiedBalance = waitFor frontend.eth_getBalance(address, latestTag)
      verifiedNonce = waitFor frontend.eth_getTransactionCount(address, latestTag)
      verifiedCode = waitFor frontend.eth_getCode(address, latestTag)
      verifiedSlot = waitFor frontend.eth_getStorageAt(address, slot, latestTag)
      verifiedCall = waitFor frontend.eth_call(tx, latestTag)
      verifiedCallSameChain = waitFor frontend.eth_call(txSameChain, latestTag)
      verifiedAccessList = waitFor frontend.eth_createAccessList(tx, latestTag)
      verifiedEstimate = waitFor frontend.eth_estimateGas(tx, latestTag)

    check:
      verifiedBalance.isOk()
      verifiedNonce.isOk()
      verifiedCode.isOk()
      verifiedSlot.isOk()
      verifiedCall.isOk()
      verifiedAccessList.isOk()
      verifiedEstimate.isOk()
      verifiedBalance.get() == UInt256.fromHex("0x1d663f6a4afc5b01abb5d")
      verifiedNonce.get() == Quantity(1)
      verifiedCode.get() == contractCode
      verifiedSlot.get().to(UInt256) ==
        UInt256.fromHex(
          "0x000000000000000000000000000000000000000000000000288a82d13c3d1600"
        )
      verifiedCall.get() ==
        "000000000000000000000000000000000000000000000000288a82d13c3d1600".hexToSeqByte()
      verifiedAccessList.get() == accessList
      verifiedEstimate.get() <= Quantity(30000)
      verifiedCallSameChain == verifiedCall

    ts.clear()
    engine.headerStore.clear()

  test "calls for another chain are refused before they reach a backend":
    let
      address = address"0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"
      latestTag = BlockTag(kind: BlockIdentifierKind.bidAlias, alias: "latest")

    for chainId in [0.u256, 2.u256]:
      let
        tx = TransactionArgs(to: Opt.some(address), chainId: Opt.some(chainId))
        expected = (
          FrontendError,
          "chainId does not match node's (have=" & $chainId & ", want=1)",
          UNTAGGED,
        )
        call = waitFor frontend.eth_call(tx, latestTag)
        accessList = waitFor frontend.eth_createAccessList(tx, latestTag)
        estimate = waitFor frontend.eth_estimateGas(tx, latestTag)

      check:
        call.isErr() and call.error == expected
        accessList.isErr() and accessList.error == expected
        estimate.isErr() and estimate.error == expected

  test "calls to an OP chain are checked against the chain id of the L2":
    let
      opEngine = RpcVerificationEngine
        .initCore(
          chainId = 10.u256,
          networkId = 1.u256,
          maxBlockWalk = 1,
          maxWindowJumps = 1,
          parallelBlockDownloads = 1,
          headerStoreLen = 1,
          accountCacheLen = 1,
          codeCacheLen = 1,
          storageCacheLen = 1,
        )
        .expect("initCore should succeed")
      opFrontend = getOpExecutionApiFrontend(opEngine, engine)
      latestTag = BlockTag(kind: BlockIdentifierKind.bidAlias, alias: "latest")
      address = address"0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"
      l1Tx = TransactionArgs(to: Opt.some(address), chainId: Opt.some(1.u256))
      l2Tx = TransactionArgs(to: Opt.some(address), chainId: Opt.some(10.u256))
      l1Call = waitFor opFrontend.eth_call(l1Tx, latestTag)
      l2Call = waitFor opFrontend.eth_call(l2Tx, latestTag)

    check:
      l1Call.isErr()
      l1Call.error.errMsg == "chainId does not match node's (have=1, want=10)"
      # not refused, but this engine has no block to run the call on
      l2Call.isErr()
      l2Call.error.errType != FrontendError
