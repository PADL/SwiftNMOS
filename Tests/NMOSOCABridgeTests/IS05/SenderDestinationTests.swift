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

import FlyingFox
import Foundation
import NMOS
import NMOSOCABridge
import SwiftOCA
import SwiftOCADevice
import XCTest

/// An AES67 sender whose adaptation data advertises a cast mode (AES70-21
/// Aes67StreamTransmissionCapabilities) is given its IS-05 `destination_ip` and
/// `destination_port` with SetEndpointAdaptationData.
final class SenderDestinationTests: XCTestCase {
  private static let multicast = """
  v=0\r\no=- 1311738121 1311738121 IN IP4 192.168.1.1\r\ns=Stage left I/O\r\nc=IN IP4 239.0.0.1/32\r\n\
  t=0 0\r\nm=audio 5004 RTP/AVP 96\r\na=rtpmap:96 L24/48000/8\r\na=sendonly\r\na=ptime:1\r\n
  """

  /// The adaptation data of a sender to `address`:`port` on network assignment 1, as the
  /// media bridge reports it.
  private static func adaptationData(
    _ address: String = "239.0.0.1",
    port: OcaUint16 = 5004,
    sdp: OcaSDPString = multicast,
    capabilities: Aes67StreamTransmissionCapabilities = [.unicastCapable, .multicastCapable]
  ) -> Aes67EndpointAdaptationData {
    Aes67EndpointAdaptationData(
      ipParameters: [.init(
        networkAssignmentID: 1, sourceAddress: "192.168.1.1", destinationAddress: address, timeToLive: 32,
        destinationPort: port
      )],
      payloadType: 96, remoteControlType: Aes67RemoteControlType.none, transmissionCapabilities: capabilities,
      activeSDP: sdp
    )
  }

  /// A running sender to 239.0.0.1:5004 on network assignment 1, with payload type 96.
  @OcaDevice
  private func makeApplication(
    _ capabilities: Aes67StreamTransmissionCapabilities = [.unicastCapable, .multicastCapable]
  ) async throws -> TestAes67Application {
    _ = try await TestDevice.networkManager()
    let application = try await TestAes67Application(
      role: TestDevice.role("Aes67"), deviceDelegate: OcaDevice.shared
    )
    application.sendersStart = true
    application.networkInterfaceAssignments = try await [TestDevice.interfaceAssignment(address: "192.168.1.20")]
    application.insert(endpoint: OcaMediaStreamEndpoint(
      idInternal: 1001, direction: .output, userLabel: "Tx 1", networkAssignmentIDs: [1]
    ), status: .init(state: .running))
    var endpoint = try application.endpoint(1001)
    endpoint.adaptationData = try Self.adaptationData(capabilities: capabilities).blob
    try application.update(endpoint: endpoint)
    return application
  }

  @OcaDevice
  private func patch(
    _ stack: ConnectionStack,
    _ path: String,
    _ body: [String: NMOSJSONValue]
  ) async throws -> HTTPStatusCode {
    var body = body
    body["activation"] = ["mode": "activate_immediate"]
    return try await stack.send(.PATCH, "\(path)/staged", .object(body)).status
  }

  /// The destinations SetEndpointAdaptationData was given, as `address:port`.
  @OcaDevice
  private func destinations(_ application: TestAes67Application) throws -> [String] {
    try application.adaptations.map {
      let ip = try XCTUnwrap($0.data.decode(Aes67EndpointAdaptationData.self).ipParameters.first)
      return "\(ip.destinationAddress):\(ip.destinationPort)"
    }
  }

  /// The `destination_ip` a PATCH stages on `path`, and the status it gets.
  @OcaDevice
  private func stage(
    _ stack: ConnectionStack,
    _ path: String,
    _ address: NMOSJSONValue
  ) async throws -> HTTPStatusCode {
    try await patch(stack, path, ["transport_params": [["destination_ip": address]]])
  }

  /// Its destination is settable and advertised with no pattern, as IS-05 constraints are
  /// advisory; a PATCH parses it and refuses what is no address, unspecified, or IPv6, which an
  /// `IN IP4` sender cannot describe.
  @OcaDevice
  func testAUnicastCapableSenderHasASettableDestination() async throws {
    let application = try await makeApplication()
    let stack = try await ConnectionStack([application])
    let path = "senders/\(await stack.id(application, 1001))"
    let constraints = try await stack.send(.GET, "\(path)/constraints")
    XCTAssertEqual(constraints.json, [[
      "source_ip": ["enum": ["192.168.1.1"]], "source_port": ["enum": [5004]], "rtp_enabled": ["enum": [true]],
      "destination_ip": [:], "destination_port": [:],
    ]])
    for address in ["not-an-address", "1.2.3", "300.1.1.1", "::g", "0.0.0.0", "127.0.0.1", "::1", "2001:db8::1", "ff3e::1"] {
      let refused = try await stage(stack, path, .string(address))
      XCTAssertEqual(refused, .badRequest, address)
    }
    XCTAssertTrue(application.adaptations.isEmpty)
    let unicast = try await stage(stack, path, "192.168.1.30")
    XCTAssertEqual(unicast, .ok)
    let group = try await stage(stack, path, "239.1.2.3")
    XCTAssertEqual(group, .ok)
    XCTAssertEqual(try destinations(application), ["192.168.1.30:5004", "239.1.2.3:5004"])
  }

  /// IPv6 is refused for what the sender is, not for its form: the error says so.
  @OcaDevice
  func testAnIPv6DestinationIsRefusedAsUnsupportedByTheSender() async throws {
    let application = try await makeApplication()
    let stack = try await ConnectionStack([application])
    let path = "senders/\(await stack.id(application, 1001))"
    var body: [String: NMOSJSONValue] = ["transport_params": [["destination_ip": "2001:db8::1"]]]
    body["activation"] = ["mode": "activate_immediate"]
    let response = try await stack.send(.PATCH, "\(path)/staged", .object(body))
    XCTAssertEqual(response.status, .badRequest)
    XCTAssertEqual(response.json?["error"], "IPv6 not supported by this sender")
  }

  @OcaDevice
  func testAUnicastOnlySenderIsGivenOnlyAUnicastAddress() async throws {
    let application = try await makeApplication([.unicastCapable])
    let stack = try await ConnectionStack([application])
    let path = "senders/\(await stack.id(application, 1001))"
    let constraints = try await stack.send(.GET, "\(path)/constraints")
    XCTAssertEqual(constraints.json?.arrayValue?.first?["destination_ip"], [:])
    let group = try await stage(stack, path, "239.1.2.3")
    XCTAssertEqual(group, .badRequest)
    let unicast = try await stage(stack, path, "192.168.1.30")
    XCTAssertEqual(unicast, .ok)
    XCTAssertEqual(try destinations(application), ["192.168.1.30:5004"])
  }

  @OcaDevice
  func testAMulticastOnlySenderIsGivenOnlyAMulticastGroup() async throws {
    let application = try await makeApplication([.multicastCapable])
    let stack = try await ConnectionStack([application])
    let path = "senders/\(await stack.id(application, 1001))"
    let unicast = try await stage(stack, path, "192.168.1.30")
    XCTAssertEqual(unicast, .badRequest)
    XCTAssertTrue(application.adaptations.isEmpty)
    let group = try await stage(stack, path, "239.1.2.3")
    XCTAssertEqual(group, .ok)
    XCTAssertEqual(try destinations(application), ["239.1.2.3:5004"])
  }

  /// A sender that reports no cast mode keeps every parameter fixed.
  @OcaDevice
  func testASenderWithoutTransmissionCapabilitiesIsFixed() async throws {
    let application = try await makeApplication([])
    let stack = try await ConnectionStack([application])
    let path = "senders/\(await stack.id(application, 1001))"
    let constraints = try await stack.send(.GET, "\(path)/constraints")
    XCTAssertEqual(constraints.json?.arrayValue?.first?["destination_ip"], ["enum": ["239.0.0.1"]])
    XCTAssertEqual(constraints.json?.arrayValue?.first?["destination_port"], ["enum": [5004]])
  }

  /// A new destination is set in the endpoint's own adaptation data, without the ActiveSDP,
  /// which leaves it Ready, then started with ConnectAndStart.
  @OcaDevice
  func testANewDestinationIsSetAndStarted() async throws {
    let application = try await makeApplication()
    let stack = try await ConnectionStack([application])
    let path = "senders/\(await stack.id(application, 1001))"
    let status = try await patch(stack, path, [
      "master_enable": true, "transport_params": [["destination_ip": "192.168.1.30", "destination_port": 5006]],
    ])
    XCTAssertEqual(status, .ok)
    let expected = try Self.adaptationData("192.168.1.30", port: 5006, sdp: "").blob
    XCTAssertEqual(application.adaptations.map(\.data), [expected])
    XCTAssertEqual(application.adaptations.map(\.id), [1001])
    XCTAssertEqual(application.commands.map(\.command), [.connectAndStart])
    XCTAssertEqual(application.endpointStatuses[1001]?.state, .running)
    let active = try await stack.send(.GET, "\(path)/active")
    XCTAssertEqual(active.json?["master_enable"], true)
    XCTAssertEqual(active.json?["transport_params"]?.arrayValue?.first?["destination_ip"], "192.168.1.30")
    XCTAssertEqual(active.json?["transport_params"]?.arrayValue?.first?["destination_port"], 5006)
  }

  /// A sender that reports no source port of its own sends from its destination port, so a
  /// `source_port` staged `auto` with a new port reads back as that port.
  @OcaDevice
  func testASourcePortStagedAutoFollowsTheNewPort() async throws {
    let application = try await makeApplication()
    let stack = try await ConnectionStack([application])
    let path = "senders/\(await stack.id(application, 1001))"
    let status = try await patch(stack, path, [
      "transport_params": [["destination_port": 5006, "source_port": "auto"]],
    ])
    XCTAssertEqual(status, .ok)
    let active = try await stack.send(.GET, "\(path)/active")
    XCTAssertEqual(active.json?["transport_params"]?.arrayValue?.first?["source_port"], 5006)
  }

  /// `auto` keeps the destination the sender has: a new port alone moves only the port.
  @OcaDevice
  func testAnAutoDestinationKeepsTheAddressItHas() async throws {
    let application = try await makeApplication()
    let stack = try await ConnectionStack([application])
    let path = "senders/\(await stack.id(application, 1001))"
    let status = try await patch(stack, path, [
      "transport_params": [["destination_ip": "auto", "destination_port": 5008]],
    ])
    XCTAssertEqual(status, .ok)
    XCTAssertEqual(try destinations(application), ["239.0.0.1:5008"])
    let active = try await stack.send(.GET, "\(path)/active")
    XCTAssertEqual(active.json?["transport_params"]?.arrayValue?.first?["destination_ip"], "239.0.0.1")
  }

  /// Disabled with a new destination, the sender is stopped and disconnected first, then
  /// given the destination, and left Ready.
  @OcaDevice
  func testADisabledSenderIsGivenItsDestinationAndLeftReady() async throws {
    let application = try await makeApplication()
    let stack = try await ConnectionStack([application])
    let path = "senders/\(await stack.id(application, 1001))"
    let status = try await patch(stack, path, [
      "master_enable": false, "transport_params": [["destination_ip": "192.168.1.30"]],
    ])
    XCTAssertEqual(status, .ok)
    XCTAssertEqual(application.commands.map(\.command), [.stopAndDisconnect])
    XCTAssertEqual(try destinations(application), ["192.168.1.30:5004"])
    XCTAssertEqual(application.endpointStatuses[1001]?.state, .ready)
    let active = try await stack.send(.GET, "\(path)/active")
    XCTAssertEqual(active.json?["master_enable"], false)
    XCTAssertEqual(active.json?["transport_params"]?.arrayValue?.first?["destination_ip"], "192.168.1.30")
  }

  /// An activation that changes nothing sends nothing, so the stream runs on.
  @OcaDevice
  func testAnUnchangedDestinationIsNotSent() async throws {
    let application = try await makeApplication()
    let stack = try await ConnectionStack([application])
    let path = "senders/\(await stack.id(application, 1001))"
    let status = try await patch(stack, path, [
      "master_enable": true, "transport_params": [["destination_ip": "239.0.0.1", "destination_port": "auto"]],
    ])
    XCTAssertEqual(status, .ok)
    XCTAssertTrue(application.adaptations.isEmpty)
    XCTAssertTrue(application.commands.isEmpty)
    XCTAssertEqual(application.interruptions, 0)
    XCTAssertEqual(application.endpointStatuses[1001]?.state, .running)
  }

  /// A destination the device refuses fails the activation (ParameterError 400, Locked 423)
  /// and changes nothing.
  @OcaDevice
  func testARefusedDestinationChangesNothing() async throws {
    let application = try await makeApplication()
    let stack = try await ConnectionStack([application])
    let path = "senders/\(await stack.id(application, 1001))"
    let moved: [String: NMOSJSONValue] = ["transport_params": [["destination_ip": "192.168.1.30"]]]
    application.adaptationRefusal = .parameterError
    let refused = try await patch(stack, path, moved)
    XCTAssertEqual(refused, .badRequest)
    application.adaptationRefusal = .locked
    let locked = try await patch(stack, path, moved)
    XCTAssertEqual(locked, .locked)
    XCTAssertTrue(application.commands.isEmpty)
    XCTAssertEqual(application.interruptions, 0)
    XCTAssertEqual(application.endpointStatuses[1001]?.state, .running)
    let active = try await stack.send(.GET, "\(path)/active")
    XCTAssertEqual(active.json?["master_enable"], true)
    XCTAssertEqual(active.json?["transport_params"]?.arrayValue?.first?["destination_ip"], "239.0.0.1")
  }

  /// A start refused after the destination was set puts the sender back at the destination
  /// it had, running.
  @OcaDevice
  func testARefusedStartPutsTheSenderBack() async throws {
    let application = try await makeApplication()
    let stack = try await ConnectionStack([application])
    let path = "senders/\(await stack.id(application, 1001))"
    application.nextStartRefusal = .deviceError
    let status = try await patch(stack, path, ["transport_params": [["destination_ip": "192.168.1.30"]]])
    XCTAssertEqual(status, .internalServerError)
    XCTAssertEqual(try destinations(application), ["192.168.1.30:5004", "239.0.0.1:5004"])
    XCTAssertEqual(application.commands.map(\.command), [.connectAndStart])
    XCTAssertEqual(application.endpointStatuses[1001]?.state, .running)
    let active = try await stack.send(.GET, "\(path)/active")
    XCTAssertEqual(active.json?["master_enable"], true)
    XCTAssertEqual(active.json?["transport_params"]?.arrayValue?.first?["destination_ip"], "239.0.0.1")
    let staged = try await stack.send(.GET, "\(path)/staged")
    XCTAssertEqual(staged.json?["transport_params"]?.arrayValue?.first?["destination_ip"], "239.0.0.1")
  }
}
