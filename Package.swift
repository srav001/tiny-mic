// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TinyMic",
    platforms: [.macOS("26.0")],
    dependencies: [
        // Pinned: the engine has no tagged releases yet.
        .package(url: "https://github.com/srav001/cohere-metal", revision: "7106cb6117c6bc922780ef7d456ee28f545f141a"),
    ],
    targets: [
        .executableTarget(
            name: "TinyMic",
            dependencies: [.product(name: "CohereMetal", package: "cohere-metal")]
        ),
    ]
)
