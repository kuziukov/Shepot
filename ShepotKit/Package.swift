// swift-tools-version: 6.0
//
// ShepotKit — platform-neutral core shared by the macOS app and the
// upcoming iOS app: transcription, text post-processing, corrections,
// history and settings models. Nothing here may import AppKit or UIKit.
import PackageDescription

let package = Package(
    name: "ShepotKit",
    platforms: [
        .macOS("14.0"),
        .iOS("17.0"),
    ],
    products: [
        .library(name: "ShepotKit", targets: ["ShepotKit"]),
    ],
    targets: [
        .target(name: "ShepotKit"),
    ]
)
