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

from system/ansi_c import c_malloc, c_calloc, c_realloc, c_free

proc cCreateU*(T: typedesc): ptr T {.inline.} =
  let p = c_malloc(csize_t(sizeof(T)))
  doAssert not p.isNil(), "out of memory"
  cast[ptr T](p)

proc cCreate*(T: typedesc): ptr T {.inline.} =
  let p = c_calloc(1, csize_t(sizeof(T)))
  doAssert not p.isNil(), "out of memory"
  cast[ptr T](p)

proc cCreateArrayU*(T: typedesc, size: Positive): ptr UncheckedArray[T] {.inline.} =
  let p = c_malloc(csize_t(size * sizeof(T)))
  doAssert not p.isNil(), "out of memory"
  cast[ptr UncheckedArray[T]](p)

const callocMinBytes = 128 * 1024

proc cCreateArray*(T: typedesc, size: Positive): ptr UncheckedArray[T] {.inline.} =
  if size * sizeof(T) < callocMinBytes:
    let p = cCreateArrayU(T, size)
    zeroMem(p, size * sizeof(T))
    p
  else:
    let p = c_calloc(csize_t(size), csize_t(sizeof(T)))
    doAssert not p.isNil(), "out of memory"
    cast[ptr UncheckedArray[T]](p)

when defined(windows):
  proc c_aligned_malloc(
    size, alignment: csize_t
  ): pointer {.importc: "_aligned_malloc", header: "<malloc.h>".}

  proc c_aligned_free(p: pointer) {.importc: "_aligned_free", header: "<malloc.h>".}
else:
  proc c_posix_memalign(
    p: var pointer, alignment, size: csize_t
  ): cint {.importc: "posix_memalign", header: "<stdlib.h>".}

proc cCreateArrayAlignedU*(
    T: typedesc, size: Positive
): ptr UncheckedArray[T] {.inline.} =
  let alignment = csize_t(max(alignof(T), sizeof(pointer)))
  let bytes = csize_t(size * sizeof(T))
  when defined(windows):
    let p = c_aligned_malloc(bytes, alignment)
  else:
    var p: pointer
    if c_posix_memalign(p, alignment, bytes) != 0:
      p = nil
  doAssert not p.isNil(), "out of memory"
  cast[ptr UncheckedArray[T]](p)

proc cCreateArrayAligned*(
    T: typedesc, size: Positive
): ptr UncheckedArray[T] {.inline.} =
  let p = cCreateArrayAlignedU(T, size)
  zeroMem(p, size * sizeof(T))
  p

proc cResizeU*[T](
    p: ptr UncheckedArray[T], newSize: Positive
): ptr UncheckedArray[T] {.inline.} =
  let res = c_realloc(p, csize_t(newSize * sizeof(T)))
  doAssert not res.isNil(), "out of memory"
  cast[ptr UncheckedArray[T]](res)

proc cResize*[T](
    p: ptr UncheckedArray[T], oldSize: Natural, newSize: Positive
): ptr UncheckedArray[T] {.inline.} =
  let res = cResizeU(p, newSize)
  if newSize > oldSize:
    zeroMem(addr res[oldSize], (newSize - oldSize) * sizeof(T))
  res

proc cDealloc*(p: pointer) {.inline.} =
  c_free(p)

proc cDeallocAligned*(p: pointer) {.inline.} =
  when defined(windows):
    c_aligned_free(p)
  else:
    c_free(p)

{.pop.}
