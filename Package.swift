// swift-tools-version:6.2

import PackageDescription

let package = Package(
  name: "SwiftNMOS",
  platforms: [
    .macOS(.v15),
    .iOS(.v18),
  ],
  products: [
    .library(name: "NMOS", targets: ["NMOS"]),
    .library(name: "NMOSClient", targets: ["NMOSClient"]),
    .library(name: "NMOSDiscovery", targets: ["NMOSDiscovery"]),
    .library(name: "NMOSOCABridge", targets: ["NMOSOCABridge"]),
  ],
  dependencies: [
    .package(url: "https://github.com/PADL/SwiftOCA", branch: "main"),
    // its address classification (in_addr/in6_addr isMulticast) arrived in 0.6.0
    .package(url: "https://github.com/PADL/SocketAddress", from: "0.6.0"),
    // main until a release after 0.28.0 includes #289; then from: that release
    .package(url: "https://github.com/swhitty/FlyingFox", branch: "main"),
    .package(url: "https://github.com/apple/swift-log", from: "1.6.2"),
    .package(url: "https://github.com/apple/swift-crypto", from: "3.10.0"),
  ],
  targets: [
    // AMWA NMOS node protocols (IS-04, IS-05, IS-12); knows nothing of OCA
    .target(
      name: "NMOS",
      dependencies: [
        .product(name: "FlyingFox", package: "FlyingFox"),
        .product(name: "FlyingSocks", package: "FlyingFox"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "Crypto", package: "swift-crypto"),
      ]
    ),
    // DNS-SD for NMOS services, through SwiftOCA's dns_sd wrapper
    .target(
      name: "NMOSDiscovery",
      dependencies: [
        "NMOS",
        .product(name: "SwiftOCA", package: "SwiftOCA"),
        .product(name: "SwiftOCADevice", package: "SwiftOCA"),
      ]
    ),
    // a controller's view of NMOS: the IS-04 Query API and IS-05
    .target(
      name: "NMOSClient",
      dependencies: [
        "NMOS",
        .product(name: "FlyingFox", package: "FlyingFox"),
        .product(name: "Logging", package: "swift-log"),
      ]
    ),
    // presents a SwiftOCADevice object model through the NMOS target
    .target(
      name: "NMOSOCABridge",
      dependencies: [
        "NMOS",
        "NMOSDiscovery",
        .product(name: "SocketAddress", package: "SocketAddress"),
        .product(name: "SwiftOCA", package: "SwiftOCA"),
        .product(name: "SwiftOCADevice", package: "SwiftOCA"),
        .product(name: "FlyingFox", package: "FlyingFox"),
        .product(name: "Logging", package: "swift-log"),
      ],
      exclude: ["IS12/README.md"]
    ),
    // an AES70 device with mock AES67 and Dante transports, served as an NMOS node
    .executableTarget(
      name: "NMOSDevice",
      dependencies: [
        "NMOS",
        "NMOSOCABridge",
        .product(name: "SwiftOCA", package: "SwiftOCA"),
        .product(name: "SwiftOCADevice", package: "SwiftOCA"),
        .product(name: "Logging", package: "swift-log"),
      ],
      path: "Examples/NMOSDevice"
    ),
    // what a registry holds, followed from the command line
    .executableTarget(
      name: "NMOSQueryTool",
      dependencies: ["NMOS", "NMOSClient", "NMOSDiscovery"],
      path: "Examples/NMOSQueryTool"
    ),
    .testTarget(
      name: "NMOSClientTests",
      dependencies: ["NMOS", "NMOSClient", .product(name: "FlyingFox", package: "FlyingFox")]
    ),
    .testTarget(
      name: "NMOSDiscoveryTests",
      dependencies: [
        "NMOS",
        "NMOSClient",
        "NMOSDiscovery",
        .product(name: "SwiftOCA", package: "SwiftOCA"),
        .product(name: "SwiftOCADevice", package: "SwiftOCA"),
        .product(name: "FlyingFox", package: "FlyingFox"),
      ]
    ),
    .testTarget(
      name: "NMOSTests",
      dependencies: [
        "NMOS",
        .product(name: "FlyingFox", package: "FlyingFox"),
        .product(name: "Logging", package: "swift-log"),
      ]
    ),
    .testTarget(
      name: "NMOSOCABridgeTests",
      dependencies: [
        "NMOS",
        "NMOSOCABridge",
        .product(name: "SwiftOCA", package: "SwiftOCA"),
        .product(name: "SwiftOCADevice", package: "SwiftOCA"),
        .product(name: "Logging", package: "swift-log"),
      ]
    ),
  ]
)
