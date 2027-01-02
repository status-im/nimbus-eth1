# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [], gcsafe.}

import
  std/[options, strutils, os, uri, net],
  chronos/transports/common,
  chronicles,
  confutils,
  confutils/defs,
  confutils/std/net as confnet,
  confutils/toml/defs as tomldefs,
  confutils/json/defs as jsdefs,
  json_serialization/std/net as jsnet,
  toml_serialization/std/net as tomlnet,
  results,
  beacon_chain/buildinfo,
  beacon_chain/nimbus_binary_common,
  toml_serialization,
  eth/[common, net/nat, net/nat_toml],
  ./networking/[bootnodes, peer_pool],
  ./[constants, compile_info, version_info],
  ./common/chain_config,
  ./common/chain_config_loader,
  ./db/opts

export net, defs, jsdefs, jsnet, nat_toml, nimbus_binary_common, options

const NimbusCopyright* =
  "Copyright (c) 2018-" & compileYear & " Status Research & Development GmbH"

func getLogLevels(): string =
  var logLevels: seq[string]
  for level in LogLevel:
    if level < enabledLogLevel:
      continue
    logLevels.add($level)
  join(logLevels, ", ")

const
  defaultExecutionPort*    = 30303
  defaultMetricsServerPort = 9093
  defaultHttpPort          = 8545
  # https://github.com/ethereum/execution-apis/blob/v1.0.0-beta.4/src/engine/authentication.md#jwt-specifications
  defaultEngineApiPort*    = 8551
  defaultAdminListenAddress = (static parseIpAddress("127.0.0.1"))
  defaultAdminListenAddressDesc = $defaultAdminListenAddress & ", meaning local host only"
  logLevelDesc = getLogLevels()
  defaultParallelStateRootComputation* = true
  defaultParallelSenderRecovery* = true
  defaultOptimisticStatePrefetch* = false
  defaultBalStatePrefetch* = false
  defaultBalStatePrefetchWorkers* = 0
  defaultBalStatePrefetchWarmWrites* = true
  maxBalStatePrefetchWorkers* = 64
  defaultBalParallelExecution* = false
  defaultBalPruning* = true

template defaultListenAddress(): IpAddress =
  getAutoAddress(Port(0)).toIpAddress()

template defaultListenAddressDesc(): string =
  $defaultListenAddress() & ", meaning all network interfaces"

type
  NimbusCmd* {.pure.} = enum
    executionClient
    `import`

  RpcFlag* {.pure.} = enum
    ## RPC flags
    Eth                           ## enable eth_ set of RPC API
    Debug                         ## enable debug_ set of RPC API
    Admin                         ## enable admin_ set of RPC API
    Testing                       ## enable testing_ set of RPC API
    Trace                         ## enable trace_ set of RPC API

  ExecutionClientConf* = object
    ## Main configuration for the execution client - when updating, coordinate
    ## options shared with other executables (logging, metrics etc)
    configFile* {.
      separator: "ETHEREUM OPTIONS:"
      desc: "Loads the configuration from a TOML file"
      name: "config-file" .}: Option[InputFile]

    dataDirFlag* {.
      desc: "The directory where nimbus will store all blockchain data"
      abbr: "d"
      name: "data-dir" .}: Option[OutDir]

    era1DirFlag* {.
      desc: "Directory for era1 archive (pre-merge history)"
      defaultValueDesc: "<data-dir>/era1"
      name: "era1-dir" .}: Option[OutDir]

    eraDirFlag* {.
      desc: "Directory for era archive (post-merge history)"
      defaultValueDesc: "<data-dir>/era"
      name: "era-dir" .}: Option[OutDir]

    ereDirFlag* {.
      desc: "Directory for ere archive (full execution history)"
      defaultValueDesc: "<data-dir>/ere"
      name: "ere-dir" .}: Option[OutDir]

    keyStoreDirFlag* {.
      desc: "Load one or more keystore files from this directory"
      defaultValueDesc: "inside datadir"
      abbr: "k"
      name: "key-store" .}: Option[OutDir]

    importKey* {.
      desc: "Import unencrypted 32 bytes hex private key from a file"
      defaultValue: ""
      abbr: "e"
      name: "import-key" .}: InputFile

    trustedSetupFile* {.
      hidden
      desc: "Alternative EIP-4844 trusted setup file"
      defaultValue: none(string)
      defaultValueDesc: "Baked in trusted setup"
      name: "debug-trusted-setup-file" .}: Option[string]

    extraData* {.
      separator: "\pPAYLOAD BUILDING OPTIONS:"
      desc: "Value of extraData field when building an execution payload(max 32 bytes)"
      defaultValue: ShortClientId
      name: "extra-data" .}: string

    gasLimit* {.
      desc: "Desired gas limit when building an execution payload"
      defaultValue: none(uint64)
      name: "gas-limit" .}: Option[uint64]

    # https://eips.ethereum.org/EIPS/eip-7872
    maxBlobs* {.
      desc: "EIP-7872 maximum blobs used when building a local payload"
      name: "max-blobs" .}: Option[uint8]

    # https://ethereum.org/developers/docs/networks/#ethereum-testnets
    network {.
      desc: "Name or id number of Ethereum network"
      longDesc:
        "- mainnet/1       : Ethereum main network\n" &
        "- sepolia/11155111: Testnet for smart contract testing\n" &
        "- hoodi/560048    : Testnet for staking and hard forks\n" &
        "- custom/path     : /path/to/genesis-or-network-configuration.json\n" &
        "Both --network: name/path --network:id can be set at the same time to override network id number"
      defaultValue: @[] # the default value is set in makeConfig
      defaultValueDesc: "mainnet(1)"
      abbr: "i"
      name: "network" .}: seq[string]

    logLevel* {.
      separator: "\pLOGGING AND DEBUGGING OPTIONS:"
      desc: "Sets the log level for process and topics (" & logLevelDesc & ")"
      defaultValue: "INFO"
      name: "log-level" .}: string

    logFormat* {.
      desc: "Choice of log format (auto, colors, nocolors, json)"
      defaultValueDesc: "auto"
      defaultValue: StdoutLogKind.Auto
      name: "log-format" .}: StdoutLogKind

    metricsEnabled* {.
      desc: "Enable the built-in metrics HTTP server"
      defaultValue: false
      name: "metrics" .}: bool

    metricsPort* {.
      desc: "Listening port of the built-in metrics HTTP server"
      defaultValue: defaultMetricsServerPort
      name: "metrics-port" .}: Port

    metricsAddress* {.
      desc: "Listening IP address of the built-in metrics HTTP server"
      defaultValue: defaultAdminListenAddress
      defaultValueDesc: defaultAdminListenAddressDesc
      name: "metrics-address" .}: IpAddress

    bootstrapNodes {.
      separator: "\pNETWORKING OPTIONS:"
      desc: "Specifies one or more bootstrap nodes (ENR) to use when connecting to the network. " &
            "Alias = el-bootstrap-node"
      defaultValue: @[]
      defaultValueDesc: ""
      abbr: "b"
      name: "bootstrap-node" .}: seq[string]

    elBootstrapNodes {.
      hidden
      desc: "alias to bootstrap-node"
      defaultValue: @[]
      defaultValueDesc: ""
      name: "el-bootstrap-node" .}: seq[string]

    bootstrapFile {.
      desc: "Specifies a file of bootstrap Ethereum network addresses (ENR). " &
            "Both line delimited or YAML format are supported. Alias = el-bootstrap-file"
      defaultValue: ""
      name: "bootstrap-file" .}: InputFile

    elBootstrapFile {.
      hidden
      desc: "alias to bootstrap-file"
      defaultValue: ""
      name: "el-bootstrap-file" .}: InputFile

    staticPeers {.
      desc: "Connect to one or more trusted peers(ENR or enode URL)"
      defaultValue: @[]
      defaultValueDesc: ""
      name: "static-peers" .}: seq[string]

    staticPeersFile {.
      desc: "Specifies a file of trusted peers addresses(ENR or enode URL). " &
            "Both line delimited or YAML format are supported"
      defaultValue: ""
      name: "static-peers-file" .}: InputFile

    reconnectMaxRetry* {.
      desc: "Specifies max number of retries if static peers disconnected/not connected. " &
            "0 = infinite."
      defaultValue: 0
      name: "reconnect-max-retry" .}: int

    reconnectInterval* {.
      desc: "Interval in seconds before next attempt to reconnect to static peers. Min 5 seconds."
      defaultValue: 15
      name: "reconnect-interval" .}: int

    listenAddress* {.
      desc: "Listening IP address for Ethereum P2P and Discovery traffic"
      defaultValue: defaultListenAddress
      defaultValueDesc: defaultListenAddressDesc
      name: "listen-address" .}: IpAddress

    tcpPort* {.
      desc: "Ethereum P2P network listening TCP port"
      defaultValue: defaultExecutionPort
      name: "tcp-port" .}: Port

    udpPortFlag* {.
      desc: "Ethereum P2P network listening UDP port"
      defaultValueDesc: "default to --tcp-port"
      name: "udp-port" .}: Option[Port]

    maxPeersOpt {.
      desc: "Maximum number of peers to connect to"
      defaultValue: none(int)
      defaultValueDesc: $defaultMaxPeers
      name: "max-peers" .}: Option[int]

    elMaxPeersOpt {.
      hidden
      desc: "alias to max-peers"
      defaultValue: none(int)
      name: "el-max-peers" .}: Option[int]

    nat* {.
      desc: "Specify method to use for determining public address. " &
            "Must be one of: any, none, upnp, pmp, extip:<IP>"
      defaultValue: NatConfig(hasExtIp: false, nat: NatAny)
      defaultValueDesc: "any"
      name: "nat" .}: NatConfig

    discv5* {.
      desc: "Enable peer discovery. When disabled, peers must be added manually"
      defaultValue: true
      name: "discv5" .}: bool

    netKey* {.
      desc: "P2P ethereum node (secp256k1) private key (random, path, hex)"
      longDesc:
        "- random: generate random network key for this node instance\n" &
        "- path  : path to where the private key will be loaded or auto generated\n" &
        "- hex   : 32 bytes hex of network private key"
      defaultValue: "random"
      name: "net-key" .}: string

    agentString* {.
      desc: "Node agent string which is used as identifier in network"
      defaultValue: ClientId
      name: "agent-string" .}: string

    numThreads* {.
      separator: "\pPERFORMANCE OPTIONS",
      defaultValue: 0,
      desc: "Number of worker threads (\"0\" = use as many threads as there are CPU cores available)"
      name: "num-threads" .}: int

    persistBatchSize* {.
      hidden
      defaultValue: 4'u64
      name: "debug-persist-batch-size" .}: uint64

    dynamicBatchSize* {.
      hidden
      defaultValue: false
      name: "debug-dynamic-batch-size" .}: bool

    rocksdbMaxOpenFiles {.
      hidden
      defaultValue: defaultMaxOpenFiles
      name: "debug-rocksdb-max-open-files".}: int

    rocksdbWriteBufferSize {.
      hidden
      defaultValue: defaultWriteBufferSize
      name: "debug-rocksdb-write-buffer-size".}: int

    rocksdbRowCacheSize {.
      hidden
      defaultValue: defaultRowCacheSize
      name: "debug-rocksdb-row-cache-size".}: int

    rocksdbBlockCacheSize {.
      hidden
      defaultValue: defaultBlockCacheSize
      name: "debug-rocksdb-block-cache-size".}: int

    rocksdbBlockCacheType {.
      hidden
      defaultValue: defaultBlockCacheType
      name: "debug-rocksdb-block-cache-type" .}: RocksDbBlockCacheType

    rdbVtxCacheSize {.
      hidden
      defaultValue: defaultRdbVtxCacheSize
      name: "debug-rdb-vtx-cache-size".}: int

    rdbKeyCacheSize {.
      hidden
      defaultValue: defaultRdbKeyCacheSize
      name: "debug-rdb-key-cache-size".}: int

    rdbBranchCacheSize {.
      hidden
      defaultValue: defaultRdbBranchCacheSize
      name: "debug-rdb-branch-cache-size".}: int

    accLeafCacheSize {.
      hidden
      defaultValue: defaultAccLeafCacheSize
      desc: "Number of entries in the account leaf cache"
      name: "debug-acc-leaf-cache-size".}: int

    stoLeafCacheSize {.
      hidden
      defaultValue: defaultStoLeafCacheSize
      desc: "Number of entries in the storage leaf cache"
      name: "debug-sto-leaf-cache-size".}: int

    stoStaticLookup {.
      hidden
      defaultValue: defaultStoStaticLookup
      desc: "Resolve storage slot lookups through the storage trie's static vids"
      name: "debug-sto-static-lookup".}: bool

    rdbPrintStats {.
      hidden
      desc: "Print RDB statistics at exit"
      name: "debug-rdb-print-stats".}: bool

    rewriteDatadirId* {.
      hidden
      desc: "Skip checking that the genesis block matches the selected network"
      name: "debug-rewrite-datadir-id".}: bool

    migrateCode* {.
      hidden
      defaultValue: true
      desc: "Rewrite legacy contract code records at startup so that they " &
        "include the jump destination bitmap"
      name: "debug-migrate-code".}: bool

    aristoDbMaxSnapshots* {.
      hidden
      defaultValue: defaultMaxSnapshots
      name: "debug-aristo-db-max-snapshots" .}: int

    debugParallel* {.
      hidden
      defaultValue: none(bool)
      desc: "Enable or disable all parallel features, overriding the " &
        "individual parallel feature flags"
      name: "debug-parallel".}: Option[bool]

    parallelStateRootComputationFlag* {.
      hidden
      defaultValue: defaultParallelStateRootComputation
      desc: "Compute state root in parallel using multiple threads"
      name: "debug-parallel-state-root".}: bool

    parallelSenderRecoveryFlag* {.
      hidden
      defaultValue: defaultParallelSenderRecovery
      desc: "Recover transaction senders in parallel on background threads"
      name: "debug-parallel-sender-recovery".}: bool

    optimisticStatePrefetchFlag* {.
      hidden
      defaultValue: defaultOptimisticStatePrefetch
      desc: "Optimistically pre-execute block transactions on background " &
        "threads to warm DB caches"
      name: "debug-optimistic-state-prefetch".}: bool

    balStatePrefetchFlag* {.
      hidden
      defaultValue: defaultBalStatePrefetch
      desc: "Use the supplied block access list to prefetch state on " &
        "background threads to warm DB caches"
      name: "debug-bal-state-prefetch".}: bool

    balStatePrefetchWorkers* {.
      hidden
      defaultValue: defaultBalStatePrefetchWorkers
      desc: "Number of threads in the dedicated block access list state " &
        "prefetching thread pool (0 = twice the number of taskpool threads, " &
        "at most 64)"
      name: "debug-bal-state-prefetch-workers".}: int

    balStatePrefetchWarmWrites* {.
      hidden
      defaultValue: defaultBalStatePrefetchWarmWrites
      desc: "Warm the trie paths that a block writes to in a second pass " &
        "of the block access list state prefetch"
      name: "debug-bal-state-prefetch-warm-writes".}: bool

    balParallelExecutionFlag* {.
      hidden
      defaultValue: defaultBalParallelExecution
      desc: "Execute block transactions in parallel on background threads " &
        "using the supplied block access list"
      name: "debug-bal-parallel-execution".}: bool

    balPruning* {.
      hidden
      defaultValue: defaultBalPruning
      desc: "Prune block access lists which have fallen outside of the " &
        "retention period defined by EIP-7928"
      name: "debug-bal-pruning".}: bool

    eagerStateRootCheck* {.
      hidden
      desc: "Eagerly check state roots when syncing finalized blocks"
      name: "debug-eager-state-root".}: bool

    deserializeFcState* {.
      hidden
      defaultValue: true
      name: "debug-deserialize-fc-state" .}: bool

    statelessProvider* {.
      separator: "\pSTATELESS PROVIDER OPTIONS:"
      desc: "Enable the stateless provider. This turns on the features required" &
        " by stateless clients such as generation and storage of block witnesses" &
        " and serving these witnesses to peers over the p2p network."
      defaultValue: false
      name: "stateless-provider" .}: bool

    statelessWitnessValidation* {.
      hidden
      desc: "Enable full validation of execution witnesses."
      defaultValue: false
      name: "stateless-witness-validation" .}: bool

    case cmd* {.
      command
      defaultValue: NimbusCmd.executionClient .}: NimbusCmd

    of NimbusCmd.executionClient:
      httpPort* {.
        separator: "\pLOCAL SERVICES OPTIONS:"
        desc: "Listening port of the HTTP server(rpc, ws)"
        defaultValue: defaultHttpPort
        name: "http-port" .}: Port

      httpAddress* {.
        desc: "Listening IP address of the HTTP server(rpc, ws)"
        defaultValue: defaultAdminListenAddress
        defaultValueDesc: $defaultAdminListenAddressDesc
        name: "http-address" .}: IpAddress

      rpcEnabled* {.
        desc: "Enable the JSON-RPC server"
        defaultValue: false
        name: "rpc" .}: bool

      rpcApi {.
        desc: "Enable specific set of RPC API (available: eth, debug, admin, testing)"
        defaultValue: @[]
        defaultValueDesc: $RpcFlag.Eth
        name: "rpc-api" .}: seq[string]

      rpcGasCap* {.
        desc: "Gas cap for eth_call, eth_estimateGas, eth_createAccessList, trace_call and trace_callMany (0 = no cap)"
        defaultValue: DEFAULT_RPC_GAS_CAP
        name: "rpc-gas-cap" .}: GasInt

      wsEnabled* {.
        desc: "Enable the Websocket JSON-RPC server"
        defaultValue: false
        name: "ws" .}: bool

      wsApi {.
        desc: "Enable specific set of Websocket RPC API (available: eth, debug, admin, testing)"
        defaultValue: @[]
        defaultValueDesc: $RpcFlag.Eth
        name: "ws-api" .}: seq[string]

      historyExpiry* {.
        desc: "Enable the data from Portal Network"
        defaultValue: false
        name: "history-expiry" .}: bool

      historyExpiryLimit* {.
        hidden
        desc: "Limit the number of blocks to be kept in history"
        name: "debug-history-expiry-limit" .}: Option[BlockNumber]

      portalUrl* {.
        desc: "URL of the Portal JSON-RPC API"
        defaultValue: ""
        name: "portal-url" .}: string

      engineApiEnabled* {.
        desc: "Enable the Engine API"
        defaultValue: false
        name: "engine-api" .}: bool

      engineApiPort* {.
        desc: "Listening port for the Engine API(http and ws)"
        defaultValue: defaultEngineApiPort
        name: "engine-api-port" .}: Port

      engineApiAddress* {.
        desc: "Listening address for the Engine API(http and ws)"
        defaultValue: defaultAdminListenAddress
        defaultValueDesc: $defaultAdminListenAddressDesc
        name: "engine-api-address" .}: IpAddress

      engineApiWsEnabled* {.
        desc: "Enable the WebSocket Engine API"
        defaultValue: false
        name: "engine-api-ws" .}: bool

      allowedOrigins* {.
        desc: "Comma-separated list of domains from which to accept cross origin requests"
        defaultValue: @[]
        defaultValueDesc: "*"
        name: "allowed-origins" .}: seq[string]

      backgroundPruning* {.
        desc: "Enable background pruning of expired block bodies and receipts"
        defaultValue: false
        name: "prune" .}: bool

      # https://github.com/ethereum/execution-apis/blob/v1.0.0-beta.4/src/engine/authentication.md#key-distribution
      jwtSecret* {.
        desc: "Path to a file containing a 32 byte hex-encoded shared secret" &
          " needed for websocket authentication. By default, the secret key" &
          " is auto-generated."
        defaultValueDesc: "\"jwt.hex\" in the data directory (see --data-dir)"
        name: "jwt-secret" .}: Option[InputFile]

      jwtSecretValue* {.
        hidden
        desc: "Hex string with jwt secret"
        defaultValueDesc: "\"jwt.hex\" in the data directory (see --data-dir)"
        name: "debug-jwt-secret-value" .}: Option[string]

      snapSyncEnabled* {.
        desc: "Start syncing using the snap/2 protocol to be continued by" &
              " beacon syncing using the eth/xx protocol. Without this" &
              " option, a full beacon sync will be performed." &
              " Note that this option requires, that the underlying block" &
              " chain supports the Amsterdam fork. If not reached yet, the" &
              " syncer will hold and wait until reached." &
              # FIXME: The following text needs to be removed in time.
              " Currently, Amsterdam supporting networks are Sepolia, Hoodi," &
              " and soon Mainnet. Some specialised Devnets may support" &
              " Amsterdam, too."
        defaultValue: false
        name: "snap-sync" .}: bool

      snapSyncResume* {.
        hidden
        desc: "Experimental feature attempting to recover an interrupted" &
              " snap/2 session. This procedure is ignored if there is no" &
              " usable previous session."
        defaultValue: false
        name: "debug-snap-sync-resume" .}: bool

      snapServerEnabled* {.
        hidden
        desc: "Start the snap peer service. This is of no effect if snap sync" &
              " is enabled as this will also start the snap service."
        defaultValue: false
        name: "debug-snap-server" .}: bool

      beaconSyncTicker* {.
        hidden
        desc: "Activate periodic state message logger"
        defaultValue: false
        name: "debug-beacon-sync-ticker" .}: bool

      beaconSyncLoopInterval* {.
        hidden
        desc: "Replace the beacon sync daemon wait and the worker idle waits" &
              " by this interval in milliseconds (for testing)"
        name: "debug-beacon-sync-loop-interval" .}: Option[uint32]

      beaconSyncTarget* {.
        hidden
        desc: "Manually set the initial sync target specified by its 32 byte" &
              " block hash (e.g. as found on etherscan.io) represented by a" &
              " hex string"
        name: "debug-beacon-sync-target" .}: Option[string]

      beaconSyncTargetIsFinal* {.
        hidden
        defaultValue: false
        desc: "If the sync taget is finalised (e.g. as stated on" &
              " etherscan.io) this can be set here. For a non-finalised" &
              " manual sync target it is advisable to run this EL against a" &
              " CL which will result in a smaller memory footprint"
        name: "debug-beacon-sync-target-is-final".}: bool

      bootstrapBlocksFile* {.
        hidden
        desc: "Import RLP encoded block files before starting the client"
        defaultValue: @[]
        name: "debug-bootstrap-blocks-file" .}: seq[InputFile]

      bootstrapBlocksFinalized* {.
        hidden
        desc: "Treat bootstrap RLP imports as finalized chain segments"
        defaultValue: false
        name: "debug-bootstrap-finalized" .}: bool

    # We now load all the import specific configurations directly into  ExecutionClientConf
    of NimbusCmd.`import`:
      maxBlocks* {.
        desc: "Maximum number of blocks to import"
        defaultValue: uint64.high()
        name: "max-blocks" .}: uint64

      chunkSize* {.
        desc: "Number of blocks per database transaction"
        defaultValue: 8192
        name: "chunk-size" .}: uint64

      withStateRoot* {.
        desc: "Compute state root at the end of the import (instead of the first launch)"
        defaultValue: false
        name: "with-state-root".}: bool

      csvStats* {.
        hidden
        desc: "Save performance statistics to CSV"
        name: "debug-csv-stats".}: Option[string]

      # TODO validation and storage options should be made non-hidden when the
      #      UX has stabilised and era1 storage is in the app
      validation* {.
        hidden
        desc: "Enable per-chunk validation"
        defaultValue: false
        name: "debug-validation".}: bool

      fullValidation* {.
        hidden
        desc: "Enable full per-block validation (slow)"
        defaultValue: false
        name: "debug-full-validation".}: bool

      storeBodies* {.
        hidden
        desc: "Store block blodies in database"
        defaultValue: false
        name: "debug-store-bodies".}: bool

      # TODO this option should probably only cover the redundant parts, ie
      #      those that are in era1 files - era files presently do not store
      #      receipts
      storeReceipts* {.
        hidden
        desc: "Store receipts in database"
        defaultValue: false
        name: "debug-store-receipts".}: bool

      storeSlotHashes* {.
        hidden
        desc: "Store reverse slot hashes in database"
        defaultValue: false
        name: "debug-store-slot-hashes".}: bool

func parseHexOrDec256(p: string): UInt256 {.raises: [ValueError].} =
  if startsWith(p, "0x"):
    parse(p, UInt256, 16)
  else:
    parse(p, UInt256, 10)

func getName*(params: NetworkParams): string =
  params.networkId.name().valueOr:
    "custom-" & $params.networkId

proc dataDir*(config: ExecutionClientConf, params: NetworkParams): string =
  string config.dataDirFlag.get(OutDir defaultDataDir("", params.getName()))

proc keyStoreDir*(config: ExecutionClientConf, params: NetworkParams): string =
  string config.keyStoreDirFlag.get(OutDir config.dataDir(params) / "keystore")

func processList(v: string, o: var seq[string])
    =
  ## Process comma-separated list of strings.
  if len(v) > 0:
    for n in v.split({' ', ','}):
      if len(n) > 0:
        o.add(n)

iterator repeatingList(listOfList: openArray[string]): string =
  for strList in listOfList:
    var list = newSeq[string]()
    processList(strList, list)
    for item in list:
      yield item

func breakRepeatingList(listOfList: openArray[string], list: var seq[string]) =
  for strList in listOfList:
    processList(strList, list)

func breakRepeatingList(listOfList: openArray[string]): seq[string] =
  breakRepeatingList(listOfList, result)

func decOrHex(s: string): bool =
  const allowedDigits = Digits + HexDigits + {'x', 'X'}
  for c in s:
    if c notin allowedDigits:
      return false
  true

proc parseNetworkId(network: string): NetworkId =
  try:
    return parseHexOrDec256(network)
  except CatchableError:
    error "Failed to parse network id", id=network
    quit QuitFailure

proc parseNetworkParams(network: string): NetworkParams =
  case toLowerAscii(network)
  of "mainnet": networkParams(MainNet)
  of "sepolia": networkParams(SepoliaNet)
  of "hoodi"  : networkParams(HoodiNet)
  else:
    var params: NetworkParams
    if not loadNetworkParams(network, params):
      # `loadNetworkParams` have it's own error log
      quit QuitFailure
    params.custom = true
    params.networkId = params.config.chainId
    params

proc computeNetworkParams*(config: ExecutionClientConf): NetworkParams =
  if config.network.len == 0:
    # Default value if none is set
    return networkParams(MainNet)

  var
    params: Opt[NetworkParams]
    id: Opt[NetworkId]

  for network in config.network:
    if decOrHex(network):
      if id.isSome:
        warn "Network ID already set, ignore new value", id=network
        continue
      id = Opt.some parseNetworkId(network)
    else:
      if params.isSome:
        warn "Network configuration already set, ignore new value", network
        continue
      params = Opt.some parseNetworkParams(network)

  # WARNING: networkId and chainId are two distinct things
  # their usage should not be mixed in other places.
  # We only set networkId to chainId if networkId not set in cli and
  # network config is loaded from file.
  # If chainId is not defined in config file, it's ok because
  # zero means CustomNet
  if id.isNone and params.isNone:
    # Default value if none is set
    return networkParams(MainNet)
  elif id.isNone and params.isSome:
    id = Opt.some NetworkId(params.value.config.chainId)
  elif id.isSome and params.isNone:
    params = Opt.some networkParams(id.value)
  else:
    # Both id and params isSome
    params.value.config.chainId = id.value
    params.value.networkId = id.value

  params.expect("Network params exists")

proc getRpcFlags(api: openArray[string]): set[RpcFlag] =
  if api.len == 0:
    return {RpcFlag.Eth}

  for item in repeatingList(api):
    case item.toLowerAscii()
    of "eth": result.incl RpcFlag.Eth
    of "debug": result.incl RpcFlag.Debug
    of "admin": result.incl RpcFlag.Admin
    of "testing": result.incl RpcFlag.Testing
    of "trace": result.incl RpcFlag.Trace
    else:
      error "Unknown RPC API: ", name=item
      quit QuitFailure

proc getRpcFlags*(config: ExecutionClientConf): set[RpcFlag] =
  getRpcFlags(config.rpcApi)

proc getWsFlags*(config: ExecutionClientConf): set[RpcFlag] =
  getRpcFlags(config.wsApi)

proc getBootstrapNodes*(config: ExecutionClientConf, params: NetworkParams): BootstrapNodes =
  # Ignore builtin bootnodes if network is not builtin
  if not params.custom:
    if params.networkId == MainNet:
      getBootstrapNodes("mainnet", result).expect("no error")
    elif params.networkId == SepoliaNet:
      getBootstrapNodes("sepolia", result).expect("no error")
    elif params.networkId == HoodiNet:
      getBootstrapNodes("hoodi", result).expect("no error")

  var list = breakRepeatingList(config.bootstrapNodes)
  if config.elBootstrapNodes.len > 0:
    # Add el-bootstrap-node
    breakRepeatingList(config.elBootstrapNodes, list)
  parseBootstrapNodes(list, result).isOkOr:
    warn "Error when parsing bootstrap nodes", msg=error

  let bootstrapFile = if config.bootstrapFile.string.len > 0: config.bootstrapFile.string
                      elif config.elBootstrapFile.string.len > 0: config.elBootstrapFile.string
                      else: ""

  if bootstrapFile.len > 0:
    loadBootstrapNodes(bootstrapFile, result).isOkOr:
      warn "Error when parsing bootstrap nodes from file", msg=error, file=bootstrapFile

proc getStaticPeers*(config: ExecutionClientConf): BootstrapNodes =
  let list = breakRepeatingList(config.staticPeers)
  parseBootstrapNodes(list, result).isOkOr:
    warn "Error when parsing static peers", msg=error

  if config.staticPeersFile.string.len > 0:
    loadBootstrapNodes(config.staticPeersFile.string, result).isOkOr:
      warn "Error when parsing static peers from file", msg=error, file=config.staticPeersFile.string

func getAllowedOrigins*(config: ExecutionClientConf): seq[Uri] =
  for item in repeatingList(config.allowedOrigins):
    result.add parseUri(item)

func engineApiServerEnabled*(config: ExecutionClientConf): bool =
  config.engineApiEnabled or config.engineApiWsEnabled

func shareServerWithEngineApi*(config: ExecutionClientConf): bool =
  config.engineApiServerEnabled and
    config.engineApiPort == config.httpPort

func httpServerEnabled*(config: ExecutionClientConf): bool =
  config.wsEnabled or config.rpcEnabled

proc era1Dir*(config: ExecutionClientConf, params: NetworkParams): string =
  string config.era1DirFlag.get(OutDir config.dataDir(params) / "era1")

proc eraDir*(config: ExecutionClientConf, params: NetworkParams): string =
  string config.eraDirFlag.get(OutDir config.dataDir(params) / "era")

proc ereDir*(config: ExecutionClientConf, params: NetworkParams): string =
  string config.ereDirFlag.get(OutDir config.dataDir(params) / "ere")

func udpPort*(config: ExecutionClientConf): Port =
  config.udpPortFlag.get(config.tcpPort)

func parallelStateRootComputation*(config: ExecutionClientConf): bool =
  config.debugParallel.get(config.parallelStateRootComputationFlag)

func parallelSenderRecovery*(config: ExecutionClientConf): bool =
  config.debugParallel.get(config.parallelSenderRecoveryFlag)

func optimisticStatePrefetch*(config: ExecutionClientConf): bool =
  config.debugParallel.get(config.optimisticStatePrefetchFlag)

func balStatePrefetch*(config: ExecutionClientConf): bool =
  config.debugParallel.get(config.balStatePrefetchFlag)

func balParallelExecution*(config: ExecutionClientConf): bool =
  config.debugParallel.get(config.balParallelExecutionFlag)

func threadSafeCaches*(config: ExecutionClientConf): bool =
  (config.parallelSenderRecovery and config.optimisticStatePrefetch) or
    config.parallelStateRootComputation or
    config.balStatePrefetch or
    config.balParallelExecution

func parallelFeaturesEnabled*(config: ExecutionClientConf): bool =
  config.threadSafeCaches() or config.parallelSenderRecovery

func dbOptions*(config: ExecutionClientConf, noKeyCache = false): DbOptions =
  DbOptions.init(
    maxOpenFiles = config.rocksdbMaxOpenFiles,
    writeBufferSize = config.rocksdbWriteBufferSize,
    rowCacheSize = config.rocksdbRowCacheSize,
    blockCacheSize = config.rocksdbBlockCacheSize,
    rdbKeyCacheSize =
      if noKeyCache: 0 else: config.rdbKeyCacheSize,
    rdbVtxCacheSize = config.rdbVtxCacheSize,
    rdbBranchCacheSize =
      # The import command does not use the key cache - better give it to branch
      if noKeyCache: config.rdbKeyCacheSize + config.rdbBranchCacheSize
      else: config.rdbBranchCacheSize,
    accLeafCacheSize = config.accLeafCacheSize,
    stoLeafCacheSize = config.stoLeafCacheSize,
    rdbPrintStats = config.rdbPrintStats,
    maxSnapshots = config.aristoDbMaxSnapshots,
    parallelStateRootComputation = config.parallelStateRootComputation,
    threadSafeCaches = config.threadSafeCaches(),
    blockCacheType = config.rocksdbBlockCacheType,
    stoStaticLookup = config.stoStaticLookup,
  )

func jwtSecretOpt*(config: ExecutionClientConf): Opt[InputFile] =
  if config.jwtSecret.isSome:
    Opt.some config.jwtSecret.get
  else:
    Opt.none InputFile

proc readValue*(r: var TomlReader, value: var seq[string]) {.raises: [IOError, SerializationError].} =
  mixin readValue
  case r.tokKind
  of TomlTokKind.Array:
    r.parseList():
      value.add r.parseAsString()
  else:
    value.add r.parseAsString()

func maxPeers*(config: ExecutionClientConf): int =
  if config.maxPeersOpt.isSome:
    return config.maxPeersOpt.get

  if config.elMaxPeersOpt.isSome:
    return config.elMaxPeersOpt.get

  defaultMaxPeers

{.pop.}

#-------------------------------------------------------------------
# Constructor
#-------------------------------------------------------------------

proc makeConfig*(cmdLine = commandLineParams(), ignoreUnknown = false): ExecutionClientConf =
  ## Note: this function is not gc-safe
  result = ExecutionClientConf.loadWithBanners(
    ClientId, NimbusCopyright, [], ignoreUnknown, cmdLine
  ).valueOr:
    writePanicLine error # Logging not yet set up
    quit QuitFailure

when isMainModule:
  # for testing purpose
  discard makeConfig()
