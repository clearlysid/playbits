// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CChiaki",
    platforms: [
        .macOS(.v15),
        .iOS(.v18)
    ],
    products: [
        .library(name: "CChiaki", targets: ["CChiaki"])
    ],
    targets: [
        .binaryTarget(
            name: "CChiaki",
            url: "https://github.com/clearlysid/playbits/releases/download/chiaki-v2/CChiaki.xcframework.zip",
            checksum: "9e8fc37dc2545c30397ad35d2a06a416bd0bf2c0a6e721c9bb7653fce459a0d9"
        )
    ]
)
