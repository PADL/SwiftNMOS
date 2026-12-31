# SwiftNMOS

An [AMWA NMOS](https://specs.amwa.tv/nmos/) node in Swift, and a bridge that presents a
[SwiftOCA](https://github.com/PADL/SwiftOCA) device through it.

- **`NMOS`** knows nothing of OCA. It has the resource models and their store, an HTTP
  router, the IS-04 Node API with registration, heartbeats and peer-to-peer
  advertisement, the IS-05 Connection API, and the IS-12 control protocol with the
  MS-05-02 model, its standard descriptors generated from the AMWA model files. The
  host supplies the HTTP server (FlyingFox), DNS-SD and a connection provider.
- **`NMOSClient`** is a controller's side of NMOS: the IS-04 Query API, read and followed by
  subscription, the Node API, and IS-05 connection. `NMOSRegistryMirror` keeps a copy of a
  registry, and `NMOSRegistryLocator` finds one by DNS-SD. Where there is none, `NMOSPeerMirror`
  delivers the same from the nodes advertising themselves, reading each when its `ver_` TXT
  records change.
- **`NMOSDiscovery`** is DNS-SD for NMOS services, for those not wanting the bridge.
- **`NMOSOCABridge`** maps a SwiftOCADevice device onto `NMOS`. One `NMOSOcaBridge`
  describes the device as IS-04 resources from its media transport applications, and
  from that description serves IS-05 through one adaptation per transport (RTP by SDP,
  Dante by channel subscription, IEEE 1722 by stream binding) and IS-12 by presenting every
  AES70 object as an MS-05-02 object, with native NMOS classes where one applies. See
  [`Sources/NMOSOCABridge/IS12/README.md`](Sources/NMOSOCABridge/IS12/README.md).

### Resource IDs

The bridge derives every ID as a UUIDv5, so the same device gives the same IDs after every
restart. The node and device are named from the host's seed (a MAC address or serial
number). A sender, receiver, flow or source is named `<kind>/<native name>`, from its
transport's own name for the endpoint; the kind (`sender`, `receiver`, `flow` or
`source`, none containing `/`) keeps apart a talker and a listener of the same entity ID
and index, and a sender from its flow and source. The native names are canonical:

| Transport | Native name | Namespace |
|---|---|---|
| IEEE 1722 (Milan) | `ieee1722:<entity ID>:<unique ID>`: the entity ID as 16 lowercase hex digits without `0x`, and the stream's ACMP talker or listener unique ID, its STREAM_OUTPUT or STREAM_INPUT index | fixed, `2a72491d-cc4b-42a3-8690-bd91e5a856d5` |
| Dante | `dante:<channel>@<device>`, Dante's own notation for a channel on a device | the device's ID |
| RTP (AES67) | none: named from the application and the endpoint | the device's ID |

IS-04 IDs share one space in a registry: a UUID is universally unique (RFC 4122), and
the Registration API refuses an `id` "already used by another resource type held in the
registry" (IS-04 v1.3 Behaviour: Registration). An IEEE 1722 entity ID is an EUI-64
(IEEE 1722.1-2021 Clause 6.2.1.8), unique everywhere, so its streams are named in the
fixed namespace and any node presenting the bridge's entity gives them the same IDs. A
Dante device name is unique only within its Dante network, and two bridges on two
networks may both keep the default name, so a Dante name is qualified by the device.
IS-04 also says a sender, receiver or source is owned by its device and SHOULD change
if the device ID does (Data Model: Identifier Mapping), which the device namespace keeps.

The transport prefix is not needed for uniqueness today: every Dante name contains `@`,
which neither name may (the IS-05 patterns), and no IEEE 1722 name does. It is kept
because IS-04 says a sender or receiver ID SHOULD change if its transport type URN
changes, and naming the transport makes that hold by construction for any transport
added later whose names could overlap.

AES70-23 exposes no Dante device ID that survives a rename, so renaming a Dante device or
channel makes its senders, receivers, flows and sources new resources: the old ones are
removed and new ones registered, and a controller connects them again. A Milan entity ID
is fixed for the entity's life. An RTP endpoint has no name that outlives its session,
so it stays seeded. IS-04 lets one node register a resource, so only the node that owns
an endpoint presents it to a registry.

The specifications followed are IS-04 v1.3, IS-05 v1.1 and v1.2, IS-12 v1.0 and
MS-05-02 v1.0.

### Enabling and disabling senders

A sender's stream is set up outside NMOS, so its transport parameters are fixed by its
constraints, an AES67 sender's destination apart (below). IS-05 `master_enable` enables
and disables it with the AES70 method `ApplyEndpointCommand`: ConnectAndStart and
StopAndDisconnect (AES70-21 Annex F). Stop alone would leave the endpoint Connected, still
announced (SAP) and reserved (SRP) while sending nothing, and IS-05 "inactive" means
neither. An IEEE 1722 talker is the exception: it is started and stopped with Start and
Stop, which an AES70-22 entity sends as START_STREAMING and STOP_STREAMING, as the talker
holds no connection of its own.
`/active` reads the endpoint's state in `EndpointStatuses`:

- An IEEE 1722 or Dante sender is disabled while Connected, where Stop leaves a talker
  (STREAMING_WAIT); Ready, a talker with no listener or a Dante transmit channel, is enabled.
- An RTP sender is disabled while Ready, where StopAndDisconnect leaves it, or while it has
  no active description. Connected counts as enabled, as a started sender may wait there
  for its media.

Nothing waits for the device. After an accepted command, `/active` reads what the device
reports at that moment; for an RTP endpoint the activation's IS-04 update says what the
commands that succeeded did, as a device that proxies another may report its state later,
and `/active` shows the change when it does.

A refused command is the device's failure, not the request's: `Locked` gives 423,
and any other status 500, because the request meets the schema and the constraints and
IS-05 answers it with 500 when it cannot be carried out. IS-05 cannot
constrain `master_enable` (`/constraints` covers transport parameters only), so these
senders say nothing in advance and refuse a disable with 500:

- every IEEE 1722 sender behind AES70-22, because Milan refuses STOP_STREAMING on a
  STREAM_OUTPUT (Milan v1.2 Section 5.4.2.20);
- every Dante sender, because AES70-23 has no transmit stop (StopAndDisconnect is
  NotImplemented).

The bridge does not observe sender states beyond what it already reads. A stop made by
another controller reaches `/active` at once, and IS-04 the next time the device is
described. An RTP application is the exception: an AES67 application's statuses, and
those of an application that describes its streams itself, are observed, so IS-04
follows that change too.

### AES67 sender destinations

An AES67 sender has a settable `destination_ip` and `destination_port` when its application
conforms to `Aes67SenderDestinationSettable`, saying it implements
`SetEndpointAdaptationData` (SwiftOCA cannot tell whether a subclass overrides a method), its
adaptation data advertises a cast mode (AES70-21 `Aes67StreamTransmissionCapabilities`), and
it has `IPParameters` or a network assignment to put a destination on; otherwise its
destination stays fixed, as its other parameters always do. IS-05 constraints are advisory,
so `destination_ip` carries none; a PATCH parses it (`inet_pton`) and refuses (400) an
address the sender cannot send to: a group without MulticastCapable, a unicast address
without UnicastCapable, the unspecified or a loopback address, or an IPv6 address, which the
SDP an AES67 sender describes (`IN IP4`) cannot carry yet; the address the sender already
sends to always passes, and addresses are compared parsed, not as strings. IS-05 lets a
sender choose its own address for `auto`; a bridge output has no pool to choose from, so
`auto` keeps the address or port the sender has. A sender with no destination has nothing
for `auto` to keep: a change that needs one (a new port) is refused (400), while an
activation that changes nothing else is not, whether it stages `auto` or the 0.0.0.0 that
`/staged`, starting as `/active`, already holds. A sender that reports no source port of its own sends from its
destination port, so `source_port` follows a new `destination_port` only if it is staged
`auto` with it; otherwise `/staged` and `/active` keep the value staged before.

A changed destination is set with `SetEndpointAdaptationData`: the endpoint's own adaptation
data with the first `IPParameters`' destination changed (one on its first network assignment
if it has none) and no `ActiveSDP`, which only `ConfigureEndpointFromSDP` sets. If the
adaptation data cannot be read, the activation fails (500). If `master_enable` is true,
ConnectAndStart then starts the sender, whatever its status reads, as a proxy may report the
Ready a move leaves (the media bridge's) only later; a device that moved a running stream in
place may refuse that start (InvalidRequest), which counts as success if its status says
Running. If it is false, a sender that was enabled is stopped with StopAndDisconnect first.
A `destination_port` outside 1-65535 is refused (400). An activation that
changes neither address nor port sends nothing but a change of `master_enable`, so the stream
runs on. A refused destination fails the activation as the device's status says
(ParameterError 400, Locked 423); a start refused after it gives the sender back the
adaptation data it had, description and media selection included, whatever its destination
was, and starts it again if it was running. `/active` reads a sender's destination from its
`ActiveSDP`, or from its first `IPParameters` on a device that keeps the data as it was given,
and then counts it enabled only while its status is Running.

### Activating RTP receivers

AES70-21 Clause 10.2.4 has `ConfigureEndpointFromSDP` configure a receiver and leave it
Ready, without starting it; the controller then starts it with `ApplyEndpointCommand`
ConnectAndStart, which starts a Ready endpoint (Annex F). An RTP receiver's activation does
the same, with the staged transport file or a description made from the staged
parameters:

- With `master_enable` true, the receiver is configured, then started with
  ConnectAndStart.
- With `master_enable` false, a receiver that has a description and is not known to be
  Ready (Running, Connected, halted, or with no status) is stopped and disconnected with
  StopAndDisconnect, then configured, so it ends Ready on what is staged: a disabled
  receiver does not stay joined to its multicast group, as a Connected one would.
- With `master_enable` false and nothing staged that names a stream (no transport file,
  multicast group or source), it is configured with an empty description, which closes
  its connection (NotReady).

The bridge does not decide whether a description is the one a receiver already runs: the
devices do. Each keeps running a receiver configured with the stream it runs (the media
bridge, the XMOS firmware's receivers, Dante flows and the mock alike), so re-asserting a
running receiver does not interrupt it.

A refused ConnectAndStart or StopAndDisconnect, `NotImplemented` included, fails the
activation (423 for `Locked`, else 500). An activation that fails puts the receiver back: the previous
description, or none, is configured again and started again if it was running, so the
request changes nothing and `/staged` and `/active` say what the device is doing. Another
controller may configure the receiver while an activation runs: IS-05's per-endpoint lock
covers IS-05 requests only.

An AES67 receiver with an active description is enabled only while Running: Ready,
Connected without a start, halted, unknown, or with no status, it is disabled. Any other
application describes a receiver's stream only once it is started.

## Example

`Examples/NMOSDevice` is an AES70 device with a mixer (a block of channel blocks, each
with a gain and a mute), an identify actuator that logs when a controller asks the device
to identify itself (an NcIdentBeacon over IS-12), and mock AES67 and Dante transports, served as an NMOS node. The transports move no audio, but behave as a device's would when patched,
so IS-04, IS-05 (`urn:x-nmos:transport:rtp` and `urn:x-padl:transport:dante`) and IS-12
can all be exercised. OCP.1 and OCP.2 share its HTTP port, as WebSocket subprotocols,
and OCP.1 is also served over TCP on `--oca-port` (65000), for `ocacli -h localhost`.

    swift run NMOSDevice --peer-to-peer
    scripts/nmos/nmosctl.py --url http://localhost:8080 list receivers
    scripts/nmos/nmosctl.py --url http://localhost:8080 connect RECEIVER_ID SENDER_ID
    scripts/nmos/nmosctl.py --url http://localhost:8080 ncp tree

Without `--peer-to-peer` it looks for a registry by DNS-SD, or uses the one `--registry`
names. `--port`, `--receivers` and `--senders` set the port and the number of each.

## Tools

`scripts/nmos/` has `nmosctl.py`, a standard-library client for IS-04, IS-05 and IS-12
(`nmosctl.py --url http://node:port ncp tree` draws a node's IS-12 object tree);
`is12demo.py`, a walk through a node's IS-12 endpoint; `fetch-specs.sh`, which clones the
AMWA specifications into `.build/nmos-specs`; and `generate-ms0502.py`, which regenerates
the MS-05-02 descriptors from them.

## Licence

Apache 2.0; see [LICENSE.md](LICENSE.md).
