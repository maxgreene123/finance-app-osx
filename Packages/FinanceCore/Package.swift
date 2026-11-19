// swift-tools-version: 6.2
// Models, storage, sync, and categorization. No UI, so `swift test` runs on a Mac.

import PackageDescription

let package = Package(
    name: "FinanceCore",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "FinanceCore", targets: ["FinanceCore"]),
    ],
    targets: [
        .target(name: "FinanceCore"),
        .testTarget(
            name: "FinanceCoreTests",
            dependencies: ["FinanceCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
