// swift-tools-version: 5.9
import PackageDescription

// 显式接入开发 App，不自动改动宿主构建配置。
let package = Package(name: "RunnerCaptureKit", platforms: [.iOS(.v13)], products: [.library(name: "RunnerCaptureKit", targets: ["RunnerCaptureKit"])], targets: [.target(name: "RunnerCaptureKit")], swiftLanguageVersions: [.v5])
