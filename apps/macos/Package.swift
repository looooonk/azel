// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AzelMac",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "AzelMac", targets: ["AzelMac"])],
    targets: [
        .executableTarget(
            name: "AzelMac",
            resources: [.embedInCode("Resources/AzelWordmark.png")]
        ),
        .testTarget(name: "AzelMacTests", dependencies: ["AzelMac"]),
    ]
)
