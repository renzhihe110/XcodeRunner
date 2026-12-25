import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Per-tab observable state

@MainActor
final class ProjectTabModel: ObservableObject, Identifiable {
    let id: ProjectID
    let container: ProjectContainer
    @Published var loadState: ProjectLoadState = .loading
    @Published var metadata: ProjectMetadata?
    // Android 配置独立保存，运行时复制到作业，避免编辑影响当前命令。
    @Published var androidConfiguration = AndroidRunConfiguration()
    // 日志选择与构建包名分开保存，连接日志不依赖 Gradle 配置。
    @Published var androidLogPackageName = ""
    @Published var androidStudioConfigurations: [AndroidStudioRunConfiguration] = []
    @Published var selectedAndroidProfileID = ""
    @Published var androidStudioConfigurationError: String?
    var androidProfileConfigurations: [String: AndroidRunConfiguration] = [:]
    var selectedAndroidStudioConfiguration: AndroidStudioRunConfiguration? {
        androidStudioConfigurations.first { $0.id == selectedAndroidProfileID }
    }
    var canUseAndroidProfile: Bool {
        selectedAndroidProfileID.isEmpty || (selectedAndroidStudioConfiguration != nil && selectedAndroidStudioConfiguration?.unsupportedReason == nil)
    }
    @Published var selectedScheme = ""
    @Published var selectedConfiguration = ""
    // Android 记住设备；iOS 沿用每次启动优先选择已连接真机。
    @Published var selectedDestinationID = ""
    @Published var runPhase: RunPhase = .none { didSet { if runPhase != .building { buildProgress = nil } } }
    @Published var runOutcome: RunOutcome?
    @Published var appProcessState: AppProcessState = .unknown
    @Published var consoleSourceState: LogSourceState = .disabled
    @Published var unifiedSourceState: LogSourceState = .disabled
    @Published var selectedDeviceLogSessionID: UUID?
    @Published var statusMessage = "正在读取工程…"
    // 弹窗关闭后仍保留本轮错误，供会话详情追查。
    @Published var lastRunError: String?
    // 磁盘保存异常独立展示，不覆盖设备运行结果。
    @Published var logArchiveError: String?
    @Published var errorMessage: String? {
        didSet {
            if let errorMessage {
                lastRunError = errorMessage
            }
        }
    }
    // 刷新期间互斥运行和配置变更，避免旧清理结果覆盖新会话。
    @Published var isRefreshingSession = false
    // 清理和 Gradle 维护与设备作业分开持有，可取消并在退出前等待日志排空。
    @Published var maintenanceOperation: ProjectMaintenanceOperation?
    @Published var cleanMode: BuildCleanMode = .standard
    @Published var autoAttachDebugger = false
    var maintenanceTask: Task<Void, Never>?
    var maintenanceRunID: UUID?
    @Published var buildLines: [String] = []
    // 诊断仅解析新增输出，和当前 Build 缓冲共享绝对行号及淘汰生命周期。
    @Published private(set) var buildDiagnostics: [BuildDiagnostic] = []
    @Published private(set) var selectedBuildDiagnosticID: Int?
    @Published private(set) var buildNavigationRevision = 0
    // Build 跟随开关按项目独立保存于内存，不影响 Runtime 或日志采集。
    @Published var followBuildLogs = true
    // 仅当前构建的真实快照，阶段切换或新 Run 立即清除，Quick Restart 不复用旧进度。
    @Published var buildProgress: BuildProgressSnapshot?
    // 批量提交更新现有筛选缓存；清空、替换等其他写入统一失效，覆盖预览和新会话。
    @Published var runtimeLogs: [RuntimeLogEntry] = [] { didSet { if !isApplyingRuntimeBatch { cachedRuntimeLogs = nil; rebuildFindMatches() } } }
    @Published var droppedBuildLineCount = 0
    @Published var droppedRuntimeLogCount = 0
    @Published var buildSummary: BuildSummary?
    // 查找仅标记过滤结果，独立于过滤文本与用户选区；按日志 ID 保存当前命中。
    @Published var customTitle: String?
    // 分支仅作为实时展示状态，不写入项目标题或持久化配置。
    @Published var gitBranchLabel: String?
    @Published var findText = "" { didSet { if findText != oldValue { rebuildFindMatches() } } }
    @Published var showsFindBar = false { didSet { if showsFindBar != oldValue { rebuildFindMatches() } } }
    @Published private(set) var findMatchIDs: [UInt64] = []
    @Published private(set) var currentFindID: UInt64?
    @Published private(set) var findNavigationRevision = 0
    var displayTitle: String { customTitle ?? container.displayName }
    var findPosition: Int { currentFindID.flatMap { findMatchIDs.firstIndex(of: $0) }.map { $0 + 1 } ?? 0 }
    @Published var searchText = "" { didSet { if searchText != oldValue { runtimeFilterDidChange() } } }
    @Published var selectedLevel: RuntimeLogLevel? { didSet { if selectedLevel != oldValue { runtimeFilterDidChange() } } }
    @Published var selectedSource: RuntimeLogSource? { didSet { if selectedSource != oldValue { runtimeFilterDidChange() } } }
    // 展示控制仅作用于阅读器，不暂停日志采集；筛选条件按项目隔离。
    @Published var selectedSubsystem: String? { didSet { if selectedSubsystem != oldValue { runtimeFilterDidChange() } } }
    @Published var selectedProcess: String? { didSet { if selectedProcess != oldValue { runtimeFilterDidChange() } } }
    @Published var selectedThread: String? { didSet { if selectedThread != oldValue { runtimeFilterDidChange() } } }
    @Published var includeText = "" { didSet { if includeText != oldValue { runtimeFilterDidChange() } } }
    @Published var excludeText = "" { didSet { if excludeText != oldValue { runtimeFilterDidChange() } } }
    // 自动跟随是唯一的滚动状态；选区和查找关闭跟随，恢复跟随时清除选区。
    @Published var followLogs = true { didSet { if followLogs { resetRuntimeSelection() } } }
    @Published var showBuildSummary = true
    @Published var runStartedAt: Date?
    @Published var runEndedAt: Date?
    // 行选择不展开详情；换行仅影响当前项目的显示，不改变正文与采集。
    @Published var selectedLogIDs: Set<UInt64> = [] { didSet { if selectedLogIDs != oldValue, !selectedLogIDs.isEmpty { followLogs = false } } }
    // Runtime 日志默认自动换行，仍可通过 Wrap 按钮手动切换。
    @Published var wrapLogs = true
    // 日志入口（含 Run 自动切换）退出抓包页，采集生命周期仍由工作区持有。
    @Published var showNetworkPane = false
    @Published var showBuildPane = false {
        didSet {
            showNetworkPane = false
        }
    }

    var generation = 0
    var activeJob: ActiveJob?
    var activeExecutionIDs: Set<ExecutionID> = []
    var orchestrationTask: Task<Void, Never>?
    var processMonitorTask: Task<Void, Never>?
    // MainActor 上传递当前真机启动错误，让进程等待及时结束。
    var physicalLaunchError: Error?
    var physicalLogRoute: PhysicalRunLogRoute?
    var physicalConsoleTask: Task<Void, Never>?
    let deviceLogSource: DeviceLogSource?
    var usesTailoLogSource: Bool {
        if case .tailo? = physicalLogRoute?.source {
            return true
        }
        return deviceLogSource == .tailo
    }
    var lastSuccessfulInstall: LastSuccessfulInstall?
    // 从点击到旧任务停止结束保持互斥，避免连续 Restart 创建多个作业。
    @Published var isRestarting = false
    // 当前 Tab 首次接受 Run 后保留重新运行文案，停止或失败不恢复为首次运行。
    @Published var hasRequestedRun = false
    // 截屏独立于构建任务，防止连续点击产生重复请求。
    @Published var isTakingScreenshot = false
    // 文件传输独立于运行作业，状态与错误不覆盖 App 的运行结果。
    @Published var isExportingLogFile = false
    @Published var logFileExportError: String?
    var logFileExportTask: Task<Void, Never>?
    var temporaryDirectory: URL?
    var leaseKey: DestinationLeaseKey?
    var leaseOwner: DestinationLeaseOwner?
    var nextLogSequence: UInt64 = 1
    var buildPayloadBytes = 0
    var runtimePayloadBytes = 0
    // 待发布数据不触发 SwiftUI；缓存和定时任务都按项目隔离，日志 ID 在入队时分配。
    fileprivate var pendingRuntimeLogs: [RuntimeLogEntry] = []
    fileprivate var pendingRuntimePayloadBytes = 0
    fileprivate var runtimeLogFlushTask: Task<Void, Never>?
    private var cachedRuntimeLogs: [RuntimeLogEntry]?
    private var isApplyingRuntimeBatch = false

    init(container: ProjectContainer, persisted: PersistedProjectTab? = nil, deviceLogSource: DeviceLogSource? = nil) {
        id = container.id
        self.container = container
        self.deviceLogSource = deviceLogSource
        androidConfiguration = persisted?.androidConfiguration ?? AndroidRunConfiguration()
        androidLogPackageName = persisted?.androidLogPackageName ?? androidConfiguration.packageName
        if container.kind == .android {
            selectedDestinationID = persisted?.selectedDestinationID ?? ""
        }
        androidProfileConfigurations = persisted?.androidProfileConfigurations ?? [:]
        selectedAndroidProfileID = persisted?.selectedAndroidProfileID ?? ""
        customTitle = persisted?.customTitle
        selectedScheme = persisted?.selectedScheme ?? ""
        selectedConfiguration = persisted?.selectedConfiguration ?? ""
        autoAttachDebugger = container.kind != .android && persisted?.autoAttachDebugger == true
    }

    // 点击诊断暂停跟随；重复点击同一条也会重新定位原始输出。
    func selectBuildDiagnostic(_ diagnostic: BuildDiagnostic) {
        guard buildDiagnostics.contains(where: { $0.id == diagnostic.id }) else { return }
        followBuildLogs = false
        selectedBuildDiagnosticID = diagnostic.id
        buildNavigationRevision += 1
    }

    func appendBuildDiagnostics(_ lines: [String], firstLine: Int) {
        let directory = container.url.deletingLastPathComponent()
        let diagnostics = lines.enumerated().compactMap { BuildDiagnostic.parse($0.element, id: firstLine + $0.offset, projectDirectory: directory) }
        if !diagnostics.isEmpty {
            buildDiagnostics.append(contentsOf: diagnostics)
        }
    }

    func pruneBuildDiagnostics() {
        if let first = buildDiagnostics.first, first.id < droppedBuildLineCount {
            buildDiagnostics.removeAll { $0.id < droppedBuildLineCount }
        }
        if let selectedBuildDiagnosticID, selectedBuildDiagnosticID < droppedBuildLineCount {
            self.selectedBuildDiagnosticID = nil
        }
    }

    func resetBuildDiagnostics() {
        buildDiagnostics.removeAll(keepingCapacity: true)
        selectedBuildDiagnosticID = nil
    }

    var isBusy: Bool {
        if maintenanceOperation != nil {
            return true
        }
        switch runPhase {
        case .preflighting, .building, .resolvingArtifact, .installing, .preparingLogs, .launching, .running, .stopping:
            return true
        case .none, .finished:
            return false
        }
    }

    // 筛选变化时对账；淘汰直接移除对应 ID，不为每条追加重扫缓冲。
    func reconcileRuntimeSelection() { guard !selectedLogIDs.isEmpty else { return }; let retained = selectedLogIDs.intersection(filteredRuntimeLogs.map(\.id)); if retained != selectedLogIDs { selectedLogIDs = retained } }
    func resetRuntimeSelection() { selectedLogIDs = [] }

    // 列表、计数和复制共用同一结果；计时、设备刷新等无关状态变化不再重扫日志。
    var filteredRuntimeLogs: [RuntimeLogEntry] { if let cachedRuntimeLogs { return cachedRuntimeLogs }; let result = matchingRuntimeLogs(runtimeLogs); cachedRuntimeLogs = result; return result }
    private func runtimeFilterDidChange() { cachedRuntimeLogs = nil; reconcileRuntimeSelection(); rebuildFindMatches() }

    // 新查询或过滤变化重建索引；批量追加走增量分支，后台状态刷新不触发正文重扫。
    private func rebuildFindMatches() { findMatchIDs = showsFindBar && !findText.isEmpty ? filteredRuntimeLogs.filter { $0.message.localizedCaseInsensitiveContains(findText) }.map(\.id) : []; reconcileFindTarget() }
    private func reconcileFindTarget() { if let currentFindID, findMatchIDs.contains(currentFindID) { return }; currentFindID = findMatchIDs.first; if currentFindID != nil { followLogs = false; findNavigationRevision += 1 } }
    func moveFindMatch(backwards: Bool = false) { guard !findMatchIDs.isEmpty else { return }; let index = currentFindID.flatMap { findMatchIDs.firstIndex(of: $0) } ?? (backwards ? 0 : -1); currentFindID = findMatchIDs[(index + (backwards ? -1 : 1) + findMatchIDs.count) % findMatchIDs.count]; followLogs = false; findNavigationRevision += 1 }
    func closeFind() { showsFindBar = false }

    // 每批只读取一次筛选条件；先比较元数据，再执行较昂贵的本地化文本搜索。
    private func matchingRuntimeLogs(_ entries: [RuntimeLogEntry]) -> [RuntimeLogEntry] {
        let search = searchText, include = includeText, exclude = excludeText; let query = RuntimeLogQuery(search); let level = selectedLevel, source = selectedSource; let subsystem = selectedSubsystem, process = selectedProcess, thread = selectedThread
        guard !search.isEmpty || !include.isEmpty || !exclude.isEmpty || level != nil || source != nil || subsystem != nil || process != nil || thread != nil else { return entries }
        return entries.filter { entry in
            guard (level == nil || level == entry.level) && (source == nil || source == entry.source) && (subsystem == nil || subsystem == entry.subsystem) && (process == nil || process == entry.process) && (thread == nil || thread == entry.thread) else { return false }
            guard query.matches(entry) else { return false }
            return (include.isEmpty || entry.message.localizedCaseInsensitiveContains(include)) && (exclude.isEmpty || !entry.message.localizedCaseInsensitiveContains(exclude))
        }
    }

    // 批量发布日志，并按实际淘汰 ID 同步更新缓存、查找和选区。
    fileprivate func applyRuntimeLogBatch(_ entries: [RuntimeLogEntry], removing removedIDs: Set<UInt64>) {
        var updated = runtimeLogs
        updated.append(contentsOf: entries)
        let matches = matchingRuntimeLogs(entries)
        if !removedIDs.isEmpty {
            updated.removeAll { removedIDs.contains($0.id) }
        }
        if let cachedCount = cachedRuntimeLogs?.count {
            if cachedCount == runtimeLogs.count && matches.count == entries.count {
                cachedRuntimeLogs = updated
            } else {
                cachedRuntimeLogs?.append(contentsOf: matches)
                if !removedIDs.isEmpty {
                    cachedRuntimeLogs?.removeAll { removedIDs.contains($0.id) }
                }
            }
        }
        isApplyingRuntimeBatch = true
        runtimeLogs = updated
        isApplyingRuntimeBatch = false
        if showsFindBar && !findText.isEmpty {
            findMatchIDs.append(contentsOf: matches.filter { $0.message.localizedCaseInsensitiveContains(findText) }.map(\.id))
            findMatchIDs.removeAll { removedIDs.contains($0) }
            reconcileFindTarget()
        }
        if !removedIDs.isEmpty && !selectedLogIDs.isEmpty {
            let retained = selectedLogIDs.subtracting(removedIDs)
            if retained != selectedLogIDs {
                selectedLogIDs = retained
            }
        }
    }

    // 清空/新 Run 取消旧定时器并释放待发布数据，防止旧日志稍后重新出现。
    fileprivate func discardPendingRuntimeLogs() { runtimeLogFlushTask?.cancel(); runtimeLogFlushTask = nil; pendingRuntimeLogs.removeAll(keepingCapacity: true); pendingRuntimePayloadBytes = 0 }
}

// MARK: - Workspace orchestration errors

enum WorkspaceRunnerError: LocalizedError {
    case invalidSelection
    case staleJob
    case buildFailed(exitCode: Int32, details: String)
    case quickRestartUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidSelection:
            return "请选择有效的 Scheme、Configuration 和运行目的地。"
        case .staleJob:
            return "任务已被新的运行代替。"
        case let .buildFailed(exitCode, details):
            return details.isEmpty ? "Build 失败（exit \(exitCode)）。" : "Build 失败：\(details)"
        case .quickRestartUnavailable:
            return "当前选择没有可复用的最近成功安装，请先执行 Run。"
        }
    }
}

// MARK: - Window-level workspace model

private struct AndroidLogTarget: Equatable {
    let destination: AndroidDestination
    let packageName: String
}

@MainActor
final class WorkspaceModel: ObservableObject {
    // 全局保存上次成功打开仓库的应用路径，自选应用也可在重启后恢复。
    @Published private(set) var repositoryApplicationPath = UserDefaults.standard.string(forKey: "repository-application-path-v1") ?? ""
    var repositoryApplicationName: String {
        guard !repositoryApplicationPath.isEmpty else {
            return "Finder"
        }
        let name = URL(fileURLWithPath: repositoryApplicationPath).deletingPathExtension().lastPathComponent
        return name == "Visual Studio Code" ? "VS Code" : name
    }

    @Published var tabs: [ProjectTabModel] = []
    @Published var selectedTabID: ProjectID? {
        willSet {
            if newValue != selectedTabID, let selectedTab {
                rememberFilter(selectedTab.searchText)
            }
        }
        didSet {
            if selectedTabID != oldValue {
                updateTailoMonitoring()
                updateAndroidLogMonitoring()
            }
        }
    }
    @Published private var deviceLogSessions: [DeviceLogSession] = []
    private var tailoStreams: [TailoLogSessionID: TailoLogSession] = [:]
    private var tailoDevice: PhysicalDeviceDestination?
    private var tailoMonitorID = UUID()
    private var tailoMonitorTask: Task<Void, Never>?
    private var deviceLogShutdownCount = 0
    private var androidLogTarget: AndroidLogTarget?
    private var pausedAndroidLogTarget: AndroidLogTarget?
    private var androidLogMonitorID = UUID()
    private var androidLogMonitorTask: Task<Void, Never>?
    @Published private var androidLogStatus: String?
    // 主过滤框历史全局共享；独立键不会改变原有工作区解码格式。
    @Published private(set) var filterHistory = Array((UserDefaults.standard.stringArray(forKey: "runtime-filter-history-v1") ?? []).prefix(5))
    @Published var destinations: [RunDestination] = []
    @Published var toolchainReport: ToolchainReport?
    @Published private(set) var physicalDeviceNotices: [String] = []
    @Published var environmentMessage = "正在检查 Xcode…"
    // 刷新状态用于菜单反馈和请求互斥，不进入项目运行状态机。
    @Published private(set) var isRefreshingDestinations = false
    @Published private(set) var destinationsRefreshedAt: Date?

    // 保持预览窗口存活，后续截图替换上一张预览。
    private var screenshotPreview: ScreenshotPreviewController?
    // 一个工作区只允许一段网络录制，关闭面板后仍由退出流程管理。
    let networkCapture = NetworkCaptureModel()
    // 历史窗口独立于实时 Tab，关闭或查看历史均不改变采集状态。
    let logArchive = RunLogArchive()
    @Published var logHistoryError: String?
    private let supervisor = CommandSupervisor()
    private let logFileExporter = RuntimeLogFileExporter()
    private lazy var toolchainGate = ToolchainGate(supervisor: supervisor)
    private lazy var inspector = ProjectInspector(supervisor: supervisor)
    private lazy var android = AndroidAdapter(supervisor: supervisor)
    private lazy var simulator = SimulatorAdapter(supervisor: supervisor)
    private lazy var physicalDevice = PhysicalDeviceAdapter(supervisor: supervisor)
    private let registry = DeviceExecutionRegistry()
    private let temporaryDirectories = TemporaryDirectoryManager()
    private lazy var crashReports = IOSCrashReportCollector(physicalDevice: physicalDevice, temporaryDirectories: temporaryDirectories)
    private var crashReportTasks: [JobID: Task<Void, Never>] = [:]

    init() {
        // 独立视觉预览不读取工程、不连设备，也不覆盖用户工作区。
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--design-preview") { loadDesignPreview(); return }
        #endif
        restoreWorkspace()
        Task {
            do {
                _ = try await logArchive.history()
            } catch {
                logHistoryError = "历史日志读取或自动清理失败：\(error.localizedDescription)"
            }
        }
    }

    var selectedTab: ProjectTabModel? {
        guard let selectedTabID else { return nil }
        return tabs.first { $0.id == selectedTabID }
    }

    func runtimeLogSessions(for project: ProjectTabModel) -> [DeviceLogSession] {
        deviceLogSessions.filter { session in
            guard session.device.id == project.selectedDestinationID else {
                return false
            }
            if case let .android(packageName)? = session.logTab.deviceLogSource {
                return project.androidLogPackageName == packageName
            }
            return true
        }
    }

    func runtimeLogTab(for project: ProjectTabModel) -> ProjectTabModel {
        runtimeLogSessions(for: project).first { $0.id == project.selectedDeviceLogSessionID }?.logTab ?? project
    }

    func automaticAndroidLogStatus(for project: ProjectTabModel) -> String? {
        guard let androidLogTarget, selectedAndroidLogTarget(for: project) == androidLogTarget else {
            return nil
        }
        return androidLogStatus
    }

    private func runtimeLogTab(withID id: ProjectID) -> ProjectTabModel? {
        tab(for: id) ?? deviceLogSessions.first(where: { $0.logTab.id == id })?.logTab
    }

    var hasActiveJobs: Bool {
        isKillingGradle || networkCapture.isBusy || tabs.contains(where: \.isBusy)
    }

    // Kill 是整个工作区的操作，执行期间阻止任何工程新建 Gradle 作业。
    @Published private(set) var isKillingGradle = false
    private var gradleKillTask: Task<Void, Never>?

    // 点击时固定日志原有来源；后台传输成功后由 Finder 打开目录并选中文件。
    func exportLogFile(_ path: String, entry: RuntimeLogEntry, tabID: ProjectID) {
        guard let tab = runtimeLogTab(withID: tabID), !tab.isExportingLogFile else {
            return
        }
        guard let origin = entry.fileOrigin else {
            tab.logFileExportError = "这条日志没有来源设备或应用信息，请重新连接日志后导出新采集日志中的文件。"
            return
        }
        tab.isExportingLogFile = true
        tab.logFileExportError = nil
        tab.logFileExportTask = Task {
            defer {
                tab.isExportingLogFile = false
                tab.logFileExportTask = nil
            }
            do {
                let saved = try await logFileExporter.export(path: path, origin: origin)
                try Task.checkCancellation()
                NSWorkspace.shared.activateFileViewerSelecting([saved])
            } catch is CancellationError {
                return
            } catch {
                tab.logFileExportError = error.localizedDescription
            }
        }
    }

    func chooseAndOpenProject() {
        let panel = NSOpenPanel()
        panel.title = "打开 Xcode 或 Gradle 工程"
        panel.prompt = "打开"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        addProject(url: url)
    }

    // 固定点击时的设备，异步完成后即使切换 Tab 也不会截到其他设备。
    func captureScreenshot(_ tabID: ProjectID) {
        guard let tab = tab(for: tabID), !tab.isTakingScreenshot, let destination = destinations.first(where: { $0.id == tab.selectedDestinationID }) else {
            return
        }
        tab.isTakingScreenshot = true
        Task {
            defer { tab.isTakingScreenshot = false }
            do {
                let screenshot = try await captureScreenshotData(for: destination)
                screenshotPreview?.close()
                // 刷新闭包固定原目的地，并与所属 Tab 的截屏入口共用互斥状态。
                let preview = ScreenshotPreviewController(data: screenshot.data, deviceName: destination.name, filename: screenshot.filename) { [weak self] in
                    guard let self else {
                        throw CancellationError()
                    }
                    guard !tab.isTakingScreenshot else {
                        throw NSError(domain: "XcodeRunner", code: -1, userInfo: [NSLocalizedDescriptionKey: "当前正在截屏，请稍后重试。"])
                    }
                    tab.isTakingScreenshot = true
                    defer { tab.isTakingScreenshot = false }
                    return try await self.captureScreenshotData(for: destination)
                }
                screenshotPreview = preview
                preview.showWindow(nil)
                preview.window?.makeKeyAndOrderFront(nil)
            } catch {
                let alert = NSAlert()
                alert.messageText = "截屏失败"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    // 首次截屏和预览刷新共用真机、模拟器命令，成功或失败都会清理临时 PNG。
    private func captureScreenshotData(for destination: RunDestination) async throws -> (data: Data, filename: String) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("XcodeRunner-Screenshots", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = directory.appendingPathComponent("Screenshot-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let arguments: [String]
        switch destination {
        case .simulator:
            arguments = ["simctl", "io", destination.id, "screenshot", "--type=png", url.path]
        case .android:
            throw AndroidRunnerError(message: "Android 截屏暂未接入。")
        case .physical:
            arguments = ["devicectl", "device", "capture", "screenshot", "--device", destination.id, "--destination", url.path, "--timeout", "30"]
        }
        let spec = CommandSpec(id: ExecutionID(), label: "Device screenshot", executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments, environment: CommandEnvironment.make(), currentDirectoryURL: directory)
        let result = try await supervisor.run(spec)
        guard result.exitCode == 0, NSImage(contentsOf: url) != nil else {
            throw NSError(domain: "XcodeRunner", code: Int(result.exitCode), userInfo: [NSLocalizedDescriptionKey: "无法截取 \(destination.name) 的屏幕。请确认设备已启动、解锁并连接。\n" + String((result.stderrText + result.stdoutText).suffix(2_000))])
        }
        return (data: try Data(contentsOf: url), filename: url.lastPathComponent)
    }

    // 每个 Tab 独立刷新，SwiftUI 在关闭 Tab 时取消任务；Git 自行处理子目录和 worktree。
    func monitorGitBranch(_ tabID: ProjectID) async {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--design-preview") {
            return
        }
        #endif
        guard let tab = tab(for: tabID) else {
            return
        }
        let directory = tab.container.kind == .android ? tab.container.url : tab.container.url.deletingLastPathComponent()
        while !Task.isCancelled {
            var label: String?
            do {
                let spec = CommandSpec(id: ExecutionID(), label: "Read Git branch", executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", directory.path, "symbolic-ref", "--quiet", "--short", "HEAD"], environment: CommandEnvironment.make(), currentDirectoryURL: directory)
                let result = try await supervisor.run(spec)
                if result.exitCode == 0 {
                    label = result.stdoutText.trimmingCharacters(in: .newlines)
                } else if result.exitCode == 1 {
                    // 游离 HEAD 展示短提交号；非仓库及读取失败均隐藏，不影响运行状态。
                    try Task.checkCancellation()
                    let commitSpec = CommandSpec(id: ExecutionID(), label: "Read detached Git HEAD", executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", directory.path, "rev-parse", "--short", "HEAD"], environment: CommandEnvironment.make(), currentDirectoryURL: directory)
                    let commit = try await supervisor.run(commitSpec)
                    if commit.exitCode == 0 {
                        label = "游离 · " + commit.stdoutText.trimmingCharacters(in: .newlines)
                    }
                }
            } catch {
                label = nil
            }
            guard !Task.isCancelled else {
                return
            }
            if tab.gitBranchLabel != label {
                tab.gitBranchLabel = label
            }
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
        }
    }

    // 固定当前工程，使用 Git 定位所属仓库；worktree 的 .git 文件也由 Git 正确处理。
    func openRepository(_ tabID: ProjectID, bundleIdentifier: String? = nil, chooseApplication: Bool = false) {
        guard let tab = tab(for: tabID) else {
            return
        }
        let directory = tab.container.kind == .android ? tab.container.url : tab.container.url.deletingLastPathComponent()
        let savedApplicationPath = repositoryApplicationPath
        Task {
            do {
                let spec = CommandSpec(id: ExecutionID(), label: "Locate repository", executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", directory.path, "rev-parse", "--show-toplevel"], environment: CommandEnvironment.make(), currentDirectoryURL: directory)
                let result = try await supervisor.run(spec)
                // Git 输出仅移除行尾换行，保留目录名自身的空格。
                let path = result.stdoutText.replacingOccurrences(of: "\n$", with: "", options: .regularExpression)
                guard result.exitCode == 0, path.hasPrefix("/") else {
                    throw NSError(domain: "XcodeRunner", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法识别工程所属的 Git 仓库，请确认工程位于有效仓库内。\n" + String(result.stderrText.suffix(2_000))])
                }
                let repositoryURL = URL(fileURLWithPath: path, isDirectory: true)
                let applicationURL: URL
                if chooseApplication {
                    // 允许选择未列出的编辑器，始终传入仓库目录而非工程容器。
                    let panel = NSOpenPanel()
                    panel.title = "选择打开仓库目录的应用"
                    panel.prompt = "打开仓库"
                    panel.allowedContentTypes = [.applicationBundle]
                    panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
                    panel.canChooseDirectories = false
                    panel.allowsMultipleSelection = false
                    guard panel.runModal() == .OK, let selectedURL = panel.url else {
                        return
                    }
                    applicationURL = selectedURL
                } else if bundleIdentifier == nil && !savedApplicationPath.isEmpty {
                    applicationURL = URL(fileURLWithPath: savedApplicationPath, isDirectory: true)
                } else {
                    guard let installedURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier ?? "com.apple.finder") else {
                        throw NSError(domain: "XcodeRunner", code: 1, userInfo: [NSLocalizedDescriptionKey: "未找到所选应用，请先安装或使用“其他应用…”选择应用。"])
                    }
                    applicationURL = installedURL
                }
                try await NSWorkspace.shared.open([repositoryURL], withApplicationAt: applicationURL, configuration: NSWorkspace.OpenConfiguration())
                // 仅打开成功后更新偏好；取消选择或启动失败均保留原来的应用。
                repositoryApplicationPath = applicationURL.path
                UserDefaults.standard.set(applicationURL.path, forKey: "repository-application-path-v1")
            } catch {
                let alert = NSAlert()
                alert.messageText = "打开仓库目录失败"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    func openProjectInXcode(_ tabID: ProjectID) { guard let tab = tab(for: tabID) else { return }; Task { do { guard let applicationURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode") else { throw NSError(domain: "XcodeRunner", code: 1, userInfo: [NSLocalizedDescriptionKey: "未找到 Xcode，请先安装 Xcode。"]) }; try await NSWorkspace.shared.open([tab.container.url], withApplicationAt: applicationURL, configuration: NSWorkspace.OpenConfiguration()) } catch { let alert = NSAlert(); alert.messageText = "无法使用 Xcode 打开工程"; alert.informativeText = error.localizedDescription; alert.alertStyle = .warning; alert.runModal() } } }

    func addProject(url: URL) {
        guard let container = Self.makeContainer(url: url) else {
            environmentMessage = "请选择 .xcodeproj、.xcworkspace 或包含 gradlew 和 settings.gradle(.kts) 的 Android 工程目录。"
            return
        }
        if tabs.contains(where: { $0.id == container.id }) {
            selectedTabID = container.id
            return
        }
        let tab = ProjectTabModel(container: container)
        tabs.append(tab)
        selectedTabID = tab.id
        persistWorkspace()
        Task { await loadMetadata(for: tab.id) }
    }

    func closeTab(_ id: ProjectID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        guard !tab.isBusy, !tab.isRefreshingSession, !(isKillingGradle && tab.container.kind == .android) else {
            tab.errorMessage = "请先停止当前任务，再关闭项目。"
            return
        }
        rememberFilter(tab.searchText)
        tab.discardPendingRuntimeLogs()
        tabs.removeAll { $0.id == id }
        if selectedTabID == id { selectedTabID = tabs.last?.id }
        persistWorkspace()
    }

    func selectTab(_ id: ProjectID) {
        // 双击或重复点击当前项目不重复发布状态、刷新界面和保存工作区。
        guard selectedTabID != id, tabs.contains(where: { $0.id == id }) else {
            return
        }
        selectedTabID = id
        persistWorkspace()
    }

    // 历史只在提交或结束编辑时落盘；隔离预览不污染用户偏好。
    func rememberFilter(_ text: String) { let value = text.trimmingCharacters(in: .whitespacesAndNewlines); guard !value.isEmpty else { return }; var values = filterHistory.filter { $0 != value }; values.insert(value, at: 0); filterHistory = Array(values.prefix(5)); guard !ProcessInfo.processInfo.arguments.contains("--design-preview") else { return }; UserDefaults.standard.set(filterHistory, forKey: "runtime-filter-history-v1") }
    func renameTab(_ id: ProjectID, title: String) { guard let tab = tab(for: id) else { return }; let value = title.trimmingCharacters(in: .whitespacesAndNewlines); tab.customTitle = value.isEmpty ? nil : value; persistWorkspace() }
    func selectNextTab() { guard tabs.count > 1 else { return }; let index = tabs.firstIndex { $0.id == selectedTabID } ?? -1; selectTab(tabs[(index + 1) % tabs.count].id) }
    // 顺序处理拖入项，复用校验与去重；无效项单独报告，不中断有效工程加载。
    func openDroppedProjects(_ urls: [URL]) { var invalid: [String] = []; for url in urls { guard url.isFileURL, Self.makeContainer(url: url) != nil else { invalid.append(url.lastPathComponent); continue }; addProject(url: url) }; if !invalid.isEmpty { let alert = NSAlert(); alert.messageText = "部分文件无法打开"; alert.informativeText = "只支持 Xcode 工程或包含 Gradle Wrapper 的 Android 工程目录：\n" + invalid.joined(separator: "\n"); alert.runModal() } }
    // 每次保存默认打开当前用户的下载目录；面板打开前截取正文快照，保存失败不更改日志。
    func saveRuntimeLogs(_ tabID: ProjectID, window: NSWindow) {
        guard let tab = runtimeLogTab(withID: tabID), !tab.showBuildPane, !tab.filteredRuntimeLogs.isEmpty, window.attachedSheet == nil else {
            return
        }
        let text = tab.filteredRuntimeLogs.map(\.message).joined(separator: "\n")
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let panel = NSSavePanel()
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.title = "保存过滤后的日志"
        panel.allowedContentTypes = [UTType(filenameExtension: "log") ?? .plainText]
        panel.nameFieldStringValue = "\(tab.deviceLogSource?.fileName ?? tab.container.displayName)-\(formatter.string(from: Date())).log"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else {
                return
            }
            Task {
                do {
                    try await Task.detached(priority: .utility) { try text.write(to: url, atomically: true, encoding: .utf8) }.value
                    // 文件写入成功后打开所在目录，并在 Finder 中选中本次保存的日志。
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } catch {
                    let alert = NSAlert()
                    alert.messageText = "保存日志失败"
                    alert.informativeText = error.localizedDescription
                    await alert.beginSheetModal(for: window)
                }
            }
        }
    }

    // 保存面板打开时固定快照，保留当前缓冲原文和 stderr 标识，写入失败显示独立提示。
    func saveBuildLogs(_ tabID: ProjectID, window: NSWindow) {
        guard let tab = tab(for: tabID), !tab.buildLines.isEmpty, window.attachedSheet == nil else { return }
        let text = tab.buildLines.joined(separator: "\n")
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let panel = NSSavePanel()
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.title = "保存构建日志"
        panel.message = tab.droppedBuildLineCount > 0 ? "保存当前保留的 \(tab.buildLines.count) 行；较早的 \(tab.droppedBuildLineCount) 行已淘汰。" : "保存当前保留的全部构建日志。"
        panel.allowedContentTypes = [UTType(filenameExtension: "log") ?? .plainText]
        panel.nameFieldStringValue = "\(tab.container.displayName)-Build-\(formatter.string(from: Date())).log"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    try await Task.detached(priority: .utility) { try text.write(to: url, atomically: true, encoding: .utf8) }.value
                    // 文件写入成功后打开所在目录，并在 Finder 中选中本次保存的日志。
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } catch {
                    let alert = NSAlert()
                    alert.messageText = "保存构建日志失败"
                    alert.informativeText = error.localizedDescription
                    await alert.beginSheetModal(for: window)
                }
            }
        }
    }

    // xed 使用参数数组打开已知源码行，既不执行日志中的命令，也不创建不存在的文件。
    func openBuildDiagnostic(_ diagnostic: BuildDiagnostic, tabID: ProjectID) {
        guard tab(for: tabID) != nil, let url = diagnostic.fileURL, let line = diagnostic.line else { return }
        Task {
            do {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                    throw NSError(domain: "XcodeRunner", code: 1, userInfo: [NSLocalizedDescriptionKey: "源码文件不存在：\(url.path)"])
                }
                let spec = CommandSpec(id: ExecutionID(), label: "Open build diagnostic", executableURL: URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/xed"), arguments: ["--line", String(line), url.path], environment: CommandEnvironment.make(), currentDirectoryURL: url.deletingLastPathComponent())
                let result = try await supervisor.run(spec)
                guard result.exitCode == 0 else {
                    throw NSError(domain: "XcodeRunner", code: Int(result.exitCode), userInfo: [NSLocalizedDescriptionKey: "Xcode 无法打开源码。\n" + String(result.stderrText.suffix(2_000))])
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = "打开源码失败"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    // 平台隔离贯穿默认选择、菜单及 Run 门禁，避免工程运行到另一平台。
    func destinationsFor(_ tab: ProjectTabModel) -> [RunDestination] {
        destinations.filter { ($0.android != nil) == (tab.container.kind == .android) }
    }

    private func defaultDestination(for tab: ProjectTabModel) -> RunDestination? {
        let available = destinationsFor(tab)
        let physical = available.filter { $0.physical != nil }
        // 只有唯一真机时沿用默认选择。多台真机的监听目标由用户选定。
        return physical.count == 1 ? physical.first : available.first { $0.physical == nil }
    }

    func setAndroidConfiguration(_ configuration: AndroidRunConfiguration, for tabID: ProjectID) {
        guard let tab = tab(for: tabID), !tab.isBusy, !tab.isRefreshingSession else { return }
        tab.androidConfiguration = configuration
        if tab.androidLogPackageName.isEmpty {
            tab.androidLogPackageName = configuration.packageName
        }
        if let studio = tab.selectedAndroidStudioConfiguration {
            tab.androidConfiguration.activity = studio.activity
        }
        tab.androidProfileConfigurations[tab.selectedAndroidProfileID] = tab.androidConfiguration
        tab.statusMessage = configuration.packageName.isEmpty ? "请填写 Android 运行配置" : "就绪"
        tab.selectedScheme = configuration.task
        tab.metadata = ProjectMetadata(name: tab.container.displayName, schemes: [configuration.task], configurations: ["Android"], targets: [])
        tab.lastSuccessfulInstall = nil
        updateAndroidLogMonitoring()
        persistWorkspace()
    }

    // 只读取当前设备已安装包名；由界面任务取消旧请求，避免切换设备后串列表。
    func androidLogPackages(for tabID: ProjectID) async throws -> [String] {
        guard let tab = tab(for: tabID), let destination = destinationsFor(tab).first(where: { $0.id == tab.selectedDestinationID })?.android else {
            throw AndroidRunnerError(message: "请先连接并选择 Android 设备。")
        }
        return try await android.installedPackages(destination: destination).keys.sorted()
    }

    func setAndroidLogPackage(_ package: String, for tabID: ProjectID) {
        guard let tab = tab(for: tabID), !tab.isBusy, !tab.isRefreshingSession else {
            return
        }
        if tab.androidLogPackageName != package {
            tab.selectedDeviceLogSessionID = nil
            tab.androidLogPackageName = package
            updateAndroidLogMonitoring()
        }
        persistWorkspace()
    }

    // 独立入口只需要设备和包名，不检查 APK、Gradle、Activity 或 Studio 配置。
    func canConnectAndroidLogs(_ tabID: ProjectID) -> Bool {
        guard let tab = tab(for: tabID), tab.container.kind == .android, !tab.isBusy, !tab.isRefreshingSession, !tab.isRestarting, tab.loadState != .loading, !tab.androidLogPackageName.isEmpty else {
            return false
        }
        return destinationsFor(tab).contains { $0.id == tab.selectedDestinationID }
    }

    func connectAndroidLogs(_ tabID: ProjectID) {
        guard canConnectAndroidLogs(tabID), let tab = tab(for: tabID), let destination = destinationsFor(tab).first(where: { $0.id == tab.selectedDestinationID }) else {
            return
        }
        if tab.id == selectedTabID, tab.loadState == .ready,
           let target = selectedAndroidLogTarget(for: tab), target == pausedAndroidLogTarget {
            pausedAndroidLogTarget = nil
            updateAndroidLogMonitoring()
            return
        }
        beginJob(tab: tab, context: (tab.selectedScheme, "Android", destination), quickRestartApplication: nil, androidLogsOnly: true)
    }

    // 无论日志来自独立连接还是 Run，断开都只清理采集并释放租约，不停止应用。
    func disconnectAndroidLogs(_ tabID: ProjectID) {
        guard let tab = tab(for: tabID), tab.container.kind == .android, !tab.isRefreshingSession else {
            return
        }
        if let target = selectedAndroidLogTarget(for: tab) {
            pausedAndroidLogTarget = target
            updateAndroidLogMonitoring()
        }
        guard tab.runPhase == .running || tab.activeJob?.androidLogsOnly == true else {
            return
        }
        tab.isRestarting = false
        Task { [weak self] in
            await self?.stopActiveJob(tabID, finalOutcome: .succeeded, stopApplication: false)
        }
    }

    // 手动配置和每个 Studio 配置分别存储，切换不复用其他模块的包名或 APK。
    func selectAndroidProfile(_ id: String, for tabID: ProjectID) {
        guard let tab = tab(for: tabID), !tab.isBusy, !tab.isRefreshingSession, tab.loadState == .ready, id.isEmpty || tab.androidStudioConfigurations.contains(where: { $0.id == id }) else { return }
        tab.androidProfileConfigurations[tab.selectedAndroidProfileID] = tab.androidConfiguration
        tab.selectedAndroidProfileID = id
        let studio = tab.selectedAndroidStudioConfiguration
        tab.androidStudioConfigurationError = studio?.unsupportedReason
        let configuration = tab.androidProfileConfigurations[id] ?? studio?.initialConfiguration ?? AndroidRunConfiguration()
        setAndroidConfiguration(configuration, for: tabID)
    }

    func refreshAndroidStudioConfigurations(_ tabID: ProjectID) {
        guard let tab = tab(for: tabID), !tab.isBusy, !tab.isRefreshingSession, tab.loadState != .loading else { return }
        Task { await loadMetadata(for: tabID) }
    }

    private func syncAndroidStudioConfigurations(_ tab: ProjectTabModel) async {
        let projectURL = tab.container.url
        do {
            let configurations = try await Task.detached(priority: .utility) { try AndroidStudioConfigurations.read(project: projectURL) }.value
            guard self.tab(for: tab.id) === tab, !tab.isBusy else { return }
            tab.androidStudioConfigurations = configurations
            tab.androidStudioConfigurationError = nil
            // 旧版本仅有单份配置：匹配完整模块任务前缀后迁移，避免丢失已有 setup64 等参数。
            if tab.androidProfileConfigurations.isEmpty {
                tab.androidProfileConfigurations[""] = tab.androidConfiguration
                let matches = configurations.filter { profile in profile.gradleModulePath.map { tab.androidConfiguration.task.hasPrefix($0 + ":assemble") } ?? false }
                // 同模块可存在多个启动入口，只有唯一匹配才迁移，歧义时保留手动配置。
                if matches.count == 1, let match = matches.first {
                    tab.selectedAndroidProfileID = match.id
                    tab.androidProfileConfigurations[match.id] = tab.androidConfiguration
                }
            }
            if let studio = tab.selectedAndroidStudioConfiguration {
                tab.androidConfiguration.activity = studio.activity
                tab.androidProfileConfigurations[studio.id] = tab.androidConfiguration
                tab.androidStudioConfigurationError = studio.unsupportedReason
            } else if !tab.selectedAndroidProfileID.isEmpty {
                tab.androidStudioConfigurationError = "Studio 中已找不到所选配置，请重新选择。"
            }
        } catch {
            tab.androidStudioConfigurations = []
            tab.androidStudioConfigurationError = "读取 Studio 配置失败：\(error.localizedDescription)"
        }
    }

    func setScheme(_ scheme: String, for tabID: ProjectID) {
        guard let tab = tab(for: tabID), !tab.isBusy, !tab.isRefreshingSession, tab.loadState == .ready, tab.metadata?.schemes.contains(scheme) == true else { return }
        tab.selectedScheme = scheme
        tab.lastSuccessfulInstall = nil
        persistWorkspace()
    }

    // Scheme 刷新只读取元数据；忙碌和重复加载期间不改本轮运行上下文。
    func refreshSchemes(for tabID: ProjectID) { Task { guard let tab = self.tab(for: tabID), !tab.isBusy, !tab.isRefreshingSession, tab.loadState != .loading else { return }; tab.lastSuccessfulInstall = nil; await self.loadMetadata(for: tabID) } }

    func setConfiguration(_ configuration: String, for tabID: ProjectID) {
        guard let tab = tab(for: tabID), !tab.isBusy, !tab.isRefreshingSession else { return }
        tab.selectedConfiguration = configuration
        tab.lastSuccessfulInstall = nil
        persistWorkspace()
    }

    func setAutoAttachDebugger(_ enabled: Bool, for tabID: ProjectID) {
        guard let tab = tab(for: tabID), tab.container.kind != .android, tab.autoAttachDebugger != enabled else {
            return
        }
        tab.autoAttachDebugger = enabled
        persistWorkspace()
    }

    func setDestination(_ destinationID: String, for tabID: ProjectID) {
        guard let tab = tab(for: tabID), !tab.isBusy, !tab.isRefreshingSession else { return }
        if tab.selectedDestinationID != destinationID {
            tab.selectedDeviceLogSessionID = nil
        }
        tab.selectedDestinationID = destinationID
        tab.lastSuccessfulInstall = nil
        updateTailoMonitoring()
        updateAndroidLogMonitoring()
        persistWorkspace()
    }

    // 由前台 Scene 的 task 持有生命周期；退到后台或关窗时取消轮询。
    func monitorDestinations() async {
        #if DEBUG
        guard !ProcessInfo.processInfo.arguments.contains("--design-preview") else { return }
        #endif
        while !Task.isCancelled {
            await refreshEnvironment()
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    // 手动与自动刷新共用入口；取消的查询不得发布残缺快照。
    func refreshEnvironment() async {
        #if DEBUG
        guard !ProcessInfo.processInfo.arguments.contains("--design-preview") else { return }
        #endif
        guard !isRefreshingDestinations, !Task.isCancelled else { return }
        isRefreshingDestinations = true
        defer { isRefreshingDestinations = false }
        let report = await toolchainGate.validate()
        guard !Task.isCancelled else { return }
        toolchainReport = report
        environmentMessage = report.message

        var refreshedDestinations: [RunDestination] = []
        var notices: [String] = []
        var deviceNotices: [String] = []
        if report.isReady {
            do {
                refreshedDestinations.append(contentsOf: try await simulator.destinations().map(RunDestination.simulator))
            } catch {
                notices.append("模拟器不可用")
            }
            do {
                let (physicalDestinations, diagnostics) = try await physicalDevice.destinations()
                deviceNotices = diagnostics
                refreshedDestinations.append(contentsOf: physicalDestinations.map(RunDestination.physical))
                if physicalDestinations.count > 1 {
                    notices.append("检测到多台真机 · Runner 安装或启动需仅连接一台")
                }
            } catch {
                deviceNotices = [error.localizedDescription]
            }
        }
        do {
            refreshedDestinations.append(contentsOf: try await android.destinations().map(RunDestination.android))
        } catch {
            notices.append(error.localizedDescription)
        }
        guard !Task.isCancelled else { return }
        if destinations != refreshedDestinations { destinations = refreshedDestinations }
        physicalDeviceNotices = deviceNotices
        environmentMessage = ([report.message] + notices + deviceNotices).joined(separator: " · ")
        destinationsRefreshedAt = Date()
        // 设备消失或查询失败时保留所选 ID，Run 由当前可用列表门禁拒绝，不改选模拟器。
        var selectionChanged = false
        for tab in tabs where !tab.isBusy && tab.selectedDestinationID.isEmpty {
            // 仅初始化尚未选择的项目，真机优先；后续轮询不覆盖本次会话的手动选择。
            if let preferred = defaultDestination(for: tab) {
                tab.selectedDestinationID = preferred.id
                selectionChanged = true
            }
        }
        updateTailoMonitoring()
        updateAndroidLogMonitoring()
        if selectionChanged { persistWorkspace() }
    }

    // 运行中仍允许完整重新 Run；设备、Scheme 和工具链无效时继续保留原有门禁。
    func canRun(_ tabID: ProjectID) -> Bool {
        if let tab = tab(for: tabID), tab.container.kind == .android {
            return !isKillingGradle && tab.maintenanceOperation == nil && tab.canUseAndroidProfile && !tab.isRefreshingSession && tab.appProcessState != .stateUnknown && makeRunContext(for: tab) != nil && (try? AndroidAdapter.validate(tab.androidConfiguration, building: true)) != nil
        }
        guard let tab = tab(for: tabID), tab.maintenanceOperation == nil, !tab.isRefreshingSession, tab.appProcessState != .stateUnknown, tab.metadata?.schemes.contains(tab.selectedScheme) == true, toolchainReport?.isReady == true else {
            return false
        }
        return makeRunContext(for: tab) != nil
    }

    func run(_ tabID: ProjectID) {
        #if DEBUG
        guard !ProcessInfo.processInfo.arguments.contains("--design-preview") else { return }
        #endif
        // 清理期间的连续点击合并到当前请求，不创建多份停止或构建任务。
        guard let tab = tab(for: tabID), !tab.isRestarting, tab.runPhase != .stopping else { return }
        guard canRun(tabID), let context = makeRunContext(for: tab) else {
            tab.errorMessage = WorkspaceRunnerError.invalidSelection.localizedDescription
            return
        }
        tab.hasRequestedRun = true
        let autoAttachDebugger = context.destination.android == nil && tab.autoAttachDebugger
        if !tab.isBusy {
            beginJob(tab: tab, context: context, quickRestartApplication: nil, autoAttachDebugger: autoAttachDebugger)
            return
        }
        // 复用 Restart 的互斥与安全停止；Stop 或退出应用可撤销待执行的重新 Run。
        tab.isRestarting = true
        Task { [weak self] in
            defer { tab.isRestarting = false }
            guard let self else { return }
            await self.stopActiveJob(tabID, finalOutcome: nil)
            guard let current = self.tab(for: tabID), current.isRestarting, !current.isBusy, self.canRun(tabID), current.selectedScheme == context.scheme, current.selectedConfiguration == context.configuration, current.selectedDestinationID == context.destination.id else { return }
            self.beginJob(tab: current, context: context, quickRestartApplication: nil, autoAttachDebugger: autoAttachDebugger)
        }
    }

    // 直接启动只支持当前真机，空闲时开放，不依赖 Runner 的成功安装记录。
    func canLaunchInstalledApplication(_ tabID: ProjectID) -> Bool {
        guard let tab = tab(for: tabID), !tab.isBusy, !tab.isRefreshingSession, !tab.isRestarting, tab.appProcessState != .stateUnknown, tab.loadState == .ready, let context = makeRunContext(for: tab) else { return false }
        if tab.container.kind == .android {
            return !isKillingGradle && tab.canUseAndroidProfile && (try? AndroidAdapter.validate(tab.androidConfiguration, building: false)) != nil
        }
        return tab.metadata?.schemes.contains(tab.selectedScheme) == true && toolchainReport?.isReady == true && context.destination.physical != nil
    }

    // 两个平台复用直接启动入口，由作业中的平台选择具体执行流程。
    func launchInstalledApplication(_ tabID: ProjectID) {
        guard canLaunchInstalledApplication(tabID), let tab = tab(for: tabID), let context = makeRunContext(for: tab) else { return }
        beginJob(tab: tab, context: context, quickRestartApplication: nil, launchInstalled: true)
    }

    // UI 与入口共用重启门禁，只允许空闲或运行中且安装记录与当前选择完全一致的项目。
    func canQuickRestart(_ tabID: ProjectID) -> Bool {
        guard let tab = tab(for: tabID), tab.maintenanceOperation == nil, !tab.isRefreshingSession, !tab.isRestarting, !tab.isBusy || tab.runPhase == .running, tab.appProcessState != .stateUnknown, tab.loadState == .ready, toolchainReport?.isReady == true, let install = tab.lastSuccessfulInstall, install.projectID == tab.id, install.scheme == tab.selectedScheme, install.configuration == tab.selectedConfiguration, install.destinationID == tab.selectedDestinationID else {
            return false
        }
        return makeRunContext(for: tab) != nil
    }

    func quickRestart(_ tabID: ProjectID) {
        // 重复点击或构建、启动、停止中的调用不排队执行。
        guard let tab = tab(for: tabID), !tab.isRefreshingSession, !tab.isRestarting, !tab.isBusy || tab.runPhase == .running else { return }
        guard canQuickRestart(tabID), let install = tab.lastSuccessfulInstall else {
            tab.errorMessage = WorkspaceRunnerError.quickRestartUnavailable.localizedDescription
            return
        }
        guard install.scheme == tab.selectedScheme, install.configuration == tab.selectedConfiguration, install.destinationID == tab.selectedDestinationID else {
            tab.errorMessage = WorkspaceRunnerError.quickRestartUnavailable.localizedDescription
            return
        }
        // 在创建异步任务前占用入口，停止完成后再次检查安装记录和选择，失败不进入新作业。
        tab.isRestarting = true
        Task { [weak self] in
            defer { tab.isRestarting = false }
            guard let self else { return }
            if tab.isBusy { await self.stopActiveJob(tabID, finalOutcome: nil) }
            guard let refreshedTab = self.tab(for: tabID), refreshedTab.isRestarting, !refreshedTab.isBusy, refreshedTab.appProcessState != .stateUnknown, refreshedTab.lastSuccessfulInstall?.installedAt == install.installedAt, refreshedTab.selectedScheme == install.scheme, refreshedTab.selectedConfiguration == install.configuration, refreshedTab.selectedDestinationID == install.destinationID, let context = self.makeRunContext(for: refreshedTab) else { return }
            self.beginJob(tab: refreshedTab, context: context, quickRestartApplication: install.application)
        }
    }

    // 刷新重建本地会话状态；不将放弃旧进程跟踪误报为手机 App 已退出。
    func refreshSession(_ tabID: ProjectID) {
        guard let tab = tab(for: tabID), !tab.isRefreshingSession, tab.loadState != .loading, !(isKillingGradle && tab.container.kind == .android) else {
            return
        }
        tab.isRefreshingSession = true
        tab.isRestarting = false
        Task { [weak self] in
            defer { tab.isRefreshingSession = false }
            guard let self else {
                return
            }
            await self.cancelMaintenanceOperation(tab)
            await self.stopActiveJob(tabID, finalOutcome: .cancelled)
            guard self.tab(for: tabID) === tab else {
                return
            }
            // 丢弃旧异常门禁，日志与最近错误保留；下次启动重新校验目标进程。
            tab.processMonitorTask?.cancel()
            tab.processMonitorTask = nil
            tab.appProcessState = .unknown
            tab.runPhase = .none
            tab.runOutcome = nil
            tab.errorMessage = nil
            tab.statusMessage = "正在刷新工程和设备…"
            // 等已有环境查询结束，再执行本次刷新，避免拿旧设备快照报告成功。
            while self.isRefreshingDestinations {
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    return
                }
            }
            await self.refreshEnvironment()
            await self.loadMetadata(for: tabID)
            guard self.tab(for: tabID) === tab else {
                return
            }
            if tab.loadState != .ready {
                return
            }
            if tab.container.kind != .android && self.toolchainReport?.isReady != true {
                tab.statusMessage = self.environmentMessage
                tab.errorMessage = self.environmentMessage
            } else if self.makeRunContext(for: tab) == nil {
                tab.statusMessage = "刷新完成，所选设备不可用，请连接设备或重新选择"
                tab.errorMessage = tab.statusMessage
            } else {
                tab.statusMessage = "刷新完成，可以运行"
            }
        }
    }

    func stop(_ tabID: ProjectID) {
        // 维护期间的停止只取消当前清理或同步，不停止手机上的 App。
        if let tab = tab(for: tabID), tab.maintenanceOperation != nil {
            Task { await cancelMaintenanceOperation(tab) }
            return
        }
        // Stop 同时取消尚在等待旧进程退出的 Restart，已有停止流程时不重复排队。
        guard let tab = tab(for: tabID), !tab.isRefreshingSession else { return }; tab.isRestarting = false; guard tab.runPhase != .stopping else { return }
        Task { [weak self] in await self?.stopActiveJob(tabID, finalOutcome: .cancelled) }
    }

    func stopAll() {
        Task { [weak self] in await self?.stopAllAndWait() }
    }

    func stopAllAndWait() async {
        deviceLogShutdownCount += 1
        defer { deviceLogShutdownCount -= 1 }
        let tailoTask = tailoMonitorTask
        let androidTask = androidLogMonitorTask
        changeTailoDevice(to: nil)
        changeAndroidLogTarget(to: nil)
        await tailoTask?.value
        await androidTask?.value
        // 正常退出等待清理、同步、Kill 和输出消费者结束，避免遗留管道或临时脚本。
        gradleKillTask?.cancel()
        await gradleKillTask?.value
        for tab in tabs {
            await cancelMaintenanceOperation(tab)
        }
        // 退出时先取消独立文件传输，等待暂存文件清理后再结束进程。
        let exports = tabs.compactMap(\.logFileExportTask)
        for task in exports {
            task.cancel()
        }
        for task in exports {
            await task.value
        }
        // 先保存网络录制，再停止目标 App，避免丢失最后的 HTTP 事务。
        await networkCapture.stopAndWait()
        // 退出应用时先撤销重启请求，避免旧任务清理后再创建新任务。
        for tab in tabs { tab.isRestarting = false }
        let activeTabIDs = tabs.filter(\.isBusy).map(\.id)
        for tabID in activeTabIDs { await stopActiveJob(tabID, finalOutcome: .cancelled) }
        let crashChecks = Array(crashReportTasks.values)
        for task in crashChecks {
            task.cancel()
        }
        for task in crashChecks {
            await task.value
        }
        for session in deviceLogSessions where session.logTab.deviceLogSource == .tailo {
            logArchive.finish(session.id, status: "设备日志已结束")
        }
        tailoStreams.removeAll()
        deviceLogSessions.removeAll()
        for tab in tabs {
            tab.selectedDeviceLogSessionID = nil
        }
        await logArchive.drain()
    }

    func clearRuntimeLogs(_ tabID: ProjectID) {
        guard let tab = runtimeLogTab(withID: tabID) else {
            return
        }
        // 清空同时丢弃尚未发布的旧记录，避免延迟批次把它们重新带回表格。
        tab.physicalLogRoute?.standby = PhysicalLogBuffer()
        tab.physicalLogRoute?.clearedAt = Date()
        tab.discardPendingRuntimeLogs()
        tab.runtimeLogs.removeAll(keepingCapacity: true)
        tab.resetRuntimeSelection()
        tab.runtimePayloadBytes = 0
        tab.droppedRuntimeLogCount = 0
    }

    func clearError(_ tabID: ProjectID) {
        tab(for: tabID)?.errorMessage = nil
    }

    // 清理使用当前工程配置和通用平台目标，不要求连接真机或模拟器。
    func canCleanBuild(_ tabID: ProjectID) -> Bool {
        guard let tab = tab(for: tabID), tab.maintenanceOperation == nil, !tab.isBusy || tab.runPhase == .running, !tab.isRefreshingSession, !tab.isRestarting, tab.loadState != .loading else {
            return false
        }
        if tab.container.kind == .android {
            return !isKillingGradle
        }
        return toolchainReport?.isReady == true && tab.metadata?.schemes.contains(tab.selectedScheme) == true && !tab.selectedConfiguration.isEmpty
    }

    func cleanBuild(_ tabID: ProjectID) {
        guard canCleanBuild(tabID), let tab = tab(for: tabID) else {
            return
        }
        let operation = ProjectMaintenanceOperation.clean(tab.cleanMode)
        // 清理失败也可能已删除部分产物，立即失效快速重启记录。
        tab.lastSuccessfulInstall = nil
        tab.maintenanceOperation = operation
        tab.maintenanceTask = Task {
            await performMaintenanceOperation(operation, tab: tab)
            tab.maintenanceTask = nil
        }
    }

    // 同步只需要工程和构建变体，设备、包名或旧运行失败均不阻止修复依赖。
    func canSyncGradle(_ tabID: ProjectID) -> Bool {
        guard let tab = tab(for: tabID) else {
            return false
        }
        return tab.container.kind == .android && (!tab.isBusy || tab.runPhase == .running) && tab.maintenanceOperation == nil && !tab.isRefreshingSession && !tab.isRestarting && tab.loadState != .loading && !isKillingGradle
    }

    func syncGradle(_ tabID: ProjectID) {
        guard canSyncGradle(tabID), let tab = tab(for: tabID) else {
            return
        }
        tab.maintenanceOperation = .sync
        tab.maintenanceTask = Task {
            await performMaintenanceOperation(.sync, tab: tab)
            tab.maintenanceTask = nil
        }
    }

    // 先取消 Runner 自己的 Gradle 客户端，再强杀所有版本的 Daemon、客户端和 Worker。
    func killGradle(_ tabID: ProjectID) {
        guard let tab = tab(for: tabID), tab.container.kind == .android, !isKillingGradle, !tab.isRefreshingSession else {
            return
        }
        isKillingGradle = true
        gradleKillTask = Task {
            defer {
                isKillingGradle = false
                gradleKillTask = nil
            }
            for project in tabs where project.container.kind == .android && project.maintenanceOperation != nil {
                await cancelMaintenanceOperation(project)
            }
            for project in tabs where project.activeJob?.androidBuildsWithGradle == true && [.preflighting, .building, .resolvingArtifact].contains(project.runPhase) {
                project.isRestarting = false
                await stopActiveJob(project.id, finalOutcome: .cancelled, stopApplication: false)
            }
            guard !Task.isCancelled else {
                return
            }
            tab.maintenanceOperation = .kill
            await performMaintenanceOperation(.kill, tab: tab)
        }
    }

    private func cancelMaintenanceOperation(_ tab: ProjectTabModel) async {
        if tab.maintenanceOperation == .kill {
            gradleKillTask?.cancel()
            await gradleKillTask?.value
        } else {
            tab.maintenanceTask?.cancel()
            await tab.maintenanceTask?.value
        }
    }

    // 两端维护操作单独归档，复用构建日志容量限制，不清空现有设备运行日志。
    private func performMaintenanceOperation(_ operation: ProjectMaintenanceOperation, tab: ProjectTabModel) async {
        let runID = UUID()
        let startedAt = Date()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("XcodeRunner-Maintenance-\(runID.uuidString)", isDirectory: true)
        let configuration = tab.androidConfiguration
        let isAndroid = tab.container.kind == .android
        let scheme = isAndroid ? configuration.task : tab.selectedScheme
        let buildConfiguration = isAndroid ? "Android" : tab.selectedConfiguration
        let platform = destinations.first(where: { $0.id == tab.selectedDestinationID })?.simulator == nil ? "iOS" : "iOS Simulator"
        tab.maintenanceRunID = runID
        tab.buildLines.removeAll(keepingCapacity: true)
        tab.buildPayloadBytes = 0
        tab.droppedBuildLineCount = 0
        tab.resetBuildDiagnostics()
        tab.buildSummary = nil
        tab.buildProgress = nil
        tab.showBuildSummary = true
        tab.showBuildPane = true
        tab.errorMessage = nil
        tab.lastRunError = nil
        tab.logArchiveError = nil
        tab.statusMessage = "\(operation.title)执行中…"
        if tab.activeJob == nil {
            tab.runStartedAt = startedAt
            tab.runEndedAt = nil
            tab.runOutcome = nil
        }
        logArchive.begin(ArchivedRun(id: runID, projectName: tab.displayTitle, projectPath: tab.container.url.path, scheme: scheme, configuration: buildConfiguration, deviceName: isAndroid ? "本机 Gradle" : "本机 Xcode", operation: operation.title, startedAt: startedAt, ownerPID: ProcessInfo.processInfo.processIdentifier, status: tab.statusMessage)) { [weak tab] message in
            Task { @MainActor in
                if tab?.maintenanceRunID == runID {
                    tab?.logArchiveError = message
                }
            }
        }
        defer {
            try? FileManager.default.removeItem(at: directory)
            tab.maintenanceRunID = nil
            tab.maintenanceOperation = nil
        }
        var outcome: RunOutcome = .succeeded
        var message = "\(operation.title)完成"
        do {
            let spec: CommandSpec
            var derivedData: URL?
            switch operation {
            case .sync:
                let name = "xcodeRunnerSync" + runID.uuidString.replacingOccurrences(of: "-", with: "")
                let script = try AndroidAdapter.syncScript(configuration: configuration, taskName: name)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let scriptURL = directory.appendingPathComponent("sync.gradle")
                try script.write(to: scriptURL, atomically: true, encoding: .utf8)
                // 根目录临时任务也要配置目标模块，避免 configure-on-demand 跳过 Android 变体。
                spec = try await android.gradleSpec(container: tab.container, configuration: configuration, arguments: [name, "--init-script", scriptURL.path, "--refresh-dependencies", "--no-configuration-cache", "--no-configure-on-demand"])
            case .kill:
                spec = await android.killGradleSpec()
            case let .clean(mode):
                if isAndroid {
                    spec = try await android.gradleSpec(container: tab.container, configuration: configuration, arguments: ["clean"])
                } else {
                    let arguments = ["xcodebuild"] + tab.container.xcodebuildArguments + ["-scheme", scheme, "-configuration", buildConfiguration, "-destination", "generic/platform=\(platform)", "-hideShellScriptEnvironment", "clean", "CODE_SIGNING_ALLOWED=NO"]
                    spec = CommandSpec(id: ExecutionID(), label: operation.title, executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments, environment: CommandEnvironment.make(), currentDirectoryURL: tab.container.url.deletingLastPathComponent())
                    if mode == .deep {
                        appendBuildLines(["正在核对当前工程的 DerivedData…"], stream: .stdout, tab: tab, runID: runID)
                        derivedData = try await inspector.derivedDataDirectory(for: tab.container, scheme: scheme, configuration: buildConfiguration, platform: platform)
                    }
                }
            }
            try Task.checkCancellation()
            appendBuildLines(["\(operation.title) · \(tab.container.url.path)"], stream: .stdout, tab: tab, runID: runID)
            appendBuildLines(["执行：" + ([spec.executableURL.path] + spec.arguments).joined(separator: " ")], stream: .stdout, tab: tab, runID: runID)
            let result = try await streamCommandLines(spec) { [weak self] lines, stream, _ in
                self?.appendBuildLines(lines, stream: stream, tab: tab, runID: runID)
            }
            try Task.checkCancellation()
            guard result.exitCode == 0 || (operation == .kill && result.exitCode == 1) else {
                // 提示保留 stderr 中最早的失败原因，完整输出留在日志，避免被配置输出淹没。
                let details = result.stderrText.isEmpty ? result.stdoutText : result.stderrText
                let summary = details.split(whereSeparator: \.isNewline).prefix(10).joined(separator: "\n")
                throw ProjectInspectionError.metadataFailed("\(operation.title)失败（exit \(result.exitCode)），请查看构建日志。\n" + String(summary.prefix(700)))
            }
            // 标准 Clean 成功后才清除工程缓存；删除前再次校验路径与工程归属。
            if case .clean(.deep) = operation {
                try Task.checkCancellation()
                if isAndroid {
                    let cache = tab.container.url.appendingPathComponent(".gradle", isDirectory: true)
                    appendBuildLines(["清除工程缓存：\(cache.path)"], stream: .stdout, tab: tab, runID: runID)
                    try await android.clearProjectCache(container: tab.container)
                } else if let derivedData {
                    appendBuildLines(["清除 DerivedData：\(derivedData.path)"], stream: .stdout, tab: tab, runID: runID)
                    try await inspector.clearDerivedData(derivedData, for: tab.container)
                    appendBuildLines(["当前工程 DerivedData 已移到废纸篓，可恢复。"], stream: .stdout, tab: tab, runID: runID)
                }
            }
            if operation == .kill {
                message = result.exitCode == 1 ? "未发现 Gradle 进程" : "已强制结束所有 Gradle 进程"
            }
        } catch is CancellationError {
            outcome = .cancelled
            message = "\(operation.title)已取消"
        } catch {
            outcome = .failed
            message = "\(operation.title)失败"
            tab.errorMessage = error.localizedDescription
            appendBuildLines([error.localizedDescription], stream: .stderr, tab: tab, runID: runID)
        }
        appendBuildLines([message], stream: .stdout, tab: tab, runID: runID)
        tab.statusMessage = message
        tab.buildSummary = BuildSummary(outcome: outcome, duration: Date().timeIntervalSince(startedAt), lineCount: tab.buildLines.count, title: message, completedAt: Date())
        if tab.activeJob == nil {
            tab.runPhase = .finished
            tab.runOutcome = outcome
            tab.runEndedAt = Date()
        }
        logArchive.finish(runID, status: message)
    }

    // 直接启动复用作业清理与互斥状态，通过独立分支保证不进入构建安装流程。
    // 所有 Gradle/adb 输出按到达顺序解码，结束前排空，避免 UTF-8 分片及尾部日志丢失。
    private func runAndroidCommand(_ spec: CommandSpec, tabID: ProjectID, job: ActiveJob, runtime: Bool = false, runtimeUID: UInt32? = nil) async throws -> CommandResult {
        try ensureCurrent(tabID: tabID, job: job)
        register(spec.id, tabID: tabID)
        defer { unregister(spec.id, tabID: tabID) }
        return try await streamCommandLines(spec) { [weak self] lines, stream, _ in
            let selected = runtimeUID.map { uid in lines.compactMap { AndroidAdapter.logLine($0, matchingUID: uid) } } ?? lines
            self?.appendAndroidLines(selected, stream: stream, runtime: runtime, tabID: tabID, job: job)
        }
    }

    // 构建、维护和 logcat 共用有序解码，取消时仍等待尾部日志排空。
    private func streamCommandLines(_ spec: CommandSpec, onLines: @escaping @MainActor ([String], CommandStream, Date) -> Void) async throws -> CommandResult {
        let (stream, continuation) = AsyncStream<CommandChunk>.makeStream()
        let consumer = Task { @MainActor in
            let stdout = UTF8LineFramer()
            let stderr = UTF8LineFramer()
            for await chunk in stream {
                let framer = chunk.stream == .stdout ? stdout : stderr
                let lines = await framer.append(chunk.data)
                onLines(lines, chunk.stream, chunk.receivedAt)
            }
            for (framer, source) in [(stdout, CommandStream.stdout), (stderr, CommandStream.stderr)] {
                if let tail = await framer.finish() {
                    onLines([tail], source, Date())
                }
            }
        }
        do {
            let result = try await supervisor.run(spec) { continuation.yield($0) }
            continuation.finish()
            await consumer.value
            return result
        } catch {
            continuation.finish()
            await consumer.value
            throw error
        }
    }

    private func appendAndroidLines(_ lines: [String], stream: CommandStream, runtime: Bool, tabID: ProjectID, job: ActiveJob) {
        guard let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.generation == job.generation else { return }
        if runtime {
            for line in lines {
                // 已按本次连接的 UID 过滤，将包名快照写入日志供查询和归档使用。
                var entry = AndroidAdapter.logEntry(line, id: tab.nextLogSequence)
                entry.packageName = job.androidConfiguration?.packageName
                appendRuntimeEntry(entry, to: tab)
            }
        } else {
            appendBuildLines(lines, stream: stream, tabID: tabID, job: job)
        }
    }

    private func executeAndroidRun(tabID: ProjectID, job: ActiveJob, launchInstalled: Bool) async {
        let startedAt = Date()
        do {
            guard let destination = job.destination.android, let configuration = job.androidConfiguration else { throw WorkspaceRunnerError.invalidSelection }
            try AndroidAdapter.validate(configuration, building: !launchInstalled)
            guard try await android.destinations().contains(destination) else {
                throw AndroidRunnerError(message: "所选 Android 设备离线或未授权，请解锁设备并允许 USB 调试。")
            }
            try ensureCurrent(tabID: tabID, job: job)
            try await acquireLease(tabID: tabID, job: job, bundleIdentifier: configuration.packageName)
            tab(for: tabID)?.activeJob?.bundleIdentifier = configuration.packageName
            if !launchInstalled {
                setPhase(.building, message: "正在执行 Gradle \(configuration.task)…", tabID: tabID, job: job)
                let spec = try await android.buildSpec(container: job.container, configuration: configuration, destination: destination)
                let result = try await runAndroidCommand(spec, tabID: tabID, job: job)
                try ensureCurrent(tabID: tabID, job: job)
                guard result.exitCode == 0 else {
                    throw AndroidRunnerError(message: "Gradle 构建失败（exit \(result.exitCode)），请查看构建日志。\n" + String((result.stderrText + result.stdoutText).suffix(4_000)))
                }
                setPhase(.resolvingArtifact, message: "正在核对 APK…", tabID: tabID, job: job)
                let apk = URL(fileURLWithPath: configuration.apkPath, relativeTo: job.container.url).standardizedFileURL
                try await android.validateAPK(apk, package: configuration.packageName)
                try ensureCurrent(tabID: tabID, job: job)
                setPhase(.installing, message: "正在安装 APK…", tabID: tabID, job: job)
                let install = try await android.adbSpec(["install", "-r", apk.path], destination: destination)
                let installed = try await runAndroidCommand(install, tabID: tabID, job: job)
                try ensureCurrent(tabID: tabID, job: job)
                guard installed.exitCode == 0, installed.stdoutText.contains("Success") else {
                    throw AndroidRunnerError(message: "APK 安装失败：" + String((installed.stderrText + installed.stdoutText).suffix(4_000)))
                }
                tab(for: tabID)?.buildSummary = BuildSummary(outcome: .succeeded, duration: Date().timeIntervalSince(startedAt), lineCount: tab(for: tabID)?.buildLines.count ?? 0, title: "构建与安装成功", completedAt: Date())
            }
            // 使用明确组件或设备解析的 Launcher，绝不把界面文本直接拼进 shell。
            var component = configuration.packageName + "/" + configuration.activity
            if configuration.activity.isEmpty {
                let resolved = try await android.query(["shell", "cmd", "package", "resolve-activity", "--brief", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER", configuration.packageName], destination: destination)
                guard let value = resolved.stdoutText.split(whereSeparator: \.isNewline).map(String.init).last(where: { $0.hasPrefix(configuration.packageName + "/") }), value.range(of: #"^[A-Za-z0-9_.]+/[A-Za-z0-9_.$]+$"#, options: .regularExpression) != nil else {
                    throw AndroidRunnerError(message: "没有找到已安装应用的 Launcher Activity，请填写启动入口。")
                }
                component = value
            }
            try ensureCurrent(tabID: tabID, job: job)
            _ = try await android.query(["shell", "am", "force-stop", configuration.packageName], destination: destination)
            try ensureCurrent(tabID: tabID, job: job)
            let clock = try await android.query(["shell", "date", "+%s"], destination: destination)
            guard let epoch = UInt64(clock.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw AndroidRunnerError(message: "无法读取 Android 设备时间。")
            }
            try ensureCurrent(tabID: tabID, job: job)
            setPhase(.launching, message: "正在启动 Android 应用…", tabID: tabID, job: job)
            tab(for: tabID)?.appProcessState = .launching
            let launch = try await android.adbSpec(["shell", "am", "start", "-W", "-n", "'" + component + "'"], destination: destination)
            let launched = try await runAndroidCommand(launch, tabID: tabID, job: job)
            try ensureCurrent(tabID: tabID, job: job)
            guard launched.exitCode == 0, !launched.stdoutText.contains("Error:"), !launched.stderrText.contains("Error:") else {
                throw AndroidRunnerError(message: "Android 应用启动失败：" + String((launched.stderrText + launched.stdoutText).suffix(4_000)))
            }
            var identity: AndroidProcessIdentity?
            for _ in 0..<20 {
                identity = try await android.processIdentity(package: configuration.packageName, destination: destination)
                if identity != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            try ensureCurrent(tabID: tabID, job: job)
            guard let identity, let tab = tab(for: tabID) else {
                throw AndroidRunnerError(message: "启动后未找到 Android 主进程，应用可能已退出；请检查启动入口。")
            }
            tab.activeJob?.androidProcess = identity
            tab.activeJob?.processIdentifier = identity.pid
            tab.appProcessState = .running
            tab.consoleSourceState = .connecting
            tab.showBuildPane = false
            setPhase(.running, message: "运行中 · Android · \(destination.name)", tabID: tabID, job: job)
            try await streamAndroidLogs(tabID: tabID, job: job, destination: destination, package: configuration.packageName, since: epoch)
        } catch is CancellationError {
            return
        } catch {
            await failJob(tabID: tabID, job: job, error: error, startedAt: startedAt)
        }
    }

    // 独立连接不调用启动/停止命令，也不获取设备执行租约。
    private func executeAndroidLogConnection(tabID: ProjectID, job: ActiveJob) async {
        do {
            guard let destination = job.destination.android, let package = job.androidConfiguration?.packageName else {
                throw WorkspaceRunnerError.invalidSelection
            }
            try await streamAndroidLogs(tabID: tabID, job: job, destination: destination, package: package)
        } catch is CancellationError {
            return
        } catch {
            await failJob(tabID: tabID, job: job, error: error, startedAt: tab(for: tabID)?.runStartedAt ?? Date())
        }
    }

    // 日志生命周期由连接控制，App 未运行或手动重启都不结束 logcat。
    private func streamAndroidLogs(tabID: ProjectID, job: ActiveJob, destination: AndroidDestination, package: String, since epoch: UInt64? = nil) async throws {
        try ensureCurrent(tabID: tabID, job: job)
        tab(for: tabID)?.consoleSourceState = .connecting
        let logs = try await android.logSpec(package: package, destination: destination, since: epoch)
        try ensureCurrent(tabID: tabID, job: job)
        guard let tab = tab(for: tabID) else {
            throw WorkspaceRunnerError.staleJob
        }
        tab.activeJob?.bundleIdentifier = package
        tab.consoleSourceState = .streaming
        tab.showBuildPane = false
        setPhase(.running, message: "日志已连接 · \(package)", tabID: tabID, job: job)
        tab.processMonitorTask = Task { [weak self] in
            await self?.monitorAndroidProcess(tabID: tabID, job: job, destination: destination, package: package)
        }
        let result = try await runAndroidCommand(logs.command, tabID: tabID, job: job, runtime: true, runtimeUID: logs.uid)
        try ensureCurrent(tabID: tabID, job: job)
        tab.processMonitorTask?.cancel()
        tab.processMonitorTask = nil
        tab.consoleSourceState = .degraded
        tab.statusMessage = "日志连接已中断（exit \(result.exitCode)），请断开后重新连接"
        tab.lastRunError = String((result.stderrText + result.stdoutText).suffix(2_000))
    }

    // 状态查询只更新展示，退出后等待手动启动；新进程不继承 Runner 的停止所有权。
    private func monitorAndroidProcess(tabID: ProjectID, job: ActiveJob, destination: AndroidDestination, package: String) async {
        while !Task.isCancelled {
            do {
                let pid = try await android.processID(package: package, destination: destination)
                try ensureCurrent(tabID: tabID, job: job)
                guard let tab = tab(for: tabID), tab.consoleSourceState == .streaming else {
                    return
                }
                tab.activeJob?.processIdentifier = pid
                if tab.activeJob?.androidProcess?.pid != pid {
                    tab.activeJob?.androidProcess = nil
                }
                tab.appProcessState = pid == nil ? .notRunning : .running
                tab.statusMessage = pid == nil ? "日志已连接 · 等待 \(package) 启动" : "日志已连接 · \(package)"
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.consoleSourceState == .streaming else {
                    return
                }
                tab.appProcessState = .unknown
                tab.statusMessage = "日志已连接 · 应用状态暂不可用"
            }
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
        }
    }

    private func beginJob(tab: ProjectTabModel, context: (scheme: String, configuration: String, destination: RunDestination), quickRestartApplication: BuiltApplication?, launchInstalled: Bool = false, androidLogsOnly: Bool = false, autoAttachDebugger: Bool = false) {
        tab.processMonitorTask?.cancel()
        tab.processMonitorTask = nil
        // 先取消旧会话的发布任务，再允许新的日志 ID 从 1 开始。
        tab.discardPendingRuntimeLogs()
        tab.selectedDeviceLogSessionID = nil
        tab.generation += 1
        tab.runStartedAt = Date()
        tab.runEndedAt = nil
        tab.showBuildSummary = true
        var androidConfiguration = tab.container.kind == .android ? tab.androidConfiguration : nil
        if androidLogsOnly {
            androidConfiguration?.packageName = tab.androidLogPackageName
        }
        let job = ActiveJob(id: JobID(), generation: tab.generation, container: tab.container, scheme: context.scheme, configuration: context.configuration, destination: context.destination, bundleIdentifier: quickRestartApplication?.bundleIdentifier, processIdentifier: nil, physicalOwnership: nil, androidConfiguration: androidConfiguration, androidLogsOnly: androidLogsOnly, androidBuildsWithGradle: tab.container.kind == .android && !launchInstalled && !androidLogsOnly, autoAttachDebugger: autoAttachDebugger)
        tab.activeJob = job
        if job.destination.android != nil {
            updateAndroidLogMonitoring()
        }
        // 每次实际创建的运行作业单独建档；清空和内存淘汰不影响历史文件。
        tab.logArchiveError = nil
        let archivedRun = ArchivedRun(id: job.id.rawValue, projectName: tab.displayTitle, projectPath: tab.container.url.path, scheme: job.scheme, configuration: job.configuration, deviceName: job.destination.name, operation: androidLogsOnly ? "连接日志" : launchInstalled ? "直接启动" : (quickRestartApplication == nil ? "Run" : "快速重启"), startedAt: tab.runStartedAt ?? Date(), ownerPID: ProcessInfo.processInfo.processIdentifier, status: "运行中")
        logArchive.begin(archivedRun) { [weak self, weak tab] message in
            Task { @MainActor in
                self?.logHistoryError = message
                if tab?.generation == job.generation {
                    tab?.logArchiveError = message
                }
            }
        }
        tab.buildProgress = nil
        tab.runPhase = .preflighting
        tab.runOutcome = nil
        // 新运行开始时清除上一轮的错误详情。
        tab.lastRunError = nil
        tab.errorMessage = nil
        tab.statusMessage = androidLogsOnly ? "正在连接 Android 日志…" : launchInstalled ? "正在准备启动已安装 App…" : (quickRestartApplication == nil ? "正在准备 Run…" : "正在准备快速重启…")
        // 直接启动默认展示新一轮 Runtime，避免显示前次编译内容。
        if launchInstalled || androidLogsOnly {
            tab.showBuildPane = false
        }
        tab.appProcessState = .unknown
        tab.consoleSourceState = .disabled
        tab.unifiedSourceState = .disabled
        tab.runtimeLogs.removeAll(keepingCapacity: true)
        tab.resetRuntimeSelection()
        // 每次 Run 或 Quick Restart 默认跟随新日志，不沿用上一轮的关闭或暂停状态。
        tab.followLogs = true
        tab.nextLogSequence = 1
        tab.runtimePayloadBytes = 0
        tab.droppedRuntimeLogCount = 0
        if quickRestartApplication == nil && !androidLogsOnly {
            // 新一轮完整 Run 失效旧安装记录，避免失败后重启已被替换的产物。
            tab.lastSuccessfulInstall = nil
            tab.buildLines.removeAll(keepingCapacity: true)
            tab.droppedBuildLineCount = 0
            tab.resetBuildDiagnostics()
            tab.buildPayloadBytes = 0
            tab.buildSummary = nil
        }
        let task = Task { [weak self] in
            guard let self else { return }
            if androidLogsOnly {
                await self.executeAndroidLogConnection(tabID: tab.id, job: job)
            } else if job.destination.android != nil {
                await self.executeAndroidRun(tabID: tab.id, job: job, launchInstalled: launchInstalled)
            } else if launchInstalled {
                await self.executePhysicalInstalledLaunch(tabID: tab.id, job: job)
            } else if let application = quickRestartApplication {
                await self.executeQuickRestart(tabID: tab.id, job: job, application: application)
            } else {
                await self.executeFullRun(tabID: tab.id, job: job)
            }
        }
        tab.orchestrationTask = task
    }

    private func executeFullRun(tabID: ProjectID, job: ActiveJob) async {
        if let destination = job.destination.physical {
            await executePhysicalRun(tabID: tabID, job: job, destination: destination)
            return
        }
        let startedAt = Date()
        do {
            guard let simulatorDestination = job.destination.simulator else { throw WorkspaceRunnerError.invalidSelection }
            try ensureCurrent(tabID: tabID, job: job)
            let report = await toolchainGate.validate()
            guard report.isReady else { throw WorkspaceRunnerError.buildFailed(exitCode: 1, details: report.message) }
            try ensureCurrent(tabID: tabID, job: job)

            setPhase(.building, message: "正在读取构建设置…", tabID: tabID, job: job)
            let settings = try await inspector.loadBuildSettings(for: job.container, scheme: job.scheme, configuration: job.configuration, destination: simulatorDestination)
            try ensureCurrent(tabID: tabID, job: job)
            let directory = try await temporaryDirectories.create(for: job.id)
            tab(for: tabID)?.temporaryDirectory = directory

            let buildExecutionID = ExecutionID()
            register(buildExecutionID, tabID: tabID)
            let destinationValue = "platform=iOS Simulator,id=\(simulatorDestination.id)"
            let resultBundleURL = directory.appendingPathComponent("Build.xcresult", isDirectory: true)
            let arguments = ["xcodebuild"] + job.container.xcodebuildArguments + ["-scheme", job.scheme, "-configuration", job.configuration, "-destination", destinationValue, "-resultBundlePath", resultBundleURL.path, "-hideShellScriptEnvironment", "build"]
            let buildSpec = CommandSpec(id: buildExecutionID, label: "Build", executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments, environment: CommandEnvironment.make(), currentDirectoryURL: job.container.url.deletingLastPathComponent())
            let buildFramer = UTF8LineFramer()
            setPhase(.building, message: "正在构建 \(job.scheme)…", tabID: tabID, job: job)
            let buildResult = try await runObservedBuild(buildSpec, directory: directory, framer: buildFramer, tabID: tabID, job: job)
            unregister(buildExecutionID, tabID: tabID)
            if let tail = await buildFramer.finish() { appendBuildLines([tail], stream: .stdout, tabID: tabID, job: job) }
            // 重新 Run 取消旧构建后，不把取消退出码发布为失败或继续核验旧产物。
            try ensureCurrent(tabID: tabID, job: job)
            // 编译失败直接展示诊断面板，并优先报告首条真实 error；无诊断时保留原始 stderr。
            guard buildResult.exitCode == 0 else {
                let tab = tab(for: tabID)
                tab?.showBuildPane = true
                let diagnostic = tab?.buildDiagnostics.first { $0.severity == .error }
                let details = diagnostic.map { "\($0.location)：\($0.message)" } ?? String(buildResult.stderrText.trimmingCharacters(in: .whitespacesAndNewlines).suffix(2_000))
                throw WorkspaceRunnerError.buildFailed(exitCode: buildResult.exitCode, details: details)
            }
            tab(for: tabID)?.buildSummary = BuildSummary(outcome: .succeeded, duration: buildResult.finishedAt.timeIntervalSince(buildResult.startedAt), lineCount: tab(for: tabID)?.buildLines.count ?? 0, title: "构建成功", completedAt: buildResult.finishedAt)

            try ensureCurrent(tabID: tabID, job: job)
            setPhase(.resolvingArtifact, message: "正在核验 App 产物…", tabID: tabID, job: job)
            let application = try await inspector.verifyArtifact(from: settings)
            try ensureCurrent(tabID: tabID, job: job)
            tab(for: tabID)?.activeJob?.bundleIdentifier = application.bundleIdentifier
            try await acquireLease(tabID: tabID, job: job, bundleIdentifier: application.bundleIdentifier)

            let bootExecutionID = ExecutionID()
            register(bootExecutionID, tabID: tabID)
            setPhase(.installing, message: "正在准备 iOS \(simulatorDestination.runtimeVersion) 模拟器…", tabID: tabID, job: job)
            try await simulator.boot(simulatorDestination, executionID: bootExecutionID) { [weak self] chunk in
                Task { await self?.appendBuildChunk(chunk, tabID: tabID, job: job) }
            }
            unregister(bootExecutionID, tabID: tabID)
            try ensureCurrent(tabID: tabID, job: job)

            let installExecutionID = ExecutionID()
            register(installExecutionID, tabID: tabID)
            setPhase(.installing, message: "正在安装 \(application.url.lastPathComponent)…", tabID: tabID, job: job)
            try await simulator.install(application: application, destination: simulatorDestination, executionID: installExecutionID) { [weak self] chunk in
                Task { await self?.appendBuildChunk(chunk, tabID: tabID, job: job) }
            }
            unregister(installExecutionID, tabID: tabID)
            try ensureCurrent(tabID: tabID, job: job)
            invalidateLastSuccessfulInstalls(destinationID: job.destination.id, bundleIdentifier: application.bundleIdentifier, except: tabID)
            tab(for: tabID)?.lastSuccessfulInstall = LastSuccessfulInstall(projectID: job.container.id, scheme: job.scheme, configuration: job.configuration, destinationID: job.destination.id, application: application, installedAt: Date())
            try await launchSimulator(tabID: tabID, job: job, application: application, destination: simulatorDestination)
            try? await temporaryDirectories.cleanup(directory, for: job.id)
            tab(for: tabID)?.temporaryDirectory = nil
            tab(for: tabID)?.statusMessage = "运行中 · \(job.destination.name)"
        } catch is CancellationError {
            return
        } catch {
            await failJob(tabID: tabID, job: job, error: error, startedAt: startedAt)
        }
    }

    private func executeQuickRestart(tabID: ProjectID, job: ActiveJob, application: BuiltApplication) async {
        // 真机重启复用安装信息与现有 Console 启动流程，不进入完整构建安装路径。
        if let destination = job.destination.physical { await executePhysicalQuickRestart(tabID: tabID, job: job, destination: destination, application: application); return }
        let startedAt = Date()
        do {
            guard let simulatorDestination = job.destination.simulator else { throw WorkspaceRunnerError.quickRestartUnavailable }
            let report = await toolchainGate.validate()
            guard report.isReady else { throw WorkspaceRunnerError.buildFailed(exitCode: 1, details: report.message) }
            let bootExecutionID = ExecutionID()
            register(bootExecutionID, tabID: tabID)
            setPhase(.preflighting, message: "正在准备 iOS \(simulatorDestination.runtimeVersion) 模拟器…", tabID: tabID, job: job)
            try await simulator.boot(simulatorDestination, executionID: bootExecutionID) { [weak self] chunk in
                Task { await self?.appendBuildChunk(chunk, tabID: tabID, job: job) }
            }
            unregister(bootExecutionID, tabID: tabID)
            guard try await simulator.isInstalled(bundleIdentifier: application.bundleIdentifier, destination: simulatorDestination) else { throw SimulatorAdapterError.appNotInstalled }
            try ensureCurrent(tabID: tabID, job: job)
            try await acquireLease(tabID: tabID, job: job, bundleIdentifier: application.bundleIdentifier)
            try await launchSimulator(tabID: tabID, job: job, application: application, destination: simulatorDestination)
            tab(for: tabID)?.statusMessage = "运行中 · 快速重启"
        } catch is CancellationError {
            return
        } catch {
            await failJob(tabID: tabID, job: job, error: error, startedAt: startedAt)
        }
    }

    private func launchSimulator(tabID: ProjectID, job: ActiveJob, application: BuiltApplication, destination: SimulatorDestination) async throws {
        try ensureCurrent(tabID: tabID, job: job)
        setPhase(.preparingLogs, message: "正在连接控制台日志…", tabID: tabID, job: job)
        let consoleExecutionID = ExecutionID()
        let consoleFramer = UTF8LineFramer()
        register(consoleExecutionID, tabID: tabID)
        tab(for: tabID)?.consoleSourceState = .connecting
        let consoleSpec = await simulator.launchConsoleSpec(bundleIdentifier: application.bundleIdentifier, destination: destination, executionID: consoleExecutionID, waitForDebugger: job.autoAttachDebugger)
        try ensureCurrent(tabID: tabID, job: job)
        tab(for: tabID)?.activeJob?.iosCrashLaunch = IOSCrashLaunch(destination: job.destination, bundleIdentifier: application.bundleIdentifier, executableName: application.executableName, startedAt: Date())
        Task { [weak self] in
            guard let self else { return }
            var consoleErrorMessage: String?
            do {
                _ = try await self.supervisor.run(consoleSpec) { [weak self] chunk in
                    Task { let lines = await consoleFramer.append(chunk.data); await self?.appendConsoleLines(lines, tabID: tabID, job: job) }
                }
                if let tail = await consoleFramer.finish() { self.appendConsoleLines([tail], tabID: tabID, job: job) }
            } catch {
                consoleErrorMessage = error.localizedDescription
            }
            // Console 结束时立即发布已收到的尾部，不必再等待合并窗口。
            self.flushRuntimeLogs(tabID: tabID, job: job)
            self.unregister(consoleExecutionID, tabID: tabID)
            await self.reconcileSimulatorConsoleExit(tabID: tabID, job: job, destination: destination, message: consoleErrorMessage)
        }

        setPhase(.launching, message: "正在确认 App 进程…", tabID: tabID, job: job)
        var processIdentifier: Int32?
        for _ in 0..<120 {
            try Task.checkCancellation()
            try ensureCurrent(tabID: tabID, job: job)
            do {
                processIdentifier = try await simulator.processIdentifier(bundleIdentifier: application.bundleIdentifier, destination: destination)
                break
            } catch SimulatorAdapterError.processIdentityUnavailable {
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        guard let processIdentifier else { throw SimulatorAdapterError.processIdentityUnavailable }
        try ensureCurrent(tabID: tabID, job: job)
        tab(for: tabID)?.activeJob?.processIdentifier = processIdentifier
        if job.autoAttachDebugger {
            try await attachDebugger(tabID: tabID, job: job, processIdentifier: processIdentifier)
        }
        tab(for: tabID)?.appProcessState = .running
        tab(for: tabID)?.consoleSourceState = .streaming

        let logExecutionID = ExecutionID()
        let logFramer = UTF8LineFramer()
        register(logExecutionID, tabID: tabID)
        tab(for: tabID)?.unifiedSourceState = .connecting
        let logSpec = await simulator.unifiedLogSpec(processIdentifier: processIdentifier, destination: destination, executionID: logExecutionID)
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.supervisor.run(logSpec) { [weak self] chunk in
                    Task { let lines = await logFramer.append(chunk.data); await self?.appendUnifiedLines(lines, receivedAt: chunk.receivedAt, tabID: tabID, job: job) }
                }
                if let tail = await logFramer.finish() { self.appendUnifiedLines([tail], receivedAt: Date(), tabID: tabID, job: job) }
            } catch {
                self.markUnifiedLogEnded(tabID: tabID, job: job, message: error.localizedDescription)
            }
            self.flushRuntimeLogs(tabID: tabID, job: job)
            self.unregister(logExecutionID, tabID: tabID)
            self.markUnifiedLogEnded(tabID: tabID, job: job, message: nil)
        }
        try await Task.sleep(for: .milliseconds(350))
        if await supervisor.isRunning(logExecutionID) {
            tab(for: tabID)?.unifiedSourceState = .streaming
        } else {
            tab(for: tabID)?.unifiedSourceState = .degraded
        }
        setPhase(.running, message: "运行中 · \(application.url.deletingPathExtension().lastPathComponent)", tabID: tabID, job: job)
        let processMonitorTask = Task { [weak self] in
            guard let self else { return }
            await self.monitorSimulatorProcess(tabID: tabID, job: job, destination: destination, expectedProcessIdentifier: processIdentifier)
        }
        tab(for: tabID)?.processMonitorTask = processMonitorTask
    }

    // MARK: - Physical-device Run and Quick Restart

    // 重新读取真机安装路径和版本，持有设备租约后停止唯一旧进程，再为本轮建立 Console 与进程身份。
    private func executePhysicalQuickRestart(tabID: ProjectID, job: ActiveJob, destination: PhysicalDeviceDestination, application: BuiltApplication) async { let startedAt = Date(); do { try ensureCurrent(tabID: tabID, job: job); let report = await toolchainGate.validate(); guard report.isReady else { throw WorkspaceRunnerError.buildFailed(exitCode: 1, details: report.message) }; setPhase(.preflighting, message: "正在核对真机与已安装 App…", tabID: tabID, job: job); try await physicalDevice.validateSelectedDestination(destination); try ensureCurrent(tabID: tabID, job: job); let installed = try await physicalDevice.installedApplication(bundleIdentifier: application.bundleIdentifier, executableName: application.executableName, destination: destination); try ensureCurrent(tabID: tabID, job: job); guard installed.version == application.version, installed.buildVersion == application.buildVersion else { tab(for: tabID)?.lastSuccessfulInstall = nil; throw WorkspaceRunnerError.quickRestartUnavailable }; let directory = try await temporaryDirectories.create(for: job.id); tab(for: tabID)?.temporaryDirectory = directory; try ensureCurrent(tabID: tabID, job: job); try await acquireLease(tabID: tabID, job: job, bundleIdentifier: application.bundleIdentifier); try ensureCurrent(tabID: tabID, job: job); setPhase(.preflighting, message: "正在停止真机上的已有 App…", tabID: tabID, job: job); try await physicalDevice.stopExistingApplicationIfRunning(application: installed, destination: destination, launchGeneration: job.generation, terminateJSONURL: directory.appendingPathComponent("Preflight-Terminate.json")); try ensureCurrent(tabID: tabID, job: job); try await launchPhysical(tabID: tabID, job: job, destination: destination, application: installed, directory: directory); setPhase(.running, message: "运行中 · 快速重启 · \(destination.name)", tabID: tabID, job: job) } catch is CancellationError { return } catch { if case PhysicalDeviceAdapterError.appNotInstalled = error { tab(for: tabID)?.lastSuccessfulInstall = nil }; await failJob(tabID: tabID, job: job, error: error, startedAt: startedAt) } }

    // 读取当前 Scheme 的身份后查询真机；无需本地构建产物，也不校验源码版本或执行安装。
    private func executePhysicalInstalledLaunch(tabID: ProjectID, job: ActiveJob) async { let startedAt = Date(); do { try ensureCurrent(tabID: tabID, job: job); guard let destination = job.destination.physical else { throw WorkspaceRunnerError.invalidSelection }; let report = await toolchainGate.validate(); guard report.isReady else { throw ProjectInspectionError.metadataFailed(report.message) }; try ensureCurrent(tabID: tabID, job: job); setPhase(.preflighting, message: "正在核对真机与当前 Scheme…", tabID: tabID, job: job); try await physicalDevice.validateSelectedDestination(destination); try ensureCurrent(tabID: tabID, job: job); let settings = try await inspector.loadBuildSettings(for: job.container, scheme: job.scheme, configuration: job.configuration, destination: destination); try ensureCurrent(tabID: tabID, job: job); setPhase(.preflighting, message: "正在查询真机上已安装的 App…", tabID: tabID, job: job); let installed = try await physicalDevice.installedApplication(bundleIdentifier: settings.bundleIdentifier, executableName: settings.executableName, destination: destination); try ensureCurrent(tabID: tabID, job: job); tab(for: tabID)?.activeJob?.bundleIdentifier = installed.bundleIdentifier; let directory = try await temporaryDirectories.create(for: job.id); tab(for: tabID)?.temporaryDirectory = directory; try ensureCurrent(tabID: tabID, job: job); try await acquireLease(tabID: tabID, job: job, bundleIdentifier: installed.bundleIdentifier); try ensureCurrent(tabID: tabID, job: job); setPhase(.preflighting, message: "正在停止真机上的已有 App…", tabID: tabID, job: job); try await physicalDevice.stopExistingApplicationIfRunning(application: installed, destination: destination, launchGeneration: job.generation, terminateJSONURL: directory.appendingPathComponent("Preflight-Terminate.json")); try ensureCurrent(tabID: tabID, job: job); try await launchPhysical(tabID: tabID, job: job, destination: destination, application: installed, directory: directory); setPhase(.running, message: "运行中 · 已安装应用 · \(destination.name)", tabID: tabID, job: job) } catch is CancellationError { return } catch { await failJob(tabID: tabID, job: job, error: error, startedAt: startedAt) } }

    private func executePhysicalRun(tabID: ProjectID, job: ActiveJob, destination: PhysicalDeviceDestination) async {
        let startedAt = Date()
        do {
            try ensureCurrent(tabID: tabID, job: job)
            let report = await toolchainGate.validate()
            guard report.isReady else { throw WorkspaceRunnerError.buildFailed(exitCode: 1, details: report.message) }
            setPhase(.preflighting, message: "正在核对真机…", tabID: tabID, job: job)
            try await physicalDevice.validateSelectedDestination(destination)
            try ensureCurrent(tabID: tabID, job: job)

            // 真机 Run 使用当前设备读取 iphoneos Build Settings，并构建签名 App。
            setPhase(.building, message: "正在读取真机构建设置…", tabID: tabID, job: job)
            let settings = try await inspector.loadBuildSettings(for: job.container, scheme: job.scheme, configuration: job.configuration, destination: destination)
            try ensureCurrent(tabID: tabID, job: job)
            let directory = try await temporaryDirectories.create(for: job.id)
            tab(for: tabID)?.temporaryDirectory = directory

            let buildExecutionID = ExecutionID()
            register(buildExecutionID, tabID: tabID)
            let destinationValue = "platform=iOS,id=\(destination.id)"
            let resultBundleURL = directory.appendingPathComponent("Build.xcresult", isDirectory: true)
            let arguments = ["xcodebuild"] + job.container.xcodebuildArguments + ["-scheme", job.scheme, "-configuration", job.configuration, "-destination", destinationValue, "-resultBundlePath", resultBundleURL.path, "-hideShellScriptEnvironment", "build"]
            let buildSpec = CommandSpec(id: buildExecutionID, label: "Physical Build", executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments, environment: CommandEnvironment.make(), currentDirectoryURL: job.container.url.deletingLastPathComponent())
            let buildFramer = UTF8LineFramer()
            setPhase(.building, message: "正在为 \(destination.name) 构建 \(job.scheme)…", tabID: tabID, job: job)
            let buildResult = try await runObservedBuild(buildSpec, directory: directory, framer: buildFramer, tabID: tabID, job: job)
            unregister(buildExecutionID, tabID: tabID)
            if let tail = await buildFramer.finish() { appendBuildLines([tail], stream: .stdout, tabID: tabID, job: job) }
            // 真机同样先复验旧构建是否已被重新 Run 取消，再发布结果。
            try ensureCurrent(tabID: tabID, job: job)
            // 编译失败直接展示诊断面板，并优先报告首条真实 error；无诊断时保留原始 stderr。
            guard buildResult.exitCode == 0 else {
                let tab = tab(for: tabID)
                tab?.showBuildPane = true
                let diagnostic = tab?.buildDiagnostics.first { $0.severity == .error }
                let details = diagnostic.map { "\($0.location)：\($0.message)" } ?? String(buildResult.stderrText.trimmingCharacters(in: .whitespacesAndNewlines).suffix(2_000))
                throw WorkspaceRunnerError.buildFailed(exitCode: buildResult.exitCode, details: details)
            }
            tab(for: tabID)?.buildSummary = BuildSummary(outcome: .succeeded, duration: buildResult.finishedAt.timeIntervalSince(buildResult.startedAt), lineCount: tab(for: tabID)?.buildLines.count ?? 0, title: "构建成功", completedAt: buildResult.finishedAt)

            try ensureCurrent(tabID: tabID, job: job)
            setPhase(.resolvingArtifact, message: "正在核验真机 App 产物…", tabID: tabID, job: job)
            let builtApplication = try await inspector.verifyArtifact(from: settings)
            tab(for: tabID)?.activeJob?.bundleIdentifier = builtApplication.bundleIdentifier
            try await acquireLease(tabID: tabID, job: job, bundleIdentifier: builtApplication.bundleIdentifier)

            // 覆盖安装前仅停止唯一且安装路径精确匹配的旧进程；未安装时直接继续。
            do {
                let existingApplication = try await physicalDevice.installedApplication(bundleIdentifier: builtApplication.bundleIdentifier, executableName: builtApplication.executableName, destination: destination)
                setPhase(.preflighting, message: "正在停止真机上的已有 App…", tabID: tabID, job: job)
                try await physicalDevice.stopExistingApplicationIfRunning(application: existingApplication, destination: destination, launchGeneration: job.generation, terminateJSONURL: directory.appendingPathComponent("Preflight-Terminate.json"))
            } catch PhysicalDeviceAdapterError.appNotInstalled {
                // 首次安装没有旧进程需要停止。
            }

            try ensureCurrent(tabID: tabID, job: job)
            let installExecutionID = ExecutionID()
            register(installExecutionID, tabID: tabID)
            setPhase(.installing, message: "正在安装 \(builtApplication.url.lastPathComponent) 到 \(destination.name)…", tabID: tabID, job: job)
            try await physicalDevice.install(application: builtApplication, destination: destination, jsonURL: directory.appendingPathComponent("Install.json"), executionID: installExecutionID) { [weak self] chunk in
                Task { await self?.appendBuildChunk(chunk, tabID: tabID, job: job) }
            }
            unregister(installExecutionID, tabID: tabID)

            try ensureCurrent(tabID: tabID, job: job)
            let installedApplication = try await physicalDevice.installedApplication(bundleIdentifier: builtApplication.bundleIdentifier, executableName: builtApplication.executableName, destination: destination)
            invalidateLastSuccessfulInstalls(destinationID: job.destination.id, bundleIdentifier: builtApplication.bundleIdentifier, except: tabID)
            // 成功安装并查询到 App 后记录本次产物，即使锁屏导致首次启动失败也可解锁后 Restart。
            tab(for: tabID)?.lastSuccessfulInstall = LastSuccessfulInstall(projectID: job.container.id, scheme: job.scheme, configuration: job.configuration, destinationID: job.destination.id, application: builtApplication, installedAt: Date())
            let localExecutable = builtApplication.url.appendingPathComponent(builtApplication.executableName)
            try await launchPhysical(tabID: tabID, job: job, destination: destination, application: installedApplication, directory: directory, localExecutable: localExecutable)
            tab(for: tabID)?.statusMessage = "运行中 · \(destination.name)"
        } catch is CancellationError {
            return
        } catch {
            await failJob(tabID: tabID, job: job, error: error, startedAt: startedAt)
        }
    }

    private func launchPhysical(tabID: ProjectID, job: ActiveJob, destination: PhysicalDeviceDestination, application: PhysicalInstalledApplication, directory: URL, localExecutable: URL? = nil) async throws {
        try ensureCurrent(tabID: tabID, job: job)
        setPhase(.preparingLogs, message: "正在连接真机控制台日志…", tabID: tabID, job: job)
        let consoleExecutionID = ExecutionID()
        let launchJSONURL = directory.appendingPathComponent("Launch.json")
        // 每次启动独立清空错误，旧作业回调通过作业身份和阶段校验隔离。
        tab(for: tabID)?.physicalLaunchError = nil
        register(consoleExecutionID, tabID: tabID)
        tab(for: tabID)?.appProcessState = .launching
        tab(for: tabID)?.consoleSourceState = .connecting
        tab(for: tabID)?.unifiedSourceState = .disabled
        let consoleSpec = await physicalDevice.launchConsoleSpec(bundleIdentifier: application.bundleIdentifier, destination: destination, jsonURL: launchJSONURL, executionID: consoleExecutionID, waitForDebugger: job.autoAttachDebugger)
        try ensureCurrent(tabID: tabID, job: job)
        guard let tab = tab(for: tabID) else {
            throw WorkspaceRunnerError.staleJob
        }
        let route = PhysicalRunLogRoute(bundleID: application.bundleIdentifier)
        tab.physicalLogRoute = route
        updateTailoMonitoring()
        let executableName = URL(fileURLWithPath: application.installedExecutablePath).lastPathComponent
        tab.activeJob?.iosCrashLaunch = IOSCrashLaunch(destination: job.destination, bundleIdentifier: application.bundleIdentifier, executableName: executableName, startedAt: Date(), installedExecutablePath: application.installedExecutablePath)
        tab.physicalConsoleTask = Task { [weak self, weak tab] in
            guard let self, let tab else {
                return
            }
            var consoleErrorMessage: String?
            // Console 结束时同时记录启动失败，不能仅走 running 阶段的退出对账。
            var launchError: Error?
            do {
                let result = try await self.streamCommandLines(consoleSpec) { [weak self] lines, _, receivedAt in
                    self?.appendPhysicalConsole(lines, receivedAt: receivedAt, tabID: tabID, job: job)
                }
                // 非零退出优先传递真实原因，避免继续等待不存在的 App 进程。
                if result.exitCode != 0 { launchError = PhysicalDeviceAdapterError.launchFailure(from: result); consoleErrorMessage = launchError?.localizedDescription } else if !Self.isParseableJSONObject(at: launchJSONURL) { consoleErrorMessage = "Launch JSON unavailable" }
            } catch {
                consoleErrorMessage = error.localizedDescription
                // 命令本身无法启动时也结束进程等待。
                launchError = error
            }
            // 用户停止、新作业和已运行的 Console 退出均不回写启动错误；锁屏拒绝明确表示没有启动。
            guard tab.physicalLogRoute === route, tab.activeJob?.id == job.id else {
                return
            }
            route.consoleAvailable = false
            tab.physicalConsoleTask = nil
            if let launchError, tab.runPhase == .launching {
                tab.physicalLaunchError = launchError
                if let physicalError = launchError as? PhysicalDeviceAdapterError, case .deviceLocked = physicalError {
                    tab.appProcessState = .notRunning
                }
            }
            self.flushRuntimeLogs(tabID: tabID, job: job)
            self.unregister(consoleExecutionID, tabID: tabID)
            await self.reconcilePhysicalConsoleExit(tabID: tabID, job: job, message: consoleErrorMessage)
        }

        setPhase(.launching, message: "正在确认真机 App 进程…", tabID: tabID, job: job)
        let deadline = Date().addingTimeInterval(30)
        var process: PhysicalProcessIdentity?
        while Date() < deadline {
            try Task.checkCancellation()
            try ensureCurrent(tabID: tabID, job: job)
            // 启动命令失败后优先报告原因，不再等到 30 秒身份超时。
            if let error = tab.physicalLaunchError { throw error }
            do {
                process = try await physicalDevice.processIdentity(application: application, destination: destination)
                break
            } catch PhysicalDeviceAdapterError.processIdentityUnavailable {
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        try ensureCurrent(tabID: tabID, job: job)
        // 进程查询挂起期间也可能收到失败回调，在建立所有权或报超时前再次核对。
        if let error = tab.physicalLaunchError { throw error }
        guard let process else { throw PhysicalDeviceAdapterError.processIdentityUnavailable }
        let ownership = PhysicalAppOwnership(deviceID: destination.id, bundleIdentifier: application.bundleIdentifier, installedAppURLPrefix: application.installedURLPrefix, installedExecutablePath: application.installedExecutablePath, process: process, launchGeneration: job.generation)
        tab.activeJob?.processIdentifier = process.processIdentifier
        tab.activeJob?.physicalOwnership = ownership
        routePendingTailoLogs()
        if job.autoAttachDebugger {
            try await attachDebugger(tabID: tabID, job: job, processIdentifier: process.processIdentifier, localExecutable: localExecutable)
        }
        tab.appProcessState = .running
        setPhase(.running, message: "运行中 · \(destination.name)", tabID: tabID, job: job)
        if route.tailoDisconnectedAt != nil {
            waitForTailoReconnect(tab, route: route)
        } else if route.source == .waiting && tailoDevice?.id != destination.id {
            selectPhysicalConsole(tab, route: route)
        } else {
            waitForInitialTailo(tab, route: route)
        }
        let processMonitorTask = Task { [weak self] in
            guard let self else { return }
            await self.monitorPhysicalProcess(tabID: tabID, job: job, ownership: ownership)
        }
        tab.processMonitorTask = processMonitorTask
    }

    private func attachDebugger(tabID: ProjectID, job: ActiveJob, processIdentifier: Int32, localExecutable: URL? = nil) async throws {
        try ensureCurrent(tabID: tabID, job: job)
        guard let directory = tab(for: tabID)?.temporaryDirectory else {
            throw IOSLiveDebuggerError.attachFailed("本次运行的暂存目录不可用。")
        }
        setPhase(.launching, message: "正在附加 LLDB…", tabID: tabID, job: job)
        let debugger = IOSLiveDebugger(directory: directory)
        let executionID = ExecutionID()
        let spec = try debugger.command(destination: job.destination, processIdentifier: processIdentifier, executionID: executionID, localExecutable: localExecutable)
        register(executionID, tabID: tabID)
        var exitDetails: String?
        let debuggerTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            defer {
                self.unregister(executionID, tabID: tabID)
            }
            do {
                let result = try await self.supervisor.run(spec)
                let diagnostic = result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
                let details = diagnostic.isEmpty ? "LLDB 已退出（exit \(result.exitCode)）。" : String(diagnostic.suffix(2_000))
                exitDetails = details
                if result.exitCode != 0, let tab = self.tab(for: tabID), tab.activeJob?.id == job.id, tab.runPhase == .running {
                    self.appendDebuggerLog("LLDB 会话已结束 · \(details)", level: .warning, to: tab)
                }
            } catch {
                exitDetails = error.localizedDescription
            }
        }

        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while ContinuousClock.now < deadline {
                try ensureCurrent(tabID: tabID, job: job)
                if debugger.isAttached, let tab = tab(for: tabID) {
                    appendDebuggerLog("LLDB 已附加 · PID \(processIdentifier)", level: .notice, to: tab)
                    return
                }
                if let exitDetails {
                    throw IOSLiveDebuggerError.attachFailed(exitDetails)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw IOSLiveDebuggerError.attachFailed("等待 PID \(processIdentifier) 超时。")
        } catch {
            debuggerTask.cancel()
            throw error
        }
    }

    private func appendDebuggerLog(_ message: String, level: RuntimeLogLevel, to tab: ProjectTabModel) {
        appendRuntimeEntry(RuntimeLogEntry(id: tab.nextLogSequence, timestamp: Date(), level: level, source: .system, subsystem: "LLDB", category: level == .fault ? "崩溃堆栈" : "调试", process: tab.activeJob?.iosCrashLaunch?.executableName ?? "", thread: "", message: message), to: tab)
    }

    @discardableResult
    private func appendLiveBacktrace(tab: ProjectTabModel, job: ActiveJob) -> Bool {
        guard job.autoAttachDebugger, tab.activeJob?.id == job.id, let processIdentifier = tab.activeJob?.processIdentifier,
              let directory = tab.temporaryDirectory, let backtrace = IOSLiveDebugger(directory: directory).backtrace, !backtrace.isEmpty else {
            return false
        }
        appendDebuggerLog("LLDB 崩溃堆栈 · PID \(processIdentifier)\n\(backtrace)", level: .fault, to: tab)
        return true
    }

    private func acquireLease(tabID: ProjectID, job: ActiveJob, bundleIdentifier: String) async throws {
        let key = DestinationLeaseKey(destinationID: job.destination.id, bundleIdentifier: bundleIdentifier)
        let owner = DestinationLeaseOwner(projectID: tabID, jobID: job.id, generation: job.generation)
        try await registry.acquire(key: key, owner: owner)
        guard let tab = tab(for: tabID), tab.activeJob?.id == job.id else {
            await registry.release(key: key, owner: owner)
            throw WorkspaceRunnerError.staleJob
        }
        tab.leaseKey = key
        tab.leaseOwner = owner
    }

    private func stopActiveJob(_ tabID: ProjectID, finalOutcome: RunOutcome?, stopApplication: Bool = true) async {
        guard let tab = tab(for: tabID), let job = tab.activeJob else { return }
        // 退出等待已开始的停止完成，复用其结果，避免同时释放租约或删除临时目录。
        if tab.runPhase == .stopping { while tab.activeJob?.id == job.id && tab.runPhase == .stopping { try? await Task.sleep(for: .milliseconds(50)) }; return }
        tab.runPhase = .stopping
        tab.statusMessage = "正在停止…"
        tab.processMonitorTask?.cancel()
        tab.processMonitorTask = nil
        let stoppingTask = tab.orchestrationTask
        tab.orchestrationTask?.cancel()
        tab.orchestrationTask = nil
        let physicalStopError = !stopApplication || (job.destination.physical == nil && job.destination.android == nil) ? nil : await stopOwnedApplication(tab: tab, job: job)
        let executionIDs = tab.activeExecutionIDs
        await supervisor.cancelAll(executionIDs)
        // Android 解码队列排空后再封存，避免退出时丢失管道尾部输出。
        if job.destination.android != nil {
            await stoppingTask?.value
        }
        await tab.physicalConsoleTask?.value
        if !stopApplication, let key = tab.leaseKey, let owner = tab.leaseOwner {
            await registry.release(key: key, owner: owner)
        }
        let simulatorStopError = job.destination.simulator == nil ? nil : await stopOwnedApplication(tab: tab, job: job)
        let stopError = physicalStopError ?? simulatorStopError
        appendLiveBacktrace(tab: tab, job: job)
        if let directory = tab.temporaryDirectory { try? await temporaryDirectories.cleanup(directory, for: job.id) }
        tab.activeExecutionIDs.removeAll()
        tab.temporaryDirectory = nil
        tab.leaseKey = nil
        tab.leaseOwner = nil
        // 停止完成前提交本轮余下日志，再撤销作业身份以拒绝旧回调。
        finishPhysicalLogRoute(tab)
        flushRuntimeLogs(tab)
        tab.activeJob = nil
        tab.appProcessState = !stopApplication || job.androidLogsOnly ? .unknown : (stopError == nil ? .notRunning : .stateUnknown)
        tab.consoleSourceState = .stopped
        tab.unifiedSourceState = .stopped
        tab.runPhase = .finished
        tab.runEndedAt = Date()
        tab.runOutcome = stopError == nil ? finalOutcome : .failed
        tab.errorMessage = stopError?.localizedDescription
        tab.statusMessage = stopError == nil ? (finalOutcome == .cancelled ? "已取消" : "已停止，可以重新运行") : "停止未确认 · \(stopError?.localizedDescription ?? "未知错误")"
        if !stopApplication || job.androidLogsOnly {
            tab.statusMessage = "日志已断开"
        }
        logArchive.finish(job.id.rawValue, status: tab.statusMessage)
        if job.destination.android != nil {
            updateAndroidLogMonitoring()
        }
    }

    private func failJob(tabID: ProjectID, job: ActiveJob, error: Error, startedAt: Date) async {
        // 取消旧任务时由停止流程负责清理，避免命令退出错误再次进入失败清理。
        guard !Task.isCancelled, let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.runPhase != .stopping else { return }
        let failedLaunch = tab.runPhase == .launching && Self.mayHaveCrashedOnLaunch(error) ? tab.activeJob?.iosCrashLaunch : nil
        let failureObservedAt = Date()
        if failedLaunch != nil {
            tab.runPhase = .stopping
        }
        tab.processMonitorTask?.cancel()
        tab.processMonitorTask = nil
        let physicalStopError = job.destination.physical == nil && job.destination.android == nil ? nil : await stopOwnedApplication(tab: tab, job: job)
        let executionIDs = tab.activeExecutionIDs
        await supervisor.cancelAll(executionIDs)
        await tab.physicalConsoleTask?.value
        let simulatorStopError = job.destination.simulator == nil ? nil : await stopOwnedApplication(tab: tab, job: job)
        let stopError = physicalStopError ?? simulatorStopError
        appendLiveBacktrace(tab: tab, job: job)
        if let directory = tab.temporaryDirectory { try? await temporaryDirectories.cleanup(directory, for: job.id) }
        tab.activeExecutionIDs.removeAll()
        tab.temporaryDirectory = nil
        tab.leaseKey = nil
        tab.leaseOwner = nil
        finishPhysicalLogRoute(tab)
        flushRuntimeLogs(tab)
        tab.activeJob = nil
        tab.runPhase = .finished
        tab.runEndedAt = Date()
        tab.runOutcome = .failed
        let physicalStateUnknown = (job.destination.physical != nil && (tab.appProcessState == .launching || Self.isUncertainPhysicalProcessError(error))) || (job.destination.android != nil && tab.appProcessState == .launching)
        tab.appProcessState = job.androidLogsOnly ? .unknown : (stopError == nil && !physicalStateUnknown ? .notRunning : .stateUnknown)
        tab.consoleSourceState = .stopped
        tab.unifiedSourceState = .stopped
        tab.errorMessage = stopError.map { "\(error.localizedDescription)\n\($0.localizedDescription)" } ?? error.localizedDescription
        tab.statusMessage = "失败"
        tab.showBuildPane = !job.androidLogsOnly
        // 构建成功摘要可能已自动隐藏，后续安装或运行失败仍需显示错误摘要。
        tab.showBuildSummary = true
        if !job.androidLogsOnly {
            tab.buildSummary = BuildSummary(outcome: .failed, duration: Date().timeIntervalSince(startedAt), lineCount: tab.buildLines.count, title: "运行失败", completedAt: Date())
        }
        let failureStatus = "失败：\(tab.lastRunError ?? error.localizedDescription)"
        if let failedLaunch {
            checkCrashReport(tab: tab, job: job, launch: failedLaunch, processIdentifier: nil, exitedAt: failureObservedAt, fallbackStatus: failureStatus)
        } else {
            logArchive.finish(job.id.rawValue, status: failureStatus)
        }
        if job.destination.android != nil {
            updateAndroidLogMonitoring()
        }
    }

    private static func mayHaveCrashedOnLaunch(_ error: Error) -> Bool {
        if let physicalError = error as? PhysicalDeviceAdapterError {
            switch physicalError {
            case .processIdentityUnavailable, .launchFailed:
                return true
            default:
                return false
            }
        }
        if let simulatorError = error as? SimulatorAdapterError, case .processIdentityUnavailable = simulatorError {
            return true
        }
        return false
    }

    private func stopOwnedApplication(tab: ProjectTabModel, job: ActiveJob) async -> Error? {
        guard let key = tab.leaseKey, let owner = tab.leaseOwner, await registry.owns(key: key, owner: owner) else { return nil }
        var stopError: Error?
        if let simulatorDestination = job.destination.simulator {
            do { try await simulator.terminate(bundleIdentifier: key.bundleIdentifier, destination: simulatorDestination) } catch { stopError = error }
        } else if let destination = job.destination.android {
            do {
                if let expected = tab.activeJob?.androidProcess {
                    if let current = try await android.processIdentity(package: key.bundleIdentifier, destination: destination) {
                        guard current == expected else {
                            throw AndroidRunnerError(message: "Android 进程已被替换，已拒绝停止其他运行。")
                        }
                        _ = try await android.query(["shell", "am", "force-stop", key.bundleIdentifier], destination: destination)
                        guard try await android.processIdentity(package: key.bundleIdentifier, destination: destination) == nil else {
                            throw AndroidRunnerError(message: "Android 应用停止后仍存在进程。")
                        }
                    }
                } else if tab.appProcessState == .launching {
                    throw AndroidRunnerError(message: "Android 启动尚未取得进程身份，请检查设备后刷新。")
                }
            } catch {
                stopError = error
            }
        } else if job.destination.physical != nil {
            if let ownership = tab.activeJob?.physicalOwnership, ownership.launchGeneration == job.generation, let directory = tab.temporaryDirectory {
                do { try await physicalDevice.stop(ownership: ownership, terminateJSONURL: directory.appendingPathComponent("Terminate.json")) } catch { stopError = error }
            } else if tab.appProcessState == .launching {
                // 未取得身份与已取得身份后发生变化是两种不同情况。
                stopError = PhysicalDeviceAdapterError.stopIdentityUnavailable
            }
        }
        await registry.release(key: key, owner: owner)
        return stopError
    }

    private func monitorSimulatorProcess(tabID: ProjectID, job: ActiveJob, destination: SimulatorDestination, expectedProcessIdentifier: Int32) async {
        var consecutiveMissingCount = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled, let currentTab = tab(for: tabID), currentTab.activeJob?.id == job.id, currentTab.activeJob?.generation == job.generation, currentTab.runPhase == .running else { return }
            do {
                let currentProcessIdentifier = try await simulator.processIdentifier(bundleIdentifier: currentTab.activeJob?.bundleIdentifier ?? "", destination: destination)
                consecutiveMissingCount = 0
                guard currentProcessIdentifier == expectedProcessIdentifier else {
                    await finishObservedProcess(tabID: tabID, job: job, expectedProcessIdentifier: expectedProcessIdentifier, state: .stateUnknown, message: "进程身份已变化，已跳过停止")
                    return
                }
            } catch SimulatorAdapterError.processIdentityUnavailable {
                consecutiveMissingCount += 1
                if consecutiveMissingCount >= 2 {
                    await finishObservedProcess(tabID: tabID, job: job, expectedProcessIdentifier: expectedProcessIdentifier, state: .exited, message: "已退出")
                    return
                }
            } catch {
                guard let current = tab(for: tabID), current.activeJob?.id == job.id else { return }
                current.appProcessState = .stateUnknown
                current.statusMessage = "进程状态未知 · \(error.localizedDescription)"
                return
            }
        }
    }

    private func monitorPhysicalProcess(tabID: ProjectID, job: ActiveJob, ownership: PhysicalAppOwnership) async {
        var consecutiveMissingCount = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled, let currentTab = tab(for: tabID), currentTab.activeJob?.id == job.id, currentTab.activeJob?.generation == job.generation, currentTab.runPhase == .running else { return }
            do {
                switch try await physicalDevice.ownershipState(ownership) {
                case .owned:
                    consecutiveMissingCount = 0
                case .absent:
                    consecutiveMissingCount += 1
                    if consecutiveMissingCount >= 2 {
                        await finishObservedProcess(tabID: tabID, job: job, expectedProcessIdentifier: ownership.process.processIdentifier, state: .exited, message: "已退出")
                        return
                    }
                case .lost:
                    await finishObservedProcess(tabID: tabID, job: job, expectedProcessIdentifier: ownership.process.processIdentifier, state: .stateUnknown, message: "进程身份已变化，已跳过停止")
                    return
                }
            } catch {
                guard let current = tab(for: tabID), current.activeJob?.id == job.id else { return }
                current.appProcessState = .stateUnknown
                current.statusMessage = "真机进程状态未知"
                return
            }
        }
    }

    private func finishObservedProcess(tabID: ProjectID, job: ActiveJob, expectedProcessIdentifier: Int32, state: AppProcessState, message: String) async {
        guard !Task.isCancelled, let tab = tab(for: tabID), let active = tab.activeJob, active.id == job.id, active.generation == job.generation, active.processIdentifier == expectedProcessIdentifier, tab.runPhase == .running else {
            return
        }
        // 退出监视与 Console 回调共用结束入口，先接管收尾再释放资源。
        tab.runPhase = .stopping
        let exitedAt = Date()
        tab.processMonitorTask?.cancel()
        tab.processMonitorTask = nil
        let endingTask = job.destination.android == nil ? nil : tab.orchestrationTask
        endingTask?.cancel()
        let executionIDs = tab.activeExecutionIDs
        await supervisor.cancelAll(executionIDs)
        await endingTask?.value
        await tab.physicalConsoleTask?.value
        if let key = tab.leaseKey, let owner = tab.leaseOwner, await registry.owns(key: key, owner: owner) { await registry.release(key: key, owner: owner) }
        let hasLiveBacktrace = appendLiveBacktrace(tab: tab, job: job)
        if let directory = tab.temporaryDirectory { try? await temporaryDirectories.cleanup(directory, for: job.id) }
        tab.activeExecutionIDs.removeAll()
        tab.temporaryDirectory = nil
        tab.leaseKey = nil
        tab.leaseOwner = nil
        finishPhysicalLogRoute(tab)
        flushRuntimeLogs(tab)
        tab.activeJob = nil
        tab.appProcessState = state
        tab.consoleSourceState = .stopped
        tab.unifiedSourceState = .stopped
        tab.runPhase = .finished
        tab.runEndedAt = exitedAt
        tab.runOutcome = state == .exited && !hasLiveBacktrace ? .succeeded : .failed
        let status = hasLiveBacktrace ? "已崩溃 · 已记录 LLDB 堆栈" : message
        tab.statusMessage = status
        if state == .exited || hasLiveBacktrace, let launch = active.iosCrashLaunch {
            checkCrashReport(tab: tab, job: job, launch: launch, processIdentifier: expectedProcessIdentifier, exitedAt: exitedAt, fallbackStatus: status, hasLiveBacktrace: hasLiveBacktrace)
        } else {
            logArchive.finish(job.id.rawValue, status: status)
        }
    }

    private func checkCrashReport(tab: ProjectTabModel, job: ActiveJob, launch: IOSCrashLaunch, processIdentifier: Int32?, exitedAt: Date, fallbackStatus: String, hasLiveBacktrace: Bool = false) {
        let previousMessage = tab.statusMessage
        let pendingMessage = "\(previousMessage) · 正在检查崩溃报告…"
        let archivedSequence = tab.nextLogSequence
        let runID = job.id.rawValue
        tab.statusMessage = pendingMessage
        if hasLiveBacktrace {
            logArchive.markCrashed(runID, status: fallbackStatus, endedAt: exitedAt)
        }

        // 释放设备后再查报告。若用户已开始下一轮，结果只追加到旧会话。
        crashReportTasks[job.id] = Task { [weak self, weak tab] in
            guard let self else {
                return
            }
            defer {
                self.crashReportTasks.removeValue(forKey: job.id)
            }
            guard let report = await self.crashReports.collect(launch: launch, processIdentifier: processIdentifier, exitedAt: exitedAt, waitForDelayedReport: hasLiveBacktrace), !Task.isCancelled else {
                if let tab, tab.generation == job.generation, tab.statusMessage == pendingMessage {
                    tab.statusMessage = previousMessage
                }
                self.logArchive.finish(runID, status: fallbackStatus, endedAt: exitedAt)
                return
            }

            let reportLocation: String
            do {
                let url = try await self.logArchive.saveCrashReport(report.data, runID: runID)
                reportLocation = "原始报告 \(url.path)"
            } catch {
                reportLocation = "原始报告保存失败 · \(error.localizedDescription)"
            }
            let currentTab = tab.flatMap { $0.generation == job.generation && $0.activeJob == nil && $0.runPhase == .finished ? $0 : nil }
            let status = "已崩溃 · \(report.reason)"
            let message = "崩溃堆栈 · \(report.reason) · PID \(report.processIdentifier)\n\(reportLocation)\n\n\(report.backtrace)"
            let entry = RuntimeLogEntry(id: currentTab?.nextLogSequence ?? archivedSequence, timestamp: report.capturedAt, level: .fault, source: .system, subsystem: "XcodeRunner", category: "崩溃堆栈", process: launch.executableName, thread: "", message: Self.boundedText(message, maximumBytes: 64 * 1_024))
            self.logArchive.appendRuntime(entry, runID: runID)
            if let currentTab {
                self.appendRuntimeEntry(entry, to: currentTab)
                self.flushRuntimeLogs(currentTab)
                currentTab.runOutcome = .failed
                currentTab.statusMessage = status
                if processIdentifier == nil {
                    currentTab.errorMessage = nil
                    currentTab.showBuildPane = false
                }
            }
            self.logArchive.finish(runID, status: status, endedAt: exitedAt)
        }
    }

    private func loadMetadata(for tabID: ProjectID) async {
        guard let tab = tab(for: tabID) else { return }
        if tab.container.kind == .android {
            tab.loadState = .loading
            await syncAndroidStudioConfigurations(tab)
            tab.metadata = ProjectMetadata(name: tab.container.displayName, schemes: [tab.androidConfiguration.task], configurations: ["Android"], targets: [])
            tab.selectedScheme = tab.androidConfiguration.task
            tab.selectedConfiguration = "Android"
            if tab.selectedDestinationID.isEmpty {
                tab.selectedDestinationID = destinationsFor(tab).first?.id ?? ""
            }
            tab.loadState = .ready
            tab.statusMessage = tab.androidConfiguration.packageName.isEmpty ? "请填写 Android 运行配置" : "就绪"
            updateAndroidLogMonitoring()
            persistWorkspace()
            return
        }
        tab.loadState = .loading
        tab.statusMessage = "正在读取工程…"
        do {
            let metadata = try await inspector.loadMetadata(for: tab.container)
            guard let current = self.tab(for: tabID) else { return }
            current.metadata = metadata
            // 首次打开大型 workspace 时优先选择与容器同名的业务 Scheme，避免落到按字母排序的依赖 Scheme。
            current.selectedScheme = metadata.schemes.contains(current.selectedScheme) ? current.selectedScheme : metadata.schemes.first(where: { $0 == metadata.name }) ?? metadata.schemes.first ?? ""
            current.selectedConfiguration = metadata.configurations.contains(current.selectedConfiguration) ? current.selectedConfiguration : metadata.configurations.first(where: { $0 == "Debug" }) ?? metadata.configurations.first ?? ""
            // 新打开项目沿用真机优先规则；设备尚未枚举时留空，等待刷新补齐。
            if current.selectedDestinationID.isEmpty {
                current.selectedDestinationID = defaultDestination(for: current)?.id ?? ""
            }
            updateTailoMonitoring()
            current.loadState = .ready
            current.statusMessage = "就绪"
            persistWorkspace()
        } catch {
            guard let current = self.tab(for: tabID) else { return }
            current.loadState = .invalid
            current.statusMessage = "工程无效"
            current.errorMessage = error.localizedDescription
        }
    }

    private func appendBuildChunk(_ chunk: CommandChunk, tabID: ProjectID, job: ActiveJob) {
        let text = String(decoding: chunk.data, as: UTF8.self)
        appendBuildLines(text.split(whereSeparator: \.isNewline).map(String.init), stream: chunk.stream, tabID: tabID, job: job)
    }

    // 两类设备共用进程局部观察；退出与异常路径都等待观察任务结束，通知不能跨任务/阶段发布。
    private func runObservedBuild(_ spec: CommandSpec, directory: URL, framer: UTF8LineFramer, tabID: ProjectID, job: ActiveJob) async throws -> CommandResult {
        let transport = BuildProgressTransport.prepare(directory: directory, executionID: spec.id)
        let environment = spec.environment.merging(transport?.environment ?? [:]) { _, new in new }
        let observedSpec = CommandSpec(id: spec.id, label: spec.label, executableURL: spec.executableURL, arguments: spec.arguments, environment: environment, currentDirectoryURL: spec.currentDirectoryURL)
        let monitor = Task { [weak self] in
            guard let url = transport?.url else { return }
            while !Task.isCancelled {
                guard let self, let tab = self.tab(for: tabID), tab.activeJob?.id == job.id, tab.activeJob?.generation == job.generation, tab.activeExecutionIDs.contains(spec.id), tab.runPhase == .building else { return }
                if let value = BuildProgressTransport.read(url, executionID: spec.id), value != tab.buildProgress { tab.buildProgress = value }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
        do {
            let result = try await supervisor.run(observedSpec) { [weak self] chunk in Task { let lines = await framer.append(chunk.data); await self?.appendBuildLines(lines, stream: chunk.stream, tabID: tabID, job: job) } }
            monitor.cancel(); await monitor.value
            return result
        } catch { monitor.cancel(); await monitor.value; throw error }
    }

    private func appendBuildLines(_ lines: [String], stream: CommandStream, tabID: ProjectID, job: ActiveJob) {
        guard let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.activeJob?.generation == job.generation else { return }
        appendBuildLines(lines, stream: stream, tab: tab, runID: job.id.rawValue)
    }

    // 设备作业与 Gradle 维护共享日志呈现，磁盘记录仍按各自作业 ID 隔离。
    private func appendBuildLines(_ lines: [String], stream: CommandStream, tab: ProjectTabModel, runID: UUID) {
        let prefix = stream == .stderr ? "stderr │ " : ""
        let boundedLines = lines.filter { !$0.isEmpty }.map { Self.boundedText(prefix + $0, maximumBytes: 64 * 1_024) }
        logArchive.appendBuild(boundedLines, runID: runID)
        tab.appendBuildDiagnostics(boundedLines, firstLine: tab.droppedBuildLineCount + tab.buildLines.count)
        tab.buildLines.append(contentsOf: boundedLines)
        tab.buildPayloadBytes += boundedLines.reduce(0) { $0 + $1.utf8.count }
        while tab.buildLines.count > 50_000 || tab.buildPayloadBytes > 64 * 1_024 * 1_024 {
            let removalCount = min(max(1_000, tab.buildLines.count - 50_000), tab.buildLines.count)
            let removedBytes = tab.buildLines.prefix(removalCount).reduce(0) { $0 + $1.utf8.count }
            tab.buildLines.removeFirst(removalCount)
            tab.buildPayloadBytes = max(0, tab.buildPayloadBytes - removedBytes)
            tab.droppedBuildLineCount += removalCount
        }
        tab.pruneBuildDiagnostics()
    }

    private func appendConsoleLines(_ lines: [String], tabID: ProjectID, job: ActiveJob) {
        guard let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.activeJob?.generation == job.generation else { return }
        for line in lines where !line.isEmpty {
            appendRuntimeEntry(RuntimeLogEntry(id: tab.nextLogSequence, timestamp: Date(), level: .unknown, source: .console, subsystem: "", category: "", process: tab.container.displayName, thread: "", message: line), to: tab)
        }
    }

    private func appendUnifiedLines(_ lines: [String], receivedAt: Date, tabID: ProjectID, job: ActiveJob) {
        guard let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.activeJob?.generation == job.generation else { return }
        for line in lines {
            if let entry = UnifiedLogDecoder.decode(line: line, sequence: tab.nextLogSequence, receivedAt: receivedAt) { appendRuntimeEntry(entry, to: tab) }
        }
    }

    private func appendRuntimeEntry(_ entry: RuntimeLogEntry, to tab: ProjectTabModel, archiveID: UUID? = nil) {
        // 来源只在采集入口补齐，后续刷新、过滤和设备选择都不改变已有日志归属。
        var origin = entry.fileOrigin
        if origin == nil, let job = tab.activeJob, let bundle = job.bundleIdentifier, !bundle.isEmpty {
            origin = RuntimeLogFileOrigin(destination: job.destination, bundleIdentifier: entry.packageName ?? bundle)
        }
        let boundedEntry = RuntimeLogEntry(id: entry.id, timestamp: entry.timestamp, level: entry.level, source: entry.source, subsystem: Self.boundedText(entry.subsystem, maximumBytes: 8 * 1_024), category: Self.boundedText(entry.category, maximumBytes: 8 * 1_024), process: Self.boundedText(entry.process, maximumBytes: 8 * 1_024), thread: Self.boundedText(entry.thread, maximumBytes: 8 * 1_024), message: Self.boundedText(entry.message, maximumBytes: 64 * 1_024), packageName: entry.packageName.map { Self.boundedText($0, maximumBytes: 8 * 1_024) }, fileOrigin: origin)
        // 保存采集入口的记录，不等待 UI 发布，确保清空待发布队列也不丢磁盘日志。
        if let runID = archiveID ?? tab.activeJob?.id.rawValue {
            logArchive.appendRuntime(boundedEntry, runID: runID)
        }
        tab.pendingRuntimeLogs.append(boundedEntry)
        tab.pendingRuntimePayloadBytes += Self.runtimePayloadSize(boundedEntry)
        tab.nextLogSequence += 1
        // 常规输出合并 100ms；突发达到 1,000 条或 1MiB 时提前发布，待发布队列不会无限增长。
        if tab.pendingRuntimeLogs.count >= 1_000 || tab.pendingRuntimePayloadBytes >= 1_024 * 1_024 { flushRuntimeLogs(tab); return }
        guard tab.runtimeLogFlushTask == nil else { return }
        let generation = tab.generation
        tab.runtimeLogFlushTask = Task { [weak self, weak tab] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard !Task.isCancelled, let self, let tab, tab.generation == generation else { return }
            self.flushRuntimeLogs(tab)
        }
    }

    // 使用 30 万条/512 MiB 预算，始终按接收顺序淘汰最早日志，不受过滤条件影响。
    private func flushRuntimeLogs(_ tab: ProjectTabModel) {
        tab.runtimeLogFlushTask?.cancel()
        tab.runtimeLogFlushTask = nil
        guard !tab.pendingRuntimeLogs.isEmpty else { return }
        let entries = tab.pendingRuntimeLogs
        var bytes = tab.runtimePayloadBytes + tab.pendingRuntimePayloadBytes
        tab.pendingRuntimeLogs = []
        tab.pendingRuntimePayloadBytes = 0
        let total = tab.runtimeLogs.count + entries.count
        let entryLimit = tab.deviceLogSource == nil ? 300_000 : 50_000
        let byteLimit = (tab.deviceLogSource == nil ? 512 : 32) * 1_024 * 1_024
        var removedIDs = Set<UInt64>()
        if total > entryLimit || bytes > byteLimit {
            let candidates = tab.runtimeLogs + entries
            let batchTarget = min(total, max(1_000, total - entryLimit))
            for entry in candidates {
                if removedIDs.count >= batchTarget && bytes <= byteLimit {
                    break
                }
                removedIDs.insert(entry.id)
                bytes -= Self.runtimePayloadSize(entry)
            }
        }
        tab.applyRuntimeLogBatch(entries, removing: removedIDs)
        tab.runtimePayloadBytes = max(0, bytes)
        if !removedIDs.isEmpty {
            tab.droppedRuntimeLogCount += removedIDs.count
        }
    }

    // 结束流时只冲刷仍属于当前作业的尾部，迟到的旧作业回调不能发布新会话队列。
    private func flushRuntimeLogs(tabID: ProjectID, job: ActiveJob) { guard let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.generation == job.generation else { return }; flushRuntimeLogs(tab) }

    private func invalidateLastSuccessfulInstalls(destinationID: String, bundleIdentifier: String, except projectID: ProjectID) {
        for candidate in tabs where candidate.id != projectID && candidate.lastSuccessfulInstall?.destinationID == destinationID && candidate.lastSuccessfulInstall?.application.bundleIdentifier == bundleIdentifier { candidate.lastSuccessfulInstall = nil }
    }

    private static func boundedText(_ text: String, maximumBytes: Int) -> String {
        let data = Data(text.utf8)
        guard data.count > maximumBytes else { return text }
        return String(decoding: data.prefix(maximumBytes), as: UTF8.self) + " …[truncated]"
    }

    private static func isParseableJSONObject(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url), let value = try? JSONSerialization.jsonObject(with: data) else { return false }
        return value is [String: Any]
    }

    private static func isUncertainPhysicalProcessError(_ error: Error) -> Bool {
        guard let physicalError = error as? PhysicalDeviceAdapterError else { return false }
        switch physicalError {
        case .processIdentityAmbiguous, .ownershipLost, .processDidNotStop: return true
        default: return false
        }
    }

    private static func runtimePayloadSize(_ entry: RuntimeLogEntry) -> Int {
        entry.subsystem.utf8.count + entry.category.utf8.count + entry.process.utf8.count + entry.thread.utf8.count + entry.message.utf8.count + (entry.packageName?.utf8.count ?? 0) + 64
    }

    private func reconcileSimulatorConsoleExit(tabID: ProjectID, job: ActiveJob, destination: SimulatorDestination, message: String?) async {
        guard let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.activeJob?.generation == job.generation, tab.runPhase == .running, let expectedProcessIdentifier = tab.activeJob?.processIdentifier, let bundleIdentifier = tab.activeJob?.bundleIdentifier else { return }
        tab.consoleSourceState = .degraded
        for attempt in 0..<2 {
            do {
                let currentProcessIdentifier = try await simulator.processIdentifier(bundleIdentifier: bundleIdentifier, destination: destination)
                if currentProcessIdentifier == expectedProcessIdentifier {
                    if let message, !message.isEmpty { tab.statusMessage = "运行中 · 控制台日志连接异常" }
                    return
                }
                await finishObservedProcess(tabID: tabID, job: job, expectedProcessIdentifier: expectedProcessIdentifier, state: .stateUnknown, message: "进程身份已变化，已跳过停止")
                return
            } catch SimulatorAdapterError.processIdentityUnavailable {
                if attempt == 0 {
                    try? await Task.sleep(for: .milliseconds(500))
                    continue
                }
                await finishObservedProcess(tabID: tabID, job: job, expectedProcessIdentifier: expectedProcessIdentifier, state: .exited, message: "已退出")
                return
            } catch {
                tab.appProcessState = .stateUnknown
                tab.statusMessage = "进程状态未知 · 控制台日志已结束"
                return
            }
        }
    }

    private func reconcilePhysicalConsoleExit(tabID: ProjectID, job: ActiveJob, message: String?) async {
        guard let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.activeJob?.generation == job.generation, tab.runPhase == .running, let ownership = tab.activeJob?.physicalOwnership else { return }
        if !tab.usesTailoLogSource || tab.physicalLogRoute?.tailoDisconnectedAt != nil {
            tab.consoleSourceState = .degraded
        }
        for attempt in 0..<2 {
            do {
                switch try await physicalDevice.ownershipState(ownership) {
                case .owned:
                    if !tab.usesTailoLogSource, let message, !message.isEmpty {
                        tab.statusMessage = "运行中 · 控制台日志连接异常"
                    }
                    return
                case .lost:
                    await finishObservedProcess(tabID: tabID, job: job, expectedProcessIdentifier: ownership.process.processIdentifier, state: .stateUnknown, message: "进程身份已变化，已跳过停止")
                    return
                case .absent:
                    if attempt == 0 {
                        try? await Task.sleep(for: .milliseconds(500))
                        continue
                    }
                    await finishObservedProcess(tabID: tabID, job: job, expectedProcessIdentifier: ownership.process.processIdentifier, state: .exited, message: "已退出")
                    return
                }
            } catch {
                tab.appProcessState = .stateUnknown
                tab.statusMessage = "真机进程状态未知 · 控制台日志已结束"
                return
            }
        }
    }

    private func markUnifiedLogEnded(tabID: ProjectID, job: ActiveJob, message: String?) {
        guard let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.runPhase == .running else { return }
        tab.unifiedSourceState = .degraded
        if let message, !message.isEmpty { tab.statusMessage = "运行中 · 统一日志连接异常" }
    }

    private func register(_ executionID: ExecutionID, tabID: ProjectID) {
        tab(for: tabID)?.activeExecutionIDs.insert(executionID)
    }

    private func unregister(_ executionID: ExecutionID, tabID: ProjectID) {
        tab(for: tabID)?.activeExecutionIDs.remove(executionID)
    }

    private func setPhase(_ phase: RunPhase, message: String, tabID: ProjectID, job: ActiveJob) {
        guard let tab = tab(for: tabID), tab.activeJob?.id == job.id else { return }
        // 启动成功进入运行阶段时切换一次，后续状态刷新不打断手动查看构建日志。
        if phase == .running && tab.runPhase != .running {
            tab.showBuildPane = false
        }
        tab.runPhase = phase
        tab.statusMessage = message
    }

    private func ensureCurrent(tabID: ProjectID, job: ActiveJob) throws {
        guard !Task.isCancelled, let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.activeJob?.generation == job.generation, tab.runPhase != .stopping else { throw CancellationError() }
    }

    private func makeRunContext(for tab: ProjectTabModel) -> (scheme: String, configuration: String, destination: RunDestination)? {
        let available = destinationsFor(tab)
        guard tab.loadState == .ready, !tab.selectedScheme.isEmpty, !tab.selectedConfiguration.isEmpty,
              let destination = available.first(where: { $0.id == tab.selectedDestinationID }) else {
            return nil
        }
        if destination.physical != nil, available.filter({ $0.physical != nil }).count > 1 {
            return nil
        }
        return (tab.selectedScheme, tab.selectedConfiguration, destination)
    }

    private func tab(for id: ProjectID) -> ProjectTabModel? {
        tabs.first { $0.id == id }
    }

    private func restoreWorkspace() {
        let persisted = WorkspacePersistence.load()
        for item in persisted.tabs {
            let url = URL(fileURLWithPath: item.path)
            guard let container = Self.makeContainer(url: url) else { continue }
            tabs.append(ProjectTabModel(container: container, persisted: item))
        }
        selectedTabID = tabs.first(where: { $0.container.url.path == persisted.selectedProjectPath })?.id ?? tabs.first?.id
        for tab in tabs { Task { await loadMetadata(for: tab.id) } }
    }

    private func persistWorkspace() {
        #if DEBUG
        guard !ProcessInfo.processInfo.arguments.contains("--design-preview") else { return }
        #endif
        let persistedTabs = tabs.map { tab in
            // Android 恢复设备和日志包名；iOS 仍在启动后按真机优先选择。
            return PersistedProjectTab(path: tab.container.url.path, kind: tab.container.kind, selectedScheme: tab.selectedScheme.isEmpty ? nil : tab.selectedScheme, selectedConfiguration: tab.selectedConfiguration.isEmpty ? nil : tab.selectedConfiguration, selectedDestinationID: tab.container.kind == .android ? tab.selectedDestinationID : nil, customTitle: tab.customTitle, androidConfiguration: tab.container.kind == .android ? tab.androidConfiguration : nil, androidProfileConfigurations: tab.container.kind == .android ? tab.androidProfileConfigurations : nil, selectedAndroidProfileID: tab.container.kind == .android ? tab.selectedAndroidProfileID : nil, androidLogPackageName: tab.container.kind == .android ? tab.androidLogPackageName : nil, autoAttachDebugger: tab.container.kind == .android ? nil : tab.autoAttachDebugger)
        }
        WorkspacePersistence.save(PersistedWorkspace(tabs: persistedTabs, selectedProjectPath: selectedTab?.container.url.path))
    }

    private static func makeContainer(url: URL) -> ProjectContainer? {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let kind: ProjectContainerKind
        switch resolved.pathExtension.lowercased() {
        case "xcodeproj":
            kind = .project
        case "xcworkspace":
            kind = .workspace
        default:
            let manager = FileManager.default
            guard manager.fileExists(atPath: resolved.appendingPathComponent("gradlew").path), ["settings.gradle", "settings.gradle.kts"].contains(where: { manager.fileExists(atPath: resolved.appendingPathComponent($0).path) }) else { return nil }
            kind = .android
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return ProjectContainer(id: ProjectID(rawValue: resolved.path), url: resolved, kind: kind)
    }
}

// MARK: - Device sessions and physical Run log source

private extension WorkspaceModel {
    func selectedAndroidLogTarget(for project: ProjectTabModel) -> AndroidLogTarget? {
        guard project.container.kind == .android, !project.androidLogPackageName.isEmpty else {
            return nil
        }
        // 设备临时离线时，已选目标的采集任务可以继续等待同一设备重连。
        let remembered = androidLogTarget?.destination.id == project.selectedDestinationID ? androidLogTarget?.destination : nil
        guard let destination = destinations.first(where: { $0.id == project.selectedDestinationID })?.android ?? remembered else {
            return nil
        }
        return AndroidLogTarget(destination: destination, packageName: project.androidLogPackageName)
    }

    func updateAndroidLogMonitoring() {
        guard deviceLogShutdownCount == 0 else {
            return
        }
        guard let project = selectedTab, project.loadState == .ready, project.activeJob == nil,
              let target = selectedAndroidLogTarget(for: project), target != pausedAndroidLogTarget,
              !tabs.contains(where: { tab in
                  tab.activeJob?.destination.id == target.destination.id && tab.activeJob?.androidConfiguration?.packageName == target.packageName
              }) else {
            changeAndroidLogTarget(to: nil)
            return
        }
        changeAndroidLogTarget(to: target)
    }

    func changeAndroidLogTarget(to target: AndroidLogTarget?) {
        guard androidLogTarget != target else {
            return
        }
        let previous = androidLogMonitorTask
        previous?.cancel()
        let monitorID = UUID()
        androidLogMonitorID = monitorID
        androidLogTarget = target
        androidLogStatus = target.map { "正在连接 · \($0.packageName)" }
        // 切换设备或包名时先排空旧命令，避免同一时间采集两台设备。
        androidLogMonitorTask = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self, let target else {
                return
            }
            await self.monitorAndroidLogs(target, monitorID: monitorID)
        }
    }

    func monitorAndroidLogs(_ target: AndroidLogTarget, monitorID: UUID) async {
        let destination = RunDestination.android(target.destination)
        while !Task.isCancelled && androidLogMonitorID == monitorID {
            var session: DeviceLogSession?
            let message: String
            do {
                let logs = try await android.logSpec(package: target.packageName, destination: target.destination)
                guard !Task.isCancelled, androidLogMonitorID == monitorID else {
                    return
                }
                androidLogStatus = "正在监听 · \(target.packageName)"
                let result = try await streamCommandLines(logs.command) { [weak self] lines, stream, receivedAt in
                    guard let self, self.androidLogMonitorID == monitorID, stream == .stdout else {
                        return
                    }
                    let matching = lines.compactMap { AndroidAdapter.logLine($0, matchingUID: logs.uid) }
                    guard !matching.isEmpty else {
                        return
                    }
                    if session == nil {
                        session = self.openDeviceLogSession(id: UUID(), device: destination, title: "Android · \(target.packageName)", source: .android(packageName: target.packageName), startedAt: receivedAt)
                        let androidSessions = self.deviceLogSessions.filter { $0.device.android != nil }
                        for old in androidSessions.dropFirst(12) where self.selectedTab?.selectedDeviceLogSessionID != old.id {
                            self.removeDeviceLogSession(old.id)
                        }
                    }
                    if let session {
                        let origin = RuntimeLogFileOrigin(destination: destination, bundleIdentifier: target.packageName)
                        for line in matching {
                            var entry = AndroidAdapter.logEntry(line, id: session.logTab.nextLogSequence)
                            entry.packageName = target.packageName
                            entry.fileOrigin = origin
                            self.appendRuntimeEntry(entry, to: session.logTab, archiveID: session.id)
                        }
                    }
                }
                message = "adb logcat 已退出（exit \(result.exitCode)）"
            } catch {
                message = error.localizedDescription
            }
            if let session {
                flushRuntimeLogs(session.logTab)
                session.logTab.consoleSourceState = Task.isCancelled ? .stopped : .degraded
                logArchive.finish(session.id, status: Task.isCancelled ? "设备日志已结束" : "设备日志连接已中断")
            }
            guard !Task.isCancelled, androidLogMonitorID == monitorID else {
                return
            }
            androidLogStatus = "\(message) · 将自动重连"
            try? await Task.sleep(for: .seconds(3))
        }
    }

    func updateTailoMonitoring() {
        #if DEBUG
        guard !ProcessInfo.processInfo.arguments.contains("--design-preview") else {
            return
        }
        #endif
        guard deviceLogShutdownCount == 0 else {
            return
        }
        guard let project = selectedTab, project.container.kind != .android else {
            changeTailoDevice(to: nil)
            return
        }
        if let destination = destinations.first(where: { $0.id == project.selectedDestinationID })?.physical {
            changeTailoDevice(to: destination)
        } else if tailoDevice?.id != project.selectedDestinationID {
            // 列表因 USB 暂时断开而变空时，保留已选真机的重连任务。
            changeTailoDevice(to: nil)
        }
    }

    func changeTailoDevice(to device: PhysicalDeviceDestination?) {
        guard tailoDevice?.id != device?.id else {
            return
        }
        let previous = tailoMonitorTask
        previous?.cancel()
        tailoMonitorTask = nil
        let monitorID = UUID()
        tailoMonitorID = monitorID
        if let oldDevice = tailoDevice {
            for stream in tailoStreams.values where stream.device.id == oldDevice.id {
                tailoDisconnected(stream.id)
            }
        }
        tailoDevice = device
        guard let device else {
            return
        }
        tailoMonitorTask = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self else {
                return
            }
            await self.monitorTailo(device, monitorID: monitorID)
        }
    }

    func monitorTailo(_ device: PhysicalDeviceDestination, monitorID: UUID) async {
        while !Task.isCancelled && tailoMonitorID == monitorID {
            if let serial = try? await physicalDevice.instrumentsDeviceIdentifier(device) {
                await withTaskGroup(of: Void.self) { group in
                    for port in 49_200...49_204 {
                        group.addTask { [weak self] in
                            await self?.pollTailoPort(UInt16(port), serial: serial, device: device, monitorID: monitorID)
                        }
                    }
                }
                return
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func pollTailoPort(_ port: UInt16, serial: String, device: PhysicalDeviceDestination, monitorID: UUID) async {
        while !Task.isCancelled && tailoMonitorID == monitorID {
            let client = SDKCaptureClient()
            var sessionID: TailoLogSessionID?
            do {
                try await withTaskCancellationHandler {
                    try await client.receiveTailo(serial: serial, port: port) { hello, log in
                        guard !Task.isCancelled, self.tailoMonitorID == monitorID else {
                            return
                        }
                        let receivedID = TailoLogSessionID(deviceID: device.id, session: log.session)
                        if let sessionID, sessionID != receivedID {
                            self.tailoDisconnected(sessionID)
                        }
                        sessionID = receivedID
                        self.receiveTailo(log, id: receivedID, device: device, hello: hello)
                    }
                } onCancel: {
                    Task { @MainActor in client.close() }
                }
            } catch {
                // 待启动的 App 没有监听端口，沿用当前设备继续探测。
            }
            if let sessionID, tailoMonitorID == monitorID {
                tailoDisconnected(sessionID)
            }
            try? await Task.sleep(for: sessionID == nil ? .seconds(2) : .milliseconds(500))
        }
    }

    func receiveTailo(_ log: TailoConsoleEnvelope.Log, id: TailoLogSessionID, device: PhysicalDeviceDestination, hello: TailoConsoleEnvelope.Hello) {
        let receivedAt = Date()
        let stream = tailoStreams[id] ?? TailoLogSession(id: id, device: device, hello: hello)
        tailoStreams[id] = stream
        stream.connected = true
        var lines: [PhysicalLogLine] = []
        for line in log.lines where line.seq > stream.lastSequence {
            let missing = line.seq - stream.lastSequence - 1
            if missing > 0 {
                lines.append(PhysicalLogLine(receivedAt: receivedAt, text: "[Tailo] 缓冲中缺少 \(missing) 条日志"))
            }
            stream.lastSequence = line.seq
            if !line.text.isEmpty {
                lines.append(PhysicalLogLine(receivedAt: receivedAt, text: line.text))
            }
        }
        routeTailo(lines, stream: stream)
        trimTailoHistory()
    }

    func routeTailo(_ lines: [PhysicalLogLine], stream: TailoLogSession) {
        if stream.logTab == nil, let bundle = stream.hello.bundle, let pid = stream.hello.pid, pid > 0,
           let project = tabs.first(where: { tab in
               tab.activeJob?.destination.physical?.id == stream.device.id && tab.physicalLogRoute?.bundleID == bundle
                   && (tab.activeJob?.processIdentifier == nil || tab.activeJob?.processIdentifier == pid)
           }), let route = project.physicalLogRoute {
            if project.activeJob?.processIdentifier == nil {
                stream.pending.append(lines)
                return
            }
            switch route.source {
            case .waiting where project.runPhase != .stopping:
                guard !stream.pending.lines.isEmpty || !lines.isEmpty else {
                    return
                }
                route.source = .tailo(stream.id)
                route.deadline?.cancel()
                route.deadline = nil
                route.standby = PhysicalLogBuffer()
                project.consoleSourceState = stream.connected ? .streaming : .connecting
                appendPhysicalLogLines(stream.pending.take() + lines, to: project, source: .tailo)
                if !stream.connected {
                    waitForTailoReconnect(project, route: route)
                }
                return
            case .tailo(let id) where id == stream.id:
                if stream.connected, route.tailoDisconnectedAt != nil {
                    route.deadline?.cancel()
                    route.deadline = nil
                    route.tailoDisconnectedAt = nil
                    route.standby = PhysicalLogBuffer()
                    project.consoleSourceState = .streaming
                }
                appendPhysicalLogLines(lines, to: project, source: .tailo)
                return
            case .console, .waiting:
                // 已确认属于这一轮的备用流不再产生第二份运行日志。
                stream.pending = PhysicalLogBuffer()
                return
            default:
                break
            }
        }
        let recorded = stream.pending.take() + lines
        if let tab = stream.logTab {
            tab.consoleSourceState = stream.connected ? .streaming : .connecting
            appendPhysicalLogLines(recorded, to: tab, source: .tailo, archiveID: stream.archiveID)
        } else if !recorded.isEmpty {
            let tab = openTailoLogSession(stream)
            appendPhysicalLogLines(recorded, to: tab, source: .tailo, archiveID: stream.archiveID)
        }
    }

    func openTailoLogSession(_ session: TailoLogSession) -> ProjectTabModel {
        let opened = openDeviceLogSession(id: session.archiveID, device: .physical(session.device), title: session.title, source: .tailo, startedAt: session.startedAt)
        opened.logTab.consoleSourceState = session.connected ? .streaming : .connecting
        session.logTab = opened.logTab
        return opened.logTab
    }

    func openDeviceLogSession(id: UUID, device: RunDestination, title: String, source: DeviceLogSource, startedAt: Date) -> DeviceLogSession {
        let modelID = ProjectID(rawValue: "device-log:\(id.uuidString)")
        let archiveDirectory = logArchive.directory.appendingPathComponent(id.uuidString, isDirectory: true)
        // 独立会话复用运行日志模型及表格，工程列表只包含真实工程。
        let model = ProjectTabModel(container: ProjectContainer(id: modelID, url: archiveDirectory, kind: device.android == nil ? .project : .android), deviceLogSource: source)
        if case let .android(packageName) = source {
            model.androidLogPackageName = packageName
        }
        model.customTitle = title
        model.runStartedAt = startedAt
        model.selectedDestinationID = device.id
        model.consoleSourceState = .streaming
        model.statusMessage = "\(device.name) · \(source.title)"
        let archive = ArchivedRun(id: id, projectName: title, projectPath: "", scheme: "", configuration: device.android == nil ? "" : "Android", deviceName: device.name, operation: source.title, startedAt: startedAt, ownerPID: ProcessInfo.processInfo.processIdentifier, status: "设备日志")
        logArchive.begin(archive) { [weak self, weak model] message in
            Task { @MainActor in
                self?.logHistoryError = message
                model?.logArchiveError = message
            }
        }
        let session = DeviceLogSession(id: id, device: device, startedAt: startedAt, logTab: model)
        deviceLogSessions.insert(session, at: 0)
        if let project = selectedTab, runtimeLogSessions(for: project).contains(where: { $0.id == id }) {
            // 外部启动的 App 收到首批 Tailo 日志时，直接显示新会话。
            if source == .tailo {
                project.selectedDeviceLogSessionID = session.id
                project.showBuildPane = false
            } else if !project.showBuildPane, !project.showNetworkPane,
                      (project.generation == 0 && project.activeJob == nil) || (project.selectedDeviceLogSessionID != nil && runtimeLogTab(for: project).followLogs) {
                project.selectedDeviceLogSessionID = session.id
            }
        }
        return session
    }

    func removeDeviceLogSession(_ id: UUID) {
        deviceLogSessions.removeAll { $0.id == id }
        for tab in tabs where tab.selectedDeviceLogSessionID == id {
            tab.selectedDeviceLogSessionID = nil
        }
    }

    func routePendingTailoLogs() {
        for stream in Array(tailoStreams.values) where !stream.pending.lines.isEmpty {
            let lines = stream.pending.take()
            routeTailo(lines, stream: stream)
        }
    }

    func tailoDisconnected(_ id: TailoLogSessionID) {
        guard let stream = tailoStreams[id], stream.connected else {
            return
        }
        stream.connected = false
        stream.logTab?.consoleSourceState = .connecting
        for project in tabs {
            if let route = project.physicalLogRoute, route.source == .tailo(id), project.runPhase != .stopping {
                waitForTailoReconnect(project, route: route)
            }
        }
    }

    func trimTailoHistory() {
        guard tailoStreams.count > 12 else {
            return
        }
        let removable = tailoStreams.values.filter { stream in
            !stream.connected && stream.pending.lines.isEmpty && selectedTab?.selectedDeviceLogSessionID != stream.archiveID
                && !tabs.contains { $0.physicalLogRoute?.source == .tailo(stream.id) }
        }.sorted { $0.startedAt < $1.startedAt }
        for stream in removable.prefix(tailoStreams.count - 12) {
            stream.logTab?.discardPendingRuntimeLogs()
            if stream.logTab != nil {
                logArchive.finish(stream.archiveID, status: "设备日志已结束")
                removeDeviceLogSession(stream.archiveID)
            }
            tailoStreams.removeValue(forKey: stream.id)
        }
    }

    func appendPhysicalLogLines(_ lines: [PhysicalLogLine], to tab: ProjectTabModel, source: RuntimeLogSource, archiveID: UUID? = nil) {
        for line in lines where !line.text.isEmpty && line.receivedAt >= (tab.physicalLogRoute?.clearedAt ?? .distantPast) {
            let entry = RuntimeLogEntry(id: tab.nextLogSequence, timestamp: line.receivedAt, level: .unknown, source: source, subsystem: "", category: "", process: tab.displayTitle, thread: "", message: line.text)
            appendRuntimeEntry(entry, to: tab, archiveID: archiveID)
        }
    }

    func appendPhysicalConsole(_ lines: [String], receivedAt: Date, tabID: ProjectID, job: ActiveJob) {
        guard let tab = tab(for: tabID), tab.activeJob?.id == job.id, let route = tab.physicalLogRoute,
              receivedAt >= (route.clearedAt ?? .distantPast) else {
            return
        }
        let batch = lines.filter { !$0.isEmpty }.map { PhysicalLogLine(receivedAt: receivedAt, text: $0) }
        switch route.source {
        case .waiting:
            route.standby.append(batch)
        case .tailo:
            if let disconnectedAt = route.tailoDisconnectedAt, receivedAt >= disconnectedAt {
                route.standby.append(batch)
            }
        case .console:
            if receivedAt >= (route.consoleFrom ?? .distantPast) {
                appendPhysicalLogLines(batch, to: tab, source: .console)
            }
        }
    }

    func selectPhysicalConsole(_ tab: ProjectTabModel, route: PhysicalRunLogRoute) {
        route.deadline?.cancel()
        route.deadline = nil
        route.source = .console
        route.consoleFrom = route.tailoDisconnectedAt
        route.tailoDisconnectedAt = nil
        tab.consoleSourceState = route.consoleAvailable ? .streaming : .degraded
        if let consoleFrom = route.consoleFrom {
            let message = "Tailo 连接中断，已切换到真机控制台日志"
            appendPhysicalLogLines([PhysicalLogLine(receivedAt: max(consoleFrom, route.clearedAt ?? .distantPast), text: message)], to: tab, source: .system)
        }
        appendPhysicalLogLines(route.standby.take(), to: tab, source: .console)
    }

    func waitForTailoReconnect(_ tab: ProjectTabModel, route: PhysicalRunLogRoute) {
        if route.tailoDisconnectedAt == nil {
            route.tailoDisconnectedAt = Date()
            tab.consoleSourceState = .connecting
        }
        guard tab.runPhase == .running, route.deadline == nil else {
            return
        }
        // 控制台在首次启动时已经接好，切换后保留它作为本轮唯一来源。
        route.deadline = Task { [weak self, weak tab, weak route] in
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
            guard let self, let tab, let route, tab.physicalLogRoute === route, tab.runPhase == .running else {
                return
            }
            if route.consoleAvailable {
                self.selectPhysicalConsole(tab, route: route)
            } else {
                route.deadline = nil
                tab.consoleSourceState = .degraded
            }
        }
    }

    func waitForInitialTailo(_ tab: ProjectTabModel, route: PhysicalRunLogRoute) {
        guard route.source == .waiting else {
            return
        }
        route.deadline = Task { [weak self, weak tab, weak route] in
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            guard let self, let tab, let route, tab.physicalLogRoute === route, route.source == .waiting, tab.runPhase == .running else {
                return
            }
            self.selectPhysicalConsole(tab, route: route)
        }
    }

    func finishPhysicalLogRoute(_ tab: ProjectTabModel) {
        guard let route = tab.physicalLogRoute else {
            return
        }
        if route.source == .waiting {
            selectPhysicalConsole(tab, route: route)
        }
        route.deadline?.cancel()
        routePendingTailoLogs()
        tab.physicalLogRoute = nil
        routePendingTailoLogs()
    }
}

// MARK: - Debug-only reference fixture; never used for actual project sessions.
#if DEBUG
private extension WorkspaceModel {
    func loadDesignPreview() {
        let start = Calendar.current.date(bySettingHour: 9, minute: 41, second: 22, of: Date()) ?? Date()
        destinations = [.simulator(SimulatorDestination(id: "design-preview", name: "iPhone 16 Pro", runtimeIdentifier: "preview", runtimeVersion: "26.5", state: "Booted"))]
        environmentMessage = "Design preview · synthetic data · Xcode 26.5"
        toolchainReport = ToolchainReport(isReady: false, xcodeVersion: "26.5", buildVersion: "17F42", message: environmentMessage)
        for name in ["MTXX", "CameraKit", "ProfileDemo", "PaymentsCore"] {
            let container = ProjectContainer(id: ProjectID(rawValue: "preview-\(name)"), url: URL(fileURLWithPath: "/DesignPreview/\(name).xcodeproj"), kind: .project)
            let tab = ProjectTabModel(container: container)
            tab.loadState = .ready
            tab.selectedScheme = name == "MTXX" ? "MTXX-App" : name
            tab.selectedConfiguration = "Debug"
            tab.metadata = ProjectMetadata(name: name, schemes: [tab.selectedScheme], configurations: ["Debug", "Release"], targets: [name])
            tab.selectedDestinationID = "design-preview"
            tab.statusMessage = "Design preview · synthetic data"
            tabs.append(tab)
        }
        guard let tab = tabs.first else { return }
        selectedTabID = tab.id
        tab.runPhase = .running
        tabs[1].runPhase = .building
        tabs[3].runOutcome = .failed
        tab.generation = 134
        tab.runStartedAt = start
        tab.runEndedAt = start.addingTimeInterval(768)
        tab.consoleSourceState = .streaming
        tab.unifiedSourceState = .streaming
        tab.selectedProcess = "MTXX"
        let rows: [(Double, RuntimeLogLevel, String, String, String)] = [
            (0.001, .unknown, "Default", "main", "Application launched – build 1.42 (142)"),
            (0.128, .info, "MTXX", "Lifecycle", "didFinishLaunchingWithOptions"),
            (0.356, .info, "MTXX", "Scene", "scene(_:willConnectTo:options:)"),
            (0.524, .debug, "MTXX", "Network", "GET https://api.example.invalid/v1/config  200 OK (142ms)"),
            (0.631, .debug, "MTXX", "Auth", "Auth: checking stored credentials"),
            (0.845, .debug, "MTXX", "Auth", "POST https://api.example.invalid/v1/auth/refresh  200 OK (186ms)"),
            (1.102, .info, "MTXX", "Database", "CoreData: migrated store to v18"),
            (1.214, .info, "MTXX", "Database", "CoreData: background save completed (34 objects)"),
            (1.619, .debug, "MTXX", "Network", "GET https://api.example.invalid/v1/user/profile  304 Not Modified (98ms)"),
            (2.031, .error, "MTXX", "Network", "POST https://api.example.invalid/v1/payments  500 Internal Server Error (512ms)\nResponse status: 500 Internal Server Error\nResponse headers:\n    date: Thu, 04 Sep 2026 13:41:24 GMT\n    content-type: application/json; charset=utf-8\n    content-length: 342\n    x-request-id: synthetic-preview-request\n    server: nginx\nResponse body:\n{\n    \"error\": \"payment_failed\",\n    \"message\": \"Payment authorization failed. Please contact support.\",\n    \"code\": \"PAYMENT_AUTH_FAILED\",\n    \"details\": { \"reason\": \"card_declined\", \"issuer\": \"VISA\" }\n}"),
            (2.553, .error, "MTXX", "Payments", "PaymentService: authorization failed – card declined"),
            (2.554, .warning, "MTXX", "Analytics", "Event: payment_failed (source: checkout)"),
            (3.104, .info, "MTXX", "UI", "Presenting error state to user"),
            (3.780, .debug, "MTXX", "Network", "GET https://api.example.invalid/v1/notifications  200 OK (121ms)")
        ]
        tab.runtimeLogs = rows.enumerated().map { index, row in RuntimeLogEntry(id: UInt64(index + 1), timestamp: start.addingTimeInterval(row.0), level: row.1, source: .unified, subsystem: row.2, category: row.3, process: "MTXX", thread: index < 3 || index == 12 ? "0x1003c" : (index == 6 || index == 7 ? "0x10b22" : "0x10a91"), message: row.4) }
        tab.selectedLogIDs = [10]
        tab.buildSummary = BuildSummary(outcome: .succeeded, duration: 31, lineCount: 4, title: "构建成功", completedAt: start.addingTimeInterval(-1884))
        tab.buildLines = ["Design preview — no build or device operation is performed.", "Scheme MTXX-App · Configuration Debug · iPhone 16 Pro Simulator", "CompileSwift · Link · Copy resources", "BUILD SUCCEEDED (synthetic visual fixture)"]
        // 多选验收使用独立合成正文和超一屏数据，不读写真实工作区。
        if ProcessInfo.processInfo.arguments.contains("--selection-preview") {
            // 性能预览沿用手工选择入口，将数据量提高到真实反馈的约两万条。
            let performancePreview = ProcessInfo.processInfo.arguments.contains("--log-performance-preview")
            let previewCount = performancePreview ? 20_852 : 120
            for previewTab in tabs {
                previewTab.runtimeLogs = (1...previewCount).map { index in RuntimeLogEntry(id: UInt64(index), timestamp: start.addingTimeInterval(Double(index)), level: .info, source: .console, subsystem: "Preview", category: "Selection", process: previewTab.container.displayName, thread: "main", message: performancePreview ? "\(index.isMultiple(of: 40) ? "mtik 匹配" : "其他") 记录 \(index) 中文 duration=32ms path=/Library/Caches/preview/\(index).db\n    {\"status\":200,\"cached\":true,\"value\":\(index)}\n\n尾行 \(index)" : "\(index.isMultiple(of: 2) ? "匹配" : "其他") 记录 \(index) 中文\n    缩进正文 \(index)\n\n尾行 \(index)") }
                previewTab.nextLogSequence = UInt64(previewCount + 1)
                previewTab.runtimePayloadBytes = previewTab.runtimeLogs.reduce(0) { $0 + Self.runtimePayloadSize($1) }
                previewTab.resetRuntimeSelection(); previewTab.followLogs = false
                if performancePreview { previewTab.searchText = "mtik" }
            }
        }
        // 内容高亮的隔离视觉样本覆盖 Unicode、转义、嵌套 JSON 和规则重叠，不进入真实工作区。
        if ProcessInfo.processInfo.arguments.contains("--highlight-preview") {
            let messages: [(RuntimeLogLevel, String)] = [
                (.info, "[INFO] 应用已启动 🚀 build=1.42"),
                (.debug, "[DEBUG] GET https://api.example.invalid:8443/v1/config?page=2 (142ms)"),
                (.info, #"[INFO] Response: {"status":200,"cached":true,"user":"demo"}"#),
                (.debug, "[DEBUG] Cache path: /Library/Caches/image-cache.db"),
                (.debug, #"[DEBUG] Relative: ./Sources/Render.swift  Windows: C:\Logs\runner.log"#),
                (.info, "[INFO] Render completed: count=34 duration=16.8ms memory=2.5MiB ratio=50%"),
                (.warning, "[WARN] Retry scheduled: attempt=2 delay=500ms"),
                (.error, "[ERROR] Request failed: code=500 retry=false"),
                (.debug, "[DEBUG] Object allocated at 0x10B22A000; delta=-1.2e-3"),
                (.unknown, "I/mtik/[:0:]: Render<draw:42> time:32ms. count:1."),
                (.info, "[INFO] Payload:\n{\n    \"status\": 200,\n    \"message\": \"成功 ✅\",\n    \"cached\": true,\n    \"duration\": 142.5,\n    \"data\": null,\n    \"details\": { \"reason\": \"error\", \"escaped\": \"quote: \\\"true 500 ERROR\\\"\" },\n    \"items\": [1, \"value\", false]\n}"),
                (.info, "普通文本保留默认色：request_id=abc123 version=v1.2.3; ERROR_CODE 不是级别词。")
            ]
            tab.runtimeLogs = messages.enumerated().map { RuntimeLogEntry(id: UInt64($0.offset + 1), timestamp: start.addingTimeInterval(Double($0.offset)), level: $0.element.0, source: .console, subsystem: "Preview", category: "Highlight", process: "MTXX", thread: "main", message: $0.element.1) }
            tab.nextLogSequence = UInt64(messages.count + 1); tab.runtimePayloadBytes = tab.runtimeLogs.reduce(0) { $0 + Self.runtimePayloadSize($1) }; tab.resetRuntimeSelection(); tab.wrapLogs = true; tab.followLogs = false; tab.showBuildSummary = false
        }
        // 进度条视觉验收只设置合成状态，不执行任何设备或工程命令。
        if let option = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--progress-preview=") }), let phase = RunPhase(rawValue: String(option.dropFirst("--progress-preview=".count))) {
            tab.runPhase = phase; tab.runStartedAt = Date().addingTimeInterval(-12); tab.runEndedAt = phase == .finished ? Date() : nil
            tab.appProcessState = phase == .running ? .running : .notRunning
            tab.buildSummary = nil; tab.buildLines = ["CompileSwift · Synthetic preview", "Ld · Synthetic preview"]; tab.showBuildSummary = false
            tab.statusMessage = "隔离进度预览：\(phase.rawValue) · 不执行构建、安装或启动"
            tab.runOutcome = ProcessInfo.processInfo.arguments.contains("--progress-failed") ? .failed : (phase == .finished ? .cancelled : nil)
            // 合成数值仅用于显示验收，不作为真实构建验证证据。
            if phase == .building, ProcessInfo.processInfo.arguments.contains("--progress-numeric") { tab.buildProgress = BuildProgressSnapshot(executionID: "preview", fraction: 0.617, status: "143 / 233") }
            if ProcessInfo.processInfo.arguments.contains("--progress-unknown") { tab.appProcessState = .stateUnknown }
        }
        // Build 滚动验收只填充合成多屏数据，各项目独立，不执行真实构建。
        if ProcessInfo.processInfo.arguments.contains("--build-follow-preview") { for previewTab in tabs { previewTab.buildLines = (1...400).map { "Build preview \($0) · 合成编译输出 · " + String(repeating: "Compile source.swift  ", count: 10) }; previewTab.showBuildPane = true; previewTab.showBuildSummary = false; previewTab.runPhase = .none; previewTab.runOutcome = nil } }
        // 隔离设计预览可展示指定的本地构建日志，用于核对真实诊断和导出，不执行工程任务。
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--build-log-preview"), arguments.indices.contains(index + 1), let text = try? String(contentsOfFile: arguments[index + 1], encoding: .utf8) {
            tab.buildLines = Array(text.components(separatedBy: .newlines).prefix(50_000))
            tab.resetBuildDiagnostics()
            tab.appendBuildDiagnostics(tab.buildLines, firstLine: 0)
            tab.showBuildPane = true
            tab.showBuildSummary = false
            tab.runPhase = .none
            tab.runOutcome = nil
        }
    }
}

// 手工预览控制仅操作合成缓冲，Run 仍受原有预览门禁保护。
extension WorkspaceModel {
    // 隔离大日志预览使用正式入队/预算/发布路径，便于手工观察突发追加和增量筛选。
    func appendRuntimePerformancePreviewBurst(_ tab: ProjectTabModel) { guard ProcessInfo.processInfo.arguments.contains("--design-preview"), ProcessInfo.processInfo.arguments.contains("--selection-preview"), ProcessInfo.processInfo.arguments.contains("--log-performance-preview") else { return }; for _ in 0..<2_000 { let sequence = tab.nextLogSequence; appendRuntimeEntry(RuntimeLogEntry(id: sequence, timestamp: Date(), level: .info, source: .console, subsystem: "Preview", category: "Selection", process: tab.container.displayName, thread: "main", message: "\(sequence.isMultiple(of: 40) ? "mtik 匹配" : "其他") 突发日志 \(sequence) duration=16.8ms\n    {\"cached\":false,\"value\":\(sequence)}"), to: tab) } }

    func appendSelectionPreviewLog(_ tab: ProjectTabModel) {
        guard ProcessInfo.processInfo.arguments.contains("--design-preview"), ProcessInfo.processInfo.arguments.contains("--selection-preview") else { return }
        let sequence = tab.nextLogSequence
        appendRuntimeEntry(RuntimeLogEntry(id: sequence, timestamp: Date(), level: .info, source: .console, subsystem: "Preview", category: "Selection", process: tab.container.displayName, thread: "main", message: "\(ProcessInfo.processInfo.arguments.contains("--log-performance-preview") ? "mtik " : "")匹配 追加 \(sequence)\n    新正文\n\n尾行"), to: tab)
    }
    func resetSelectionPreviewSession(_ tab: ProjectTabModel) {
        guard ProcessInfo.processInfo.arguments.contains("--design-preview"), ProcessInfo.processInfo.arguments.contains("--selection-preview") else { return }
        clearRuntimeLogs(tab.id); tab.generation += 1; tab.nextLogSequence = 1; appendSelectionPreviewLog(tab)
    }
    // 填充合成缓冲后由正式追加入口触发既有预算淘汰，不修改预算阈值。
    func evictSelectionPreviewLogs(_ tab: ProjectTabModel) {
        guard ProcessInfo.processInfo.arguments.contains("--design-preview"), ProcessInfo.processInfo.arguments.contains("--selection-preview"), tab.nextLogSequence <= 300_000 else { return }
        // 手工淘汰预览也先提交已分配 ID 的待发布记录，避免跳过它们。
        flushRuntimeLogs(tab)
        tab.runtimeLogs += (tab.nextLogSequence...300_000).map { RuntimeLogEntry(id: $0, timestamp: Date(), level: .info, source: .console, subsystem: "Preview", category: "Selection", process: tab.container.displayName, thread: "main", message: "合成淘汰记录 \($0)") }
        tab.nextLogSequence = 300_001; tab.runtimePayloadBytes = tab.runtimeLogs.reduce(0) { $0 + Self.runtimePayloadSize($1) }
        appendSelectionPreviewLog(tab)
    }
}
#endif
