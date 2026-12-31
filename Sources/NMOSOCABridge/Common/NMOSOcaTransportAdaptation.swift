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
import SwiftOCA
import SwiftOCADevice

/// What the bridge needs to know about one media transport (AES67, Dante, IEEE 1722) that
/// AES70 leaves to the adaptation: which endpoints are its, how IS-04 describes them,
/// and how IS-05 reads and changes their connections.
@OcaDevice
public protocol NMOSOcaTransportAdaptation: Sendable {
  /// Whether this adaptation presents the endpoint. Adaptations are asked in the order
  /// they were registered and the first to claim an endpoint has it, so one transport
  /// can take some endpoints of an application (Dante channels carried by AES67 flows).
  func claims(_ endpoint: NMOSOcaEndpoint) async -> Bool

  /// What these methods read of the device's objects beyond the endpoint's own helpers,
  /// which the bridge then observes.
  var observedProperties: NMOSOcaObservedProperties { get }

  // MARK: IS-04

  /// The endpoint's name in its own transport, from which the IDs of its resources are
  /// derived so that any node presenting it gives the same; nil derives them from the
  /// node instead. Changing it changes the resources, as IS-04 requires of a new endpoint.
  func nativeIdentity(of endpoint: NMOSOcaEndpoint) async -> String?

  /// Where the native name is unique, and so which namespace its IDs are derived in.
  var nativeScope: NMOSOcaNativeScope { get }

  /// The transport URN, with its subclassification where it has one, such as
  /// `urn:x-nmos:transport:rtp.mcast`.
  func transport(of endpoint: NMOSOcaEndpoint) async -> String

  /// The names of the node interfaces the endpoint is bound to, one per leg.
  func interfaceBindings(of endpoint: NMOSOcaEndpoint) async -> [String]

  /// Whether a sending endpoint has a transport file to publish at `manifest_href`.
  func hasTransportFile(_ endpoint: NMOSOcaEndpoint) async -> Bool

  // MARK: IS-05

  /// The constraints on a receiving endpoint's transport parameters, one element per leg.
  func receiverConstraints(of endpoint: NMOSOcaEndpoint) async throws -> [[String: NMOSConstraint]]

  /// The constraints on a sending endpoint's transport parameters, one element per leg. By
  /// default a sender's stream is set up outside NMOS, so each is fixed at what it is.
  func senderConstraints(of endpoint: NMOSOcaEndpoint) async throws -> [[String: NMOSConstraint]]

  /// Checks settings about to be staged on the endpoint beyond what its advisory constraints
  /// say. Throws `NMOSConnectionError.invalid` (400) for a value it cannot be given.
  func validate(_ endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws

  /// The endpoint's current connection, read from its adaptation data. The peer ID is
  /// nil: the device does not know which NMOS resource is at the other end.
  func active(of endpoint: NMOSOcaEndpoint) async throws -> NMOSConnectionState

  /// A sending endpoint's transport file, nil when it has none at present.
  func transportFile(of endpoint: NMOSOcaEndpoint) async throws -> NMOSTransportFile?

  /// The transport parameters a transport file implies for a receiving endpoint, one
  /// element per leg; a transport that takes none from files refuses the file.
  func transportParameters(
    from file: NMOSTransportFile,
    for endpoint: NMOSOcaEndpoint
  ) async throws -> [NMOSTransportParameters]?

  /// Applies the settings to a receiving endpoint through the application's AES70
  /// methods. Throws `NMOSConnectionError`; the new state is read back from the device
  /// afterwards.
  func activateReceiver(_ endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws

  /// Applies the settings to a sending endpoint. Throws `NMOSConnectionError`; the new state
  /// is read back from the device afterwards. By default its parameters are fixed, so only
  /// `master_enable` can change, through `enableSender`.
  func activateSender(_ endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws

  /// Enables or disables a sending endpoint, as its IS-05 `master_enable` says. Throws
  /// `NMOSConnectionError`; the new state is read back from the device afterwards.
  func enableSender(_ endpoint: NMOSOcaEndpoint, _ enabled: Bool) async throws

  /// Whether a sending endpoint whose status is `state` transmits, which is its IS-05
  /// `master_enable`.
  func isSenderEnabled(in state: OcaMediaStreamEndpointState) -> Bool

  /// What an activation that succeeded leaves the endpoint doing: by default, what the
  /// device reports straight afterwards.
  func activatedState(of endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws -> NMOSConnectionState
}

public extension NMOSOcaTransportAdaptation {
  /// An endpoint of a transport that gives it no name of its own is named by the node.
  func nativeIdentity(of endpoint: NMOSOcaEndpoint) async -> String? { nil }

  var nativeScope: NMOSOcaNativeScope { .universal }

  /// The ID of the source, flow, sender or receiver that stands for the endpoint.
  func id(_ kind: NMOSResourceKind, of endpoint: NMOSOcaEndpoint, in ids: NMOSOcaResourceIDs) async -> NMOSID {
    await ids.id(kind, of: endpoint, native: nativeIdentity(of: endpoint), scope: nativeScope)
  }

  /// The transport URN with any subclassification removed, as IS-05 `/transporttype`
  /// reports it.
  func transportType(of endpoint: NMOSOcaEndpoint) async -> String {
    await NMOSOcaTransport.base(of: transport(of: endpoint))
  }

  /// The interfaces AES70 says the endpoint is assigned to.
  func interfaceBindings(of endpoint: NMOSOcaEndpoint) async -> [String] {
    await endpoint.interfaceNames
  }

  /// IS-04 requires an RTP sender to give the location of its SDP file; the other
  /// transports have no transport file, so their `manifest_href` is null.
  func hasTransportFile(_ endpoint: NMOSOcaEndpoint) async -> Bool {
    guard endpoint.isSender else { return false }
    return await transportType(of: endpoint) == NMOSOcaTransport.rtp
  }

  /// An endpoint is active while its connection is enabled, which is IS-05's
  /// `master_enable`: IS-04 and IS-05 must say the same of it.
  func isActive(_ endpoint: NMOSOcaEndpoint) async -> Bool {
    await (try? active(of: endpoint).masterEnable) ?? false
  }

  func transportFile(of endpoint: NMOSOcaEndpoint) async throws -> NMOSTransportFile? { nil }

  func transportParameters(
    from file: NMOSTransportFile,
    for endpoint: NMOSOcaEndpoint
  ) async throws -> [NMOSTransportParameters]? {
    throw await NMOSConnectionError.noTransportFile(transportType(of: endpoint))
  }

  func constraints(of endpoint: NMOSOcaEndpoint) async throws -> [[String: NMOSConstraint]] {
    guard endpoint.isSender else { return try await receiverConstraints(of: endpoint) }
    return try await senderConstraints(of: endpoint)
  }

  func senderConstraints(of endpoint: NMOSOcaEndpoint) async throws -> [[String: NMOSConstraint]] {
    try await fixedConstraints(of: endpoint)
  }

  /// Each of the endpoint's transport parameters fixed at what it is now.
  func fixedConstraints(of endpoint: NMOSOcaEndpoint) async throws -> [[String: NMOSConstraint]] {
    try await active(of: endpoint).transportParameters.map { $0.mapValues { .fixed($0) } }
  }

  /// The constraints say all there is to check.
  func validate(_ endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws {}

  /// A sender is disabled only while Connected, where an IEEE 1722 talker stopped with Stop
  /// waits (STREAMING_WAIT); a talker with no listener, or a Dante transmit channel, is Ready.
  func isSenderEnabled(in state: OcaMediaStreamEndpointState) -> Bool {
    state != .connected
  }

  /// Whether a sending endpoint transmits, as its status in the application says now; one
  /// with no status is enabled.
  func isSenderEnabled(_ endpoint: NMOSOcaEndpoint) -> Bool {
    let state = try? endpoint.application.endpointStatus(endpoint.endpoint.idInternal).state
    return state.map(isSenderEnabled(in:)) ?? true
  }

  func activate(_ endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws {
    guard endpoint.isSender else { return try await activateReceiver(endpoint, staged: staged) }
    try await activateSender(endpoint, staged: staged)
  }

  /// The parameters are fixed by the constraints, so only the enablement can change; an
  /// unchanged one is not sent.
  func activateSender(_ endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws {
    try await enableSender(endpoint, staged.masterEnable, from: active(of: endpoint))
  }

  /// Enables or disables a sending endpoint whose state is `current` as `enabled` says, sending
  /// nothing when it is so already.
  func enableSender(_ endpoint: NMOSOcaEndpoint, _ enabled: Bool, from current: NMOSConnectionState) async throws {
    guard enabled != current.masterEnable else { return }
    try await enableSender(endpoint, enabled)
  }

  /// Enables a sending endpoint with ApplyEndpointCommand ConnectAndStart and disables it with
  /// StopAndDisconnect (AES70-21 Annex F): an inactive IS-05 sender keeps no connection, where
  /// Stop would leave it Connected, announced and reserved but sending nothing.
  func enableSender(_ endpoint: NMOSOcaEndpoint, _ enabled: Bool) async throws {
    try await applyEndpointCommand(enabled ? .connectAndStart : .stopAndDisconnect, to: endpoint)
  }

  /// Applies an ApplyEndpointCommand to the endpoint. A refusal fails: Locked is 423, and
  /// anything else (NotImplemented included) 500, as IS-05 answers a request that meets the
  /// schema and the constraints but cannot be carried out.
  func applyEndpointCommand(_ command: OcaMediaStreamEndpointCommand, to endpoint: NMOSOcaEndpoint) async throws {
    do {
      try await endpoint.application.applyEndpointCommand(
        endpointID: endpoint.endpoint.idInternal,
        command: command,
        from: NMOSOcaControlController.connection
      )
    } catch {
      throw Self.refusal(of: command, error)
    }
  }

  /// The IS-05 error for an ApplyEndpointCommand the device refused with `error`.
  internal static func refusal(of command: OcaMediaStreamEndpointCommand, _ error: any Error) -> NMOSConnectionError {
    if case Ocp1Error.status(.locked) = error { return NMOSConnectionError(error) }
    let reason = if case let Ocp1Error.status(status) = error { "\(status)" } else { "\(error)" }
    return NMOSConnectionError.failed("The device refused ApplyEndpointCommand \(command) (\(reason))")
  }

  /// What an activation that succeeded leaves the endpoint doing, read from the device.
  func activatedState(of endpoint: NMOSOcaEndpoint, staged: NMOSConnectionState) async throws -> NMOSConnectionState {
    try await active(of: endpoint.refreshed)
  }
}
