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

/// RTP endpoints are connected by exchanging SDP. An AES67 application carries the
/// active description in its endpoints' adaptation data and takes a new one through
/// ConfigureEndpointFromSDP; any other application does both through
/// `MediaStreamEndpointSDPRepresentable`. Either leaves a receiver Ready, and
/// ApplyEndpointCommand starts it (AES70-21 §10.2.4).
extension NMOSOcaRTPAdaptation {
  /// RFC 3551's default RTP port, for an endpoint that has not been given one.
  private static let defaultPort: Int64 = 5004
  private static let unspecifiedAddress = "0.0.0.0"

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
    let sdp = await activeSDP(of: endpoint)
    let interfaces = await endpoint.interfaceAddresses
    let ip = adaptationData(of: endpoint)?.ipParameters.first
    let port = sdp.map { Int64($0.destinationPort) } ?? Self.defaultPort

    var parameters: NMOSTransportParameters
    if endpoint.isSender {
      let sourcePort = ip.map { Int64($0.sourcePort) }.flatMap { $0 == 0 ? nil : $0 } ?? port
      parameters = [
        "source_ip": .string(sdp?.sourceAddress ?? sdp?.originAddress ?? interfaces.first ?? Self.unspecifiedAddress),
        "destination_ip": .string(sdp?.destinationAddress ?? Self.unspecifiedAddress),
        "source_port": .integer(sourcePort),
        "destination_port": .integer(port),
      ]
    } else {
      parameters = Self.receiverParameters(sdp, interfaces: interfaces)
    }
    // with one leg there is nothing for this to say that `master_enable` does not
    parameters["rtp_enabled"] = true
    let enabled = sdp != nil && (endpoint.isSender ? isSenderEnabled(endpoint) : isReceiverEnabled(endpoint))
    return NMOSConnectionState(masterEnable: enabled, transportParameters: [parameters])
  }

  /// What a receiver's parameters are when it receives the described stream; with no
  /// description, what an unconfigured receiver presents.
  private static func receiverParameters(_ sdp: MediaStreamSDP?, interfaces: [String]) -> NMOSTransportParameters {
    guard let sdp else {
      return [
        "source_ip": .null, "multicast_ip": .null, "destination_port": .integer(defaultPort),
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
      var interface = parameters["interface_ip"]?.nonEmptyString.flatMap { $0 == "auto" ? nil : $0 }
      if interface == nil { interface = await endpoint.interfaceAddresses.first }
      guard let interface else {
        throw NMOSConnectionError.invalid("A unicast stream needs an `interface_ip` to be received on")
      }
      sdp.destinationAddress = interface
    }
    if let port = parameters["destination_port"]?.integerValue {
      sdp.destinationPort = UInt16(clamping: port)
    }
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
      destinationPort: UInt16(defaultPort),
      payloadType: sampleSize == 16 ? 96 : 97,
      sampleSize: sampleSize,
      sampleRate: UInt32(exactly: mode.samplingRate.rounded()).flatMap { $0 > 0 ? $0 : nil } ?? 48000,
      channelCount: mode.channelCount > 0 ? mode.channelCount : 2,
      packetTime: mode.packetTime > 0 && mode.packetTime.isFinite ? TimeInterval(mode.packetTime) : 1e-3,
      direction: .receiveOnly
    )
  }

  // MARK: Sender destination

  /// The address families an AES67 sender can be pointed at: MediaStreamSDP describes `IN IP4`
  /// connections only (RFC 8866 Section 5.7), so an IPv6 destination is refused until it does.
  private static let senderFamilies: Set<sa_family_t> = [sa_family_t(AF_INET)]

  /// The cast modes a sender's AES70-21 Aes67StreamTransmissionCapabilities advertise.
  private struct CastModes {
    var unicast: Bool
    var multicast: Bool
  }

  /// Where a sender sends: IS-05 `destination_ip` and `destination_port`.
  private struct Destination: Equatable {
    var address: String
    var port: Int64
  }

  /// The cast modes of a sender whose `destination_ip` is settable, nil where it is fixed: it
  /// advertises UnicastCapable, MulticastCapable or both.
  private func castModes(for endpoint: NMOSOcaEndpoint) -> CastModes? {
    guard endpoint.isSender, let capabilities = adaptationData(of: endpoint)?.transmissionCapabilities else {
      return nil
    }
    let modes = CastModes(
      unicast: capabilities.contains(.unicastCapable), multicast: capabilities.contains(.multicastCapable)
    )
    return modes.unicast || modes.multicast ? modes : nil
  }

  /// An AES67 sender whose adaptation data advertises a cast mode may be given a new
  /// `destination_ip` and `destination_port` (`auto` keeps the one it has); the other
  /// parameters are fixed at what they are. IS-05 constraints are advisory, so `destination_ip`
  /// carries none: validate(_:staged:) checks it.
  public func senderConstraints(of endpoint: NMOSOcaEndpoint) async throws -> [[String: NMOSConstraint]] {
    let fixed = try await active(of: endpoint).transportParameters.map { $0.mapValues { NMOSConstraint.fixed($0) } }
    guard castModes(for: endpoint) != nil, var leg = fixed.first else { return fixed }
    leg["destination_ip"] = NMOSConstraint()
    leg["destination_port"] = NMOSConstraint()
    return [leg]
  }

  /// A staged change of destination is set with SetEndpointAdaptationData, then the sender is
  /// started with ConnectAndStart (AES70-21 Annex F) if `master_enable` is true, or stopped and
  /// disconnected first with StopAndDisconnect if it is false and the sender is enabled. An
  /// unchanged destination is not sent, so the stream runs on. A failure puts the sender back
  /// as it was.
  public func activateSender(_ endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws {
    let current = try await active(of: endpoint)
    let previous = Self.destination(in: current, else: nil)
    let wanted = Self.destination(in: staged, else: previous)
    guard castModes(for: endpoint) != nil, wanted != previous else {
      guard staged.masterEnable != current.masterEnable else { return }
      return try await enableSender(endpoint, staged.masterEnable)
    }
    let stops = !staged.masterEnable && current.masterEnable
    if stops { try await applyEndpointCommand(.stopAndDisconnect, to: endpoint) }
    var moved = false
    do {
      try await setDestination(endpoint, wanted)
      moved = true
      if staged.masterEnable { try await applyEndpointCommand(.connectAndStart, to: endpoint) }
    } catch {
      await restoreSender(endpoint, to: moved ? previous : nil, starting: current.masterEnable && (stops || moved))
      throw error
    }
  }

  /// Refuses a staged `destination_ip` the sender cannot send to (400): not an address, the
  /// unspecified address, a family it cannot describe, or a unicast address or group its
  /// TransmissionCapabilities lack. `auto` keeps the address it has.
  public func validate(_ endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws {
    guard let modes = castModes(for: endpoint),
          let address = staged.transportParameters.first?["destination_ip"]?.nonEmptyString, address != "auto"
    else { return }
    try Self.check(address, modes)
  }

  /// `address` parsed (inet_pton) and checked against what the sender can send to.
  private static func check(_ address: String, _ modes: CastModes) throws {
    let parsed = [AF_INET, AF_INET6].lazy.compactMap {
      try? sockaddr_storage(family: sa_family_t($0), presentationAddress: address)
    }.first
    guard let parsed, !parsed.isUnspecified else {
      throw NMOSConnectionError.invalid("`destination_ip` \(address) is not an address a sender can send to")
    }
    guard senderFamilies.contains(parsed.ss_family) else {
      throw NMOSConnectionError.invalid("IPv6 not supported by this sender")
    }
    if parsed.isMulticast, !modes.multicast {
      throw NMOSConnectionError.invalid("This sender cannot send to a multicast group (no MulticastCapable)")
    }
    if !parsed.isMulticast, !modes.unicast {
      throw NMOSConnectionError.invalid("This sender cannot send to a unicast address (no UnicastCapable)")
    }
  }

  /// The destination `state` stages, with what `current` has for a parameter it leaves `auto`.
  private static func destination(in state: NMOSConnectionState, else current: Destination?) -> Destination {
    let parameters = state.transportParameters.first ?? [:]
    let address = parameters["destination_ip"]?.nonEmptyString.flatMap { $0 == "auto" ? nil : $0 }
    return Destination(
      address: address ?? current?.address ?? unspecifiedAddress,
      port: parameters["destination_port"]?.integerValue ?? current?.port ?? defaultPort
    )
  }

  /// Points the sender at `destination` with SetEndpointAdaptationData: its own AES70-21
  /// Aes67EndpointAdaptationData with the first IPParameters' destination changed (one on its
  /// first network assignment if it has none) and no ActiveSDP, which ConfigureEndpointFromSDP sets.
  private func setDestination(_ endpoint: NMOSOcaEndpoint, _ destination: Destination) async throws {
    let current = endpoint.refreshed
    guard var data = adaptationData(of: current) else {
      throw NMOSConnectionError.failed("The sender's adaptation data could not be read")
    }
    if data.ipParameters.isEmpty {
      data.ipParameters = [.init(networkAssignmentID: current.endpoint.networkAssignmentIDs.first ?? 0)]
    }
    data.ipParameters[0].destinationAddress = destination.address
    data.ipParameters[0].destinationPort = UInt16(clamping: destination.port)
    (data.activeSDP, data.mediaIDType, data.mediaID) = ("", .none, "")
    do {
      try await endpoint.application.setEndpointAdaptationData(
        endpointID: endpoint.endpoint.idInternal,
        data: data.blob,
        from: NMOSOcaControlController.connection
      )
    } catch {
      throw NMOSConnectionError(error)
    }
  }

  /// Puts a sender back after a failed activation: at `previous`, the destination it had
  /// before one was set, unless it had none, and started again if `starting`. Best effort:
  /// the activation's own failure is what the client is told.
  private func restoreSender(_ endpoint: NMOSOcaEndpoint, to previous: Destination?, starting: Bool) async {
    if let previous, previous.address != Self.unspecifiedAddress { try? await setDestination(endpoint, previous) }
    guard starting else { return }
    try? await applyEndpointCommand(.connectAndStart, to: endpoint)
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
