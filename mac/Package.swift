// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HarmonyMacMVP",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "HarmonyMacMVP", targets: ["HarmonyMacMVP"])
    ],
    targets: [
        .executableTarget(
            name: "HarmonyMacMVP",
            path: "Sources/HarmonyMacMVP"
        )
    ]
)
