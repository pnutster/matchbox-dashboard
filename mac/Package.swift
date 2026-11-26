// swift-tools-version:5.9
// Optional: `swift build` in this folder. For releases use the Xcode project or ./scripts/build.sh
import PackageDescription

let package = Package(
    name: "Plinth",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Plinth",
            path: "Sources/Plinth",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("Network"),
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("AVFoundation"),
            ]
        )
    ]
)
