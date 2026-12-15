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
            url: "https://github.com/clearlysid/playbits/releases/download/chiaki-v3/CChiaki.xcframework.zip",
            checksum: "0e740a5dff5c0ad73e90df06a9acc311cc6eb11d429b9b80fb43919f44cde4ef"
        )
    ]
)
