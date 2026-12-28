2026-12-27 v26.12.0
===================

The Nimbus Ethereum client `v26.12.0` and verified proxy are `high-urgency` for all of mainnet, Hoodi, and Sepolia due to scheduling soft forks on 2027-01-07 around 06:30 UTC to temporarily disable attester slashings per EIP-8560. It also schedules Glamsterdam on mainnet at 2027-01-26 02:40:23 UTC. Nimbus Ethereum client users on any of mainnet, Hoodi, or Sepolia must update to v26.12.0 or later by 2027-01-07 to continue participating on those chains.

### Improvements

- Schedule Glamsterdam on mainnet:
  https://github.com/status-im/nimbus-eth1/pull/5403
  https://github.com/status-im/nimbus-eth1/pull/5430

- Verify the blob sidecar after the cheaper admission checks:
  https://github.com/status-im/nimbus-eth1/pull/5283

- Add Parity trace API:
  https://github.com/status-im/nimbus-eth1/pull/4993

- Drop transaction gossip undecoded while syncing:
  https://github.com/status-im/nimbus-eth1/pull/5337

- Add `eth_getHeaderByHash` and `eth_getHeaderByNumber`:
  https://github.com/status-im/nimbus-eth1/pull/5410

- Enable the parallel state root computation by default:
  https://github.com/status-im/nimbus-eth1/pull/5284

- Log percentage progress for the parallel state root computation:
  https://github.com/status-im/nimbus-eth1/pull/5273

- Limit pool lookups in `GetPooledTransactions`:
  https://github.com/status-im/nimbus-eth1/pull/5351

- Use jemalloc on Linux:
  https://github.com/status-im/nimbus-eth1/pull/5274

- Reject snap sync range proofs that do not cover the returned items:
  https://github.com/status-im/nimbus-eth1/pull/5243

### Fixes

- Accept payloads from before Shanghai in `engine_newPayloadV2`:
  https://github.com/status-im/nimbus-eth1/pull/5416

- Cap `eth_estimateGas` at the EIP-7825 gas limit:
  https://github.com/status-im/nimbus-eth1/pull/5275

- Look up transactions on the fork choice head:
  https://github.com/status-im/nimbus-eth1/pull/5404

- Fix size of the header read from baked-in genesis states:
  https://github.com/status-im/nimbus-eth1/pull/5382

- Align `eth_getProof` with execution APIs:
  https://github.com/status-im/nimbus-eth1/pull/5024

- Do not serve `eth_feeHistory` from replaced blocks after a reorg:
  https://github.com/status-im/nimbus-eth1/pull/5405

- Take `eth_feeHistory` rewards from the gas used in the receipts:
  https://github.com/status-im/nimbus-eth1/pull/5414

- Clamp getPayloadBodiesV1/V2 to `headNumber` rather than `latestNumber`:
  https://github.com/status-im/nimbus-eth1/pull/5394

- Accept cell proofs in `eth_sendTransaction`:
  https://github.com/status-im/nimbus-eth1/pull/5421

- Return the listener state from `net_listening`:
  https://github.com/status-im/nimbus-eth1/pull/5419

- Run `eth_createAccessList` in the same context as `eth_call`:
  https://github.com/status-im/nimbus-eth1/pull/5411

- Return error code 3 for reverts without data:
  https://github.com/status-im/nimbus-eth1/pull/5408

- Don't run `eth_call` and `eth_createAccessList` on the base state for older blocks:
  https://github.com/status-im/nimbus-eth1/pull/5389

2026-12-01 v0.4.5
=================

The Nimbus Ethereum client `v0.4.5` beta and verified proxy are `high-urgency` for Hoodi, due to scheduling its Glamsterdam fork activation, and `low-urgency` for other networks.

### Improvements

- Schedule Hoodi Glamsterdam activation:
  https://github.com/status-im/nimbus-eth1/pull/5231
  https://github.com/status-im/nimbus-eth1/pull/5233

- Add checkpoint storage to verified proxy:
  https://github.com/status-im/nimbus-eth1/pull/5103

- Parallelize storage root computation:
  https://github.com/status-im/nimbus-eth1/pull/5224

- Optimize BAL prefetching with a thread pool:
  https://github.com/status-im/nimbus-eth1/pull/5216

- Increase EVM opcode performance by up to 5x:
  https://github.com/status-im/nimbus-eth1/pull/5139

### Fixes

- Store transaction fee fields with full 256-bit precision:
  https://github.com/status-im/nimbus-eth1/pull/5160

- Reject transactions whose sender cannot pay their maximum cost:
  https://github.com/status-im/nimbus-eth1/pull/5218

- Align fork requirements of engine API endpoints with spec:
  https://github.com/status-im/nimbus-eth1/pull/5197

- Reject `eth_call` gas limits below intrinsic gas or calldata floor:
  https://github.com/status-im/nimbus-eth1/pull/5206

- Reject numerically out-of-range JWT `iat` claims:
  https://github.com/status-im/nimbus-eth1/pull/5214

2026-10-24 v0.4.4
=================

The Nimbus Ethereum client `v0.4.4` beta and verified proxy are `high-urgency` for Hoodi, due to unscheduling its Glamsterdam fork activation per https://blog.ethereum.org/2026/10/22/glamsterdam-hoodi-delay and `low-urgency` for other networks.

### Improvements

- Unschedule Hoodi Glamsterdam activation:
  https://github.com/status-im/nimbus-eth1/pull/5059
  https://github.com/status-im/nimbus-eth1/pull/5065

- Map consensus QUIC port during NAT setup:
  https://github.com/status-im/nimbus-eth1/pull/5052

- Add `--with-state-root` option to importing:
  https://github.com/status-im/nimbus-eth1/pull/4853

- Cap incoming connections at two thirds of max-peers:
  https://github.com/status-im/nimbus-eth1/pull/4972

- Optimize `CREATE` opcode:
  https://github.com/status-im/nimbus-eth1/pull/5058

- Optimize jumpdest position calculation:
  https://github.com/status-im/nimbus-eth1/pull/4998

- Add Glamsterdam header support to verified proxy:
  https://github.com/status-im/nimbus-eth1/pull/4984

- Add block processing duration metrics:
  https://github.com/status-im/nimbus-eth1/pull/5056

### Fixes

- Update CA certificate store to remove eMudhra certificates:
  https://github.com/status-im/nimbus-eth1/pull/5063

- Fix improper rejection of transaction signatures:
  https://github.com/status-im/nimbus-eth1/pull/5028

- Detect header mismatch during beacon sync:
  https://github.com/status-im/nimbus-eth1/pull/5029

- Fix potential crash in decoding EVM revert reasons:
  https://github.com/status-im/nimbus-eth1/pull/5025

- Track slot number in verified proxy EVM state:
  https://github.com/status-im/nimbus-eth1/pull/5018

- Increase BAL retention window:
  https://github.com/status-im/nimbus-eth1/pull/4815

- Fix Nix remote build examples:
  https://github.com/status-im/nimbus-eth1/pull/4987

2026-10-17 v0.4.3
=================

The Nimbus Ethereum client `v0.4.3` beta and verified proxy are `high-urgency` for Hoodi, due to its 26th October Glamsterdam fork activation, and `low-urgency` for other networks.

### Improvements

- Schedule Hoodi Glamsterdam activation:
  https://github.com/status-im/nimbus-eth1/pull/4938
  https://github.com/status-im/nimbus-eth1/pull/5001

- Implement asynchronous block building:
  https://github.com/status-im/nimbus-eth1/pull/4512

- Avoid spinning on packing transactions into already-nearly-full payloads:
  https://github.com/status-im/nimbus-eth1/pull/4885

- Optimize log-heavy block processing by 10%:
  https://github.com/status-im/nimbus-eth1/pull/4924

- Optimize building block access lists:
  https://github.com/status-im/nimbus-eth1/pull/4931

- Optimize block access list tracking:
  https://github.com/status-im/nimbus-eth1/pull/4940

- Optimize logs bloom computation:
  https://github.com/status-im/nimbus-eth1/pull/4906

- Ensure `finalized` tag enforced throughout verified proxy:
  https://github.com/status-im/nimbus-eth1/issues/4751

- Implement `eth_baseFee`:
  https://github.com/status-im/nimbus-eth1/pull/4913

### Fixes

- Fix `eth_getPayloadBodiesByHashV2` returning empty block access list for blocks without withdrawals:
  https://github.com/status-im/nimbus-eth1/pull/4890

- Default omitted block parameter to `latest` in state queries:
  https://github.com/status-im/nimbus-eth1/pull/4907

- Default omitted block parameter to `latest` in `eth_call`, `eth_estimateGas`, and `eth_createAccessList`:
  https://github.com/status-im/nimbus-eth1/pull/4922

- Reject `eth_getLogs` ranges beyond head as invalid params:
  https://github.com/status-im/nimbus-eth1/pull/4910

- Report `eth_call` execution failures as errors:
  https://github.com/status-im/nimbus-eth1/pull/4911

- Execute `eth_call` and `eth_executeGas` in the requested block context:
  https://github.com/status-im/nimbus-eth1/pull/4912

- Reject an empty `eth_getStorageValues` request:
  https://github.com/status-im/nimbus-eth1/pull/4917

- Skip empty log packing in parallel transaction execution:
  https://github.com/status-im/nimbus-eth1/pull/4905

- Fix `gasPrice` and `yParity` in RPC transaction objects:
  https://github.com/status-im/nimbus-eth1/pull/4908

- Report RLP-encoded length as block size in RPC:
  https://github.com/status-im/nimbus-eth1/pull/4909

- Fix shutdown crash:
  https://github.com/status-im/nimbus-eth1/pull/4948

2026-09-29 v0.4.2
=================

The Nimbus Ethereum client `v0.4.2` beta and Nimbus verified proxy are `high-urgency` for Sepolia, due to its 6th October Glamsterdam fork activation, and `low-urgency` for other networks. The unified client and consensus client components also support QUIC, which might require additional network configuration.

### Improvements

- Schedule Sepolia Glamsterdam activation:
  https://github.com/status-im/nimbus-eth1/pull/4836
  https://github.com/status-im/nimbus-eth1/pull/4838

- Improve INFO logging:
  https://github.com/status-im/nimbus-eth1/pull/4857

- Use cached code for `CREATE` and `CREATE2`-based deployments:
  https://github.com/status-im/nimbus-eth1/pull/4779

### Fixes

- Fix Sepolia fork id:
  https://github.com/status-im/nimbus-eth1/pull/4807

- Fix unbounded peer count:
  https://github.com/status-im/nimbus-eth1/pull/4748

- Use shared NAT config for the light unified client:
  https://github.com/status-im/nimbus-eth1/pull/4823

- Fix requests for blocks created before verified proxy launch:
  https://github.com/status-im/nimbus-eth1/pull/4837

- Fix verified proxy pending or unknown transaction downscoring:
  https://github.com/status-im/nimbus-eth1/pull/4834

2026-09-13 v0.4.1
=================

The Nimbus Ethereum client `v0.4.1` beta and Nimbus verified proxy are `medium-urgency` releases which improve performance and compatibility. The unified client supports a `--light` parameter which runs a light consensus layer with a full execution layer, while a new `lightClient` subcommand provides standalone access to the consensus layer light client.

### Improvements

- Support Web3 API `pending` block tag:
  https://github.com/status-im/nimbus-eth1/pull/4687

- More compatible verified proxy encoding and decoding:
  https://github.com/status-im/nimbus-eth1/pull/4740

- Optimize state root computation by 20%:
  https://github.com/status-im/nimbus-eth1/pull/4709

- Decrease EVM performance overhead 15% across opcodes and precompiles:
  https://github.com/status-im/nimbus-eth1/pull/4626

- Double Keccak hashing-related speed, including of the `KECCAK256` opcode:
  https://github.com/status-im/nimbus-eth1/pull/4590

- Decrease devp2p blob-handling time by 99%:
  https://github.com/status-im/nimbus-eth1/pull/4594

- Improve performance by caching transaction sender recovery:
  https://github.com/status-im/nimbus-eth1/pull/4607

- Avoid non-uniformly distributed Ethereum address slowdowns:
  https://github.com/status-im/nimbus-eth1/pull/4612

- Update engine_getClientVersionV1 identification code to `NE`:
  https://github.com/status-im/nimbus-eth1/pull/4447

### Fixes

- Close unified client databases properly at exit:
  https://github.com/status-im/nimbus-eth1/pull/4630

- Fix unified client hang at shutdown:
  https://github.com/status-im/nimbus-eth1/pull/4629

- Clearer eth_estimateGas error messages:
  https://github.com/status-im/nimbus-eth1/pull/4764

- Increase accuracy of engine_newPayload response rejections:
  https://github.com/status-im/nimbus-eth1/pull/4651

- Return correct engine API error code for incorrect PayloadAttributes versions:
  https://github.com/status-im/nimbus-eth1/pull/4658

- Fix verified proxy fee handling:
  https://github.com/status-im/nimbus-eth1/pull/4741

- Fix verified proxy Go transport bindings:
  https://github.com/status-im/nimbus-eth1/pull/4772

2026-07-29 v0.4.0
=================

The Nimbus Ethereum client `0.4.0` beta, along with the Nimbus verified proxy, are `medium-urgency` releases which improve performance, stability, and observability, as well as expanding verified proxy Web3 API coverage. This release marks the transition for the unified and execution clients from alpha to beta, reflecting increased suitability for testing and deployment.

### Improvements

- Propagate mempool transactions:
  https://github.com/status-im/nimbus-eth1/pull/4487

- Add verified proxy `eth_chainId` Web3 API support:
  https://github.com/status-im/nimbus-eth1/pull/4501

- Add verified proxy `eth_syncing` Web3 API support:
  https://github.com/status-im/nimbus-eth1/pull/4375

- Enable unified client custom network support:
  https://github.com/status-im/nimbus-eth1/pull/4449

- Add engine API and transaction pool metrics:
  https://github.com/status-im/nimbus-eth1/pull/4183
  https://github.com/status-im/nimbus-eth1/pull/4418

- Use EIP-2935 to allow verified proxy to serve wider block range:
  https://github.com/status-im/nimbus-eth1/pull/4530

- Simplify peer discovery configuration:
  https://github.com/status-im/nimbus-eth1/pull/4454

- Make transaction pool churn more consistent:
  https://github.com/status-im/nimbus-eth1/pull/4460

- Detect and fix certain database corruption:
  https://github.com/status-im/nimbus-eth1/pull/4581

- Optimize `MODEXP` precompile:
  https://github.com/status-im/nimbus-eth1/pull/4519
  https://github.com/status-im/nimbus-eth1/pull/4522
  https://github.com/status-im/nimbus-eth1/pull/4562

- Optimize `P256VERIFY` precompile:
  https://github.com/status-im/nimbus-eth1/pull/4521

- Optimize EIP-2537 precompiles:
  https://github.com/status-im/nimbus-eth1/pull/4547
  https://github.com/status-im/nimbus-eth1/pull/4577

- Optimize EIP-197 alt_bn128 pairing check precompile:
  https://github.com/status-im/nimbus-eth1/pull/4564

- Optimize arithmetic EVM opcodes:
  https://github.com/status-im/nimbus-eth1/pull/4549
  https://github.com/status-im/nimbus-eth1/pull/4560
  https://github.com/status-im/nimbus-eth1/pull/4572

- Optimize `PREVRANDAO` EVM opcode:
  https://github.com/status-im/nimbus-eth1/pull/4538

- Optimize EIP-152 `BLAKE2f` compression function precompile:
  https://github.com/status-im/nimbus-eth1/pull/4576

### Fixes

- Fix Discovery v5 ENR RLP encoding:
  https://github.com/status-im/nimbus-eth1/pull/4575

- Skip malformed bootstrap nodes:
  https://github.com/status-im/nimbus-eth1/pull/4515

- Avoid syncer stalls with concurrent block importing:
  https://github.com/status-im/nimbus-eth1/issues/4537

- Fix `eth_estimateGas` in presence of `CREATE2`:
  https://github.com/status-im/nimbus-eth1/pull/4475

- Fix crash in scenario with multiple unfinalized heads:
  https://github.com/status-im/nimbus-eth1/pull/4334

- Fix transaction pool-related crash:
  https://github.com/status-im/nimbus-eth1/pull/4413

2026-06-15 v0.3.1
=================

The Nimbus Ethereum client `v0.3.1` alpha, along with the Nimbus Verified Proxy, are `medium-urgency` releases which add WASM, JS, and Go bindings to the Verified Proxy and enable EIP-4444 block pruning on the execution and unified client.

### Improvements

- Enable EIP-4444 block history pruning:
  https://github.com/status-im/nimbus-eth1/pull/3953

- Implement WASM/JS bindings for verified proxy:
  https://github.com/status-im/nimbus-eth1/pull/4010

- Add verified proxy P2P backend:
  https://github.com/status-im/nimbus-eth1/pull/4208

- Support verified proxy relaying transactions to private mempools:
  https://github.com/status-im/nimbus-eth1/pull/4033

- Implement verified proxy Go bindings:
  https://github.com/status-im/nimbus-eth1/pull/4200
  https://github.com/status-im/nimbus-eth1/pull/4252

- Implement eth_getStorageValues:
  https://github.com/status-im/nimbus-eth1/pull/4146

- Improve verified proxy eth_feeHistory support:
  https://github.com/status-im/nimbus-eth1/pull/4037

- Improve execution and unified client eth_getLogs performance:
  https://github.com/status-im/nimbus-eth1/pull/4191

- Improve execution and unified client eth_getTransactionReceipt performance:
  https://github.com/status-im/nimbus-eth1/pull/4186

### Fixes

- Improve block fill rate of transactions:
  https://github.com/status-im/nimbus-eth1/pull/4143

- Fix execution and unified client eth_getLogs filtering:
  https://github.com/status-im/nimbus-eth1/pull/4237

- Fix execution and unified client debug-namespace web3 endpoints:
  https://github.com/status-im/nimbus-eth1/pull/4069

2026-03-02 v0.3.0
=================

The Nimbus Ethereum client `v0.3.0` alpha, along with the Nimbus verified Proxy, are `medium-urgency` releases which introduce a single combined binary for both the consensus and execution layers, along with a unified client interface to both consensus and execution layers; more detail on this at https://blog.nimbus.team/the-nimbus-unified-client/

### Improvements

- Provide the Nimbus client as a single binary:
  https://github.com/status-im/nimbus-eth1/pull/3966

- Provide multiarch images for the Nimbus single binary:
  https://github.com/status-im/nimbus-eth1/pull/3988

- Provide a C API for verified proxy:
  https://github.com/status-im/nimbus-eth1/pull/3745

- Support multiple Web3 endpoints for verified proxy:
  https://github.com/status-im/nimbus-eth1/pull/3891

- Support multiple frontends for verified proxy:
  https://github.com/status-im/nimbus-eth1/pull/4000

- Support by the verified proxy to download blocks in parallel:
  https://github.com/status-im/nimbus-eth1/pull/3892

- Support getBlobsV3 in execution and unified client:
  https://github.com/status-im/nimbus-eth1/pull/3893

### Fixes

- Avoid startup issues with corrupt databases:
  https://github.com/status-im/nimbus-eth1/pull/4023

2025-11-03 v0.2.2
=================

The Nimbus EL `v0.2.2` alpha is a `high-urgency` release for the impending Fusaka fork and `low-urgency` for the Hoodi and Sepolia testnets.

### Improvements

- Improve performance of certain addition, multiplication, and pairing precompiles by 80+%:
  https://github.com/status-im/nimbus-eth1/pull/3747

- Dynamically adjust block persistence batch sizes to safely maximize throughput:
  https://github.com/status-im/nimbus-eth1/pull/3750

- Optimize Portal database pruning performance by 150x:
  https://github.com/status-im/nimbus-eth1/pull/3753

- Optimize Osaka modExpFee calculation:
  https://github.com/status-im/nimbus-eth1/pull/3784

- Add support for runtime ChainId in Portal ENR field:
  https://github.com/status-im/nimbus-eth1/pull/3749

### Fixes

- Fix segfault when processing bad block:
  https://github.com/status-im/nimbus-eth1/pull/3733

- Fix crash while syncing:
  https://github.com/status-im/nimbus-eth1/pull/3751

- Fix segfault when database directory is locked or in use:
  https://github.com/status-im/nimbus-eth1/pull/3736

- Fix secp256r1 verification in certain cases:
  https://github.com/status-im/nimbus-eth1/pull/3759

- Fix forkId compatibility according to EIP-2124 and EIP-6122:
  https://github.com/status-im/nimbus-eth1/pull/3803

- Fix Portal bridge crash when JSON-RPC methods not available:
  https://github.com/status-im/nimbus-eth1/pull/3785

- Fix out-of-order execution client launch logging:
  https://github.com/status-im/nimbus-eth1/pull/3728

2025-09-26 v0.2.1
=================

The Nimbus EL `v0.2.1` alpha is a `high-urgency` release for the Hoodi, Sepolia, and Holesky testnets, due to their impending Fusaka forks. There are no Verified Proxy changes since `v0.2.0`.

### Improvements

- Improve block processing speed by 6x:
  https://github.com/status-im/nimbus-eth1/pull/3717

- Support stateless block execution:
  https://github.com/status-im/nimbus-eth1/pull/3683

- Improve precompile error-related logging:
  https://github.com/status-im/nimbus-eth1/pull/3718

### Fixes

- Prevent potential database corruption:
  https://github.com/status-im/nimbus-eth1/pull/3705

- Fix crash relating to shutting down while syncing:
  https://github.com/status-im/nimbus-eth1/pull/3695
