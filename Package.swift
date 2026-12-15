// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let chiakiRoot = "\(packageDir)/ThirdParty/chiaki-ng"
let chiakiBuild = "\(packageDir)/ThirdParty/chiaki-ng/build"

let package = Package(
    name: "Playbits",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .executable(name: "Playbits", targets: ["Playbits"]),
    ],
    dependencies: [
        .package(url: "https://github.com/stasel/WebRTC.git", branch: "latest"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.0.0"),
    ],
    targets: [
        .target(
            name: "CChiaki",
            path: "Sources/CChiaki",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags([
                    "-I\(chiakiRoot)/lib/include",
                    "-I\(chiakiBuild)/lib/include",
                    "-I\(chiakiBuild)/lib/protobuf",
                    "-I\(chiakiRoot)/third-party/nanopb",
                    "-I/opt/homebrew/opt/openssl@3/include",
                    "-I/opt/homebrew/include",
                ]),
            ],
            linkerSettings: [
                .unsafeFlags([
                    "\(chiakiBuild)/lib/libchiaki.a",
                    "\(chiakiBuild)/third-party/curl/lib/libcurl.a",
                    "\(chiakiBuild)/third-party/libjerasure.a",
                    "\(chiakiBuild)/third-party/libgf_complete.a",
                    "-L/opt/homebrew/opt/openssl@3/lib",
                    "-L/opt/homebrew/lib",
                    "-lssl",
                    "-lcrypto",
                    "-lopus",
                    "-ljson-c",
                    "-lminiupnpc",
                    "-levent",
                    "-levent_pthreads",
                    "-lnghttp2",
                    "-lz",
                    "-framework", "CoreServices",
                    "-framework", "SystemConfiguration",
                    "-framework", "Security",
                ]),
            ]
        ),
        .executableTarget(
            name: "Playbits",
            dependencies: [
                .product(name: "WebRTC", package: "WebRTC"),
                .product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS])),
                "CChiaki",
            ],
            exclude: [
                "Resources/AppIcon.icns",
            ],
            resources: [
                .copy("Rendering/MetalVideoShaders.metal"),
                .copy("Resources/backdrop.jpg"),
                .copy("Resources/playbit_logo.png"),
                .copy("Resources/AppIcon.png"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags([
                    "-Xcc", "-I\(chiakiRoot)/lib/include",
                    "-Xcc", "-I\(chiakiBuild)/lib/include",
                    "-Xcc", "-I\(chiakiBuild)/lib/protobuf",
                    "-Xcc", "-I\(chiakiRoot)/third-party/nanopb",
                    "-Xcc", "-I/opt/homebrew/opt/openssl@3/include",
                    "-Xcc", "-I/opt/homebrew/include",
                ]),
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path",
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                ]),
            ]
        ),
    ]
)
