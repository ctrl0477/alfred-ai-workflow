// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AlfredPi",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "AlfredPiCore", targets: ["AlfredPiCore"]),
        .library(name: "AlfredPiDaemon", targets: ["AlfredPiDaemon"]),
        .executable(name: "alfred-pi", targets: ["alfred-pi"])
    ],
    targets: [
        .target(
            name: "AlfredPiCore",
            dependencies: []
        ),
        .target(
            name: "AlfredPiDaemon",
            dependencies: ["AlfredPiCore"]
        ),
        .executableTarget(
            name: "alfred-pi",
            dependencies: ["AlfredPiCore", "AlfredPiDaemon"]
        ),
        .testTarget(
            name: "AlfredPiTests",
            dependencies: ["AlfredPiCore", "AlfredPiDaemon"]
        )
    ]
)
