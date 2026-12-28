// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "hintdot_flutter",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "hintdot-flutter", targets: ["hintdot_flutter"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "hintdot_flutter",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            resources: [
                // Apple's privacy manifest: what the SDK collects. The podspec bundles the same file.
                .process("PrivacyInfo.xcprivacy")
            ]
        )
    ]
)
