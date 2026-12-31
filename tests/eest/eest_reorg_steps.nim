# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [], gcsafe.}

import
  results

type
  StepKind* {.pure.} = enum
    NewPayload
    ForkchoiceUpdated
    SendRawTransaction
    GetPayload
    AssertHead
    AssertState
    AssertCanonical
    AssertReceipt
    AssertTxStatus
    AssertLogs
    ServePeer
    AwaitHead

func fromString*(_: type StepKind, x: string): Opt[StepKind] =
  case x
  of "newPayload": ok(NewPayload)
  of "sendRawTransaction": ok(SendRawTransaction)
  of "getPayload": ok(GetPayload)
  of "forkchoiceUpdated": ok(ForkchoiceUpdated)
  of "assertHead": ok(AssertHead)
  of "assertState": ok(AssertState)
  of "assertCanonical": ok(AssertCanonical)
  of "assertReceipt": ok(AssertReceipt)
  of "assertTxStatus": ok(AssertTxStatus)
  of "assertLogs": ok(AssertLogs)
  of "servePeer": ok(ServePeer)
  of "awaitHead": ok(AwaitHead)
  else: err()
