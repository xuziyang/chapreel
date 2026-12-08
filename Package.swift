// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "ChapReel",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "ChapReelCore", targets: ["ChapReelCore"]),
        .library(name: "ChapReelPersistence", targets: ["ChapReelPersistence"]),
        .library(name: "ChapReelPlayer", targets: ["ChapReelPlayer"]),
        .library(name: "ChapReelASR", targets: ["ChapReelASR"]),
        .library(name: "ChapReelAI", targets: ["ChapReelAI"]),
        .library(name: "ChapReelJobs", targets: ["ChapReelJobs"]),
        .executable(name: "ChapReelApp", targets: ["ChapReelApp"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        .systemLibrary(
            name: "CLibmpv",
            pkgConfig: "mpv",
            providers: [
                .brew(["mpv"])
            ]
        ),
        .target(
            name: "ChapReelCore"
        ),
        .target(
            name: "ChapReelPersistence",
            dependencies: [
                "ChapReelCore",
                .product(name: "GRDB", package: "GRDB.swift")
            ]
        ),
        .target(
            name: "ChapReelPlayer",
            dependencies: [
                "ChapReelCore",
                "CLibmpv"
            ]
        ),
        .target(
            name: "ChapReelASR",
            dependencies: [
                "ChapReelCore"
            ]
        ),
        .target(
            name: "ChapReelAI",
            dependencies: [
                "ChapReelCore"
            ]
        ),
        .target(
            name: "ChapReelJobs",
            dependencies: [
                "ChapReelCore"
            ]
        ),
        .executableTarget(
            name: "ChapReelApp",
            dependencies: [
                "ChapReelCore",
                "ChapReelPersistence",
                "ChapReelPlayer",
                "ChapReelASR",
                "ChapReelAI",
                "ChapReelJobs"
            ],
            resources: [
                .copy("Resources/AppIcon.icns")
            ]
        ),
        .testTarget(
            name: "ChapReelCoreTests",
            dependencies: ["ChapReelCore"]
        ),
        .testTarget(
            name: "ChapReelPersistenceTests",
            dependencies: ["ChapReelCore", "ChapReelPersistence"]
        ),
        .testTarget(
            name: "ChapReelPlayerTests",
            dependencies: ["ChapReelCore", "ChapReelPersistence", "ChapReelPlayer"]
        ),
        .testTarget(
            name: "ChapReelJobsTests",
            dependencies: ["ChapReelCore", "ChapReelPersistence", "ChapReelJobs"]
        ),
        .testTarget(
            name: "ChapReelASRTests",
            dependencies: ["ChapReelCore", "ChapReelPersistence", "ChapReelPlayer", "ChapReelASR", "ChapReelJobs"]
        ),
        .testTarget(
            name: "ChapReelAITests",
            dependencies: ["ChapReelCore", "ChapReelPersistence", "ChapReelAI", "ChapReelJobs"]
        )
    ]
)
