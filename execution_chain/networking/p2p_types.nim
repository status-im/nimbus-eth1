# nimbus-execution-client
# Copyright (c) 2018-2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import
  chronos,
  minilru,
  eth/common/[base, keys],
  eth/enode/enode,
  ./rlpx/rlpxtransport,
  ./eth1_discovery,
  ./p2p_node,
  ./p2p_peers,
  ./peer_pool,
  json_serialization/std/net as jsnet

export
  base.NetworkId, rlpxtransport, eth1_discovery, p2p_node,
  p2p_peers, jsnet

type
  Peer* = PeerRef[EthereumNode]
  Dispatcher* = DispatcherRef[Peer, EthereumNode]
  ProtocolInfo* = ProtocolInfoRef[Peer, EthereumNode]
  MessageInfo* = MessageInfoRef[Peer]
  PeerPool* = PeerPoolRef[EthereumNode]
  PeerObserver* = PeerObserverRef[EthereumNode]

  SeenNode* = object
    ## A node that is not worth dialing again until `stamp` has passed.
    nodeId*: NodeId
    stamp*: chronos.Moment

  EthereumNode* = ref object
    networkId*: NetworkId
    clientId*: string
    connectionState*: ConnectionState
    keys*: KeyPair
    address*: Address # The external address that the node will be advertising
    peerPool*: PeerPool
    discovery*: Eth1Discovery
    bindIp*: IpAddress
    bindPort*: Port
    peerSendTimeout*: Duration

    # Private fields:
    capabilities*: seq[Capability]
    protocols*: seq[ProtocolInfo]
    networkStates*: array[MAX_PROTOCOLS, RootRef] # e.g. WireRef
    listeningServer*: StreamServer
    discoveryLoop*: Future[void].Raising([CancelledError])
    connQueue*: AsyncQueue[Node]
    connWorkers*: seq[Future[void].Raising([CancelledError])]
    connectingNodes*: HashSet[Node]
      ## Dials in flight, outgoing and incoming alike, so that the dialer and
      ## `rlpxAccept` cannot both set up a connection to the same node.
    seenTable*: Table[NodeId, SeenNode]
    inboundThrottle*: LruCache[IpAddress, Moment]
      ## Until when each remote IP of a recent incoming connection may not
      ## connect again, see `throttleInbound`
    forkId*: ForkIdProc
    lastForkId*: ForkId

    rng*: ref HmacDrbgContext

proc toENode*(v: EthereumNode): ENode =
  ENode(pubkey: v.keys.pubkey, address: v.address)
