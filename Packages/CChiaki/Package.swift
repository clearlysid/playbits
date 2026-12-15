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
            url: "https://github.com/clearlysid/playbits/releases/download/chiaki-v1/CChiaki.xcframework.zip",
            checksum: "4b0c43aaeb5ff48c0f00502b0cb9be0779826a3aafc1239fa53097b08739ad95"
        )
    ]
)
