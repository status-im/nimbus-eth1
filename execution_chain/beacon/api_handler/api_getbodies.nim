# Nimbus
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

import
  eth/common/blocks,
  json_rpc/errors,
  ../web3_eth_conv,
  ../beacon_engine,
  ./api_utils

{.push gcsafe, raises: [RpcResponseError].}

const maxBodyRequest = 32

proc getPayloadBodiesByHashV1*(
    ben: BeaconEngineRef, hashes: seq[Hash32]
): seq[Opt[ExecutionPayloadBodyV1]] =
  if hashes.len > maxBodyRequest:
    raise tooLargeRequest("request exceeds max allowed " & $maxBodyRequest)

  var list = newSeqOfCap[Opt[ExecutionPayloadBodyV1]](hashes.len)

  for h in hashes:
    var body = ben.chain.payloadBodyV1ByHash(h).valueOr:
      list.add Opt.none(ExecutionPayloadBodyV1)
      continue
    list.add Opt.some(move(body))

  move(list)

proc getPayloadBodiesByHashV2*(
    ben: BeaconEngineRef, hashes: seq[Hash32]
): seq[Opt[ExecutionPayloadBodyV2]] =
  if hashes.len > maxBodyRequest:
    raise tooLargeRequest("request exceeds max allowed " & $maxBodyRequest)

  var list = newSeqOfCap[Opt[ExecutionPayloadBodyV2]](hashes.len)

  for h in hashes:
    var body = ben.chain.payloadBodyV2ByHash(h).valueOr:
      list.add Opt.none(ExecutionPayloadBodyV2)
      continue
    list.add Opt.some(move(body))

  move(list)

proc getPayloadBodiesByRangeV1*(
    ben: BeaconEngineRef, start: uint64, count: uint64
): seq[Opt[ExecutionPayloadBodyV1]] =
  if start == 0:
    raise invalidParams("start block should greater than zero")

  if count == 0:
    raise invalidParams("blocks count should greater than zero")

  if count > maxBodyRequest:
    raise tooLargeRequest("request exceeds max allowed " & $maxBodyRequest)

  var last = start + count - 1

  if start > ben.chain.latestNumber:
    # requested range beyond the latest known block.
    return

  if last > ben.chain.latestNumber:
    last = ben.chain.latestNumber

  let base = ben.chain.baseNumber
  var list = newSeqOfCap[Opt[ExecutionPayloadBodyV1]](last - start + 1)

  if start < base:
    # get bodies from database.
    for bn in start .. min(last, base):
      var body = ben.chain.payloadBodyV1ByNumber(bn).valueOr:
        list.add Opt.none(ExecutionPayloadBodyV1)
        continue
      list.add Opt.some(move(body))

    # get bodies from cache in FC module.
    if last > base:
      # exclude `base`, `base` already added in for loop above
      ben.chain.payloadBodyV1InMemory(base + 1, last, list)
  else:
    ben.chain.payloadBodyV1InMemory(start, last, list)

  move(list)

proc getPayloadBodiesByRangeV2*(
    ben: BeaconEngineRef, start: uint64, count: uint64
): seq[Opt[ExecutionPayloadBodyV2]] =
  if start == 0:
    raise invalidParams("start block should greater than zero")

  if count == 0:
    raise invalidParams("blocks count should greater than zero")

  if count > maxBodyRequest:
    raise tooLargeRequest("request exceeds max allowed " & $maxBodyRequest)

  var last = start + count - 1

  if start > ben.chain.latestNumber:
    # requested range beyond the latest known block.
    return

  if last > ben.chain.latestNumber:
    last = ben.chain.latestNumber

  let base = ben.chain.baseNumber
  var list = newSeqOfCap[Opt[ExecutionPayloadBodyV2]](last - start + 1)

  if start < base:
    # get bodies from database.
    for bn in start .. min(last, base):
      var body = ben.chain.payloadBodyV2ByNumber(bn).valueOr:
        list.add Opt.none(ExecutionPayloadBodyV2)
        continue
      list.add Opt.some(move(body))

    # get bodies from cache in FC module.
    if last > base:
      # exclude `base`, `base` already added in for loop above
      ben.chain.payloadBodyV2InMemory(base + 1, last, list)
  else:
    ben.chain.payloadBodyV2InMemory(start, last, list)

  move(list)