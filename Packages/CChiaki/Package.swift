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
            url: "https://github.com/clearlysid/playbits/releases/download/chiaki-v5/CChiaki.xcframework.zip",
            checksum: "9deb29012205b30ae1cc4161de757158963d28bb34d8c93b44057332d548918e"
        )
    ]
)
