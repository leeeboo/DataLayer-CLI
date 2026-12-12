// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DataLayerCLI",
    platforms: [.macOS(.v13), .iOS("26.0")],
    products: [
        .executable(name: "overlay", targets: ["DataLayerCLIEntry"]),
        .executable(name: "datalayer-video-worker", targets: ["DataLayerVideoWorker"]),
        .library(name: "OverlayCore", targets: ["OverlayCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/leeeboo/FITCore.git", revision: "b3bd527118707d3b4ada0120ab76735a277ca620")
    ],
    targets: [
        .target(name: "OverlayCore", dependencies: [
            .product(name: "CRTOCore", package: "FITCore"),
            .target(name: "CCairoRuntime", condition: .when(platforms: [.linux, .windows]))
        ]),
        .target(name: "CCairoRuntime", linkerSettings: [
            .linkedLibrary("dl", .when(platforms: [.linux]))
        ]),
        .target(name: "DataLayerCLICommand", dependencies: ["OverlayCore"], path: "Sources/overlay"),
        .executableTarget(name: "DataLayerCLIEntry", dependencies: ["DataLayerCLICommand"], path: "Sources/OverlayCLIEntry"),
        .executableTarget(name: "DataLayerVideoWorker", dependencies: ["OverlayCore"], path: "Sources/VideoExportWorker"),
        .testTarget(name: "OverlayCoreTests", dependencies: [
            "OverlayCore", .product(name: "CRTOCore", package: "FITCore")
        ]),
        .testTarget(name: "OverlayCLITests", dependencies: ["DataLayerCLICommand"])
    ]
)
