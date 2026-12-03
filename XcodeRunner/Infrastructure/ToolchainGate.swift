import Foundation

// MARK: - Supported Xcode toolchain gate

struct ToolchainReport: Sendable {
    let isReady: Bool
    let xcodeVersion: String
    let buildVersion: String
    let message: String
}

actor ToolchainGate {
    private let supervisor: CommandSupervisor
    private let xcodeURL = URL(fileURLWithPath: "/Applications/Xcode.app", isDirectory: true)

    init(supervisor: CommandSupervisor) {
        self.supervisor = supervisor
    }

    func validate() async -> ToolchainReport {
        guard FileManager.default.fileExists(atPath: xcodeURL.path) else { return ToolchainReport(isReady: false, xcodeVersion: "", buildVersion: "", message: "未找到 /Applications/Xcode.app") }

        let bundleVersion = readPlistString(at: xcodeURL.appendingPathComponent("Contents/Info.plist"), key: "CFBundleShortVersionString") ?? ""
        let productBuild = readPlistString(at: xcodeURL.appendingPathComponent("Contents/version.plist"), key: "ProductBuildVersion") ?? ""
        // 不限制具体 Xcode 版本；仍要求有效安装信息，并在下方核对工具链与首次启动状态。
        guard !bundleVersion.isEmpty, !productBuild.isEmpty else {
            return ToolchainReport(isReady: false, xcodeVersion: bundleVersion, buildVersion: productBuild, message: "无法读取 Xcode 版本或构建号，请检查安装是否完整")
        }

        do {
            let versionResult = try await supervisor.run(CommandSpec(id: ExecutionID(), label: "Xcode version", executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: ["xcodebuild", "-version"], environment: CommandEnvironment.make(), currentDirectoryURL: nil))
            // 按完整行核对当前安装版本，避免固定构建号阻止升级后的设备枚举。
            let versionLines = versionResult.stdoutText.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard versionResult.exitCode == 0, versionLines.contains("Xcode \(bundleVersion)"), versionLines.contains("Build version \(productBuild)") else {
                return ToolchainReport(isReady: false, xcodeVersion: bundleVersion, buildVersion: productBuild, message: "xcodebuild 版本与当前 Xcode 安装信息不一致")
            }
            let firstLaunchResult = try await supervisor.run(CommandSpec(id: ExecutionID(), label: "Xcode first launch status", executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: ["xcodebuild", "-checkFirstLaunchStatus"], environment: CommandEnvironment.make(), currentDirectoryURL: nil))
            guard firstLaunchResult.exitCode == 0 else { return ToolchainReport(isReady: false, xcodeVersion: bundleVersion, buildVersion: productBuild, message: "Xcode 首次启动组件尚未准备完成") }
            return ToolchainReport(isReady: true, xcodeVersion: bundleVersion, buildVersion: productBuild, message: "Xcode \(bundleVersion) · \(productBuild)")
        } catch {
            return ToolchainReport(isReady: false, xcodeVersion: bundleVersion, buildVersion: productBuild, message: error.localizedDescription)
        }
    }

    private func readPlistString(at url: URL, key: String) -> String? {
        guard let data = try? Data(contentsOf: url), let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil), let dictionary = object as? [String: Any] else { return nil }
        return dictionary[key] as? String
    }
}
