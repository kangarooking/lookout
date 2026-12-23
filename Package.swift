// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "Lookout",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Lookout", targets: ["Lookout"])],
    targets: [
        .target(name: "TapQPOSIXSupport", path: "Vendor/TapQ/TapQPOSIXSupport"),
        .executableTarget(name: "Lookout", dependencies: ["TapQPOSIXSupport"],
                          cSettings: [.define("ACCELERATE_NEW_LAPACK")]),
        .testTarget(name: "LookoutTests", dependencies: ["Lookout"])
    ],
    swiftLanguageModes: [.v5]
)
