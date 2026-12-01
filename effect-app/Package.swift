// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Nanospot",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "nanospot", targets: ["NanospotApp"])],
    dependencies: [.package(path: "vendor/effect-swiftui")],
    targets: [
        .target(
            name: "NanospotCore",
            linkerSettings: [.unsafeFlags(["-L../core/zig-out/lib"]), .linkedLibrary("nanospot_core")]
        ),
        .target(
            name: "NanospotHost",
            dependencies: ["NanospotCore", .product(name: "EffectSwiftUI", package: "effect-swiftui")],
            path: "Sources/Nanospot"
        ),
        .executableTarget(name: "NanospotApp", dependencies: ["NanospotHost"]),
        .testTarget(name: "NanospotTests", dependencies: ["NanospotHost"])
    ]
)
