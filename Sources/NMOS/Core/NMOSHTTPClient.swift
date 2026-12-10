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

/// The response to a request the node made, to a Registration API for instance.
public struct NMOSHTTPClientResponse: Sendable {
  public let status: Int
  public let body: Data
  /// The response headers, keyed by lower-cased name.
  public let headers: [String: String]
  /// The local address of the connection the request was sent on, nil where the client
  /// cannot tell.
  public let localAddress: HTTPRequest.Address?

  public init(
    status: Int,
    body: Data = Data(),
    headers: [String: String] = [:],
    localAddress: HTTPRequest.Address? = nil
  ) {
    self.status = status
    self.body = body
    self.headers = headers
    self.localAddress = localAddress
  }
}

/// How the node makes HTTP requests of its own. A failure to connect or a timeout is
/// thrown; any response, whatever its status, is returned.
public protocol NMOSHTTPClient: Sendable {
  /// `body` is sent as `application/json` when present.
  func send(_ method: HTTPMethod, _ url: URL, body: Data?) async throws -> NMOSHTTPClientResponse

  /// Connects, then makes the body from the connection's local address and sends it on that
  /// connection, as `application/json` when present. The response gives the same address.
  func send(
    _ method: HTTPMethod,
    _ url: URL,
    bodyForLocalAddress body: @Sendable (HTTPRequest.Address?) throws -> Data?
  ) async throws -> NMOSHTTPClientResponse
}

public extension NMOSHTTPClient {
  /// For a client that cannot tell the local address: the body is made for none, and the
  /// response gives none.
  func send(
    _ method: HTTPMethod,
    _ url: URL,
    bodyForLocalAddress body: @Sendable (HTTPRequest.Address?) throws -> Data?
  ) async throws -> NMOSHTTPClientResponse {
    let response = try await send(method, url, body: body(nil))
    return NMOSHTTPClientResponse(
      status: response.status, body: response.body, headers: response.headers
    )
  }
}
