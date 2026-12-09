// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AppDeck",
    platforms: [.macOS(.v13)],
    dependencies: [
        // Lottie 动画播放库（Airbnb 官方，MIT 授权）
        .package(url: "https://github.com/airbnb/lottie-ios.git", from: "4.4.0")
    ],
    targets: [
        .executableTarget(
            name: "AppDeck",
            dependencies: [.product(name: "Lottie", package: "lottie-ios")],
            path: ".",
            exclude: [
                "makeicon.swift",
                "cert",
                "Resources",
                "AppDeck.icns",
                "Info.plist",
                "build.sh",
                "install.sh",
                "README.md",
                "使用说明.md"
            ]
        )
    ]
)
