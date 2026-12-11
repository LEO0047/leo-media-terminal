// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "GetTheFile",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "GetTheFile", targets: ["GetTheFile"])
    ],
    targets: [
        .executableTarget(
            name: "GetTheFile",
            path: "Sources/GetTheFile"
        ),
        .testTarget(name: "GetTheFileTests", dependencies: ["GetTheFile"], path: "Tests/History")
    ]
)
