// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AzelMac",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "AzelMac", targets: ["AzelMac"])],
    targets: [
        .executableTarget(
            name: "AzelMac",
            resources: ["Orbit", "OpenAI", "Claude", "Bolt", "BoltFilled", "AskApproval", "AutoApproval", "FullAccess"]
                .map { .embedInCode("Resources/\($0).png") }
                + [.copy("Resources/OpenSans"), .copy("Resources/Satoshi")]
        ),
        .testTarget(name: "AzelMacTests", dependencies: ["AzelMac"]),
    ]
)
