// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SonosLAN",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        .library(name: "SonosLAN", targets: ["SonosLAN"]),
        .executable(name: "sonos-probe", targets: ["SonosProbe"])
    ],
    targets: [
        .target(name: "SonosLAN"),
        .executableTarget(name: "SonosProbe", dependencies: ["SonosLAN"]),
        .testTarget(name: "SonosLANTests", dependencies: ["SonosLAN"])
    ]
)
