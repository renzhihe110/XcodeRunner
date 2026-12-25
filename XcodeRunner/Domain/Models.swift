import Foundation

// MARK: - Stable identities

struct ProjectID: RawRepresentable, Codable, Hashable, Sendable, Identifiable {
    let rawValue: String
    var id: String { rawValue }
}

struct JobID: RawRepresentable, Codable, Hashable, Sendable {
    let rawValue: UUID
    init() { rawValue = UUID() }
    init(rawValue: UUID) { self.rawValue = rawValue }
}

struct ExecutionID: RawRepresentable, Codable, Hashable, Sendable {
    let rawValue: UUID
    init() { rawValue = UUID() }
    init(rawValue: UUID) { self.rawValue = rawValue }
}

// MARK: - Project metadata

// 每个标签默认标准 Clean；切换模式只影响下一次清理，不改变已有作业。
enum BuildCleanMode: String, CaseIterable, Identifiable {
    case standard
    case deep

    var id: Self { self }
    var title: String { self == .standard ? "标准 Clean" : "深度清理" }
}

// 清理与 Gradle 维护共用独立任务生命周期，不依赖设备运行状态。
enum ProjectMaintenanceOperation: Equatable {
    case sync
    case kill
    case clean(BuildCleanMode)

    var title: String {
        switch self {
        case .sync:
            return "Gradle 同步"
        case .kill:
            return "Kill Gradle"
        case let .clean(mode):
            return mode.title
        }
    }

    var progressTitle: String {
        switch self {
        case .sync:
            return "同步中"
        case .kill:
            return "结束 Gradle"
        case .clean:
            return "清理中"
        }
    }
}

enum ProjectContainerKind: String, Codable, Sendable {
    case project
    case workspace
    case android
}

struct ProjectContainer: Codable, Hashable, Sendable {
    let id: ProjectID
    let url: URL
    let kind: ProjectContainerKind
    var displayName: String { kind == .android ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent }
    var xcodebuildArguments: [String] { kind == .project ? ["-project", url.path] : ["-workspace", url.path] }
}

struct ProjectMetadata: Codable, Sendable {
    let name: String
    let schemes: [String]
    let configurations: [String]
    let targets: [String]
}

struct BuildSettings: Sendable {
    // 直接启动从工程解析可执行名称，不依赖本地 App 产物。
    let executableName: String
    let targetName: String
    let productName: String
    let wrapperName: String
    let wrapperExtension: String
    let platformName: String
    let supportedPlatforms: String
    let targetBuildDirectory: URL
    let bundleIdentifier: String
    var appURL: URL { targetBuildDirectory.appendingPathComponent(wrapperName, isDirectory: true) }
}

struct BuiltApplication: Sendable {
    let url: URL
    let bundleIdentifier: String
    let executableName: String
    let version: String
    let buildVersion: String
}

// MARK: - Simulator metadata

struct SimulatorDestination: Codable, Hashable, Sendable, Identifiable {
    let id: String
    let name: String
    let runtimeIdentifier: String
    let runtimeVersion: String
    let state: String
    var displayName: String { "\(name) · iOS \(runtimeVersion)" }
}

// MARK: - Physical-device metadata

struct PhysicalDeviceDestination: Codable, Hashable, Sendable, Identifiable {
    let id: String
    let name: String
    // 型号与系统版本仅用于展示，缺失时不影响真机识别与运行门禁。
    let modelName: String?
    let systemVersion: String?
    let supportsLaunch: Bool
    let supportsProcessControl: Bool
    let developerModeEnabled: Bool
    // 真机列表按手机名称、手机型号、系统版本排列，省略未返回的元数据。
    var displayName: String { [name, modelName, systemVersion.map { "iOS \($0)" }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ") }
}

// Android 配置按工程保存；APK 路径相对于 Gradle 根目录，入口留空时解析 Launcher Activity。
struct AndroidRunConfiguration: Codable, Equatable, Sendable {
    var task = ":app:assembleDebug"
    var apkPath = "app/build/outputs/apk/debug/app-debug.apk"
    var packageName = ""
    var activity = ""
    var javaHome = ""
}

// PID 与内核启动时刻共同识别进程，避免停止 PID 已被复用的其他运行。
struct AndroidProcessIdentity: Equatable, Sendable {
    let pid: Int32
    let startTicks: String
}

struct AndroidDestination: Hashable, Sendable, Identifiable {
    let serial: String
    let name: String
    var id: String { "android:" + serial }
    var displayName: String { "\(name) · Android · \(serial)" }
}

enum RunDestination: Hashable, Sendable, Identifiable {
    case simulator(SimulatorDestination)
    case physical(PhysicalDeviceDestination)
    case android(AndroidDestination)

    var id: String {
        switch self {
        case let .simulator(destination): destination.id
        case let .physical(destination): destination.id
        case let .android(destination): destination.id
        }
    }

    var name: String {
        switch self {
        case let .simulator(destination): destination.name
        case let .physical(destination): destination.name
        case let .android(destination): destination.name
        }
    }

    var displayName: String {
        switch self {
        case let .simulator(destination): destination.displayName
        case let .physical(destination): destination.displayName
        case let .android(destination): destination.displayName
        }
    }

    var android: AndroidDestination? {
        guard case let .android(destination) = self else { return nil }
        return destination
    }

    var simulator: SimulatorDestination? {
        guard case let .simulator(destination) = self else { return nil }
        return destination
    }

    var physical: PhysicalDeviceDestination? {
        guard case let .physical(destination) = self else { return nil }
        return destination
    }
}

struct PhysicalInstalledApplication: Sendable {
    let bundleIdentifier: String
    let version: String
    let buildVersion: String
    let installedURLPrefix: String
    let installedExecutablePath: String
}

struct PhysicalProcessIdentity: Equatable, Sendable {
    let processIdentifier: Int32
    let executable: String
    let normalizedExecutablePath: String
}

struct PhysicalAppOwnership: Sendable {
    let deviceID: String
    let bundleIdentifier: String
    let installedAppURLPrefix: String
    let installedExecutablePath: String
    let process: PhysicalProcessIdentity
    let launchGeneration: Int
}

// MARK: - Runtime state

enum ProjectLoadState: String, Codable, Sendable {
    case loading
    case ready
    case invalid
}

enum RunPhase: String, Codable, Sendable {
    case none
    case preflighting
    case building
    case resolvingArtifact
    case installing
    case preparingLogs
    case launching
    case running
    case stopping
    case finished
}

enum RunOutcome: String, Codable, Sendable {
    case succeeded
    case failed
    case cancelled
}

enum AppProcessState: String, Codable, Sendable {
    case unknown
    case notRunning
    case launching
    case running
    case exited
    case stateUnknown
}

enum LogSourceState: String, Codable, Sendable {
    case disabled
    case connecting
    case streaming
    case degraded
    case stopped
}

struct ActiveJob: Sendable {
    let id: JobID
    let generation: Int
    let container: ProjectContainer
    let scheme: String
    let configuration: String
    let destination: RunDestination
    var bundleIdentifier: String?
    var processIdentifier: Int32?
    var physicalOwnership: PhysicalAppOwnership?
    var iosCrashLaunch: IOSCrashLaunch? = nil
    var androidConfiguration: AndroidRunConfiguration? = nil
    var androidProcess: AndroidProcessIdentity? = nil
    // 独立日志会话不启动应用，也不取得停止应用的所有权。
    var androidLogsOnly = false
    // Kill Gradle 只撤销完整 Run 的构建准备，保留直接启动和日志连接。
    var androidBuildsWithGradle = false
    // 点击普通 Run 时保存本轮开关，后续偏好变更只影响下一次 Run。
    var autoAttachDebugger = false
}

struct LastSuccessfulInstall: Sendable {
    let projectID: ProjectID
    let scheme: String
    let configuration: String
    let destinationID: String
    let application: BuiltApplication
    let installedAt: Date
}

// MARK: - Logs and build summaries

enum RuntimeLogLevel: String, Codable, CaseIterable, Sendable {
    case trace
    case debug
    case info
    case notice
    case warning
    case error
    case fault
    case unknown
}

enum RuntimeLogSource: String, Codable, CaseIterable, Sendable {
    case console
    case tailo
    case unified
    case system
}

struct RuntimeLogEntry: Identifiable, Codable, Sendable {
    let id: UInt64
    let timestamp: Date
    let level: RuntimeLogLevel
    let source: RuntimeLogSource
    let subsystem: String
    let category: String
    let process: String
    let thread: String
    let message: String
    // 保存采集时的包名，切换运行配置后仍按日志原始归属筛选；旧归档允许缺失。
    var packageName: String? = nil
    // 旧日志允许没有来源；导出时不使用当前选择的设备猜测原始归属。
    var fileOrigin: RuntimeLogFileOrigin? = nil

    // iOS 运行日志隐藏未知等级和系统前缀中的进程/线程编号，保留采集原文用于归档。
    private var usesIOSDisplay: Bool { source != .system && category != "logcat" && packageName == nil }
    var displayLevel: String { usesIOSDisplay && level == .unknown ? "" : level.rawValue.uppercased() }
    private static let consoleIdentityPattern = try! NSRegularExpression(pattern: #"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d+)?(?:[+-]\d{4})? [^\r\n\[]+)\[\d+:\d+\](?=\s|$)"#)
    var displayMessage: String {
        guard usesIOSDisplay else { return message }
        return Self.consoleIdentityPattern.stringByReplacingMatches(in: message, range: NSRange(message.startIndex..., in: message), withTemplate: "$1")
    }
}


// 主过滤框的轻量字段查询：不同条件取交集，未识别的内容保留为原有文本搜索。
struct RuntimeLogQuery {
    private struct Term {
        let key: String
        let value: String
        let excluded: Bool
    }

    private static let fieldPattern = try! NSRegularExpression(pattern: #"(?<!\S)(-?)(package|level|tag|message):("[^"]*"|'[^']*'|[^\s"']+)"#, options: .caseInsensitive)
    private static let priorities = ["verbose": 0, "trace": 0, "v": 0, "debug": 1, "d": 1, "info": 2, "i": 2, "notice": 3, "warning": 4, "warn": 4, "w": 4, "error": 5, "e": 5, "assert": 6, "fatal": 6, "fault": 6, "f": 6]
    private var terms: [Term] = []
    private var text: String

    init(_ input: String) {
        let source = input as NSString
        let matches = Self.fieldPattern.matches(in: input, range: NSRange(location: 0, length: source.length))
        let remainder = NSMutableString(string: input)
        for match in matches {
            var value = source.substring(with: match.range(at: 3))
            if value.hasPrefix("\"") || value.hasPrefix("'") {
                value = String(value.dropFirst().dropLast())
            }
            terms.append(Term(key: source.substring(with: match.range(at: 2)).lowercased(), value: value, excluded: match.range(at: 1).length > 0))
        }
        // 倒序删除字段避免范围偏移；没有字段时完全保留旧的短语匹配行为。
        for match in matches.reversed() {
            remainder.replaceCharacters(in: match.range, with: "")
        }
        text = matches.isEmpty ? input : (remainder as String).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count >= 2 && text.hasPrefix("\"") && text.hasSuffix("\"") {
            text = String(text.dropFirst().dropLast())
        }
    }

    func matches(_ entry: RuntimeLogEntry) -> Bool {
        for term in terms {
            let matched: Bool
            switch term.key {
            case "package":
                if term.value.lowercased() == "mine" {
                    matched = !(entry.packageName ?? "").isEmpty
                } else {
                    matched = !term.value.isEmpty && (entry.packageName?.localizedCaseInsensitiveContains(term.value) ?? false)
                }
            case "level":
                if let minimum = Self.priorities[term.value.lowercased()], let priority = Self.priorities[entry.level.rawValue] {
                    matched = priority >= minimum
                } else {
                    matched = false
                }
            case "tag":
                matched = !term.value.isEmpty && entry.subsystem.localizedCaseInsensitiveContains(term.value)
            case "message":
                matched = !term.value.isEmpty && entry.message.localizedCaseInsensitiveContains(term.value)
            default:
                matched = false
            }
            if term.excluded ? matched : !matched {
                return false
            }
        }
        return text.isEmpty || entry.message.localizedCaseInsensitiveContains(text) || entry.subsystem.localizedCaseInsensitiveContains(text) || entry.category.localizedCaseInsensitiveContains(text)
    }
}

struct BuildSummary: Sendable {
    let outcome: RunOutcome
    let duration: TimeInterval
    let lineCount: Int
    let title: String
    let completedAt: Date
}

// 构建诊断以缓冲绝对行号关联原始输出；没有明确源码位置的工具错误仍保留。
struct BuildDiagnostic: Identifiable, Sendable {
    enum Severity: String, CaseIterable, Sendable {
        case error = "错误"
        case warning = "警告"
    }

    let id: Int
    let severity: Severity
    let message: String
    let fileURL: URL?
    let line: Int?
    let column: Int?

    var location: String {
        guard let fileURL else { return "无源码位置" }
        guard let line else { return fileURL.lastPathComponent }
        return "\(fileURL.lastPathComponent):\(line)" + (column.map { ":\($0)" } ?? "")
    }

    // 只识别诊断行的前缀，避免把命令参数或源码中的 error: 当作编译错误。
    private static let locationPattern = try! NSRegularExpression(pattern: #"^(.+?):([1-9][0-9]*):(?:([1-9][0-9]*):)?\s*(fatal error|error|warning):\s*(.*)$"#)
    private static let toolPattern = try! NSRegularExpression(pattern: #"^(?:([^:\r\n]+):\s*)?(fatal error|error|warning):\s*(.*)$"#)
    private static let ansiPattern = try! NSRegularExpression(pattern: #"\x1B\[[0-?]*[ -/]*[@-~]"#)
    // Xcode 工具的带时间戳日志先归一化，方法名中的 :error: 不属于诊断前缀。
    private static let timestampPattern = try! NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}(?:\.\d+)?\s+([^\s\[]+)\[\d+:\d+\]\s+"#)

    static func parse(_ rawLine: String, id: Int, projectDirectory: URL) -> BuildDiagnostic? {
        let raw = rawLine.hasPrefix("stderr │ ") ? String(rawLine.dropFirst("stderr │ ".count)) : rawLine
        let uncolored = ansiPattern.stringByReplacingMatches(in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: "").trimmingCharacters(in: .whitespaces)
        let text = timestampPattern.stringByReplacingMatches(in: uncolored, range: NSRange(uncolored.startIndex..., in: uncolored), withTemplate: "$1: ")
        let range = NSRange(text.startIndex..., in: text)
        if let match = locationPattern.firstMatch(in: text, range: range) {
            let path = capture(1, match: match, text: text)
            let severity: Severity = capture(4, match: match, text: text) == "warning" ? .warning : .error
            return BuildDiagnostic(id: id, severity: severity, message: capture(5, match: match, text: text), fileURL: sourceURL(path, projectDirectory: projectDirectory), line: Int(capture(2, match: match, text: text)), column: Int(capture(3, match: match, text: text)))
        }
        guard let match = toolPattern.firstMatch(in: text, range: range) else { return nil }
        let prefix = capture(1, match: match, text: text)
        let severity: Severity = capture(2, match: match, text: text) == "warning" ? .warning : .error
        let message = (prefix.isEmpty ? "" : "\(prefix): ") + capture(3, match: match, text: text)
        return BuildDiagnostic(id: id, severity: severity, message: message, fileURL: nil, line: nil, column: nil)
    }

    private static func capture(_ index: Int, match: NSTextCheckingResult, text: String) -> String {
        guard let range = Range(match.range(at: index), in: text) else { return "" }
        return String(text[range])
    }

    // 相对路径仅相对于实际构建工作目录解析，不搜索同名文件或猜测源码位置。
    private static func sourceURL(_ path: String, projectDirectory: URL) -> URL? {
        guard !path.isEmpty, !path.hasPrefix("<") else { return nil }
        if path.hasPrefix("file://") {
            return URL(string: path).flatMap { $0.isFileURL ? $0.standardizedFileURL : nil }
        }
        return URL(fileURLWithPath: path, relativeTo: projectDirectory).standardizedFileURL
    }
}

// MARK: - Persistence values

struct PersistedProjectTab: Codable, Sendable {
    let path: String
    let kind: ProjectContainerKind
    let selectedScheme: String?
    let selectedConfiguration: String?
    let selectedDestinationID: String?
    // 可选字段允许旧工作区直接解码，标题只影响展示。
    var customTitle: String? = nil
    var androidConfiguration: AndroidRunConfiguration? = nil
    var androidProfileConfigurations: [String: AndroidRunConfiguration]? = nil
    var selectedAndroidProfileID: String? = nil
    // 日志包名独立于构建配置，旧存储缺失时沿用已配置的应用包名。
    var androidLogPackageName: String? = nil
    var autoAttachDebugger: Bool? = nil
}

struct PersistedWorkspace: Codable, Sendable {
    let tabs: [PersistedProjectTab]
    let selectedProjectPath: String?
}
