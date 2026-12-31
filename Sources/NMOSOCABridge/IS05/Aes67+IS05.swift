//
// Copyright (c) 2026 PADL Software Pty Ltd
//
// Licensed under the Apache License, Version 2.0 (the License);
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an 'AS IS' BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

import Foundation
import NMOS
import SocketAddress
import SwiftOCA
import SwiftOCADevice

/// An AES67 application that implements SetEndpointAdaptationData for its senders: given
/// their own adaptation data with a new first IPParameters destination, it sends there. Only
/// such an application's senders advertise a settable IS-05 `destination_ip` and
/// `destination_port`. SwiftOCA cannot tell whether a subclass overrides a method (the base
/// class's throws NotImplemented, and its method table lists it either way), so the
/// application says so by conforming.
public protocol Aes67SenderDestinationSettable: SwiftOCADevice.Aes67OcaMediaTransportApplication {}

/// RTP endpoints are connected by exchanging SDP. An AES67 application carries the
/// active description in its endpoints' adaptation data and takes a new one through
/// ConfigureEndpointFromSDP; any other application does both through
/// `MediaStreamEndpointSDPRepresentable`. Either leaves a receiver Ready, and
/// ApplyEndpointCommand starts it (AES70-21 §10.2.4).
extension NMOSOcaRTPAdaptation {
  /// RFC 3551's default RTP port, for an endpoint that has not been given one.
  nonisolated private static let defaultPort: UInt16 = 5004
  nonisolated private static let unspecifiedAddress = "0.0.0.0"

  // MARK: Reading

  /// The application says how an endpoint is described, and the endpoint's cast mode
  /// and AES67 adaptation data are its own; the addresses are its interfaces'. An
  /// application that describes its streams itself may show a new one only in the status,
  /// and an AES67 application shows a receiver started only there.
  public var observedProperties: NMOSOcaObservedProperties {
    .of(SwiftOCADevice.OcaMediaTransportApplication.self, [.init(defLevel: 3, propertyIndex: 10)])
      + .of(SwiftOCADevice.OcaMediaTransportApplication.self, where: {
        $0 is any MediaStreamEndpointSDPRepresentable || $0 is SwiftOCADevice.Aes67OcaMediaTransportApplication
      }, [
        .init(defLevel: 3, propertyIndex: 11), // endpointStatuses
      ])
      + NMOSOcaEndpoint.addressProperties
  }

  /// A sender with an active description transmits unless it is Ready: AES70-21 starts one
  /// from there with Connect and Start (Annex, Phase 5), and StopAndDisconnect returns it there.
  /// Connected counts as enabled, as a started sender may wait there for its media.
  public func isSenderEnabled(in state: OcaMediaStreamEndpointState) -> Bool {
    state != .ready
  }

  /// A receiver with an active description receives while it is Running: ConfigureEndpointFromSDP
  /// leaves an AES67 endpoint Ready until it is started (AES70-21 §10.2.4), and one that is
  /// Connected, halted, or has no status is not known to receive. Any other application
  /// describes a receiver's stream only once it is started.
  private func isReceiverEnabled(_ endpoint: NMOSOcaEndpoint) -> Bool {
    guard adaptationData(of: endpoint) != nil else { return true }
    return state(of: endpoint) == .running
  }

  private func state(of endpoint: NMOSOcaEndpoint) -> OcaMediaStreamEndpointState? {
    try? endpoint.application.endpointStatus(endpoint.endpoint.idInternal).state
  }

  private func adaptationData(of endpoint: NMOSOcaEndpoint) -> Aes67EndpointAdaptationData? {
    guard endpoint.application is SwiftOCADevice.Aes67OcaMediaTransportApplication else { return nil }
    return try? endpoint.endpoint.adaptationData.decode(Aes67EndpointAdaptationData.self)
  }

  /// The description of the stream the endpoint carries, empty when it carries none.
  private func activeSDPString(of endpoint: NMOSOcaEndpoint) async -> OcaSDPString {
    if let data = adaptationData(of: endpoint) { return data.activeSDP }
    guard let application = endpoint.application as? any MediaStreamEndpointSDPRepresentable else { return "" }
    return await (try? application.getActiveSDP(endpoint.endpoint.idInternal)) ?? ""
  }

  private func activeSDP(of endpoint: NMOSOcaEndpoint) async -> MediaStreamSDP? {
    // the media description AdaptationData.MediaID names, else the first one that parses
    if let data = adaptationData(of: endpoint), data.mediaIDType != .none,
       let text = try? MediaStreamSDP.selectStream(
         in: data.activeSDP, mediaIDType: data.mediaIDType, mediaID: data.mediaID
       ),
       let named = MediaStreamSDP(sdpString: text)
    {
      return named
    }
    let text = await activeSDPString(of: endpoint)
    return MediaStreamSDP.streams(in: text).lazy.compactMap { MediaStreamSDP(sdpString: $0) }.first
  }

  public func active(of endpoint: NMOSOcaEndpoint) async throws -> NMOSConnectionState {
    var state: NMOSConnectionState
    if endpoint.isSender {
      state = await senderActive(of: endpoint).state
    } else {
      let sdp = await activeSDP(of: endpoint)
      let parameters = await Self.receiverParameters(sdp, interfaces: endpoint.interfaceAddresses)
      state = NMOSConnectionState(masterEnable: sdp != nil && isReceiverEnabled(endpoint), transportParameters: [parameters])
    }
    // with one leg there is nothing for this to say that `master_enable` does not
    state.transportParameters[0]["rtp_enabled"] = true
    return state
  }

  /// A sender's `/active` state but `rtp_enabled`, and the destination it reports there (unspecified, on the
  /// default port, when it sends nowhere). Without a description, the destination is read from
  /// IPParameters, as a device may keep adaptation data as it was given.
  private func senderActive(of endpoint: NMOSOcaEndpoint) async -> (state: NMOSConnectionState, destination: Destination) {
    let sdp = await activeSDP(of: endpoint)
    let interfaces = await endpoint.interfaceAddresses
    let ip = adaptationData(of: endpoint)?.ipParameters.first
    let destination = Self.senderDestination(sdp, ip)
    // an SDP whose address does not parse still says the port
    let reported = destination ?? Destination(address: Destination.unspecified.address, port: sdp?.destinationPort ?? Self.defaultPort)
    let sourcePort = ip.flatMap { $0.sourcePort == 0 ? nil : $0.sourcePort } ?? reported.port
    let ipSource = ip.map(\.sourceAddress).flatMap {
      $0.isEmpty || AnySocketAddress(ipAddress: $0)?.isUnspecified == true ? nil : $0
    }
    let source = sdp.map { $0.sourceAddress ?? $0.originAddress } ?? ipSource
    let parameters: NMOSTransportParameters = [
      "source_ip": .string(source ?? interfaces.first ?? Self.unspecifiedAddress),
      // an address the device reports that is not one is shown as it is
      "destination_ip": .string(destination?.text ?? sdp?.destinationAddress ?? Self.unspecifiedAddress),
      "source_port": .integer(Int64(sourcePort)),
      "destination_port": .integer(Int64(reported.port)),
    ]
    // with no description, enabled only while the status says it sends
    let enabled = sdp != nil ? isSenderEnabled(endpoint) : destination != nil && state(of: endpoint) == .running
    return (NMOSConnectionState(masterEnable: enabled, transportParameters: [parameters]), reported)
  }

  /// What a receiver's parameters are when it receives the described stream; with no
  /// description, what an unconfigured receiver presents.
  private static func receiverParameters(_ sdp: MediaStreamSDP?, interfaces: [String]) -> NMOSTransportParameters {
    guard let sdp else {
      return [
        "source_ip": .null, "multicast_ip": .null, "destination_port": .integer(Int64(defaultPort)),
        "interface_ip": interfaces.first.map { .string($0) } ?? "auto",
      ]
    }
    // a unicast stream is addressed to the interface it arrives on
    let interface = sdp.isMulticast
      ? interfaces.first
      : (interfaces.contains(sdp.destinationAddress) ? sdp.destinationAddress : interfaces.first)
    return [
      "source_ip": sdp.sourceAddress.map { .string($0) } ?? .null,
      "multicast_ip": sdp.isMulticast ? .string(sdp.destinationAddress) : .null,
      "destination_port": .integer(Int64(sdp.destinationPort)),
      "interface_ip": interface.map { .string($0) } ?? "auto",
    ]
  }

  public func receiverConstraints(of endpoint: NMOSOcaEndpoint) async throws -> [[String: NMOSConstraint]] {
    let interfaces = await endpoint.interfaceAddresses
    return [[
      "source_ip": .init(), "multicast_ip": .init(), "destination_port": .init(), "rtp_enabled": .fixed(true),
      "interface_ip": interfaces.isEmpty ? .init() : .init(enum: interfaces.map { .string($0) }),
    ]]
  }

  public func transportFile(of endpoint: NMOSOcaEndpoint) async throws -> NMOSTransportFile? {
    let text = await activeSDPString(of: endpoint)
    return text.isEmpty ? nil : NMOSTransportFile(data: text, type: NMOSTransportFile.sdpType)
  }

  // MARK: Transport files

  /// The stream of a transport file a single-legged receiver takes: the first one that
  /// parses, with the file's text and the stream's index among its media descriptions.
  private func stream(of file: NMOSTransportFile) throws -> (file: OcaSDPString, sdp: MediaStreamSDP, index: Int) {
    guard file.type == nil || file.type == NMOSTransportFile.sdpType, let data = file.data else {
      throw NMOSConnectionError.invalid("An RTP receiver's transport file must be `application/sdp`")
    }
    for (index, text) in MediaStreamSDP.streams(in: data).enumerated() {
      if let sdp = MediaStreamSDP(sdpString: text) { return (data, sdp, index) }
    }
    throw NMOSConnectionError.invalid("The transport file does not describe a linear PCM audio stream")
  }

  public func transportParameters(
    from file: NMOSTransportFile,
    for endpoint: NMOSOcaEndpoint
  ) async throws -> [NMOSTransportParameters]? {
    var parameters = try await Self.receiverParameters(stream(of: file).sdp, interfaces: endpoint.interfaceAddresses)
    // the file does not say which interface to receive on
    parameters["interface_ip"] = "auto"
    return [parameters]
  }

  // MARK: Activation

  /// The receiver is configured from what is staged, which leaves it Ready (AES70-21
  /// §10.2.4), then started with ConnectAndStart (Annex F) if `master_enable` is true, or
  /// stopped and disconnected first with StopAndDisconnect if it is false and may be connected,
  /// so a disabled receiver neither receives nor stays joined. Devices keep running a receiver
  /// configured with the stream it runs, so re-asserting does not interrupt it. Disabled with
  /// nothing staged that describes a stream, it is configured with no description, which
  /// closes its connection (NotReady). A failure puts the receiver back as it was.
  public func activateReceiver(_ endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws {
    let parameters = staged.transportParameters.first ?? [:]
    guard staged.masterEnable || describesStream(staged, parameters) else {
      return try await configure(endpoint, Selection(sdpString: ""))
    }
    let selection = try await description(for: endpoint, staged: staged, parameters)
    let previous = await activeSelection(of: endpoint)
    let wasRunning = await isRunning(endpoint)
    if !staged.masterEnable, await mayBeConnected(endpoint) {
      try await applyEndpointCommand(.stopAndDisconnect, to: endpoint)
    }
    do {
      try await configure(endpoint, selection)
      if staged.masterEnable { try await applyEndpointCommand(.connectAndStart, to: endpoint) }
    } catch {
      await restore(endpoint, previous, running: wasRunning)
      throw error
    }
  }

  /// The commands an activation sent succeeded, so its `master_enable` is in force, whether
  /// or not the device has reported its new status yet (a proxy may report it later, as an
  /// event); the rest is read from the device.
  public func activatedState(of endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws -> NMOSConnectionState {
    var state = try await active(of: endpoint.refreshed)
    state.masterEnable = staged.masterEnable
    return state
  }

  /// Whether what is staged names a stream for a disabled receiver to be configured with: a
  /// transport file, a multicast group or a source.
  private func describesStream(_ staged: NMOSConnectionState, _ parameters: NMOSTransportParameters) -> Bool {
    staged.transportFile?.data != nil || parameters["multicast_ip"]?.nonEmptyString != nil
      || parameters["source_ip"]?.nonEmptyString != nil
  }

  /// Puts a receiver back as it was before a failed activation: configured with what it had,
  /// or with nothing, and started again if it was running. Best effort: the activation's
  /// own failure is what the client is told.
  private func restore(_ endpoint: NMOSOcaEndpoint, _ previous: Selection?, running: Bool) async {
    try? await configure(endpoint, previous ?? Selection(sdpString: ""))
    guard running, previous != nil else { return }
    try? await applyEndpointCommand(.connectAndStart, to: endpoint)
  }

  /// Whether the receiver runs a stream, as `/active` reports it: whether to start it again
  /// if an activation fails.
  private func isRunning(_ endpoint: NMOSOcaEndpoint) async -> Bool {
    let current = endpoint.refreshed
    return await activeSDP(of: current) != nil && isReceiverEnabled(current)
  }

  /// Whether the receiver has a description and is not known to be Ready (it may be Running,
  /// Connected, halted, or have no status): whether to stop and disconnect it before disabling it.
  private func mayBeConnected(_ endpoint: NMOSOcaEndpoint) async -> Bool {
    let current = endpoint.refreshed
    guard await activeSDP(of: current) != nil else { return false }
    return state(of: current) != .ready
  }

  /// The description the receiver has, and the media description it selects, as it would be
  /// given back to ConfigureEndpointFromSDP; nil when it has none.
  private func activeSelection(of endpoint: NMOSOcaEndpoint) async -> Selection? {
    let current = endpoint.refreshed
    if let data = adaptationData(of: current) {
      guard !data.activeSDP.isEmpty else { return nil }
      return Selection(sdpString: data.activeSDP, mediaIDType: data.mediaIDType, mediaID: data.mediaID)
    }
    let text = await activeSDPString(of: current)
    return text.isEmpty ? nil : Selection(sdpString: text)
  }

  /// A ConfigureEndpointFromSDP call's description and the media description it selects.
  private struct Selection {
    var sdpString: OcaSDPString
    var mediaIDType = Aes67MediaIDType.none
    var mediaID: OcaString = ""
  }

  /// The description to subscribe with. A staged transport file is passed through
  /// untouched unless the staged parameters say otherwise, in which case they win.
  private func description(
    for endpoint: NMOSOcaEndpoint,
    staged: NMOSConnectionState,
    _ parameters: NMOSTransportParameters
  ) async throws -> Selection {
    var original: (file: OcaSDPString, sdp: MediaStreamSDP, index: Int)?
    if let file = staged.transportFile, file.data != nil {
      original = try stream(of: file)
    }
    // without a file, the stream it already receives or its stream mode says what to expect
    var sdp: MediaStreamSDP
    if let original {
      sdp = original.sdp
    } else if let current = await activeSDP(of: endpoint) {
      sdp = current
    } else {
      sdp = Self.template(for: endpoint)
    }

    if let multicast = parameters["multicast_ip"]?.nonEmptyString {
      sdp.destinationAddress = multicast
    } else if sdp.isMulticast || original == nil {
      // unicast: the stream is addressed to this receiver
      var interface = parameters["interface_ip"]?.explicitString
      if interface == nil { interface = await endpoint.interfaceAddresses.first }
      guard let interface else {
        throw NMOSConnectionError.invalid("A unicast stream needs an `interface_ip` to be received on")
      }
      sdp.destinationAddress = interface
    }
    if let port = try Self.port(parameters["destination_port"]) { sdp.destinationPort = port }
    sdp.sourceAddress = parameters["source_ip"]?.nonEmptyString
    sdp.direction = .receiveOnly

    if let original, original.sdp.destinationAddress == sdp.destinationAddress,
       original.sdp.destinationPort == sdp.destinationPort, original.sdp.sourceAddress == sdp.sourceAddress
    {
      // nothing the parameters say differs from the file, so the device gets the file
      return Self.selection(of: original.index, in: original.file)
    }
    // a rendered description has a single media description
    return Selection(sdpString: sdp.sdpString)
  }

  /// The file and the media description at `index` (AES70-21 §10.2.4): None for a file of
  /// one, else its `a=mid` if no other description has it, else its position.
  private static func selection(of index: Int, in text: OcaSDPString) -> Selection {
    let streams = MediaStreamSDP.streams(in: text)
    guard streams.count > 1 else { return Selection(sdpString: text) }
    if let mid = MediaStreamSDP.mediaID(.mid, ofStreamAt: index, in: text),
       (try? MediaStreamSDP.selectStream(in: text, mediaIDType: .mid, mediaID: mid)) == streams[index]
    {
      return Selection(sdpString: text, mediaIDType: .mid, mediaID: mid)
    }
    let ordinal = MediaStreamSDP.mediaID(.ordinal, ofStreamAt: index, in: text) ?? String(index + 1)
    return Selection(sdpString: text, mediaIDType: .ordinal, mediaID: ordinal)
  }

  /// A description in the endpoint's current stream mode, for a receiver that is given
  /// only an address to listen on.
  private static func template(for endpoint: NMOSOcaEndpoint) -> MediaStreamSDP {
    let mode = endpoint.endpoint.currentStreamMode
    let sampleSize = mode.encodingType.split(separator: "/").last
      .flatMap { $0.hasPrefix("L") ? UInt8($0.dropFirst()) : nil } ?? 24
    return MediaStreamSDP(
      sessionID: UInt64(Date().timeIntervalSince1970),
      sessionVersion: 0,
      originAddress: unspecifiedAddress,
      sessionName: endpoint.endpoint.userLabel.isEmpty ? "NMOS" : endpoint.endpoint.userLabel,
      destinationAddress: unspecifiedAddress,
      destinationPort: defaultPort,
      payloadType: sampleSize == 16 ? 96 : 97,
      sampleSize: sampleSize,
      sampleRate: UInt32(exactly: mode.samplingRate.rounded()).flatMap { $0 > 0 ? $0 : nil } ?? 48000,
      channelCount: mode.channelCount > 0 ? mode.channelCount : 2,
      packetTime: mode.packetTime > 0 && mode.packetTime.isFinite ? TimeInterval(mode.packetTime) : 1e-3,
      direction: .receiveOnly
    )
  }

  // MARK: Sender destination

  /// Where a sender sends: IS-05 `destination_ip`, as its IP address without a port, so that
  /// two spellings of one address are equal, and `destination_port`.
  private struct Destination: Equatable {
    var address: AnySocketAddress
    var port: UInt16

    static let unspecified = Destination(address: AnySocketAddress(ipAddress: unspecifiedAddress)!, port: defaultPort)

    var text: String { address.text }
    var isUnspecified: Bool { address.isUnspecified }
  }

  /// Where a sender sends, from its description, else from its first IPParameters for a device
  /// that keeps the adaptation data as it was given; nil when it is sent nowhere, or to
  /// something that is not an address.
  private static func senderDestination(_ sdp: MediaStreamSDP?, _ ip: Aes67EndpointIPParameters?) -> Destination? {
    if let sdp {
      return AnySocketAddress(ipAddress: sdp.destinationAddress).map { Destination(address: $0, port: sdp.destinationPort) }
    }
    guard let ip, let address = AnySocketAddress(ipAddress: ip.destinationAddress), !address.isUnspecified else {
      return nil
    }
    return Destination(address: address, port: ip.destinationPort == 0 ? defaultPort : ip.destinationPort)
  }

  /// A staged port parameter as a port: nil when it is absent or `auto`. The IS-05 schema check
  /// has refused anything outside 1-65535 (NMOSConnectionValidation); a value that is not one
  /// is refused (400) all the same, never clamped.
  private static func port(_ value: NMOSJSONValue?) throws -> UInt16? {
    guard let value = value?.integerValue else { return nil }
    guard let port = UInt16(exactly: value), port > 0 else {
      throw NMOSConnectionError.invalid("`destination_port` \(value) is not a port")
    }
    return port
  }

  /// The AES70-21 Aes67StreamTransmissionCapabilities and Aes67EndpointAdaptationData of a
  /// sender whose `destination_ip` is settable, nil where it is fixed. Settable means the
  /// application says it implements SetEndpointAdaptationData (`Aes67SenderDestinationSettable`),
  /// the sender advertises UnicastCapable or MulticastCapable, and it has IPParameters or a
  /// network assignment, on which the data is given IPParameters if it has none.
  private func settable(
    _ endpoint: NMOSOcaEndpoint
  ) -> (modes: Aes67StreamTransmissionCapabilities, data: Aes67EndpointAdaptationData)? {
    guard endpoint.isSender, endpoint.application is any Aes67SenderDestinationSettable,
          var data = adaptationData(of: endpoint),
          !data.transmissionCapabilities.isDisjoint(with: [.unicastCapable, .multicastCapable])
    else { return nil }
    if data.ipParameters.isEmpty {
      guard let assignment = endpoint.endpoint.networkAssignmentIDs.first else { return nil }
      data.ipParameters = [.init(networkAssignmentID: assignment)]
    }
    return (data.transmissionCapabilities, data)
  }

  /// A settable sender (settable(_:)) may be given a new `destination_ip` and
  /// `destination_port` (`auto` keeps the one it has); the other parameters are fixed at what
  /// they are. IS-05 constraints are advisory, so `destination_ip` carries none:
  /// validate(_:staged:) checks it.
  public func senderConstraints(of endpoint: NMOSOcaEndpoint) async throws -> [[String: NMOSConstraint]] {
    let fixed = try await fixedConstraints(of: endpoint)
    guard settable(endpoint) != nil, var leg = fixed.first else { return fixed }
    leg["destination_ip"] = NMOSConstraint()
    leg["destination_port"] = NMOSConstraint()
    return [leg]
  }

  /// A staged change of destination is set with SetEndpointAdaptationData, then the sender is
  /// started with ConnectAndStart (AES70-21 Annex F) if `master_enable` is true (start(_:)), or
  /// stopped and disconnected first with StopAndDisconnect if it is false and the sender is
  /// enabled. An unchanged destination is not sent, so the stream runs on. A failure puts the
  /// sender back as it was: its adaptation data as it was read before.
  public func activateSender(_ endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws {
    let endpoint = endpoint.refreshed
    let (current, previous) = await senderActive(of: endpoint)
    guard let (modes, data) = settable(endpoint), let wanted = try Self.move(staged, from: previous, current, modes) else {
      return try await enableSender(endpoint, staged.masterEnable, from: current)
    }
    let original = endpoint.endpoint.adaptationData
    let stops = !staged.masterEnable && current.masterEnable
    if stops { try await applyEndpointCommand(.stopAndDisconnect, to: endpoint) }
    var moved = false
    do {
      try await setAdaptationData(endpoint, Self.pointed(data, at: wanted))
      moved = true
      if staged.masterEnable { try await start(endpoint) }
    } catch {
      await restoreSender(endpoint, to: moved ? original : nil, starting: current.masterEnable && (stops || moved))
      throw error
    }
  }

  /// Refuses a staged destination the sender cannot be moved to (400): see move(_:from:_:).
  public func validate(_ endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws {
    let endpoint = endpoint.refreshed
    guard let modes = settable(endpoint)?.modes else { return }
    let (current, previous) = await senderActive(of: endpoint)
    _ = try Self.move(staged, from: previous, current, modes)
  }

  /// The destination `staged` moves a sender at `previous`, whose `/active` state is `current`,
  /// to; nil when it stays where it is.
  /// `auto` keeps the address or port the sender has: IS-05 lets a sender choose, and a bridge
  /// output has no pool to choose from. Throws `invalid` (400) for an explicit address parse(_:) or
  /// classify(_:_:) refuses, and for a move that leaves `auto` with no address to keep.
  private static func move(
    _ staged: NMOSConnectionState,
    from previous: Destination,
    _ current: NMOSConnectionState,
    _ modes: Aes67StreamTransmissionCapabilities
  ) throws -> Destination? {
    let parameters = staged.transportParameters.first ?? [:]
    var wanted = previous
    if let port = try port(parameters["destination_port"]) { wanted.port = port }
    // the text `/active` shows, which `/staged` starts as, passes unparsed: a device may report
    // a destination that is no address
    let reported = current.transportParameters.first?["destination_ip"]?.stringValue
    if let text = parameters["destination_ip"]?.explicitString, text != reported {
      let address = try parse(text)
      // the address the sender sends to passes, whatever it is: /staged starts as /active
      if address != previous.address { try classify(address, modes) }
      wanted.address = address
    }
    guard wanted != previous else { return nil }
    guard !wanted.isUnspecified else {
      throw NMOSConnectionError.invalid("The sender has no destination to keep: `destination_ip` must name one")
    }
    return wanted
  }

  /// `text` parsed (inet_pton) as an address; throws `invalid` (400) for one that is not.
  private static func parse(_ text: String) throws -> AnySocketAddress {
    guard let address = AnySocketAddress(ipAddress: text) else {
      throw NMOSConnectionError.invalid("`destination_ip` \(text) is not an address a sender can send to")
    }
    return address
  }

  /// Refuses (400) an address the sender cannot be moved to: an IPv6 one, as its SDP is
  /// `IN IP4` (RFC 8866 Section 5.7); the unspecified or a loopback one; and a unicast address
  /// or group its TransmissionCapabilities lack.
  private static func classify(_ address: AnySocketAddress, _ modes: Aes67StreamTransmissionCapabilities) throws {
    guard address.family == sa_family_t(AF_INET) else {
      throw NMOSConnectionError.invalid("IPv6 not supported by this sender")
    }
    let parsed = address.asStorage()
    guard !parsed.isUnspecified, !parsed.isLoopback else {
      throw NMOSConnectionError.invalid("`destination_ip` \(address.text) is not an address a sender can send to")
    }
    if parsed.isMulticast, !modes.contains(.multicastCapable) {
      throw NMOSConnectionError.invalid("This sender cannot send to a multicast group (no MulticastCapable)")
    }
    if !parsed.isMulticast, !modes.contains(.unicastCapable) {
      throw NMOSConnectionError.invalid("This sender cannot send to a unicast address (no UnicastCapable)")
    }
  }

  /// A settable sender's own AES70-21 Aes67EndpointAdaptationData (settable(_:)) pointed at
  /// `destination`: the first IPParameters' destination changed, and no ActiveSDP or media
  /// selection, which ConfigureEndpointFromSDP sets.
  private static func pointed(_ data: Aes67EndpointAdaptationData, at destination: Destination) throws -> OcaAdaptationData {
    var data = data
    data.ipParameters[0].destinationAddress = destination.text
    data.ipParameters[0].destinationPort = destination.port
    (data.activeSDP, data.mediaIDType, data.mediaID) = ("", .none, "")
    do {
      return try data.blob
    } catch {
      throw NMOSConnectionError.failed("The sender's adaptation data could not be encoded")
    }
  }

  private func setAdaptationData(_ endpoint: NMOSOcaEndpoint, _ data: OcaAdaptationData) async throws {
    do {
      try await endpoint.application.setEndpointAdaptationData(
        endpointID: endpoint.endpoint.idInternal,
        data: data,
        from: NMOSOcaControlController.connection
      )
    } catch {
      throw NMOSConnectionError(error)
    }
  }

  /// Starts a moved sender with ConnectAndStart, whatever its status reads: a proxy may report
  /// the Ready a move leaves only later. A device that moved the stream in place may refuse to
  /// start a running endpoint (InvalidRequest); that counts as started if the status says Running.
  private func start(_ endpoint: NMOSOcaEndpoint) async throws {
    do {
      try await endpoint.application.applyEndpointCommand(
        endpointID: endpoint.endpoint.idInternal,
        command: .connectAndStart,
        from: NMOSOcaControlController.connection
      )
    } catch Ocp1Error.status(.invalidRequest) where state(of: endpoint) == .running {
      return
    } catch {
      throw Self.refusal(of: .connectAndStart, error)
    }
  }

  /// Puts a sender back after a failed activation: gives it `original`, the adaptation data it
  /// had before it was moved (nil if it was not), whatever its destination was, and starts it
  /// again if `starting`. Best effort: the activation's own failure is what the client is told.
  private func restoreSender(_ endpoint: NMOSOcaEndpoint, to original: OcaAdaptationData?, starting: Bool) async {
    if let original { try? await setAdaptationData(endpoint, original) }
    guard starting else { return }
    try? await start(endpoint)
  }

  private func configure(_ endpoint: NMOSOcaEndpoint, _ selection: Selection) async throws {
    let id = endpoint.endpoint.idInternal
    do {
      switch endpoint.application {
      case let application as any MediaStreamEndpointSDPRepresentable:
        try await application.configureEndpointFromSDP(
          endpointID: id,
          sdpString: selection.sdpString,
          mediaIDType: selection.mediaIDType,
          mediaID: selection.mediaID,
          from: NMOSOcaControlController.connection
        )
      case let application as SwiftOCADevice.Aes67OcaMediaTransportApplication:
        try await application.configureEndpointFromSDP(
          endpointID: id,
          sdpString: selection.sdpString,
          mediaIDType: selection.mediaIDType,
          mediaID: selection.mediaID,
          from: NMOSOcaControlController.connection
        )
      default:
        throw NMOSConnectionError.failed("The endpoint's application takes no session description")
      }
    } catch {
      throw NMOSConnectionError(error)
    }
  }
}

private extension AnySocketAddress {
  /// `text` parsed (inet_pton) as an IPv4 or IPv6 address without a port
  /// (`init(ipAddressFor:)`), so that two spellings of one address are equal; nil for neither.
  init?(ipAddress text: String) {
    let parsed = [AF_INET, AF_INET6].lazy.compactMap {
      (try? AnySocketAddress(family: sa_family_t($0), presentationAddress: text))
        .flatMap { try? AnySocketAddress(ipAddressFor: $0) }
    }.first
    guard let parsed else { return nil }
    self = parsed
  }

  /// The address in presentation form (inet_ntop), for the wire, the client and messages.
  var text: String { (try? presentationAddressNoPort) ?? "" }

  var isUnspecified: Bool { asStorage().isUnspecified }
}
