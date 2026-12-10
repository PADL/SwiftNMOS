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
@testable import NMOS
import Synchronization
import XCTest

/// A node on a management network and a media network: every URL it gives is at the
/// address its reader can reach, and `api.endpoints` still lists them all.
final class NMOSNodeAddressingTests: XCTestCase {
  private typealias Endpoint = NMOSNodeResource.Endpoint

  private let ids = FixtureResources()
  private static let management = "192.168.2.7"
  private static let media = "169.254.13.13"
  private static let mediaSecond = "169.254.164.108"
  private static let unique = "fd00::7"
  /// A link-local address, with the zone of the interface it is on.
  private static let linkLocal = "fe80::7%eth1"
  private static let hosts = hosts(media: media)

  private static func hosts(media: String) -> [String] {
    [management, unique, media, mediaSecond, linkLocal]
  }

  private static func endpoints(media: String = media) -> [Endpoint] {
    hosts(media: media).map { .init(host: $0, port: 80) }
  }

  private static func manifest(_ authority: String, sender: NMOSID) -> String {
    "http://\(authority)/x-nmos/connection/v1.1/single/senders/\(sender)/transportfile"
  }

  /// The device's controls as it is described: the Connection API and the control protocol
  /// at each endpoint.
  private static func controls(at endpoints: [Endpoint] = endpoints()) -> [String] {
    endpoints.flatMap {
      let scheme = $0.protocol == "https" ? "wss" : "ws"
      return [
        "\($0.baseURL)/x-nmos/connection/v1.1/",
        "\(scheme)://\($0.authority)/x-nmos/ncp/v1.0",
      ]
    }
  }

  /// The node as it is described: every URL at its first address.
  private func resources(
    label: String = "node",
    endpoints: [Endpoint] = endpoints(),
    controls: [String]? = nil
  ) -> [NMOSResource] {
    var resources = ids.all.filter { $0.kind != .node && $0.kind != .device && $0.kind != .sender }
    var sender = ids.senderResource
    sender.manifestHref = Self.manifest("\(Self.management):80", sender: ids.sender)
    resources += [
      .node(NMOSNodeResource(
        id: ids.node, label: label, description: "", href: "http://\(Self.management):80/",
        api: .init(versions: [.v1_3], endpoints: endpoints)
      )),
      .device(NMOSDeviceResource(
        id: ids.device, label: "device", description: "", nodeID: ids.node,
        controls: (controls ?? Self.controls(at: endpoints)).map {
          .init(
            href: $0,
            type: $0.hasPrefix("ws") ? "urn:x-nmos:control:ncp/v1.0" : "urn:x-nmos:control:sr-ctrl/v1.1"
          )
        }
      )),
      .sender(sender),
    ]
    return resources
  }

  private static func configuration(registryURL: URL? = nil) -> NMOSNodeConfiguration {
    NMOSNodeConfiguration(registryURL: registryURL, heartbeatInterval: .milliseconds(40))
  }

  /// The node, serving its Node API to requests a test makes.
  private func node() async -> NMOSNode {
    let node = NMOSNode(configuration: Self.configuration())
    await node.store.reconcile(resources(), replacing: Set(NMOSResourceKind.allCases))
    await node.attach(to: DiscardingRegistrar())
    return node
  }

  private static func request(
    _ path: String = "/",
    host: String?,
    remote: HTTPRequest.Address? = .ip4("169.254.1.2", port: 50000),
    local: HTTPRequest.Address? = nil
  ) -> HTTPRequest {
    var headers = HTTPHeaders()
    if let host { headers[.host] = host }
    return HTTPRequest(
      method: .GET, version: .http11, path: path, query: [], headers: headers,
      body: HTTPBodySequence(data: Data()), remoteAddress: remote, localAddress: local
    )
  }

  private func get(
    _ path: String,
    from node: NMOSNode,
    host: String?,
    remote: HTTPRequest.Address?,
    local: HTTPRequest.Address?
  ) async throws -> NMOSJSONValue {
    let request = Self.request(path, host: host, remote: remote, local: local)
    let response = try await node.router.handleRequest(request)
    XCTAssertEqual(response.statusCode, .ok, path)
    return try await NMOSJSONValue(data: response.bodyData)
  }

  private func assertURLs(
    at authority: String,
    from node: NMOSNode,
    host: String?,
    remote: HTTPRequest.Address? = .ip4("169.254.1.2", port: 50000),
    local: HTTPRequest.Address? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    let get = { (path: String) in
      try await self.get(path, from: node, host: host, remote: remote, local: local)
    }
    let manifest = NMOSJSONValue.string(Self.manifest(authority, sender: ids.sender))
    let nodeJSON = try await get("/x-nmos/node/v1.3/self")
    XCTAssertEqual(nodeJSON["href"], .string("http://\(authority)/"), file: file, line: line)
    // every address is still listed
    let listed = nodeJSON["api"]?["endpoints"]?.arrayValue?.compactMap { $0["host"]?.stringValue }
    XCTAssertEqual(listed, Self.hosts, file: file, line: line)

    let senders = try await get("/x-nmos/node/v1.3/senders")
    XCTAssertEqual(senders.arrayValue?.first?["manifest_href"], manifest, file: file, line: line)
    let sender = try await get("/x-nmos/node/v1.3/senders/\(ids.sender)")
    XCTAssertEqual(sender["manifest_href"], manifest, file: file, line: line)

    let device = try await get("/x-nmos/node/v1.3/devices/\(ids.device)")
    let controls = device["controls"]?.arrayValue?.compactMap { $0["href"]?.stringValue } ?? []
    XCTAssertEqual(controls, Self.reordered(Self.controls(), at: authority), file: file, line: line)
  }

  /// `controls` with those the client can reach first, WebSocket ones included, and none
  /// dropped, each part in the order the device lists them.
  private static func reordered(_ controls: [String], at authority: String) -> [String] {
    let isReachable = { (href: String) in href.contains("://\(authority)/") }
    return controls.filter(isReachable) + controls.filter { !isReachable($0) }
  }

  func testARequestToTheMediaAddressIsAnsweredWithURLsThere() async throws {
    let node = await node()
    try await assertURLs(at: "\(Self.media):80", from: node, host: Self.media)
    try await assertURLs(at: "\(Self.mediaSecond):80", from: node, host: "\(Self.mediaSecond):80")
  }

  func testARequestToTheManagementAddressIsAnsweredWithURLsThere() async throws {
    let node = await node()
    try await assertURLs(
      at: "\(Self.management):80", from: node, host: "\(Self.management):80",
      remote: .ip4("192.168.2.20", port: 50000)
    )
  }

  func testARequestToAnIPv6AddressIsAnsweredWithBracketedURLs() async throws {
    let node = await node()
    try await assertURLs(
      at: "[\(Self.unique)]:80", from: node, host: "[\(Self.unique)]:80",
      remote: .ip6("fd00::20", port: 50000)
    )
  }

  func testTheHostIsMatchedWithoutRegardToCaseOrATrailingDot() async throws {
    let node = await node()
    try await assertURLs(
      at: "[\(Self.unique)]:80", from: node, host: "[FD00::7]", remote: .ip4(
        "192.168.2.20",
        port: 50000
      )
    )
    try await assertURLs(at: "\(Self.media):80", from: node, host: "\(Self.media).:80")

    let endpoints = [Endpoint(host: Self.management, port: 80), .init(host: "r1.local", port: 80)]
    let host = NMOSRequest.hostAndPort("R1.Local.:80")
    XCTAssertEqual(endpoints.endpoint(at: host.host, port: host.port), endpoints[1])
  }

  func testAHostWithoutAPortNamesTheDefaultPortOfTheEndpointsProtocol() {
    let endpoints = [
      Endpoint(host: Self.media, port: 8080),
      .init(host: Self.media, port: 443, protocol: "https"),
      .init(host: Self.media, port: 80),
    ]
    XCTAssertEqual(endpoints.endpoint(at: Self.media, port: nil), endpoints[1])
    XCTAssertEqual(endpoints.endpoint(at: Self.media, port: 80), endpoints[2])
    // a port that no endpoint at the host has still finds the host
    XCTAssertEqual(endpoints.endpoint(at: Self.media, port: 9), endpoints[0])
    XCTAssertNil(endpoints.endpoint(at: Self.management, port: nil))
  }

  func testAClientNamingTheNodeByNameIsAnsweredAtTheAddressItConnectedTo() async throws {
    // a controller that connects by mDNS name: Host is r1.local, and the management address
    // is listed first
    let node = await node()
    try await assertURLs(
      at: "\(Self.media):80", from: node, host: "r1.local:80",
      remote: .ip4("169.254.20.20", port: 50000), local: .ip4(Self.media, port: 80)
    )
    try await assertURLs(
      at: "\(Self.management):80", from: node, host: "r1.local:80",
      remote: .ip4("192.168.2.50", port: 50000), local: .ip4(Self.management, port: 80)
    )
    // a dual-stack socket gives an IPv4 client's addresses v4-mapped
    try await assertURLs(
      at: "\(Self.media):80", from: node, host: "r1.local:80",
      remote: .ip6("::ffff:169.254.20.20", port: 50000), local: .ip6(
        "::ffff:\(Self.media)",
        port: 80
      )
    )
  }

  func testAnIPv6LinkLocalClientNamingTheNodeByNameIsAnsweredAtItsLinkLocalAddress() async throws {
    // the local address has no zone; the URLs carry none either, as the reader applies its own
    let node = await node()
    try await assertURLs(
      at: "[fe80::7]:80", from: node, host: "r1.local:80",
      remote: .ip6("fe80::20", port: 50000), local: .ip6("fe80::7", port: 80)
    )
  }

  func testAHostNamingAScopedIPv6EndpointIsAnsweredThere() async throws {
    let node = await node()
    try await assertURLs(
      at: "[fe80::7]:80", from: node, host: "[fe80::7%25eth1]:80",
      remote: .ip6("fe80::20", port: 50000)
    )
  }

  func testOneLinkLocalAddressOnTwoInterfacesChoosesTheFirstListed() {
    let endpoints = [
      Endpoint(host: "fe80::7%eth1", port: 80),
      .init(host: "fe80::7%eth2", port: 80),
    ]
    XCTAssertEqual(endpoints.endpoint(at: "fe80::7", port: 80), endpoints[0])
    XCTAssertEqual(Array(endpoints.reversed()).endpoint(at: "fe80::7", port: nil), endpoints[1])
    // a zone that names one of them chooses it
    XCTAssertEqual(endpoints.endpoint(at: "fe80::7%25eth2", port: 80), endpoints[1])
    // either way the URLs are the same, as they carry no zone
    XCTAssertEqual(endpoints.map(\.authority), ["[fe80::7]:80", "[fe80::7]:80"])
  }

  func testAnUnknownHostWithoutALocalAddressIsAnsweredInTheClientsAddressFamily() async throws {
    let node = await node()
    // a name, not an address: IPv4 for an IPv4 client, even one on a dual-stack socket
    try await assertURLs(at: "\(Self.management):80", from: node, host: "r1.local")
    try await assertURLs(
      at: "\(Self.management):80", from: node, host: nil, remote: .ip6(
        "::ffff:192.168.2.20",
        port: 50000
      )
    )
    try await assertURLs(
      at: "[\(Self.unique)]:80",
      from: node,
      host: nil,
      remote: .ip6("fd00::20", port: 50000)
    )
    // a local address that is not one of the node's endpoints is no better
    try await assertURLs(
      at: "\(Self.management):80", from: node, host: nil,
      remote: .ip4("169.254.20.20", port: 50000), local: .ip4("10.0.0.5", port: 80)
    )
  }

  func testTheHostIsPreferredToTheLocalAddress() async throws {
    let node = await node()
    try await assertURLs(
      at: "\(Self.media):80", from: node, host: "\(Self.media):80",
      remote: .ip4("169.254.20.20", port: 50000), local: .ip4(Self.management, port: 80)
    )
  }

  func testTheLocalAddressPortChoosesBetweenServersAtOneAddress() {
    let endpoints = [Endpoint(host: Self.media, port: 80), .init(host: Self.media, port: 8080)]
    let request = NMOSRequest(
      http: Self.request(host: "r1.local", local: .ip4(Self.media, port: 8080)),
      parameters: [:]
    )
    XCTAssertEqual(request.servingEndpoint(among: endpoints), endpoints[1])
  }

  func testAURLMovesToTheServerTheClientReachedPortIncluded() {
    // two servers serving the same APIs, the second on the media network only
    let endpoints = [Endpoint(host: Self.management, port: 80), .init(host: Self.media, port: 8080)]
    let href = "http://\(Self.management):80/x-nmos/node/v1.3/"
    let request = NMOSRequest(http: Self.request(host: "\(Self.media):8080"), parameters: [:])
    let reached = request.servingEndpoint(among: endpoints)
    XCTAssertEqual(reached, endpoints[1])
    XCTAssertEqual(
      reached.map { NMOSResource.rehosted(href, to: $0, among: endpoints) },
      "http://\(Self.media):8080/x-nmos/node/v1.3/"
    )
    // a URL at none of the node's endpoints is not the node's to move
    let elsewhere = "http://192.0.2.9:80/x-nmos/"
    XCTAssertEqual(NMOSResource.rehosted(elsewhere, to: endpoints[1], among: endpoints), elsewhere)
  }

  func testEachURLMovesToTheEndpointWithItsOwnProtocol() {
    // http on 80 and https on 443 at each address: a Host without a port names both
    let endpoints = [Self.management, Self.media].flatMap {
      [Endpoint(host: $0, port: 443, protocol: "https"), Endpoint(host: $0, port: 80)]
    }
    let http = "http://\(Self.management):80/x-nmos/node/v1.3/"
    let https = "https://\(Self.management):443/x-nmos/connection/v1.1/"
    let wss = "wss://\(Self.management):443/x-nmos/ncp/v1.0"
    for endpoints in [endpoints, endpoints.reversed()] {
      let request = NMOSRequest(http: Self.request(host: Self.media), parameters: [:])
      guard let reached = request.servingEndpoint(among: endpoints)
      else { return XCTFail("no endpoint") }
      XCTAssertEqual(reached.host, Self.media)
      let rehosted = { (href: String) in
        NMOSResource.rehosted(href, to: reached, among: endpoints)
      }
      XCTAssertEqual(rehosted(http), "http://\(Self.media):80/x-nmos/node/v1.3/")
      XCTAssertEqual(rehosted(https), "https://\(Self.media):443/x-nmos/connection/v1.1/")
      XCTAssertEqual(rehosted(wss), "wss://\(Self.media):443/x-nmos/ncp/v1.0")
    }
  }

  func testAMovedURLKeepsItsPathQueryAndFragmentAsTheyAre() {
    let endpoints = Self.endpoints()
    let media = endpoints[2]
    let unique = endpoints[1]
    let rehosted = { (href: String, endpoint: Endpoint) in
      NMOSResource.rehosted(href, to: endpoint, among: endpoints)
    }
    let path = "/x-nmos/a%20b/c%2Fd?label=%26x&n=1#part%20two"
    XCTAssertEqual(
      rehosted("http://\(Self.management):80\(path)", media),
      "http://\(Self.media):80\(path)"
    )
    XCTAssertEqual(
      rehosted("http://\(Self.management):80\(path)", unique),
      "http://[\(Self.unique)]:80\(path)"
    )
    XCTAssertEqual(rehosted("http://[FD00::7]\(path)", media), "http://\(Self.media):80\(path)")
    // a query with no path, at the default port of the scheme
    XCTAssertEqual(
      rehosted("http://\(Self.management)?n=1", unique),
      "http://[\(Self.unique)]:80?n=1"
    )
    XCTAssertEqual(
      rehosted("ws://\(Self.management)/x-nmos/ncp/v1.0", media),
      "ws://\(Self.media):80/x-nmos/ncp/v1.0"
    )
  }

  func testAURLMovesToAScopedIPv6EndpointWithoutItsZone() {
    // the zone is the node's interface, of no use to a reader; written `%` or `%25`, it is dropped
    for zoned in ["fe80::7%eth1", "fe80::7%25eth1"] {
      var endpoints = Self.endpoints()
      endpoints[4] = Endpoint(host: zoned, port: 80)
      let linkLocal = endpoints[4]
      XCTAssertEqual(linkLocal.urlHost, "[fe80::7]", zoned)
      XCTAssertEqual(linkLocal.authority, "[fe80::7]:80", zoned)
      XCTAssertEqual(linkLocal.baseURL, "http://[fe80::7]:80", zoned)
      XCTAssertEqual(
        NMOSResource.rehosted(
          "http://\(Self.management):80/x-nmos/node/v1.3/",
          to: linkLocal,
          among: endpoints
        ),
        "http://[fe80::7]:80/x-nmos/node/v1.3/",
        zoned
      )
    }
    let endpoints = Self.endpoints()
    // and from it, whether its zone is encoded or not
    for href in ["http://[fe80::7%25eth1]:80/x", "http://[fe80::7%eth1]/x"] {
      XCTAssertEqual(
        NMOSResource.rehosted(href, to: endpoints[2], among: endpoints),
        "http://\(Self.media):80/x"
      )
    }
  }

  func testAnEndpointAURLCannotHoldLeavesTheURLAsItIs() {
    // setting these as a URL's host or port would trap
    let href = "http://\(Self.management):80/x-nmos/node/v1.3/"
    for unusable in [
      Endpoint(host: "fe80:: 1", port: 80),
      Endpoint(host: "r1 local", port: 80),
      Endpoint(host: Self.media, port: -1),
    ] {
      let endpoints = [Endpoint(host: Self.management, port: 80), unusable]
      XCTAssertEqual(NMOSResource.rehosted(href, to: unusable, among: endpoints), href)
    }
  }

  func testAURLThatIsNotTheNodesIsLeftAsItIs() {
    let endpoints = Self.endpoints()
    for href in [
      "http://[fd00::7/x-nmos/", // no closing bracket: does not parse
      "/x-nmos/node/v1.3/", // no host
      "rtsp://\(Self.management):80/x", // another protocol
      "https://\(Self.management)/x", // https, which no endpoint serves
      "http://\(Self.management):8080/x", // at a port no endpoint has
    ] {
      XCTAssertEqual(NMOSResource.rehosted(href, to: endpoints[2], among: endpoints), href)
    }
  }

  // MARK: Registration

  /// A node registering with the registry at `registryURL`, over connections from
  /// `localAddress`, which the test may change between requests.
  private func registeringNode(
    at registryURL: String,
    with registry: FixtureRegistry,
    endpoints: [Endpoint] = endpoints(),
    store: NMOSResourceStore = NMOSResourceStore(),
    from localAddress: HTTPRequest.Address?,
    httpClient: (any NMOSHTTPClient)? = nil
  ) async -> NMOSNode {
    registry.client.localAddress = localAddress
    let node = NMOSNode(
      configuration: Self.configuration(registryURL: URL(string: registryURL)),
      store: store, discovery: FixtureServiceDiscovery(),
      httpClient: httpClient ?? registry.client
    )
    await node.store.reconcile(
      resources(endpoints: endpoints),
      replacing: Set(NMOSResourceKind.allCases)
    )
    return node
  }

  /// A connection's local address, with the ephemeral port a client socket has.
  private static func connection(from host: String) -> HTTPRequest.Address {
    host.contains(":") ? .ip6(host, port: 50123) : .ip4(host, port: 50123)
  }

  /// The resources of each type posted to the registry, in the order they were posted.
  private static func postings(to registry: FixtureRegistry) -> [String: [NMOSJSONValue]] {
    var posted = [String: [NMOSJSONValue]]()
    for request in registry.client.requests where request.method == .POST {
      guard let body = request.body, let json = try? NMOSJSONValue(data: body),
            let type = json["type"]?.stringValue, let data = json["data"] else { continue }
      posted[type, default: []].append(data)
    }
    return posted
  }

  /// The resources posted to the registry, of each type the last.
  private static func posted(to registry: FixtureRegistry) -> [String: NMOSJSONValue] {
    postings(to: registry).compactMapValues(\.last)
  }

  /// Whether the registry was last given the node with its URLs at `authority`.
  private static func posted(to registry: FixtureRegistry, at authority: String) -> Bool {
    posted(to: registry)["node"]?["href"] == .string("http://\(authority)/")
  }

  /// The version each posting of a type carried, in the order they were posted.
  private static func versions(
    _ type: String,
    postedTo registry: FixtureRegistry
  ) -> [NMOSTimestamp] {
    (postings(to: registry)[type] ?? []).compactMap {
      $0["version"]?.stringValue.flatMap { NMOSTimestamp($0) }
    }
  }

  /// Asserts that each posting of a type carried a greater version than the one before, and
  /// that the last is the version the node's store, and so its Node API, gives.
  private static func assertVersionsIncrease(
    _ type: String,
    postedTo registry: FixtureRegistry,
    storeVersion: NMOSTimestamp?,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    let versions = versions(type, postedTo: registry)
    XCTAssertGreaterThanOrEqual(versions.count, 2, type, file: file, line: line)
    for (earlier, later) in zip(versions, versions.dropFirst()) {
      XCTAssertLessThan(earlier, later, type, file: file, line: line)
    }
    XCTAssertEqual(versions.last, storeVersion, type, file: file, line: line)
  }

  /// The heartbeats the registry has received.
  private static func heartbeats(to registry: FixtureRegistry) -> Int {
    registry.calls.count { $0.path.hasPrefix("health/nodes/") }
  }

  func testRegistersWithURLsAtTheConnectionsLocalAddress() async {
    let registry = FixtureRegistry()
    let node = await registeringNode(
      at: "http://169.254.50.1:8010",
      with: registry,
      from: Self.connection(from: Self.media)
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the sender is registered") {
      registry.holds("sender", ids.sender, registry: "169.254.50.1:8010")
    }

    let registered = Self.posted(to: registry)
    XCTAssertEqual(registered["node"]?["href"], .string("http://\(Self.media):80/"))
    let listed = registered["node"]?["api"]?["endpoints"]?.arrayValue?
      .compactMap { $0["host"]?.stringValue }
    XCTAssertEqual(listed, Self.hosts)
    XCTAssertEqual(
      registered["sender"]?["manifest_href"],
      .string(Self.manifest("\(Self.media):80", sender: ids.sender))
    )
    let controls = registered["device"]?["controls"]?.arrayValue?
      .compactMap { $0["href"]?.stringValue }
    XCTAssertEqual(controls, Self.reordered(Self.controls(), at: "\(Self.media):80"))
    // each is posted once, with its URLs right the first time
    let postings = Self.postings(to: registry)
    XCTAssertEqual(postings["node"]?.count, 1)
    XCTAssertEqual(postings["device"]?.count, 1)
    XCTAssertEqual(postings["sender"]?.count, 1)
  }

  func testRegisteredURLsMoveToTheEndpointWithTheirOwnProtocol() async {
    // https listed first at each address, so the address alone finds the https endpoint
    let endpoints = [Self.management, Self.media].flatMap {
      [Endpoint(host: $0, port: 443, protocol: "https"), Endpoint(host: $0, port: 80)]
    }
    let registry = FixtureRegistry()
    let node = await registeringNode(
      at: "http://169.254.50.1:8010",
      with: registry,
      endpoints: endpoints,
      from: Self.connection(from: Self.media)
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the sender is registered") {
      registry.holds("sender", ids.sender, registry: "169.254.50.1:8010")
    }
    let registered = Self.posted(to: registry)
    XCTAssertEqual(registered["node"]?["href"], .string("http://\(Self.media):80/"))
    XCTAssertEqual(
      registered["sender"]?["manifest_href"],
      .string(Self.manifest("\(Self.media):80", sender: ids.sender))
    )
  }

  func testAnIPv6ConnectionRegistersURLsAtTheIPv6Endpoint() async {
    let registry = FixtureRegistry()
    let node = await registeringNode(
      at: "http://[fd00::50]:8010",
      with: registry,
      from: Self.connection(from: Self.unique)
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the node is registered at its IPv6 address") {
      Self.posted(to: registry, at: "[\(Self.unique)]:80")
    }
  }

  func testALinkLocalConnectionRegistersURLsAtTheScopedEndpoint() async {
    // the socket's address has no zone, and the URLs carry none
    let registry = FixtureRegistry()
    let node = await registeringNode(
      at: "http://[fe80::50%25eth1]:8010",
      with: registry,
      from: Self.connection(from: "fe80::7")
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the node is registered at its link-local address") {
      Self.posted(to: registry, at: "[fe80::7]:80")
    }
  }

  func testAConnectionFromNoEndpointRegistersURLsAsTheNodeDescribesThem() async {
    let registry = FixtureRegistry()
    let node = await registeringNode(
      at: "http://169.254.50.1:8010",
      with: registry,
      from: Self.connection(from: "10.0.0.9")
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the sender is registered") {
      registry.holds("sender", ids.sender, registry: "169.254.50.1:8010")
    }
    XCTAssertTrue(Self.posted(to: registry, at: "\(Self.management):80"))
    XCTAssertEqual(
      Self.posted(to: registry)["sender"]?["manifest_href"],
      .string(Self.manifest("\(Self.management):80", sender: ids.sender))
    )
  }

  func testAClientThatCannotTellItsLocalAddressRegistersURLsAsTheNodeDescribesThem() async {
    let registry = FixtureRegistry()
    let node = await registeringNode(
      at: "http://169.254.50.1:8010",
      with: registry,
      from: Self.connection(from: Self.media),
      httpClient: AddresslessHTTPClient(base: registry.client)
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the sender is registered") {
      registry.holds("sender", ids.sender, registry: "169.254.50.1:8010")
    }
    let heartbeats = Self.heartbeats(to: registry)
    await eventually("the node is heartbeated twice more") {
      Self.heartbeats(to: registry) >= heartbeats + 2
    }
    XCTAssertTrue(Self.posted(to: registry, at: "\(Self.management):80"))
    XCTAssertEqual(Self.postings(to: registry)["node"]?.count, 1)
  }

  func testAHeartbeatFromAnotherAddressMovesTheRegisteredURLsThere() async {
    // registered from an address that is no endpoint, then the route to the registry moves
    let registry = FixtureRegistry()
    let node = await registeringNode(
      at: "http://169.254.50.1:8010",
      with: registry,
      from: Self.connection(from: "10.0.0.9")
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the sender is registered") {
      registry.holds("sender", ids.sender, registry: "169.254.50.1:8010")
    }
    XCTAssertTrue(Self.posted(to: registry, at: "\(Self.management):80"))

    // nothing in the store changes: the next heartbeat's connection is from the media address
    registry.client.localAddress = Self.connection(from: Self.media)
    await eventually("the sender is registered again at the media address") {
      Self.posted(to: registry)["sender"]?["manifest_href"]
        == .string(Self.manifest("\(Self.media):80", sender: ids.sender))
    }
    XCTAssertTrue(Self.posted(to: registry, at: "\(Self.media):80"))
    let controls = Self.posted(to: registry)["device"]?["controls"]?.arrayValue?
      .compactMap { $0["href"]?.stringValue }
    XCTAssertEqual(controls, Self.reordered(Self.controls(), at: "\(Self.media):80"))
    // what was posted again has a new version, which the Node API gives too
    for kind in [NMOSResourceKind.node, .device, .sender] {
      let version = await node.store.resources(kind).first?.version
      Self.assertVersionsIncrease(kind.rawValue, postedTo: registry, storeVersion: version)
    }
    // resources without URLs are not posted again
    XCTAssertEqual(Self.postings(to: registry)["source"]?.count, 1)
    XCTAssertEqual(Self.postings(to: registry)["receiver"]?.count, 1)
  }

  func testAClientThatGivesItsAddressOnlyOnPlainRequestsPostsEachResourceOnce() async {
    // its heartbeats give their connection's address, but its bodies are made for none
    let registry = FixtureRegistry()
    let node = await registeringNode(
      at: "http://169.254.50.1:8010",
      with: registry,
      from: Self.connection(from: Self.media),
      httpClient: PlainAddressedHTTPClient(base: registry.client)
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the sender is registered") {
      registry.holds("sender", ids.sender, registry: "169.254.50.1:8010")
    }
    var heartbeats = Self.heartbeats(to: registry)
    await eventually("the node is heartbeated twice more") {
      Self.heartbeats(to: registry) >= heartbeats + 2
    }
    registry.client.localAddress = Self.connection(from: Self.mediaSecond)
    heartbeats = Self.heartbeats(to: registry)
    await eventually("the node is heartbeated twice more from another address") {
      Self.heartbeats(to: registry) >= heartbeats + 2
    }
    XCTAssertTrue(Self.posted(to: registry, at: "\(Self.management):80"))
    for type in ["node", "device", "sender"] {
      XCTAssertEqual(Self.postings(to: registry)[type]?.count, 1, type)
    }
  }

  func testAResourceRemovedDuringAPassIsNotPosted() async {
    let registry = FixtureRegistry()
    let store = NMOSResourceStore()
    let sender = ids.sender
    let client = InterruptingHTTPClient(base: registry.client) { type in
      // the sender is removed while the device is being registered
      if type == "device" { await store.remove(.sender, id: sender) }
    }
    let node = await registeringNode(
      at: "http://169.254.50.1:8010",
      with: registry,
      store: store,
      from: Self.connection(from: Self.media),
      httpClient: client
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the receiver is registered") {
      registry.holds("receiver", ids.receiver, registry: "169.254.50.1:8010")
    }
    XCTAssertFalse(registry.calls.contains { $0.type == "sender" })
  }

  func testANodeReaddressedDuringAPassHasItsResourcesPostedAtTheNewAddress() async {
    let registry = FixtureRegistry()
    let store = NMOSResourceStore()
    let readdressed = "169.254.77.77"
    let endpoints = Self.endpoints(media: readdressed)
    let moved = resources(endpoints: endpoints)
    let client = InterruptingHTTPClient(base: registry.client) { [base = registry.client] type in
      // the media interface is readdressed while the node is being registered
      guard type == "node" else { return }
      base.localAddress = Self.connection(from: readdressed)
      await store.reconcile(moved, replacing: Set(NMOSResourceKind.allCases))
    }
    let node = await registeringNode(
      at: "http://169.254.50.1:8010",
      with: registry,
      store: store,
      from: Self.connection(from: Self.media),
      httpClient: client
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the sender is registered") {
      registry.holds("sender", ids.sender, registry: "169.254.50.1:8010")
    }
    // the first posting of each is at the new address, read after the node was posted
    let postings = Self.postings(to: registry)
    XCTAssertEqual(
      postings["sender"]?.first?["manifest_href"],
      .string(Self.manifest("\(readdressed):80", sender: ids.sender))
    )
    let controls = postings["device"]?.first?["controls"]?.arrayValue?
      .compactMap { $0["href"]?.stringValue }
    XCTAssertEqual(controls, Self.reordered(Self.controls(at: endpoints), at: "\(readdressed):80"))
  }

  func testAnAddressThatIsNoEndpointMovesNothing() async {
    let registry = FixtureRegistry()
    let node = await registeringNode(
      at: "http://169.254.50.1:8010",
      with: registry,
      from: Self.connection(from: Self.media)
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the sender is registered") {
      registry.holds("sender", ids.sender, registry: "169.254.50.1:8010")
    }
    registry.client.localAddress = Self.connection(from: "10.0.0.9")
    let heartbeats = Self.heartbeats(to: registry)
    await eventually("the node is heartbeated twice more") {
      Self.heartbeats(to: registry) >= heartbeats + 2
    }
    XCTAssertTrue(Self.posted(to: registry, at: "\(Self.media):80"))
    XCTAssertEqual(Self.postings(to: registry)["node"]?.count, 1)
    XCTAssertEqual(Self.postings(to: registry)["sender"]?.count, 1)
  }

  func testANodeWhoseAddressesChangeIsRegisteredAtTheNewOne() async {
    let registry = FixtureRegistry()
    let node = await registeringNode(
      at: "http://169.254.50.1:8010",
      with: registry,
      from: Self.connection(from: Self.media)
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the node is registered at the media address") {
      Self.posted(to: registry, at: "\(Self.media):80")
    }
    // the media interface is readdressed, and the route to the registry leaves from there
    let readdressed = "169.254.77.77"
    registry.client.localAddress = Self.connection(from: readdressed)
    let endpoints = Self.endpoints(media: readdressed)
    await node.store.reconcile(
      resources(endpoints: endpoints),
      replacing: Set(NMOSResourceKind.allCases)
    )
    await eventually("the node is registered at the new media address") {
      Self.posted(to: registry, at: "\(readdressed):80")
    }
    let controls = Self.posted(to: registry)["device"]?["controls"]?.arrayValue?
      .compactMap { $0["href"]?.stringValue }
    XCTAssertEqual(controls, Self.reordered(Self.controls(at: endpoints), at: "\(readdressed):80"))
  }

  func testResourcesArePostedAgainWhenOnlyTheNodeGainsTheConnectionsAddress() async {
    // the connections to the registry are from an address that is not yet an endpoint, as
    // when a link-local address comes up after the node is first described
    let registry = FixtureRegistry()
    let arriving = "169.254.77.77"
    let node = await registeringNode(
      at: "http://169.254.50.1:8010",
      with: registry,
      from: Self.connection(from: arriving)
    )
    let running = Task { try await node.run() }
    defer { running.cancel() }
    await eventually("the sender is registered") {
      registry.holds("sender", ids.sender, registry: "169.254.50.1:8010")
    }
    XCTAssertTrue(Self.posted(to: registry, at: "\(Self.management):80"))

    // only the node changes: its endpoints gain the address; the device and sender do not
    let endpoints = Self.endpoints() + [Endpoint(host: arriving, port: 80)]
    await node.store.reconcile(
      resources(endpoints: endpoints, controls: Self.controls()),
      replacing: Set(NMOSResourceKind.allCases)
    )
    await eventually("the sender is registered again at the new address") {
      Self.posted(to: registry)["sender"]?["manifest_href"]
        == .string(Self.manifest("\(arriving):80", sender: ids.sender))
    }
    XCTAssertTrue(Self.posted(to: registry, at: "\(arriving):80"))
    XCTAssertEqual(Self.postings(to: registry)["device"]?.count, 2)
    // the device and sender did not change in the store, but are posted with new versions
    let store = node.store
    let device = await store.resource(.device, id: ids.device)?.version
    let sender = await store.resource(.sender, id: ids.sender)?.version
    Self.assertVersionsIncrease("device", postedTo: registry, storeVersion: device)
    Self.assertVersionsIncrease("sender", postedTo: registry, storeVersion: sender)
    // resources without URLs are not posted again
    XCTAssertEqual(Self.postings(to: registry)["source"]?.count, 1)
  }
}

/// A client that implements only the plain request, so cannot tell its local address.
private struct AddresslessHTTPClient: NMOSHTTPClient {
  let base: FixtureHTTPClient

  func send(_ method: HTTPMethod, _ url: URL, body: Data?) async throws -> NMOSHTTPClientResponse {
    let response = try await base.send(method, url, body: body)
    return NMOSHTTPClientResponse(
      status: response.status, body: response.body, headers: response.headers
    )
  }
}

/// A client that gives its connection's local address only on plain requests: its bodies
/// are made through the protocol's default, for none.
private struct PlainAddressedHTTPClient: NMOSHTTPClient {
  let base: FixtureHTTPClient

  func send(_ method: HTTPMethod, _ url: URL, body: Data?) async throws -> NMOSHTTPClientResponse {
    try await base.send(method, url, body: body)
  }
}

/// A client that lets a test change things after each resource is posted, before the node
/// goes on, as if they changed while the request was in flight.
private struct InterruptingHTTPClient: NMOSHTTPClient {
  let base: FixtureHTTPClient
  let afterPosting: @Sendable (_ type: String) async -> Void

  func send(_ method: HTTPMethod, _ url: URL, body: Data?) async throws -> NMOSHTTPClientResponse {
    try await base.send(method, url, body: body)
  }

  func send(
    _ method: HTTPMethod,
    _ url: URL,
    bodyForLocalAddress body: @Sendable (HTTPRequest.Address?) throws -> Data?
  ) async throws -> NMOSHTTPClientResponse {
    let posted = Mutex<Data?>(nil)
    let response = try await base.send(method, url) { localAddress in
      let made = try body(localAddress)
      posted.withLock { $0 = made }
      return made
    }
    if let data = posted.withLock({ $0 }),
       let type = try? NMOSJSONValue(data: data)["type"]?.stringValue
    {
      await afterPosting(type)
    }
    return response
  }
}

/// A registrar for a node whose router a test calls directly.
private struct DiscardingRegistrar: NMOSRouteRegistrar {
  func appendRoute(_ route: HTTPRoute, to handler: some HTTPHandler) async {}
}
