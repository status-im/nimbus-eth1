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

import
  std/importutils, unittest2, ../../execution_chain/concurrency/shared_types {.all.}

privateAccess(SharedTable)

func allocated[K, V](s: SharedTable[K, V]): int =
  s.allocated

func capacity[E](s: SharedSeq[E]): int =
  # Scope privateAccess to this proc: a file-wide privateAccess(SharedSeq) would
  # expose the private `data` field and shadow the `data()` template at call sites.
  privateAccess(SharedSeq)
  s.cap

func isPowerOfTwoOrZero(n: int): bool =
  n == 0 or (n and (n - 1)) == 0

type
  Key = object
    v: int

  # Every CollKey hashes to the same bucket, so a sequence of inserts forms a
  # single probe chain. Deleting from the middle of such a chain is what forces
  # the backward-shift path in `del` to actually move following entries.
  CollKey = object
    v: int

func hash(k: Key): Hash =
  Hash(k.v)

func hash(k: CollKey): Hash =
  Hash(0)

suite "SharedTable Tests":
  test "empty table":
    var t = SharedTable[int, int].init()
    check:
      t.len == 0
      not t.contains(0)
      t.get(0).isNone()
      t[0].isNone()
      not t.del(0)
    t.dispose()

  test "put, get and contains":
    var t = SharedTable[int, int].init()
    t.put(1, 10)
    t.put(2, 20)
    t[3] = 30 # `[]=` alias

    check:
      t.len == 3
      t.contains(1)
      t.contains(2)
      t.contains(3)
      not t.contains(4)
      t.get(1) == Opt.some(10)
      t[2] == Opt.some(20) # `[]` alias
      t.get(3) == Opt.some(30)
    t.dispose()

  test "getOrDefault returns the value when present or a default when absent":
    var t = SharedTable[int, int].init()
    t.put(1, 10)

    check:
      t.getOrDefault(1) == 10 # present
      t.getOrDefault(2) == 0 # absent -> default(int)
      t.getOrDefault(1, -1) == 10 # present ignores the supplied default
      t.getOrDefault(2, -1) == -1 # absent -> supplied default
      t.len == 1 # lookups never insert
    t.dispose()

  test "put updates an existing key without changing len":
    var t = SharedTable[int, int].init()
    t.put(1, 10)
    check t.len == 1

    t.put(1, 99)
    check:
      t.len == 1
      t.get(1) == Opt.some(99)
    t.dispose()

  test "del removes entries and reports presence":
    var t = SharedTable[int, int].init()
    for i in 0 ..< 10:
      t.put(i, i)

    check:
      t.del(5)
      t.len == 9
      not t.contains(5)
      not t.del(5) # already gone

    # The remaining entries are still reachable (backward-shift kept them valid)
    for i in 0 ..< 10:
      if i == 5:
        check not t.contains(i)
      else:
        check t.get(i) == Opt.some(i)
    t.dispose()

  test "grows by powers of two as it fills":
    var t = SharedTable[int, int].init()
    check t.allocated == 0

    for i in 0 ..< 1000:
      t.put(i, i)
      check isPowerOfTwoOrZero(t.allocated)

    check:
      t.len == 1000
      isPowerOfTwoOrZero(t.allocated)
      t.allocated >= 1000

    # All entries survive the rehashes triggered by growth
    for i in 0 ..< 1000:
      check t.get(i) == Opt.some(i)
    t.dispose()

  test "init with initialSize preallocates and avoids early growth":
    var t = SharedTable[int, int].init(100)
    let start = t.allocated
    check:
      isPowerOfTwoOrZero(start)
      start >= 100

    for i in 0 ..< 80: # below the fill ratio of the initial allocation
      t.put(i, i)
    check t.allocated == start
    t.dispose()

  test "heavy churn of inserts and deletes":
    var t = SharedTable[int, int].init()

    for i in 0 ..< 500:
      t.put(i, i * 2)

    # Delete the even keys, then re-insert them with new values
    for i in countup(0, 499, 2):
      check t.del(i)
    check t.len == 250

    for i in countup(0, 499, 2):
      t.put(i, i * 3)
    check t.len == 500

    for i in 0 ..< 500:
      let expected = if i mod 2 == 0: i * 3 else: i * 2
      check t.get(i) == Opt.some(expected)
    t.dispose()

  test "clear empties the table but keeps the allocation":
    var t = SharedTable[int, int].init()
    for i in 0 ..< 50:
      t.put(i, i)
    let alloc = t.allocated

    t.clear()
    check:
      t.len == 0
      t.allocated == alloc
      not t.contains(0)

    # Still usable after clear
    t.put(1, 1)
    check t.get(1) == Opt.some(1)
    t.dispose()

  test "dispose resets and is idempotent":
    var t = SharedTable[int, int].init(10)
    t.put(1, 1)

    t.dispose()
    check:
      t.len == 0
      t.allocated == 0
      not t.contains(1)

    t.dispose() # second dispose must be a safe no-op
    check t.len == 0

  test "move transfers ownership and clears the source":
    var a = SharedTable[int, int].init()
    a.put(1, 10)
    a.put(2, 20)

    var b = move(a)
    check:
      b.len == 2
      b.get(1) == Opt.some(10)
      a.len == 0 # the moved-from value is reset
      not a.contains(1)

    b.dispose()
    a.dispose() # safe no-op on the moved-from value

  test "works with a custom key type and hash":
    var t = SharedTable[Key, int].init()
    t.put(Key(v: 1), 100)
    t.put(Key(v: 2), 200)

    check:
      t.get(Key(v: 1)) == Opt.some(100)
      t.get(Key(v: 2)) == Opt.some(200)
      not t.contains(Key(v: 3))
    t.dispose()

  test "withValue runs the do-block branch only when the key is missing":
    var t = SharedTable[int, int].init()
    t.put(1, 10)

    # Present key: the first block runs (and can mutate through the pointer);
    # the do-block must not run.
    var present = 0
    var missingRan = false
    t.withValue(1, v):
      v[] = 11
      present = v[]
    do:
      missingRan = true
    check:
      present == 11
      not missingRan
      t.get(1) == Opt.some(11)

    # Missing key: only the do-block runs.
    var foundRan = false
    var inserted = false
    t.withValue(2, _):
      foundRan = true
    do:
      inserted = true
      t[2] = 20
    check:
      not foundRan
      inserted
      t.get(2) == Opt.some(20)
    t.dispose()

suite "SharedTable with move-only values Tests":
  # These cover the documented purpose of SharedTable: holding move-only,
  # non-GC value types (SharedBytes, nested SharedTable) whose `=copy` is
  # forbidden. The table must move values internally and never copy them.

  test "a value type holding GC memory is rejected at compile time":
    template initCompiles(T: typedesc): bool =
      compiles(
        block:
          var t = SharedTable[int, T].init()
      )

    check:
      initCompiles(SharedBytes)
      initCompiles(int)
      not initCompiles(seq[byte])
      not initCompiles(string)

  test "stores and retrieves SharedBytes values via withValue":
    var t = SharedTable[int, SharedBytes].init()
    t.put(1, SharedBytes.init([1'u8, 2, 3]))
    t.put(2, SharedBytes.init([4'u8, 5, 6]))

    check:
      t.len == 2
      t.contains(1)
      t.contains(2)
      not t.contains(3)

    var seen1 = false
    t.withValue(1, v):
      check v[].data() == @[1'u8, 2, 3]
      seen1 = true
    check seen1

    # withValue on a missing key must not run the body.
    var ranMissing = false
    t.withValue(99, _):
      ranMissing = true
    check not ranMissing

    # Caller owns value lifetimes: dispose each value before the table.
    for v in t.mvalues():
      dispose(v)
    t.dispose()

  test "put updates a SharedBytes value in place":
    var t = SharedTable[int, SharedBytes].init()
    t.put(1, SharedBytes.init([1'u8, 2, 3]))

    # Overwriting leaks the previous value unless the caller frees it first.
    t.withValue(1, v):
      dispose(v[])
    t.put(1, SharedBytes.init([9'u8, 9]))

    check t.len == 1
    var ok = false
    t.withValue(1, v):
      check v[].data() == @[9'u8, 9]
      ok = true
    check ok

    for v in t.mvalues():
      dispose(v)
    t.dispose()

  test "pop backward-shifts move-only values and transfers ownership":
    # All keys collide into one probe chain, so removing a middle key forces the
    # backward-shift to move the following entries back. This guards the `=copy`
    # fix that previously prevented removal from compiling for move-only values,
    # and checks that pop hands the removed value to the caller to dispose.
    var t = SharedTable[CollKey, SharedBytes].init()
    for i in 0 ..< 20:
      t.put(CollKey(v: i), SharedBytes.init([byte(i)]))
    check t.len == 20

    var removed = t.pop(CollKey(v: 5))
    check:
      removed.isSome()
      removed.unsafeGet().data() == @[byte(5)]
      t.len == 19
      not t.contains(CollKey(v: 5))
      t.pop(CollKey(v: 5)).isNone() # already gone
    removed.unsafeGet().dispose() # the caller now owns the popped value

    # Every surviving entry kept its correct bytes through the shift.
    for i in 0 ..< 20:
      if i == 5:
        check not t.contains(CollKey(v: i))
      else:
        var ok = false
        t.withValue(CollKey(v: i), v):
          check v[].data() == @[byte(i)]
          ok = true
        check ok

    for v in t.mvalues():
      dispose(v)
    t.dispose()

  test "pop does not leak move-only values":
    # Removing an owning value via pop (and disposing the result) must return all
    # shared memory; via del the value would be abandoned and leaked instead.
    let before = getOccupiedSharedMem()
    for _ in 0 ..< 100:
      var t = SharedTable[int, SharedBytes].init()
      t[1] = SharedBytes.init([1'u8, 2, 3, 4, 5, 6, 7, 8])
      t[2] = SharedBytes.init([9'u8, 9])
      var popped = t.pop(1)
      popped.unsafeGet().dispose()
      for v in t.mvalues():
        v.dispose()
      t.dispose()
    check getOccupiedSharedMem() == before

  test "holds nested SharedTable values":
    var outer = SharedTable[CollKey, SharedTable[int, int]].init()

    for i in 0 ..< 10:
      var inner = SharedTable[int, int].init()
      inner.put(i, i * 100)
      inner.put(i + 1000, i)
      outer.put(CollKey(v: i), move(inner))
    check outer.len == 10

    # Reach into a nested table through withValue.
    var innerLen = 0
    outer.withValue(CollKey(v: 3), inner):
      check inner[].get(3) == Opt.some(300)
      check inner[].get(1003) == Opt.some(3)
      innerLen = inner[].len
    check innerLen == 2

    # Delete a middle key: the colliding chain forces nested tables to be moved
    # by the backward-shift. Dispose the victim's memory first.
    outer.withValue(CollKey(v: 4), inner):
      inner[].dispose()
    check outer.del(CollKey(v: 4))
    check outer.len == 9

    # Surviving nested tables are intact after the shift.
    for i in 0 ..< 10:
      if i == 4:
        check not outer.contains(CollKey(v: i))
      else:
        var ok = false
        outer.withValue(CollKey(v: i), inner):
          check inner[].get(i) == Opt.some(i * 100)
          ok = true
        check ok

    for inner in outer.mvalues():
      inner.dispose()
    outer.dispose()

suite "SharedBytes Tests":

  test "init and data round-trip non-empty bytes":
    let input = @[1'u8, 2, 3, 4, 5]
    var sb = SharedBytes.init(input)
    check sb.data() == input
    dispose(sb)

  test "init from an array literal":
    var sb = SharedBytes.init([10'u8, 20, 30])
    check sb.data() == @[10'u8, 20, 30]
    dispose(sb)

  test "init from an empty seq yields an empty SharedBytes":
    var sb = SharedBytes.init(newSeq[byte]())
    check:
      sb.data(asOpenArray = true).len == 0
      sb.data(asOpenArray = false).len == 0
    dispose(sb)

  test "data (asOpenArray = true) exposes a matching read-only view":
    let input = @[7'u8, 8, 9, 10]
    var sb = SharedBytes.init(input)
    check:
      sb.data(asOpenArray = true).len == input.len
      @(sb.data(asOpenArray = true)) == input
      sb.data(asOpenArray = true)[0] == 7'u8
      sb.data(asOpenArray = true)[3] == 10'u8
    dispose(sb)

  test "init copies the input, leaving SharedBytes independent of the source":
    var input = @[1'u8, 2, 3]
    var sb = SharedBytes.init(input)

    # Mutating and even clearing the source must not affect the copy.
    input[0] = 99
    input.setLen(0)

    check sb.data() == @[1'u8, 2, 3]
    dispose(sb)

  test "preserves embedded zero bytes":
    let input = @[0'u8, 1, 0, 2, 0, 0, 3, 0]
    var sb = SharedBytes.init(input)
    check sb.data() == input
    dispose(sb)

  test "round-trips large binary data":
    var input = newSeq[byte](100_000)
    for i in 0 ..< input.len:
      input[i] = byte(i and 0xFF)
    var sb = SharedBytes.init(input)
    check:
      sb.data.len == input.len
      sb.data() == input
    dispose(sb)

  test "dispose frees, resets and is idempotent":
    var sb = SharedBytes.init(@[1'u8, 2, 3])

    dispose(sb)
    check:
      sb.data().len == 0
      sb.data.len == 0

    dispose(sb) # second dispose must be a safe no-op
    check sb.data().len == 0

  test "move transfers ownership and clears the source":
    var a = SharedBytes.init(@[10'u8, 20, 30])
    var b = move(a)

    check:
      b.data() == @[10'u8, 20, 30]
      a.data().len == 0 # the moved-from value is reset

    dispose(b)
    dispose(a) # safe no-op on the moved-from value

suite "SharedString Tests":

  test "init and toString round-trip a non-empty string":
    let input = "hello world"
    var ss = SharedString.init(input)
    check:
      ss.data(asOpenArray = true).len == input.len
      ss.toString() == input
    dispose(ss)

  test "init from an empty string yields an empty SharedString":
    var ss = SharedString.init("")
    check:
      ss.data(asOpenArray = true).len == 0
      ss.toString() == ""
      ss.data(asOpenArray = true).len == 0
    dispose(ss)

  test "toString preserves embedded zero bytes":
    let input = "a\0b\0\0c"
    var ss = SharedString.init(input)
    check:
      ss.data(asOpenArray = true).len == input.len
      ss.toString() == input
    dispose(ss)

  test "init copies the input, leaving SharedString independent of the source":
    var input = "mutable"
    var ss = SharedString.init(input)

    # Mutating and even clearing the source must not affect the copy.
    input[0] = 'X'
    input.setLen(0)

    check ss.toString() == "mutable"
    dispose(ss)

  test "data (asOpenArray = true) exposes a matching read-only char view":
    let input = "abcd"
    var ss = SharedString.init(input)
    check:
      ss.data(asOpenArray = true).len == input.len
      ss.data(asOpenArray = true)[0] == 'a'
      ss.data(asOpenArray = true)[3] == 'd'
    dispose(ss)

  test "round-trips a large string":
    var input = newString(50_000)
    for i in 0 ..< input.len:
      input[i] = char(ord('a') + (i mod 26))
    var ss = SharedString.init(input)
    check:
      ss.data(asOpenArray = true).len == input.len
      ss.toString() == input
    dispose(ss)

  test "dispose frees, resets and is idempotent":
    var ss = SharedString.init("data")

    dispose(ss)
    check:
      ss.data(asOpenArray = true).len == 0
      ss.toString() == ""

    dispose(ss) # second dispose must be a safe no-op
    check ss.toString() == ""

  test "move transfers ownership and clears the source":
    var a = SharedString.init("payload")
    var b = move(a)

    check:
      b.toString() == "payload"
      a.data(asOpenArray = true).len == 0 # the moved-from value is reset

    dispose(b)
    dispose(a) # safe no-op on the moved-from value

type
  # A plain (copyMem-able) object with several fields of different sizes. The
  # char/int64 layout has interior padding, so element copying must respect the
  # object's size and alignment rather than a flat byte count.
  Elem = object
    id: uint32
    tag: char
    score: int64

suite "SharedSeq with object element Tests":

  test "init and data round-trip a seq of multi-field objects":
    let input =
      @[
        Elem(id: 1'u32, tag: 'a', score: 1000'i64),
        Elem(id: 2'u32, tag: 'b', score: -2000'i64),
        Elem(id: 3'u32, tag: 'z', score: 0'i64),
      ]
    var ss = SharedSeq[Elem].init(input)
    check:
      ss.data(asOpenArray = true).len == input.len
      ss.data() == input
    dispose(ss)

  test "every field of every element survives the copy":
    var input = newSeq[Elem](1000)
    for i in 0 ..< input.len:
      input[i] =
        Elem(id: uint32(i), tag: char(ord('a') + (i mod 26)), score: int64(i) * 7 - 3)
    var ss = SharedSeq[Elem].init(input)

    check ss.data(asOpenArray = true).len == input.len

    let got = ss.data()
    for i in 0 ..< input.len:
      check:
        got[i].id == uint32(i)
        got[i].tag == char(ord('a') + (i mod 26))
        got[i].score == int64(i) * 7 - 3
    dispose(ss)

  test "init from an empty seq yields an empty SharedSeq":
    var ss = SharedSeq[Elem].init(newSeq[Elem]())
    check:
      ss.data(asOpenArray = true).len == 0
      ss.data().len == 0
      ss.data(asOpenArray = true).len == 0
    dispose(ss)

  test "init copies the input, leaving the SharedSeq independent of the source":
    var input =
      @[Elem(id: 1'u32, tag: 'a', score: 10'i64), Elem(id: 2'u32, tag: 'b', score: 20'i64)]
    var ss = SharedSeq[Elem].init(input)

    # Mutating and even clearing the source must not affect the copy.
    input[0].id = 99'u32
    input.setLen(0)

    check ss.data() ==
      @[Elem(id: 1'u32, tag: 'a', score: 10'i64), Elem(id: 2'u32, tag: 'b', score: 20'i64)]
    dispose(ss)

  test "data (asOpenArray = true) exposes a matching read-only object view":
    let input =
      @[Elem(id: 5'u32, tag: 'x', score: 50'i64), Elem(id: 6'u32, tag: 'y', score: 60'i64)]
    var ss = SharedSeq[Elem].init(input)
    check:
      ss.data(asOpenArray = true).len == 2
      ss.data(asOpenArray = true)[0] == input[0]
      ss.data(asOpenArray = true)[1].id == 6'u32
    dispose(ss)

  test "dispose frees, resets and is idempotent":
    var ss = SharedSeq[Elem].init(@[Elem(id: 1'u32, tag: 'a', score: 1'i64)])

    dispose(ss)
    check ss.data(asOpenArray = true).len == 0

    dispose(ss) # second dispose must be a safe no-op
    check ss.data(asOpenArray = true).len == 0

  test "move transfers ownership and clears the source":
    var a = SharedSeq[Elem].init(@[Elem(id: 7'u32, tag: 'q', score: 77'i64)])
    var b = move(a)

    check:
      b.data(asOpenArray = true).len == 1
      b.data() == @[Elem(id: 7'u32, tag: 'q', score: 77'i64)]
      a.data(asOpenArray = true).len == 0 # the moved-from value is reset

    dispose(b)
    dispose(a) # safe no-op on the moved-from value

  test "init/dispose does not leak shared memory":
    let before = getOccupiedSharedMem()
    for _ in 0 ..< 100:
      var ss = SharedSeq[Elem].init(
        @[
          Elem(id: 1'u32, tag: 'a', score: 1'i64),
          Elem(id: 2'u32, tag: 'b', score: 2'i64),
        ]
      )
      dispose(ss)
    check getOccupiedSharedMem() == before

suite "SharedSeq growth Tests":
  test "add, index and len on a growing SharedSeq":
    var s: SharedSeq[int]
    check s.len == 0
    for i in 0 ..< 1000:
      s.add(i)
    check s.len == 1000
    for i in 0 ..< 1000:
      check s[i] == i

    var sum = 0
    for x in s.items():
      sum += x
    check sum == (999 * 1000) div 2

    s.dispose()

  test "grow rounds capacity up to a power of two":
    var s: SharedSeq[int]
    check s.capacity == 0
    s.add(0)
    check s.capacity == 16 # initial floor
    for i in 1 ..< 1000:
      s.add(i)
      check:
        isPowerOfTwoOrZero(s.capacity)
        s.capacity >= s.len
        s.capacity >= 16 # floor
    check s.capacity == 1024 # 1000 elements -> next power of two
    s.dispose()

    # setLen to an arbitrary size also rounds the allocation up to a power of two.
    var t: SharedSeq[int]
    t.setLen(2050, zeroed = true)
    check:
      t.len == 2050
      t.capacity == 4096
    t.dispose()

  test "large buffers grow by 1.5x instead of doubling":
    # threshold is 128 KiB; for int that is 16384 elements
    var s: SharedSeq[int]
    for i in 0 ..< 20_000:
      s.add(i)
    check:
      s.len == 20_000
      s.capacity == 16_384 + 8_192 # one 1.5x step past the threshold, not 32768
    for i in 0 ..< 20_000:
      check s[i] == i
    s.dispose()

    # a one-shot large setLen allocates exactly, not the next power of two
    var t: SharedSeq[int]
    t.setLen(100_000, zeroed = true)
    check:
      t.len == 100_000
      t.capacity == 100_000
    t.dispose()

  test "setLen with exact sizes capacity exactly, no power-of-two rounding":
    var s: SharedSeq[int]
    s.setLen(2050, zeroed = true, exact = true)
    check:
      s.len == 2050
      s.capacity == 2050 # exact, not 4096
    # a further exact grow reallocs to exactly the requested size
    s.setLen(3000, exact = true)
    check:
      s.len == 3000
      s.capacity == 3000
    # a subsequent default (power-of-two) grow still rounds up
    s.setLen(5000, zeroed = true)
    check:
      s.len == 5000
      s.capacity == 8192
    s.dispose()

  test "reserve sizes capacity exactly and keeps the contents":
    var s: SharedSeq[int]
    s.add(7)
    s.add(8)
    s.reserve(100)
    check:
      s.len == 2
      s.capacity == 100
      s[0] == 7
      s[1] == 8
    s.reserve(50)
    check s.capacity == 100
    for i in 2 ..< 100:
      s.add(i)
    check:
      s.len == 100
      s.capacity == 100
    s.dispose()

  test "init with zeroed produces zero-filled elements":
    var s = SharedSeq[int].init(5, zeroed = true)
    check s.len == 5
    for i in 0 ..< 5:
      check s[i] == 0
    s.dispose()

  test "setLen with zeroed zero-fills newly-live elements and preserves existing":
    var s = SharedSeq[int].init(3, zeroed = true)
    s[0] = 1
    s[1] = 2
    s[2] = 3
    # Grow well past capacity so grow() reallocs (its tail is NOT zeroed); setLen
    # must still zero every element that becomes live, and keep the old ones.
    s.setLen(64, zeroed = true)
    check s.len == 64
    check:
      s[0] == 1
      s[1] == 2
      s[2] == 3
    for i in 3 ..< 64:
      check s[i] == 0
    # A second growth zeroes the next live range too, even out of the previously
    # over-allocated (garbage) capacity.
    s.setLen(200, zeroed = true)
    check s.len == 200
    for i in 64 ..< 200:
      check s[i] == 0
    s.dispose()

  test "a fixed-size SharedSeq can still be grown with add":
    var s = SharedSeq[int].init(3) # 3 in-use elements
    s[0] = 10
    s[1] = 11
    s[2] = 12
    check s.len == 3
    s.add(13)
    check:
      s.len == 4
      s[3] == 13
    s.dispose()

  test "mitems allows in-place mutation":
    var s: SharedSeq[int]
    for i in 0 ..< 10:
      s.add(i)
    for x in s.mitems():
      x = x * 2
    for i in 0 ..< 10:
      check s[i] == i * 2
    s.dispose()

  test "dispose resets and is idempotent after growth":
    var s: SharedSeq[int]
    s.add(1)
    s.dispose()
    check s.len == 0
    s.dispose() # safe no-op on the already-disposed value
    check s.len == 0

  test "move transfers ownership of a grown SharedSeq and clears the source":
    var a: SharedSeq[int]
    a.add(7)
    a.add(8)
    var b = move(a)

    check:
      b.len == 2
      b[0] == 7
      b[1] == 8
      a.len == 0 # the moved-from value is reset

    dispose(b)
    dispose(a) # safe no-op on the moved-from value

  test "grow/dispose does not leak shared memory":
    let before = getOccupiedSharedMem()
    for _ in 0 ..< 100:
      var s: SharedSeq[int]
      for i in 0 ..< 50: # forces several growth doublings
        s.add(i)
      s.dispose()
    check getOccupiedSharedMem() == before

  test "grown SharedSeq of move-only SharedBytes values does not leak":
    let before = getOccupiedSharedMem()
    for _ in 0 ..< 100:
      var s: SharedSeq[SharedBytes]
      s.add(SharedBytes.init(@[1.byte, 2, 3]))
      s.add(SharedBytes.init(@[4.byte, 5, 6, 7]))
      # The outer SharedSeq does not own its elements' memory: dispose each
      # element before disposing the backing storage.
      for e in s.mitems():
        e.dispose()
      s.dispose()
    check getOccupiedSharedMem() == before

type
  PosEntry = object
    key: int
    bucket: int32

  TagKey = distinct int

  TagEntry = object
    key: TagKey
    bucket: int32

func `==`(a, b: TagKey): bool {.borrow.}

template indexHash(key: int): uint64 =
  uint64(key shr 3)

template indexHash(key: TagKey): uint64 =
  (uint64(uint32(int(key)) * 0x9E3779B1'u32) shl 32) or uint64(int(key) and 7)

template indexKey(e: PosEntry | TagEntry): untyped =
  e.key

template init(T: typedesc, k, b: untyped): untyped =
  T(key: k, bucket: b)

suite "PosTable Tests":
  test "getOrAdd and find return positions in insertion order":
    var t: PosTable[int, PosEntry]
    check t.find(1) == -1

    for i in 0 ..< 1000:
      check t.getOrAdd(i * 7) == (int32(i), true)
    check t.len == 1000
    for i in 0 ..< 1000:
      check:
        t.find(i * 7) == i
        t.getOrAdd(i * 7) == (int32(i), false)
        t[int32(i)].key == i * 7
    check t.find(3) == -1
    t.dispose()

  test "truncate drops the newest entries and keeps older ones reachable":
    var t: PosTable[int, PosEntry]
    for i in 0 ..< 500:
      discard t.getOrAdd(i)

    t.truncate(450)
    check t.len == 450
    for i in 0 ..< 500:
      check t.find(i) == (if i < 450: int32(i) else: -1)

    t.truncate(100)
    check t.len == 100
    for i in 0 ..< 500:
      check t.find(i) == (if i < 100: int32(i) else: -1)

    for i in 0 ..< 300:
      check t.getOrAdd(1000 + i) == (int32(100 + i), true)
    for i in 0 ..< 100:
      check t.find(i) == i

    t.truncate(0)
    check:
      t.len == 0
      t.find(0) == -1

    t.dispose()
    t.dispose()
    check t.len == 0

  test "tags tell apart keys that share buckets across growth and truncation":
    var t: PosTable[TagKey, TagEntry]
    for i in 0 ..< 2000:
      check t.getOrAdd(TagKey(i * 3)) == (int32(i), true)
    for i in 0 ..< 2000:
      check:
        t.find(TagKey(i * 3)) == i
        t.find(TagKey(i * 3 + 1)) == -1

    t.truncate(1500)
    t.truncate(200)
    for i in 0 ..< 2000:
      check t.find(TagKey(i * 3)) == (if i < 200: int32(i) else: -1)

    for i in 0 ..< 500:
      check t.getOrAdd(TagKey(10_000 + i)) == (int32(200 + i), true)
    for i in 0 ..< 200:
      check t.find(TagKey(i * 3)) == i
    t.dispose()
