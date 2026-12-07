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
            url: "https://github.com/SteveShi/MactermKit/releases/download/v1.0.38/MactermKitCore.xcframework.zip",
            checksum: "eb42c80901ad8ce493622e11e1c783cccbe09988c844f4279a39e2e369e7bebe"
        ),
        .testTarget(
            name: "MactermKitTests",
            dependencies: ["MactermKit"]
        )
    ]
)
