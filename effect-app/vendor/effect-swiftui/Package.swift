// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "EffectSwiftUI",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "EffectSwiftUI", targets: ["EffectSwiftUI"])],
    targets: [.target(name: "EffectSwiftUI")]
)
