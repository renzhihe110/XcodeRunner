import Foundation

// MARK: - Fixed Xcode toolchain gate

struct ToolchainReport: Sendable {
    let isReady: Bool
    let xcodeVersion: String
    let buildVersion: String
    let message: String
}

actor ToolchainGate {
    private let supervisor: CommandSupervisor
    private let xcodeURL = URL(fileURLWithPath: "/Applications/Xcode.app", isDirectory: true)
    private let expectedVersion = "26.5"
    private let expectedBuild = "17F42"

    init(supervisor: CommandSupervisor) {
        self.supervisor = supervisor
    }

    func validate() async -> ToolchainReport {
        guard FileManager.default.fileExists(atPath: xcodeURL.path) else { return ToolchainReport(isReady: false, xcodeVersion: "", buildVersion: "", message: "未找到 /Applications/Xcode.app") }

        let bundleVersion = readPlistString(at: xcodeURL.appendingPathComponent("Contents/Info.plist"), key: "CFBundleShortVersionString") ?? ""
        let productBuild = readPlistString(at: xcodeURL.appendingPathComponent("Contents/version.plist"), key: "ProductBuildVersion") ?? ""
        guard bundleVersion == expectedVersion, productBuild == expectedBuild else { return ToolchainReport(isReady: false, xcodeVersion: bundleVersion, buildVersion: productBuild, message: "只支持 Xcode 26.5（17F42）") }

        do {
            let versionResult = try await supervisor.run(CommandSpec(id: ExecutionID(), label: "Xcode version", executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: ["xcodebuild", "-version"], environment: CommandEnvironment.make(), currentDirectoryURL: nil))
            guard versionResult.exitCode == 0, versionResult.stdoutText.contains("Xcode 26.5"), versionResult.stdoutText.contains("17F42") else { return ToolchainReport(isReady: false, xcodeVersion: bundleVersion, buildVersion: productBuild, message: "xcodebuild 版本与固定工具链不一致") }
            let firstLaunchResult = try await supervisor.run(CommandSpec(id: ExecutionID(), label: "Xcode first launch status", executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: ["xcodebuild", "-checkFirstLaunchStatus"], environment: CommandEnvironment.make(), currentDirectoryURL: nil))
            guard firstLaunchResult.exitCode == 0 else { return ToolchainReport(isReady: false, xcodeVersion: bundleVersion, buildVersion: productBuild, message: "Xcode 首次启动组件尚未准备完成") }
            return ToolchainReport(isReady: true, xcodeVersion: bundleVersion, buildVersion: productBuild, message: "Xcode 26.5 · 17F42")
        } catch {
            return ToolchainReport(isReady: false, xcodeVersion: bundleVersion, buildVersion: productBuild, message: error.localizedDescription)
        }
    }

    private func readPlistString(at url: URL, key: String) -> String? {
        guard let data = try? Data(contentsOf: url), let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil), let dictionary = object as? [String: Any] else { return nil }
        return dictionary[key] as? String
    }
}
