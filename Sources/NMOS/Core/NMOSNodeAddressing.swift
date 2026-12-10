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

// A node on several networks lists every address in `api.endpoints`, but each absolute URL
// in a resource names one of them, and a client can reach only the addresses on its own
// network. So the URLs are written for the reader: for a request, at the address the client
// reached the node at; for a Registration API, at the local address of the connection that
// registers them.

extension NMOSResourceKind {
  /// Whether resources of this kind carry absolute URLs: the node's `href`, a device's
  /// `controls` and a sender's `manifest_href`.
  var carriesURLs: Bool {
    switch self {
    case .node, .device, .sender: true
    case .source, .flow, .receiver: false
    }
  }
}

extension NMOSNodeResource.Endpoint {
  /// Whether the host is an IPv6 address.
  var isIPv6: Bool {
    host.contains(":")
  }

  /// The port a URL of the endpoint's protocol implies when it names none.
  var defaultPort: Int {
    `protocol` == "https" ? 443 : 80
  }

  /// The host as a URL writes it: an IPv6 address in brackets, without a zone however it is
  /// written. A zone is local to whoever uses the URL (RFC 6874), so the reader applies its own.
  var urlHost: String {
    isIPv6 ? "[\(Self.unbracketed(host).prefix { $0 != "%" })]" : host
  }

  /// `host` without the brackets a URL or a `Host` header puts around an IPv6 address.
  static func unbracketed(_ host: String) -> String {
    host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
  }

  /// The Node API protocol a URL scheme is served by: `ws` by `http`, `wss` by `https`.
  static func apiProtocol(forScheme scheme: String?) -> String? {
    switch scheme?.lowercased() {
    case "http", "ws": "http"
    case "https", "wss": "https"
    default: nil
    }
  }

  /// Whether `other`, a URL's, a `Host` header's or a socket's host, names the endpoint's
  /// host: without regard to brackets, the address's case, one trailing dot or how a zone
  /// is encoded. A zone that only one of them gives does not count against a match.
  func isAt(host other: String) -> Bool {
    let (address, zone) = Self.addressAndZone(host)
    let (otherAddress, otherZone) = Self.addressAndZone(other)
    return address == otherAddress && (zone == nil || otherZone == nil || zone == otherZone)
  }

  private static func addressAndZone(_ host: String) -> (address: String, zone: String?) {
    var host = unbracketed(host).replacingOccurrences(of: "%25", with: "%")
    if host.hasSuffix(".") { host.removeLast() }
    guard let percent = host.firstIndex(of: "%") else { return (host.lowercased(), nil) }
    return (host[..<percent].lowercased(), String(host[host.index(after: percent)...]))
  }

  /// Whether the endpoint serves `url`: by its scheme's protocol, its host, and its port,
  /// else the protocol's default.
  func serves(_ url: URLComponents) -> Bool {
    guard Self.apiProtocol(forScheme: url.scheme) == `protocol`, let urlHost = url.host else {
      return false
    }
    return isAt(host: urlHost) && (url.port ?? defaultPort) == port
  }
}

extension [NMOSNodeResource.Endpoint] {
  /// The endpoint at `host` and `port`, or else the first at `host`; a nil port is the
  /// endpoint protocol's own. Where several match (one link-local address on two interfaces,
  /// say), the first listed is chosen.
  func endpoint(at host: String, port: Int?) -> NMOSNodeResource.Endpoint? {
    let atHost = filter { $0.isAt(host: host) }
    return atHost.first { $0.port == port ?? $0.defaultPort } ?? atHost.first
  }

  /// The endpoint at the local address of a connection the node made, whatever its port;
  /// nil for no address, or one that is not an endpoint's.
  func endpoint(sendingFrom localAddress: HTTPRequest.Address?) -> NMOSNodeResource.Endpoint? {
    localAddress?.ipAddress.flatMap { endpoint(at: $0.host, port: nil) }
  }

  /// The endpoint `url`, one of the node's, moves to for a reader that reached the node at
  /// `reached`: `reached` for a URL of its protocol, else the endpoint at its host with the
  /// URL's protocol, on the URL's port if there is one. Nil for a URL that is not the node's.
  func endpoint(
    for url: URLComponents,
    reachedAt reached: NMOSNodeResource.Endpoint
  ) -> NMOSNodeResource.Endpoint? {
    guard let urlProtocol = NMOSNodeResource.Endpoint.apiProtocol(forScheme: url.scheme),
          contains(where: { $0.serves(url) })
    else { return nil }
    if urlProtocol == reached.protocol { return reached }
    return filter { $0.protocol == urlProtocol }.endpoint(at: reached.host, port: url.port)
  }
}

extension NMOSResource {
  /// The resource as a reader that reached the node at `reached` should read it: each
  /// absolute URL at one of `endpoints` moved to the endpoint at `reached`'s host with the
  /// URL's protocol, and the device's controls at those endpoints listed first.
  func rehosted(
    to reached: NMOSNodeResource.Endpoint,
    among endpoints: [NMOSNodeResource.Endpoint]
  ) -> NMOSResource {
    switch self {
    case var .node(node):
      node.href = Self.rehosted(node.href, to: reached, among: endpoints)
      return .node(node)
    case var .sender(sender):
      sender.manifestHref = sender.manifestHref.map { Self.rehosted(
        $0,
        to: reached,
        among: endpoints
      ) }
      return .sender(sender)
    case var .device(device):
      // every control is kept, as each is reachable from somewhere; the reachable ones first
      let reachable = Set(device.controls.map(\.href).filter { href in
        guard let url = URLComponents(string: href) else { return false }
        return endpoints.endpoint(for: url, reachedAt: reached)?.serves(url) ?? false
      })
      device.controls = device.controls.filter { reachable.contains($0.href) }
        + device.controls.filter { !reachable.contains($0.href) }
      return .device(device)
    case .source, .flow, .receiver:
      return self
    }
  }

  /// `href` at the endpoint it moves to for a reader that reached the node at `reached`, its
  /// path, query and fragment as they are. A URL that does not parse, is not the node's, or
  /// cannot hold that endpoint's host and port, is left as it is.
  static func rehosted(
    _ href: String,
    to reached: NMOSNodeResource.Endpoint,
    among endpoints: [NMOSNodeResource.Endpoint]
  ) -> String {
    guard var url = URLComponents(string: href),
          let endpoint = endpoints.endpoint(for: url, reachedAt: reached),
          // setting a host or port a URL cannot hold traps, so they are parsed first
          let parsed = URLComponents(string: "http://\(endpoint.authority)/"),
          parsed.percentEncodedHost == endpoint.urlHost, parsed.port == endpoint.port
    else { return href }
    url.percentEncodedHost = endpoint.urlHost
    url.port = endpoint.port
    return url.string ?? href
  }
}

extension HTTPRequest.Address {
  /// The IP address, a v4-mapped one as IPv4, its port, and whether it is IPv6; nil for a
  /// local socket.
  var ipAddress: (host: String, port: Int, isIPv6: Bool)? {
    switch self {
    case let .ip4(address, port):
      return (address, Int(port), false)
    case let .ip6(address, port):
      // an IPv4 peer of a dual-stack socket has a mapped address
      let mapped = "::ffff:"
      let rest = address.dropFirst(mapped.count)
      guard address.lowercased().hasPrefix(mapped), !rest.contains(":") else {
        return (address, Int(port), true)
      }
      return (String(rest), Int(port), false)
    case .unix:
      return nil
    }
  }
}

extension NMOSRequest {
  /// The endpoint the client reached the node at: the one its `Host` header names (by host
  /// and port, or by host alone); failing that, the one at the connection's local address;
  /// failing that, the first in the client's address family. Nil without endpoints.
  func servingEndpoint(among endpoints: [NMOSNodeResource.Endpoint]) -> NMOSNodeResource.Endpoint? {
    guard !endpoints.isEmpty else { return nil }
    if let named = http.headers[.host].map(Self.hostAndPort),
       let endpoint = endpoints.endpoint(at: named.host, port: named.port)
    {
      return endpoint
    }
    // a client that connects by mDNS name is answered at the address it connected to
    if let local = http.localAddress?.ipAddress,
       let endpoint = endpoints.endpoint(at: local.host, port: local.port)
    {
      return endpoint
    }
    let isIPv6 = http.remoteAddress?.ipAddress?.isIPv6 ?? false
    return endpoints.first { $0.isIPv6 == isIPv6 } ?? endpoints.first
  }

  /// The resource as this request's client should read it, with its URLs at the endpoint the
  /// client reached the node at.
  func rehosted(
    _ resource: NMOSResource,
    among endpoints: [NMOSNodeResource.Endpoint]
  ) -> NMOSResource {
    rehosted([resource], among: endpoints)[0]
  }

  /// The resources as this request's client should read them, with their URLs at the
  /// endpoint the client reached the node at, which is found once for them all.
  func rehosted(
    _ resources: [NMOSResource],
    among endpoints: [NMOSNodeResource.Endpoint]
  ) -> [NMOSResource] {
    guard let endpoint = servingEndpoint(among: endpoints) else { return resources }
    return resources.map { $0.rehosted(to: endpoint, among: endpoints) }
  }

  /// A `Host` header's host, an IPv6 address without its brackets, and its port; a value
  /// that does not parse is a host without a port.
  static func hostAndPort(_ value: String) -> (host: String, port: Int?) {
    let value = value.trimmingCharacters(in: .whitespaces)
    guard let parsed = URLComponents(string: "http://\(value)"), let host = parsed.host else {
      return (value, nil)
    }
    return (NMOSNodeResource.Endpoint.unbracketed(host), parsed.port)
  }
}

extension NMOSResourceStore {
  /// The resources of `kind`, with the node's endpoints read in the same turn if they carry
  /// URLs, else none.
  func resourcesAndEndpoints(
    _ kind: NMOSResourceKind
  ) -> (resources: [NMOSResource], endpoints: [NMOSNodeResource.Endpoint]) {
    (resources(kind), kind.carriesURLs ? node?.api.endpoints ?? [] : [])
  }

  /// The resource of `kind` with `id`, if there is one, with the node's endpoints read in the
  /// same turn if it carries URLs, else none.
  func resourceAndEndpoints(
    _ kind: NMOSResourceKind,
    id: NMOSID
  ) -> (resource: NMOSResource?, endpoints: [NMOSNodeResource.Endpoint]) {
    (resource(kind, id: id), kind.carriesURLs ? node?.api.endpoints ?? [] : [])
  }
}
