// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "JianJian", platforms: [.macOS(.v13)],
    targets: [
        .target(name: "ClipCore"),
        .executableTarget(name: "JianJian", dependencies: ["ClipCore"], resources: [.copy("Analysis")]),
        .executableTarget(name: "JianJianMCP", dependencies: ["ClipCore"])
    ])
