// swift-tools-version: 6.0
import PackageDescription

// Stripped for JieJieControl: no CellUseTunnel (free Personal Team cannot
// sign Network Extension; external loopback app provides 10.7.0.1), no tests.
let package = Package(
    name: "CellUse",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "CellUse", targets: ["CellUse"])],
    targets: [.target(name: "CellUse")]
)
