// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "LegacyOfficeKit",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "LegacyOfficeKit", targets: ["LegacyOfficeKit"])],
    dependencies: [.package(url: "https://github.com/mtbalen/MsgKit-Private", exact: "0.4.0")],
    targets: [
        .target(name: "LegacyOfficeKit", dependencies: [.product(name: "CfbKit", package: "MsgKit-Private")]),
        .testTarget(name: "LegacyOfficeKitTests", dependencies: ["LegacyOfficeKit"]),
    ]
)
