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
            url: "https://github.com/SteveShi/MactermKit/releases/download/v1.0.40/MactermKitCore.xcframework.zip",
            checksum: "0aa39ecc0bd2e4541e0cdb88c73722e3333593ca6756d6262ebd7aa457731c1f"
        ),
        .testTarget(
            name: "MactermKitTests",
            dependencies: ["MactermKit"]
        )
    ]
)
