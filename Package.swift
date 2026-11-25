// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "FPVStudio",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "FPVKit", targets: ["FPVKit"]),
        .library(name: "FPVUI", targets: ["FPVUI"]),
    ],
    targets: [
        // OpenOSV's D-Log M look, with its licence (Apache-2.0).
        .target(name: "FPVKit", resources: [.copy("OpenOSV")]),
        .target(name: "FPVUI", dependencies: ["FPVKit"]),
        .executableTarget(name: "fpvcli", dependencies: ["FPVKit"]),
        // The Command Line Tools lack the overlay that joins Testing and Foundation, so the tests go without it.
        .testTarget(name: "FPVKitTests", dependencies: ["FPVKit"],
                    swiftSettings: [.unsafeFlags(["-Xfrontend", "-disable-cross-import-overlays"])]),
    ],
    swiftLanguageVersions: [.v5]
)
