# nimbus-execution-client
# Copyright (c) 2026 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.used.}

import
  unittest2,
  testutils,
  chronos,
  snappy,
  eth/common/keys,
  ../../execution_chain/networking/[devp2p_wire, p2p],
  ../../execution_chain/networking/rlpx/rlpxtransport,
  ./stubloglevel,
  ./p2p_test_helper

procSuite "RLPx Hello":

  asyncTest "A Hello with a foreign node key gets a compressed UnexpectedIdentity":
    var listener = newTestEnv()
    listener.node.startListening()

    let
      rng = newRng()
      keys = KeyPair.random(rng[])
      other = KeyPair.random(rng[])
      enode = listener.node.toENode()
      transport = await RlpxTransport.connect(
        rng, keys, initTAddress(enode.address.ip, enode.address.tcpPort),
        enode.pubkey)

    await transport.sendMsg(
      RlpBuf.encode(msgIdHello.uint64, seq[byte]) &
        RlpBuf.encode(
          HelloPacket(
            version: devp2pSnappyVersion,
            clientId: "test",
            nodeId: other.pubkey.toRaw(), # not the handshake key
          )
        )
    )

    # The listener's own Hello comes first, uncompressed
    var hello = rlpFromBytes(await transport.recvMsg(maxFrameSize).wait(5.seconds))
    check hello.read(uint64) == msgIdHello.uint64

    let msg = await transport.recvMsg(maxFrameSize).wait(5.seconds)
    var rlp = rlpFromBytes(msg)
    check rlp.read(uint64) == msgIdDisconnect.uint64

    let decoded = snappy.decode(msg.toOpenArray(rlp.position, msg.high))
    check decoded.len > 0 # empty if the payload was not snappy compressed
    var reason = rlpFromBytes(decoded)
    check reason.read(DisconnectionReasonList).value == UnexpectedIdentity

    await transport.closeWait()
    await listener.close()
