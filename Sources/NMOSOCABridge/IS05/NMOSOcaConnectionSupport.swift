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

extension NMOSConnectionError {
  /// What a failed AES70 method means to an NMOS client: its request was at fault, or
  /// the device was.
  init(_ error: any Error) {
    if let error = error as? NMOSConnectionError {
      self = error
      return
    }
    guard case let Ocp1Error.status(status) = error else {
      self = .failed("\(error)")
      return
    }
    self = switch status {
    case .parameterError, .parameterOutOfRange, .badFormat, .invalidRequest:
      .invalid("The device does not accept these settings (\(status))")
    case .locked:
      .locked("The endpoint is locked by another controller")
    default:
      .failed("The device answered \(status)")
    }
  }
}

extension NMOSOcaControlController {
  /// The controller IS-05 activations are made as: the bridge itself, which calls the
  /// device's methods directly and takes no notifications.
  static let connection = NMOSOcaControlController(description: "nmos/is05", flags: []) { _, _ in }
}

extension NMOSConnectionError {
  /// Dante and IEEE 1722 have no transport file: IS-04 gives their senders no
  /// `manifest_href`, and a receiver is patched by its transport parameters.
  static func noTransportFile(_ transport: String) -> Self {
    let name = NMOSOcaTransport.displayName(of: transport)
    return .invalid("\(name) receivers have no transport file; stage `transport_params` instead")
  }
}

extension NMOSOcaEndpoint {
  static let addressProperties = NMOSOcaObservedProperties.of(SwiftOCADevice.OcaMediaTransportApplication.self, [
    .init(defLevel: 2, propertyIndex: 3), // networkInterfaceAssignments
  ]) + .of(SwiftOCADevice.OcaNetworkInterface.self, [.init(defLevel: 2, propertyIndex: 8)])

  /// The IPv4 addresses of the network interfaces the endpoint's application is assigned.
  @OcaDevice
  var interfaceAddresses: [String] {
    get async {
      var addresses = [String]()
      for assignment in application.networkInterfaceAssignments {
        guard let interface: SwiftOCADevice.OcaNetworkInterface =
          await application.deviceDelegate?.resolve(objectNumber: assignment.networkInterfaceONo),
          let settings = try? interface.activeNetworkSettings.decode(OcaIP4NetworkSettings.self),
          let address = settings.addressAndPrefix.split(separator: "/").first, !address.isEmpty
        else { continue }
        addresses.append(String(address))
      }
      // an application bound to no interface of its own sends and receives on the host's
      return addresses.isEmpty ? localIPv4Addresses() : addresses
    }
  }
}

extension NMOSJSONValue {
  /// A string parameter, with null and the empty string both meaning there is none.
  var nonEmptyString: String? {
    guard let string = stringValue, !string.isEmpty else { return nil }
    return string
  }

  /// A string parameter given a value of its own: neither null, empty nor IS-05 `auto`.
  var explicitString: String? {
    nonEmptyString.flatMap { $0 == "auto" ? nil : $0 }
  }
}
