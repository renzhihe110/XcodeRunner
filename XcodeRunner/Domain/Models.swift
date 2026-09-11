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

enum ProjectContainerKind: String, Codable, Sendable {
    case project
    case workspace
}

struct ProjectContainer: Codable, Hashable, Sendable {
    let id: ProjectID
    let url: URL
    let kind: ProjectContainerKind
    var displayName: String { url.deletingPathExtension().lastPathComponent }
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
    let supportsLaunch: Bool
    let supportsProcessControl: Bool
    let developerModeEnabled: Bool
    var displayName: String { "\(name) · Physical iOS" }
}

enum RunDestination: Hashable, Sendable, Identifiable {
    case simulator(SimulatorDestination)
    case physical(PhysicalDeviceDestination)

    var id: String {
        switch self {
        case let .simulator(destination): destination.id
        case let .physical(destination): destination.id
        }
    }

    var name: String {
        switch self {
        case let .simulator(destination): destination.name
        case let .physical(destination): destination.name
        }
    }

    var displayName: String {
        switch self {
        case let .simulator(destination): destination.displayName
        case let .physical(destination): destination.displayName
        }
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
}

struct PersistedWorkspace: Codable, Sendable {
    let tabs: [PersistedProjectTab]
    let selectedProjectPath: String?
}
