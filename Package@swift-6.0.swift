// swift-tools-version:6.0
// Swift 6 and later build with this manifest, in the Swift 6 language mode. Swift 5.9 and 5.10 use Package.swift, which
// is the same apart from the language mode: keep the two in step.

import PackageDescription

let package = Package(
    name: "Inflate",
    products: [
        .library(name: "Inflate", targets: ["Inflate"]),
    ],
    targets: [
        .target(name: "Inflate"),
        .testTarget(name: "InflateTests", dependencies: ["Inflate"], resources: [.copy("Resources")]),
    ],
    swiftLanguageModes: [.v6]
)
