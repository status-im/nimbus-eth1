# Nimbus
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or
#    http://www.apache.org/licenses/LICENSE-2.0)
#  * MIT license ([LICENSE-MIT](LICENSE-MIT) or
#    http://opensource.org/licenses/MIT)
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

{.used.}

import unittest2, ../../execution_chain/concurrency/allocs

type
  Item = object
    a: int64
    b: array[3, int32]

  AlignedItem = object
    a {.align: 64.}: int64
    b {.align: 64.}: int32

suite "Malloc allocation helpers":
  test "cCreateArray zeroes the memory":
    let p = cCreateArray(Item, 8)
    for i in 0 ..< 8:
      check p[i] == default(Item)
    cDealloc(p)

  test "cCreateArray zeroes large arrays":
    const len = 16 * 1024
    let p = cCreateArray(Item, len)
    for i in 0 ..< len:
      check p[i] == default(Item)
    cDealloc(p)

  test "cCreateArrayAlignedU honours the type alignment":
    check alignof(AlignedItem) == 64
    for len in [1, 3, 100]:
      let p = cCreateArrayAlignedU(AlignedItem, len)
      check (cast[uint](p) and 63) == 0
      for i in 0 ..< len:
        p[i] = AlignedItem(a: i, b: int32(i))
      for i in 0 ..< len:
        check p[i].a == i
      cDeallocAligned(p)

  test "cCreateArrayAligned zeroes the memory":
    let p = cCreateArrayAligned(AlignedItem, 16)
    check (cast[uint](p) and 63) == 0
    for i in 0 ..< 16:
      check p[i] == default(AlignedItem)
    cDeallocAligned(p)

  test "cCreateArrayAligned uses at least pointer alignment":
    let p = cCreateArrayAligned(byte, 3)
    check (cast[uint](p) and uint(sizeof(pointer) - 1)) == 0
    cDeallocAligned(p)

  test "cCreate zeroes a single value":
    let p = cCreate(Item)
    check p[] == default(Item)
    p[].a = 7
    check p[].a == 7
    cDealloc(p)

  test "cCreateU allocates a usable single value":
    let p = cCreateU(Item)
    p[] = Item(a: 3, b: [1, 2, 3])
    check p[] == Item(a: 3, b: [1, 2, 3])
    cDealloc(p)

  test "cCreateArrayU allocates usable memory":
    let p = cCreateArrayU(Item, 8)
    for i in 0 ..< 8:
      p[i] = Item(a: i, b: [int32 i, 0, 0])
    for i in 0 ..< 8:
      check p[i].a == i
    cDealloc(p)

  test "cResize keeps the old values and zeroes the extension":
    var p = cCreateArrayU(Item, 4)
    for i in 0 ..< 4:
      p[i] = Item(a: i + 1, b: [1, 2, 3])
    p = cResize(p, 4, 1024)
    for i in 0 ..< 4:
      check p[i] == Item(a: i + 1, b: [1, 2, 3])
    for i in 4 ..< 1024:
      check p[i] == default(Item)
    cDealloc(p)

  test "cResize from nil zeroes everything":
    var p: ptr UncheckedArray[Item]
    p = cResize(p, 0, 16)
    for i in 0 ..< 16:
      check p[i] == default(Item)
    cDealloc(p)

  test "cResize can shrink":
    var p = cCreateArray(Item, 16)
    p[1].a = 5
    p = cResize(p, 16, 2)
    check p[1].a == 5
    cDealloc(p)

  test "cResizeU keeps the old values":
    var p: ptr UncheckedArray[Item]
    p = cResizeU(p, 4)
    for i in 0 ..< 4:
      p[i] = Item(a: i + 1)
    p = cResizeU(p, 1024)
    for i in 0 ..< 4:
      check p[i].a == i + 1
    cDealloc(p)
