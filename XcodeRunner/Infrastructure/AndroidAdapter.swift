import Foundation
import Darwin

// Gradle 与 adb 的参数分别传递；设备侧 shell 只接收经过校验的包名、组件和 PID。
struct AndroidRunnerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

actor AndroidAdapter {
    private let supervisor: CommandSupervisor
    init(supervisor: CommandSupervisor) {
        self.supervisor = supervisor
    }

    static var sdkURL: URL {
        let environment = ProcessInfo.processInfo.environment
        let path = environment["ANDROID_HOME"] ?? environment["ANDROID_SDK_ROOT"] ?? NSHomeDirectory() + "/Library/Android/sdk"
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func validate(_ configuration: AndroidRunConfiguration, building: Bool) throws {
        guard configuration.packageName.range(of: #"^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$"#, options: .regularExpression) != nil else {
            throw AndroidRunnerError(message: "请配置有效的 Android 包名，例如 com.example.app。")
        }
        guard configuration.activity.isEmpty || configuration.activity.range(of: #"^\.?[A-Za-z_][A-Za-z0-9_.$]*$"#, options: .regularExpression) != nil else {
            throw AndroidRunnerError(message: "启动入口应为 Activity 类名，例如 .MainActivity；留空可自动解析。")
        }
        if building {
            guard configuration.task.range(of: #"^:?[A-Za-z0-9_][A-Za-z0-9_:\-]*$"#, options: .regularExpression) != nil, !configuration.apkPath.isEmpty else {
                throw AndroidRunnerError(message: "请配置单个 Gradle assemble 任务和对应 APK 路径。")
            }
        }
    }

    func adbSpec(_ arguments: [String], destination: AndroidDestination? = nil) throws -> CommandSpec {
        let executable = Self.sdkURL.appendingPathComponent("platform-tools/adb")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw AndroidRunnerError(message: "未找到 adb，请安装 Android SDK platform-tools，或设置 ANDROID_HOME。当前路径：\(executable.path)")
        }
        return CommandSpec(id: ExecutionID(), label: "adb", executableURL: executable, arguments: (destination.map { ["-s", $0.serial] } ?? []) + arguments, environment: CommandEnvironment.make(), currentDirectoryURL: nil)
    }

    // 短查询有超时，设备断开时不会阻塞退出或持续占用刷新状态。
    func query(_ arguments: [String], destination: AndroidDestination? = nil, allowFailure: Bool = false) async throws -> CommandResult {
        let spec = try adbSpec(arguments, destination: destination)
        let result = try await withThrowingTaskGroup(of: CommandResult.self) { group in
            group.addTask { try await self.supervisor.run(spec) }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw AndroidRunnerError(message: "adb 查询超时，请检查设备连接。")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        try Task.checkCancellation()
        if !allowFailure && result.exitCode != 0 {
            throw AndroidRunnerError(message: "adb 失败：" + String((result.stderrText + result.stdoutText).suffix(4_000)))
        }
        return result
    }

    func destinations() async throws -> [AndroidDestination] {
        let result = try await query(["devices", "-l"])
        return result.stdoutText.split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2, fields[1] == "device" else { return nil }
            let model = fields.first(where: { $0.hasPrefix("model:") }).map { String($0.dropFirst(6)).replacingOccurrences(of: "_", with: " ") }
            return AndroidDestination(serial: fields[0], name: model ?? fields[0])
        }
    }

    func buildSpec(container: ProjectContainer, configuration: AndroidRunConfiguration, destination: AndroidDestination) async throws -> CommandSpec {
        try Self.validate(configuration, building: true)
        return try await gradleSpec(container: container, configuration: configuration, arguments: [configuration.task], destination: destination)
    }

    // 构建和同步使用相同 Wrapper/JDK；同步不要求连接设备或填写包名。
    func gradleSpec(container: ProjectContainer, configuration: AndroidRunConfiguration, arguments: [String], destination: AndroidDestination? = nil) async throws -> CommandSpec {
        guard FileManager.default.isReadableFile(atPath: container.url.appendingPathComponent("gradlew").path) else {
            throw AndroidRunnerError(message: "当前工程未找到可读取的 gradlew。")
        }
        var javaHome = configuration.javaHome
        if javaHome.isEmpty {
            javaHome = ProcessInfo.processInfo.environment["JAVA_HOME"] ?? ""
        }
        if javaHome.isEmpty {
            let spec = CommandSpec(id: ExecutionID(), label: "查找 JDK", executableURL: URL(fileURLWithPath: "/usr/libexec/java_home"), arguments: [], environment: CommandEnvironment.make(), currentDirectoryURL: nil)
            let result = try await supervisor.run(spec)
            javaHome = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard FileManager.default.isExecutableFile(atPath: javaHome + "/bin/java") else {
            throw AndroidRunnerError(message: "未找到可用 JDK，请在 Android 配置中填写 JAVA_HOME。")
        }
        var extra = ["JAVA_HOME": javaHome, "ANDROID_HOME": Self.sdkURL.path, "ANDROID_SDK_ROOT": Self.sdkURL.path]
        if let destination {
            extra["ANDROID_SERIAL"] = destination.serial
        }
        let environment = CommandEnvironment.make(extra: extra)
        // 保留工程 Wrapper 和 Gradle 自身的 Daemon/缓存策略，与 Studio 共享可复用的构建环境。
        return CommandSpec(id: ExecutionID(), label: "Gradle", executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: [container.url.appendingPathComponent("gradlew").path] + arguments + ["--console=plain"], environment: environment, currentDirectoryURL: container.url)
    }

    // 临时 init script 只下载外部依赖，不执行 assemble 或依赖项目的编译任务。
    static func syncScript(configuration: AndroidRunConfiguration, taskName: String) throws -> String {
        let parts = configuration.task.split(separator: ":").map(String.init)
        guard let task = parts.last, task.hasPrefix("assemble"), task.count > 8, parts.allSatisfy({ $0.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil }) else {
            throw AndroidRunnerError(message: "Gradle 同步需要明确的 assemble 变体，例如 :app:assembleDebug；请先调整构建参数。")
        }
        let suffix = String(task.dropFirst(8))
        let variant = suffix.prefix(1).lowercased() + suffix.dropFirst()
        let module = parts.count > 1 ? ":" + parts.dropLast().joined(separator: ":") : ":"
        return """
        // Runner 临时同步任务：验证依赖解析并下载外部制品，不编译或安装 App。
        gradle.projectsEvaluated {
            rootProject.tasks.create('\(taskName)') {
                doLast {
                    def target = rootProject.project('\(module)')
                    ['\(variant)CompileClasspath', '\(variant)RuntimeClasspath'].each { name ->
                        def configuration = target.configurations.findByName(name)
                        if (configuration == null || !configuration.canBeResolved) {
                            throw new GradleException("无法同步 ${target.path}:${name}，请核对 assemble 变体。")
                        }
                        logger.lifecycle("同步 ${target.path}:${name}")
                        // 在制品选择之前过滤本地模块，避免 AGP 的 secondary variants 产生歧义。
                        def artifacts = configuration.incoming.artifactView {
                            componentFilter { identifier -> identifier instanceof org.gradle.api.artifacts.component.ModuleComponentIdentifier }
                        }.artifacts.artifacts
                        artifacts.each { artifact ->
                            logger.lifecycle("已同步 ${artifact.file.name}")
                        }
                        logger.lifecycle("${name} 同步完成，共 ${artifacts.size()} 个依赖制品")
                    }
                }
            }
        }
        """
    }

    // 匹配 Gradle 主类和新版 -jar Wrapper 的 appname 标识，不匹配普通 Java App 或 Studio 主进程。
    func killGradleSpec() -> CommandSpec {
        let pattern = #"(^|[[:space:]])(org\.gradle\.launcher\.(daemon\.bootstrap\.GradleDaemon|GradleMain)|org\.gradle\.wrapper\.GradleWrapperMain|worker\.org\.gradle\.process\.internal\.worker\.GradleWorkerMain|-Dorg\.gradle\.appname=[^[:space:]]+)([[:space:]]|$)"#
        return CommandSpec(id: ExecutionID(), label: "Kill Gradle", executableURL: URL(fileURLWithPath: "/usr/bin/pkill"), arguments: ["-KILL", "-u", String(getuid()), "-f", pattern], environment: CommandEnvironment.make(), currentDirectoryURL: nil)
    }

    // 仅清除工程根目录的 .gradle；拒绝符号链接和用户全局依赖缓存。
    func clearProjectCache(container: ProjectContainer) throws {
        try Task.checkCancellation()
        let project = container.url.resolvingSymlinksInPath()
        let cache = project.appendingPathComponent(".gradle", isDirectory: true)
        guard FileManager.default.fileExists(atPath: cache.path) else {
            return
        }
        let values = try cache.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let attributes = try FileManager.default.attributesOfItem(atPath: cache.path)
        let global = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(".gradle").resolvingSymlinksInPath()
        guard container.kind == .android, values.isDirectory == true, values.isSymbolicLink != true, cache.resolvingSymlinksInPath() == cache, cache != global, (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
            throw AndroidRunnerError(message: "拒绝清除未通过路径或归属校验的工程 .gradle 缓存。")
        }
        try FileManager.default.removeItem(at: cache)
    }

    // 核对用户指定 APK 的实际包名，避免配置错误时安装 A 却启动 B。
    func validateAPK(_ url: URL, package: String) async throws {
        guard url.pathExtension.lowercased() == "apk", FileManager.default.isReadableFile(atPath: url.path) else {
            throw AndroidRunnerError(message: "找不到 APK，请核对构建任务与产物路径：\(url.path)")
        }
        let directory = Self.sdkURL.appendingPathComponent("build-tools")
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        guard let aapt = versions.sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending }).map({ directory.appendingPathComponent($0).appendingPathComponent("aapt") }).first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw AndroidRunnerError(message: "未找到 Android SDK build-tools/aapt，无法核对 APK 包名。")
        }
        let spec = CommandSpec(id: ExecutionID(), label: "核对 APK", executableURL: aapt, arguments: ["dump", "badging", url.path], environment: CommandEnvironment.make(), currentDirectoryURL: nil)
        let result = try await supervisor.run(spec)
        guard result.exitCode == 0, result.stdoutText.hasPrefix("package: name='\(package)' ") else {
            throw AndroidRunnerError(message: "APK 包名与配置不一致或 APK 无法解析，请核对包名及产物路径。")
        }
    }

    func processID(package: String, destination: AndroidDestination) async throws -> Int32? {
        let result = try await query(["shell", "pidof", package], destination: destination, allowFailure: true)
        let values = result.stdoutText.split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
        // pidof 返回 1 且没有输出表示进程不存在；传输错误不可当作正常退出。
        if result.exitCode == 1 && values.isEmpty && result.stderrText.isEmpty {
            return nil
        }
        guard result.exitCode == 0, values.count <= 1 else {
            throw AndroidRunnerError(message: "无法确认唯一 Android 主进程，请检查设备连接及应用的多用户状态。")
        }
        return values.first
    }

    // 使用明确的 Android 用户编号，兼容部分设备不识别 --user current 的行为。
    func installedPackages(destination: AndroidDestination) async throws -> [String: UInt32] {
        let currentUser = try await query(["shell", "am", "get-current-user"], destination: destination)
        guard let user = UInt32(currentUser.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw AndroidRunnerError(message: "无法读取 Android 当前用户。")
        }
        let result = try await query(["shell", "cmd", "package", "list", "packages", "-U", "--user", String(user)], destination: destination)
        var packages: [String: UInt32] = [:]
        for line in result.stdoutText.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if let name = fields.first, name.hasPrefix("package:"), let field = fields.first(where: { $0.hasPrefix("uid:") }), let uid = UInt32(field.dropFirst(4)) {
                packages[String(name.dropFirst(8))] = uid
            }
        }
        return packages
    }

    // UID 在应用进程重启后保持不变；旧版 logcat 也能通过 uid 输出在本地过滤。
    func logSpec(package: String, destination: AndroidDestination, since epoch: UInt64? = nil) async throws -> (command: CommandSpec, uid: UInt32) {
        let packages = try await installedPackages(destination: destination)
        guard let uid = packages[package] else {
            throw AndroidRunnerError(message: "所选设备的当前用户未安装 \(package)，请刷新包名列表。")
        }
        guard packages.values.filter({ $0 == uid }).count == 1 else {
            throw AndroidRunnerError(message: "\(package) 与其他应用共享 UID，无法独立区分日志，请选择使用独立 UID 的应用。")
        }
        let help = try await query(["logcat", "--help"], destination: destination)
        // 部分 Android 版本将帮助写到 stderr，即使退出码为 0 也必须检查两路。
        let helpText = help.stdoutText + help.stderrText
        guard helpText.contains("uid") else {
            throw AndroidRunnerError(message: "设备 logcat 不支持 UID 日志标识，无法跨进程重启持续采集。")
        }
        var start = epoch
        if start == nil {
            let clock = try await query(["shell", "date", "+%s"], destination: destination)
            start = UInt64(clock.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let start else {
            throw AndroidRunnerError(message: "无法读取 Android 设备时间。")
        }
        var arguments = ["logcat", "-v", "threadtime,epoch,uid", "-T", "\(start).000"]
        if helpText.contains("--uid=") {
            arguments.append("--uid=\(uid)")
        }
        arguments.append("*:V")
        return (try adbSpec(arguments, destination: destination), uid)
    }

    // 先严格核对 UID 再交给通用日志解析；分隔行、其他应用和缺少 UID 的行不进入归档。
    nonisolated static func logLine(_ line: String, matchingUID uid: UInt32) -> String? {
        let fields = line.split(maxSplits: 5, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard fields.count == 6, Double(fields[0]) != nil, Int32(fields[2]) != nil, Int32(fields[3]) != nil else {
            return nil
        }
        let user = uid / 100_000
        let app = uid % 100_000
        let androidID = app >= 10_000 ? "u\(user)_a\(app - 10_000)" : "u\(user)_s\(app)"
        guard UInt32(fields[1]) == uid || fields[1] == androidID else {
            return nil
        }
        return ([fields[0]] + Array(fields[2...])).joined(separator: " ")
    }

    func processIdentity(package: String, destination: AndroidDestination) async throws -> AndroidProcessIdentity? {
        guard let pid = try await processID(package: package, destination: destination) else { return nil }
        let result = try await query(["shell", "cat", "/proc/\(pid)/stat"], destination: destination, allowFailure: true)
        guard result.exitCode == 0, let end = result.stdoutText.lastIndex(of: ")") else {
            if try await processID(package: package, destination: destination) == nil {
                return nil
            }
            throw AndroidRunnerError(message: "设备不允许读取进程身份，已拒绝自动停止应用。")
        }
        let fields = result.stdoutText[result.stdoutText.index(after: end)...].split(whereSeparator: \.isWhitespace)
        guard fields.count > 19, UInt64(fields[19]) != nil else {
            throw AndroidRunnerError(message: "Android 进程身份格式无效。")
        }
        return AndroidProcessIdentity(pid: pid, startTicks: String(fields[19]))
    }

    // 使用 epoch + threadtime 保留设备时间、级别、Tag、PID 和 TID，解析失败仍保留原始正文。
    static func logEntry(_ line: String, id: UInt64) -> RuntimeLogEntry {
        let fields = line.split(maxSplits: 4, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard fields.count == 5, let epoch = Double(fields[0]), Int32(fields[1]) != nil else {
            return RuntimeLogEntry(id: id, timestamp: Date(), level: .unknown, source: .console, subsystem: "", category: "logcat", process: "", thread: "", message: line)
        }
        let levels: [String: RuntimeLogLevel] = ["V": .trace, "D": .debug, "I": .info, "W": .warning, "E": .error, "F": .fault]
        let remainder = String(fields[4])
        let tagEnd = remainder.firstIndex(of: ":")
        let tag = tagEnd.map { String(remainder[..<$0]).trimmingCharacters(in: .whitespaces) } ?? ""
        let message = tagEnd.map { String(remainder[remainder.index(after: $0)...]).trimmingCharacters(in: .whitespaces) } ?? remainder
        return RuntimeLogEntry(id: id, timestamp: Date(timeIntervalSince1970: epoch), level: levels[String(fields[3])] ?? .unknown, source: .console, subsystem: tag, category: "logcat", process: String(fields[1]), thread: String(fields[2]), message: message)
    }
}
