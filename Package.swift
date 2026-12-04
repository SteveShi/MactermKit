// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MactermKit",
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
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("Carbon")
            ]
        ),
        .binaryTarget(
            name: "MactermKitCore",
            url: "https://github.com/SteveShi/MactermKit/releases/download/v1.0.34/MactermKitCore.xcframework.zip",
            checksum: "c84f01969e9c379433dbfae53c8a38052c5eeb2f6257b58685adadfd9e06a333"
        ),
        .testTarget(
            name: "MactermKitTests",
            dependencies: ["MactermKit"]
        )
    ]
)
