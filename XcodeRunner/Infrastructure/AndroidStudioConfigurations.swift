import Foundation

// 只读取 Android App 配置，不执行 IDE 的 Before Launch 脚本，不写回 Studio 文件。
struct AndroidStudioRunConfiguration: Identifiable, Sendable {
    let name: String
    let moduleName: String
    let gradleModulePath: String?
    let activity: String
    let source: String
    let unsupportedReason: String?
    var id: String { name }

    var initialConfiguration: AndroidRunConfiguration {
        var configuration = AndroidRunConfiguration()
        configuration.activity = activity
        guard let gradleModulePath else {
            configuration.task = ""
            configuration.apkPath = ""
            return configuration
        }
        configuration.task = gradleModulePath + ":assembleDebug"
        let parts = gradleModulePath.split(separator: ":")
        configuration.apkPath = parts.joined(separator: "/") + "/build/outputs/apk/debug/" + (parts.last.map(String.init) ?? "app") + "-debug.apk"
        return configuration
    }
}

enum AndroidStudioConfigurations {
    static func read(project: URL) throws -> [AndroidStudioRunConfiguration] {
        let manager = FileManager.default
        var files = [project.appendingPathComponent(".idea/workspace.xml")]
        // 共享配置优先于 workspace 中的同名副本，顺序固定以保证刷新稳定。
        for folder in [".idea/runConfigurations", ".run"] {
            let directory = project.appendingPathComponent(folder)
            let children = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            files += children.filter { $0.pathExtension == "xml" }.sorted { $0.path < $1.path }
        }
        var projectNames = [project.lastPathComponent]
        if let name = try? String(contentsOf: project.appendingPathComponent(".idea/.name"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            projectNames.append(name)
        }
        var configurations: [String: AndroidStudioRunConfiguration] = [:]
        for file in files where manager.fileExists(atPath: file.path) {
            let values = try file.resourceValues(forKeys: [.fileSizeKey])
            guard (values.fileSize ?? 0) <= 16 * 1024 * 1024 else {
                throw AndroidRunnerError(message: "Studio 配置文件过大：\(file.lastPathComponent)")
            }
            let document = try XMLDocument(contentsOf: file, options: [.nodeLoadExternalEntitiesNever])
            let nodes = try document.nodes(forXPath: "//configuration[@type='AndroidRunConfigurationType']")
            for case let element as XMLElement in nodes {
                guard element.attribute(forName: "default")?.stringValue != "true", let name = element.attribute(forName: "name")?.stringValue, !name.isEmpty else { continue }
                let module = element.elements(forName: "module").first?.attribute(forName: "name")?.stringValue ?? ""
                var options: [String: String] = [:]
                for option in element.elements(forName: "option") {
                    if let key = option.attribute(forName: "name")?.stringValue {
                        options[key] = option.attribute(forName: "value")?.stringValue ?? ""
                    }
                }
                let mode = options["MODE"] ?? "default_activity"
                let activity = mode == "specific_activity" ? (options["ACTIVITY_CLASS"].flatMap { $0.isEmpty ? nil : $0 } ?? options["ACTIVITY"] ?? "") : ""
                var unsupported: String?
                if !["default_activity", "specific_activity"].contains(mode) {
                    unsupported = "暂不支持 Studio 启动方式：\(mode)"
                } else if mode == "specific_activity" && activity.isEmpty {
                    unsupported = "Studio 配置指定了 Activity，但没有保存类名。"
                }
                // 清数据、Bundle、参数及自定义前置任务不能静默忽略，否则与 IDE 行为不一致。
                let enabledFlags = ["DEPLOY_APK_FROM_BUNDLE", "DEPLOY_AS_INSTANT", "ALL_USERS", "CLEAR_APP_STORAGE", "RESTORE_ENABLED"].filter { options[$0] == "true" }
                let arguments = ["PM_INSTALL_OPTIONS", "ACTIVITY_EXTRA_FLAGS"].filter { !(options[$0] ?? "").isEmpty }
                let tasks = element.elements(forName: "method").flatMap { $0.elements(forName: "option") }.filter { $0.attribute(forName: "enabled")?.stringValue == "true" && $0.attribute(forName: "name")?.stringValue != "Android.Gradle.BeforeRunTask" }
                if !enabledFlags.isEmpty || !arguments.isEmpty || !tasks.isEmpty || options["DEPLOY"] == "false" {
                    unsupported = "该 Studio 配置含暂不支持的安装选项、启动参数或前置任务，请在 Studio 中运行或选择手动配置。"
                }
                // IntelliJ 模块名常带根工程前缀；只有可确认的前缀才生成默认 Gradle 路径。
                let prefix = projectNames.first(where: { module.hasPrefix($0 + ".") })
                let relative = prefix.map { String(module.dropFirst($0.count + 1)) }
                let parts = relative?.split(separator: ".").map(String.init) ?? []
                let valid = !parts.isEmpty && parts.allSatisfy { $0.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil }
                let path = valid ? ":" + parts.joined(separator: ":") : nil
                configurations[name] = AndroidStudioRunConfiguration(name: name, moduleName: module, gradleModulePath: path, activity: activity, source: file.path.replacingOccurrences(of: project.path + "/", with: ""), unsupportedReason: unsupported)
            }
        }
        return configurations.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
