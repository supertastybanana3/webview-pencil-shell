// swift-tools-version: 5.9

import PackageDescription
import AppleProductTypes

let package = Package(
    name: "SelfAnki",
    platforms: [
        .iOS("17.5")
    ],
    products: [
        .iOSApplication(
            name: "SelfAnki",
            targets: ["AppModule"],
            bundleIdentifier: "local.example.webshell",   // 組み立てるときに secret の BUNDLE_ID に置き換える
            displayVersion: "0.8",
            bundleVersion: "8",
            appIcon: .asset("AppIcon"),
            supportedDeviceFamilies: [
                .pad,
                .phone
            ],
            supportedInterfaceOrientations: [
                .portrait,
                .landscapeRight,
                .landscapeLeft,
                .portraitUpsideDown(.when(deviceFamilies: [.pad]))
            ]
        )
    ],
    targets: [
        .executableTarget(
            name: "AppModule",
            path: "."
        )
    ]
)
