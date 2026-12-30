// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MactermKit",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "MactermKit",
            targets: ["MactermKit"]
        )
    ],
    targets: [
        .target(
            name: "MactermKit",
            dependencies: [
                "MactermKitCore"
            ],
            resources: [
                .process("Resources")
            ],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("Carbon")
            ]
        ),
        .binaryTarget(
            name: "MactermKitCore",
            url: "https://github.com/SteveShi/MactermKit/releases/download/v1.0.41/MactermKitCore.xcframework.zip",
            checksum: "293a93ca5d724e4fc55913e635ce933ad3b81346262ff439d86c22720490e5d2"
        ),
        .testTarget(
            name: "MactermKitTests",
            dependencies: ["MactermKit"]
        )
    ]
)
