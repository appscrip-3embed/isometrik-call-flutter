// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "isometrik_flutter_call",
    platforms: [
        .iOS("17.0")
    ],
    products: [
        .library(name: "isometrik-flutter-call", targets: ["isometrik_flutter_call"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        // Resolved by the Flutter tool to the flutter_webrtc plugin package
        // (it comes with livekit_client). Its `WebRTC` product is the one WebRTC
        // binary of the app, so this plugin and LiveKit share one RTCAudioSession.
        .package(name: "flutter_webrtc", path: "../flutter_webrtc")
    ],
    targets: [
        .target(
            name: "isometrik_flutter_call",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "WebRTC", package: "flutter_webrtc")
            ],
            resources: [
                .process("PrivacyInfo.xcprivacy"),
                .process("Resources")
            ]
        )
    ]
)
