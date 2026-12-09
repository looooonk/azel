// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AzelMac",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "AzelMac", targets: ["AzelMac"])],
    dependencies: [
        .package(url: "https://github.com/LiYanan2004/MarkdownView.git", from: "3.0.0")
    ],
    targets: [
        .executableTarget(
            name: "AzelMac",
            dependencies: [.product(name: "MarkdownView", package: "MarkdownView")],
            resources: ["Orbit", "OpenAI", "Claude", "Gemini", "Bolt", "BoltFilled", "AskApproval", "AutoApproval", "FullAccess"]
                .map { .embedInCode("Resources/\($0).png") }
                + [.copy("Resources/OpenSans"), .copy("Resources/Satoshi"), .copy("Resources/Geist")]
        ),
        .testTarget(name: "AzelMacTests", dependencies: ["AzelMac"]),
    ]
)
