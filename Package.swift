// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "plushie-swift-probe",
    // `platforms` declares minimum deployment targets for Apple
    // platforms only; Linux and WebAssembly are unaffected. Keep it
    // minimal so the same package builds on every CI runner.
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
        .testTarget(
            name: "PlushieSwiftTests",
            dependencies: ["PlushieSwift"]),
    ]
)
