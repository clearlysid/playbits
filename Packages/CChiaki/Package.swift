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
            url: "https://github.com/clearlysid/playbits/releases/download/chiaki-v4/CChiaki.xcframework.zip",
            checksum: "85bfed4f1df8f4b6cad418ba87a2c62fcad76898b692551a60cd76ada8d73e16"
        )
    ]
)
