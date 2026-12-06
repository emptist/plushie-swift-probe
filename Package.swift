// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "plushie-swift-probe",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .executable(name: "plushie-swift-probe", targets: ["PlushieSwiftProbe"]),
    ],
    dependencies: [],
    targets: [
        // The protocol client is a library so it can be unit-tested and
        // reused; the probe executable is a thin driver.
        .target(name: "PlushieSwift"),
        .executableTarget(
            name: "PlushieSwiftProbe",
            dependencies: ["PlushieSwift"]),
    ]
)
