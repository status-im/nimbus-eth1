# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.push raises: [], gcsafe.}

import
  std/typetraits, results, eth/common/hashes, ../concurrency/lru, ../evm/code_bytes

type CodeCache* = distinct ConcurrentLruCache[Hash32, CodeBytes]

template init*(cache: var CodeCache, capacity: int) =
  distinctBase(cache).init(capacity, shardBits = 0, threadSafe = false)

proc get*(cache: var CodeCache, codeHash: Hash32): CodeBytes {.inline.} =
  distinctBase(cache).withGet(codeHash, code):
    return code.share()
  CodeBytes()

func peek*(cache: var CodeCache, codeHash: Hash32): CodeBytes {.inline.} =
  distinctBase(cache).withPeek(codeHash, code):
    return code.share()
  CodeBytes()

proc put*(cache: var CodeCache, codeHash: Hash32, code: CodeBytes) {.inline.} =
  if distinctBase(cache).capacity > 0:
    var evicted = distinctBase(cache).putWithEvicted(codeHash, code.share())
    if evicted.isSome():
      evicted[].dispose()

proc dispose*(cache: var CodeCache) =
  for code in distinctBase(cache).mvalues():
    code.dispose()
  distinctBase(cache).dispose()
