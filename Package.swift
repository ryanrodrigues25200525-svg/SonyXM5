// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "SonyXM5",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "xm5ctl", targets: ["xm5ctl"]),
        .executable(name: "SonyXM5", targets: ["SonyXM5"]),
    ],
    targets: [
        .target(name: "SonyMDR"),
        .testTarget(name: "SonyMDRTests", dependencies: ["SonyMDR"]),
        .executableTarget(name: "xm5ctl", dependencies: ["SonyMDR"]),
        .executableTarget(name: "SonyXM5", dependencies: ["SonyMDR"], resources: [.process("Resources")]),
    ]
)
