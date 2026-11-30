// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SmartPinyin",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "SmartPinyinCore", targets: ["SmartPinyinCore"]),
        .library(name: "SmartPinyinUI", targets: ["SmartPinyinUI"]),
        .executable(name: "SmartPinyinIM", targets: ["SmartPinyinIM"]),
    ],
    targets: [
        .target(
            name: "SmartPinyinCore",
            path: "Sources/SmartPinyinCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon")
            ]
        ),
        .target(
            name: "SmartPinyinUI",
            dependencies: ["SmartPinyinCore"],
            path: "Sources/SmartPinyinUI"
        ),
        .executableTarget(
            name: "SmartPinyinIM",
            dependencies: ["SmartPinyinCore", "SmartPinyinUI"],
            path: "Sources/SmartPinyinIM",
            linkerSettings: [
                .linkedFramework("InputMethodKit"),
                .linkedFramework("Carbon")
            ]
        ),
        .testTarget(
            name: "SmartPinyinCoreTests",
            dependencies: ["SmartPinyinCore"],
            path: "Tests/SmartPinyinCoreTests"
        ),
    ]
)
