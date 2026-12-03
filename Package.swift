// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MindSpace",
    platforms: [
        .iOS(.v17),
    ],
    products: [
        // xtool builds the package's single library product as the app.
        .library(
            name: "MindSpace",
            targets: ["MindSpace"]
        ),
    ],
    targets: [
        .target(
            name: "MindSpace",
            path: "Sources/MindSpace",
            // Merged into the app's Info.plist by xtool (see xtool.yml).
            exclude: ["Info.plist"],
            swiftSettings: [
                // Mirrors project.yml (SWIFT_STRICT_CONCURRENCY: complete).
                .enableUpcomingFeature("StrictConcurrency"),
            ]
        ),
    ],
    // The app is written for the Swift 5 language mode.
    swiftLanguageModes: [.v5]
)
