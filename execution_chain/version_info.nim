# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  std/[os, strutils, strformat],
  metrics,
  stew/byteutils,
  beacon_chain/buildinfo,
  eth/keccak/keccak_xkcp,
  ./compile_info,
  ./version

export version

when keccakAvx2 and defined(amd64) and (defined(gcc) or defined(clang)):
  import eth/keccak/keccak_x86_avx2
else:
  func hasAvx2(): bool =
    false # no AVX2 code in this build

declareGauge nec_version,
  "Nimbus execution client version info (as metric labels)",
  ["version", "commit"], name = "nec_version"

const
  NimbusName* = "Nimbus"
  ## project name string

  #GitRevisionOverride {.strdefine.} = ""
  sourcePath = currentSourcePath.rsplit({DirSep, AltSep}, 1)[0]

  GitRevision* = generateGitRevision(sourcePath)

  # Please keep it 4 bytes long, used in `engine_ClientVersionV1`
  # https://github.com/ethereum/execution-apis/blob/v1.0.0-beta.4/src/engine/identification.md#clientversionv1
  GitRevisionBytes* = hexToByteArray[4](GitRevision)

  FullVersionStr* = "v" & NimbusVersion & "-" & GitRevision

  CpuInfo* = &"{hostOS}-{hostCPU}/Nim-{NimVersion}"

  ClientId* = &"{NimbusName}/{FullVersionStr}/{CpuInfo}"

  ShortClientId* = NimbusName & "/" & FullVersionStr

func keccakBackend*(): string =
  ## How Keccak permutes groups of states, as leanSPHINCS hashes them.
  ## Checked at run time: `--version` shows what this CPU uses.
  if hasAvx2():
    "four states at once, with AVX2"
  elif hasSha3():
    "two states at once, with ARM64's SHA3 instructions"
  else:
    "one state at a time"

nec_version.set(1, labelValues = [FullVersionStr, GitRevision])
