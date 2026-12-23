// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "labrea",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "labrea",
            path: "Sources/labrea"
        ),
        .testTarget(name: "labreaTests", dependencies: ["labrea"], path: "tests/labreaTests")
    ]
)
