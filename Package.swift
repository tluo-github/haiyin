// swift-tools-version: 6.0
// 海印（Haiyin）：一个 Swift 工程编出双内核（HaiyinCore + AccountCore）、统一命令行 haiyin 与桌面端 HaiyinApp（装好后叫「海印.app」）。
import PackageDescription

let package = Package(
  name: "Haiyin",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "HaiyinCore", targets: ["HaiyinCore"]),
    .library(name: "AccountCore", targets: ["AccountCore"]),
    .library(name: "ShotKit", targets: ["ShotKit"]),
    .executable(name: "haiyin", targets: ["haiyin"]),
    .executable(name: "HaiyinApp", targets: ["HaiyinApp"]),
  ],
  targets: [
    .target(
      name: "HaiyinCore",
      path: "Sources/HaiyinCore"
    ),
    .target(
      name: "AccountCore",
      path: "Sources/AccountCore"
    ),
    // 海印截图：只用系统框架（AppKit、ScreenCaptureKit、Carbon），haiyin 命令与主程序都能引用
    .target(
      name: "ShotKit",
      path: "Sources/ShotKit"
    ),
    .executableTarget(
      name: "haiyin",
      dependencies: ["HaiyinCore", "AccountCore", "ShotKit"],
      path: "Sources/haiyin"
    ),
    .executableTarget(
      name: "HaiyinApp",
      dependencies: ["HaiyinCore", "AccountCore", "ShotKit"],
      path: "Sources/HaiyinApp"
    ),
    .testTarget(
      name: "HaiyinCoreTests",
      dependencies: ["HaiyinCore"],
      path: "Tests/HaiyinCoreTests"
    ),
    .testTarget(
      name: "AccountCoreTests",
      dependencies: ["AccountCore"],
      path: "Tests/AccountCoreTests"
    ),
    .testTarget(
      name: "HaiyinAppTests",
      dependencies: ["HaiyinApp"],
      path: "Tests/HaiyinAppTests"
    ),
    .testTarget(
      name: "HaiyinCLITests",
      dependencies: ["haiyin", "HaiyinCore"],
      path: "Tests/HaiyinCLITests"
    ),
    .testTarget(
      name: "ShotKitTests",
      dependencies: ["ShotKit"],
      path: "Tests/ShotKitTests"
    ),
  ],
  swiftLanguageModes: [.v5]
)
