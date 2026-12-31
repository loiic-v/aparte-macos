// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "aparte",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "AparteCore"),
        .executableTarget(
            name: "aparte",
            dependencies: ["AparteCore"],
            exclude: ["Info.plist"],
            linkerSettings: [
                // Embed Info.plist so macOS shows the Automation prompt with a usage string.
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                              "-Xlinker", "Sources/aparte/Info.plist"]),
            ]
        ),
        .testTarget(name: "AparteCoreTests", dependencies: ["AparteCore"]),
    ],
    swiftLanguageModes: [.v5]
)
