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
    @Published var selectedScheme = ""
    @Published var selectedConfiguration = ""
    // 设备选择仅在本次会话保留，启动后由设备枚举优先选择已连接真机。
    @Published var selectedDestinationID = ""
    @Published var runPhase: RunPhase = .none { didSet { if runPhase != .building { buildProgress = nil } } }
    @Published var runOutcome: RunOutcome?
    @Published var appProcessState: AppProcessState = .unknown
    @Published var consoleSourceState: LogSourceState = .disabled
    @Published var unifiedSourceState: LogSourceState = .disabled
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
    var lastSuccessfulInstall: LastSuccessfulInstall?
    // 从点击到旧任务停止结束保持互斥，避免连续 Restart 创建多个作业。
    @Published var isRestarting = false
    // 当前 Tab 首次接受 Run 后保留重新运行文案，停止或失败不恢复为首次运行。
    @Published var hasRequestedRun = false
    // 截屏独立于构建任务，防止连续点击产生重复请求。
    @Published var isTakingScreenshot = false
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

    init(container: ProjectContainer, persisted: PersistedProjectTab? = nil) {
        id = container.id
        self.container = container
        customTitle = persisted?.customTitle
        selectedScheme = persisted?.selectedScheme ?? ""
        selectedConfiguration = persisted?.selectedConfiguration ?? ""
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
        let search = searchText, include = includeText, exclude = excludeText; let level = selectedLevel, source = selectedSource; let subsystem = selectedSubsystem, process = selectedProcess, thread = selectedThread
        guard !search.isEmpty || !include.isEmpty || !exclude.isEmpty || level != nil || source != nil || subsystem != nil || process != nil || thread != nil else { return entries }
        return entries.filter { entry in
            guard (level == nil || level == entry.level) && (source == nil || source == entry.source) && (subsystem == nil || subsystem == entry.subsystem) && (process == nil || process == entry.process) && (thread == nil || thread == entry.thread) else { return false }
            guard search.isEmpty || entry.message.localizedCaseInsensitiveContains(search) || entry.subsystem.localizedCaseInsensitiveContains(search) || entry.category.localizedCaseInsensitiveContains(search) else { return false }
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

@MainActor
final class WorkspaceModel: ObservableObject {
    @Published var tabs: [ProjectTabModel] = []
    @Published var selectedTabID: ProjectID? { willSet { if newValue != selectedTabID, let selectedTab { rememberFilter(selectedTab.searchText) } } }
    // 主过滤框历史全局共享；独立键不会改变原有工作区解码格式。
    @Published private(set) var filterHistory = Array((UserDefaults.standard.stringArray(forKey: "runtime-filter-history-v1") ?? []).prefix(5))
    @Published var destinations: [RunDestination] = []
    @Published var toolchainReport: ToolchainReport?
    @Published var environmentMessage = "正在检查 Xcode 26.5…"
    // 刷新状态用于菜单反馈和请求互斥，不进入项目运行状态机。
    @Published private(set) var isRefreshingDestinations = false
    @Published private(set) var destinationsRefreshedAt: Date?

    // 保持预览窗口存活，后续截图替换上一张预览。
    private var screenshotPreview: ScreenshotPreviewController?
    // 一个工作区只允许一段网络录制，关闭面板后仍由退出流程管理。
    let networkCapture = NetworkCaptureModel()
    // 历史窗口独立于实时 Tab，关闭或查看历史均不改变采集状态。
    let logArchive = RunLogArchive()
    @Published var showsLogHistory = false
    @Published var logHistoryError: String?
    private let supervisor = CommandSupervisor()
    private lazy var toolchainGate = ToolchainGate(supervisor: supervisor)
    private lazy var inspector = ProjectInspector(supervisor: supervisor)
    private lazy var simulator = SimulatorAdapter(supervisor: supervisor)
    private lazy var physicalDevice = PhysicalDeviceAdapter(supervisor: supervisor)
    private let registry = DeviceExecutionRegistry()
    private let temporaryDirectories = TemporaryDirectoryManager()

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

    var hasActiveJobs: Bool {
        networkCapture.isBusy || tabs.contains(where: \.isBusy)
    }

    func chooseAndOpenProject() {
        let panel = NSOpenPanel()
        panel.title = "打开 Xcode 工程"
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
        let directory = tab.container.url.deletingLastPathComponent()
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

    func openProjectInXcode(_ tabID: ProjectID) { guard let tab = tab(for: tabID) else { return }; Task { do { guard let applicationURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode") else { throw NSError(domain: "XcodeRunner", code: 1, userInfo: [NSLocalizedDescriptionKey: "未找到 Xcode，请先安装 Xcode。"]) }; try await NSWorkspace.shared.open([tab.container.url], withApplicationAt: applicationURL, configuration: NSWorkspace.OpenConfiguration()) } catch { let alert = NSAlert(); alert.messageText = "无法使用 Xcode 打开工程"; alert.informativeText = error.localizedDescription; alert.alertStyle = .warning; alert.runModal() } } }

    func addProject(url: URL) {
        guard let container = Self.makeContainer(url: url) else {
            environmentMessage = "只支持 .xcodeproj 或 .xcworkspace。"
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
        guard !tab.isBusy, !tab.isRefreshingSession else {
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
        selectedTabID = id
        persistWorkspace()
    }

    // 历史只在提交或结束编辑时落盘；隔离预览不污染用户偏好。
    func rememberFilter(_ text: String) { let value = text.trimmingCharacters(in: .whitespacesAndNewlines); guard !value.isEmpty else { return }; var values = filterHistory.filter { $0 != value }; values.insert(value, at: 0); filterHistory = Array(values.prefix(5)); guard !ProcessInfo.processInfo.arguments.contains("--design-preview") else { return }; UserDefaults.standard.set(filterHistory, forKey: "runtime-filter-history-v1") }
    func renameTab(_ id: ProjectID, title: String) { guard let tab = tab(for: id) else { return }; let value = title.trimmingCharacters(in: .whitespacesAndNewlines); tab.customTitle = value.isEmpty ? nil : value; persistWorkspace() }
    func selectNextTab() { guard tabs.count > 1 else { return }; let index = tabs.firstIndex { $0.id == selectedTabID } ?? -1; selectTab(tabs[(index + 1) % tabs.count].id) }
    // 顺序处理拖入项，复用校验与去重；无效项单独报告，不中断有效工程加载。
    func openDroppedProjects(_ urls: [URL]) { var invalid: [String] = []; for url in urls { guard url.isFileURL, Self.makeContainer(url: url) != nil else { invalid.append(url.lastPathComponent); continue }; addProject(url: url) }; if !invalid.isEmpty { let alert = NSAlert(); alert.messageText = "部分文件无法打开"; alert.informativeText = "只支持存在的 .xcworkspace 或 .xcodeproj 工程：\n" + invalid.joined(separator: "\n"); alert.runModal() } }
    // 每次保存默认打开当前用户的下载目录；面板打开前截取正文快照，保存失败不更改日志。
    func saveRuntimeLogs(_ tabID: ProjectID, window: NSWindow) {
        guard let tab = tab(for: tabID), !tab.showBuildPane, !tab.filteredRuntimeLogs.isEmpty, window.attachedSheet == nil else {
            return
        }
        let text = tab.filteredRuntimeLogs.map(\.message).joined(separator: "\n")
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let panel = NSSavePanel()
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.title = "保存过滤后的日志"
        panel.allowedContentTypes = [UTType(filenameExtension: "log") ?? .plainText]
        panel.nameFieldStringValue = "\(tab.container.displayName)-\(formatter.string(from: Date())).log"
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

    func setDestination(_ destinationID: String, for tabID: ProjectID) {
        guard let tab = tab(for: tabID), !tab.isBusy, !tab.isRefreshingSession else { return }
        tab.selectedDestinationID = destinationID
        tab.lastSuccessfulInstall = nil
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
        guard report.isReady else { destinations = []; return }
        var refreshedDestinations: [RunDestination] = []
        var notices: [String] = []
        do {
            refreshedDestinations.append(contentsOf: try await simulator.destinations().map(RunDestination.simulator))
        } catch {
            notices.append("模拟器不可用")
        }
        do {
            let physicalDestinations = try await physicalDevice.destinations()
            if physicalDestinations.count == 1 {
                refreshedDestinations.append(.physical(physicalDestinations[0]))
            } else if physicalDestinations.count > 1 {
                notices.append("检测到多台真机")
            }
        } catch {
            notices.append("真机不可用")
        }
        guard !Task.isCancelled else { return }
        if destinations != refreshedDestinations { destinations = refreshedDestinations }
        environmentMessage = ([report.message] + notices).joined(separator: " · ")
        destinationsRefreshedAt = Date()
        // 设备消失或查询失败时保留所选 ID，Run 由当前可用列表门禁拒绝，不改选模拟器。
        var selectionChanged = false
        for tab in tabs where !tab.isBusy && tab.selectedDestinationID.isEmpty {
            // 仅初始化尚未选择的项目，真机优先；后续轮询不覆盖本次会话的手动选择。
            if let preferred = destinations.first(where: { $0.physical != nil }) ?? destinations.first { tab.selectedDestinationID = preferred.id; selectionChanged = true }
        }
        if selectionChanged { persistWorkspace() }
    }

    // 运行中仍允许完整重新 Run；设备、Scheme 和工具链无效时继续保留原有门禁。
    func canRun(_ tabID: ProjectID) -> Bool {
        guard let tab = tab(for: tabID), !tab.isRefreshingSession, tab.appProcessState != .stateUnknown, tab.metadata?.schemes.contains(tab.selectedScheme) == true, toolchainReport?.isReady == true else { return false }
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
        if !tab.isBusy {
            beginJob(tab: tab, context: context, quickRestartApplication: nil)
            return
        }
        // 复用 Restart 的互斥与安全停止；Stop 或退出应用可撤销待执行的重新 Run。
        tab.isRestarting = true
        Task { [weak self] in
            defer { tab.isRestarting = false }
            guard let self else { return }
            await self.stopActiveJob(tabID, finalOutcome: nil)
            guard let current = self.tab(for: tabID), current.isRestarting, !current.isBusy, self.canRun(tabID), current.selectedScheme == context.scheme, current.selectedConfiguration == context.configuration, current.selectedDestinationID == context.destination.id else { return }
            self.beginJob(tab: current, context: context, quickRestartApplication: nil)
        }
    }

    // 直接启动只支持当前真机，空闲时开放，不依赖 Runner 的成功安装记录。
    func canLaunchInstalledApplication(_ tabID: ProjectID) -> Bool { guard let tab = tab(for: tabID), !tab.isBusy, !tab.isRefreshingSession, !tab.isRestarting, tab.appProcessState != .stateUnknown, tab.loadState == .ready, tab.metadata?.schemes.contains(tab.selectedScheme) == true, toolchainReport?.isReady == true, let context = makeRunContext(for: tab) else { return false }; return context.destination.physical != nil }
    // 同步创建作业占用入口，连续点击不会排队；后续仅查询、停止并启动已安装 App。
    func launchInstalledApplication(_ tabID: ProjectID) { guard canLaunchInstalledApplication(tabID), let tab = tab(for: tabID), let context = makeRunContext(for: tab) else { return }; beginJob(tab: tab, context: context, quickRestartApplication: nil, launchInstalled: true) }

    // UI 与入口共用重启门禁，只允许空闲或运行中且安装记录与当前选择完全一致的项目。
    func canQuickRestart(_ tabID: ProjectID) -> Bool { guard let tab = tab(for: tabID), !tab.isRefreshingSession, !tab.isRestarting, !tab.isBusy || tab.runPhase == .running, tab.appProcessState != .stateUnknown, tab.loadState == .ready, toolchainReport?.isReady == true, let install = tab.lastSuccessfulInstall, install.projectID == tab.id, install.scheme == tab.selectedScheme, install.configuration == tab.selectedConfiguration, install.destinationID == tab.selectedDestinationID else { return false }; return makeRunContext(for: tab) != nil }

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
        guard let tab = tab(for: tabID), !tab.isRefreshingSession, tab.loadState != .loading else {
            return
        }
        tab.isRefreshingSession = true
        tab.isRestarting = false
        Task { [weak self] in
            defer { tab.isRefreshingSession = false }
            guard let self else {
                return
            }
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
            if self.toolchainReport?.isReady != true {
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
        // Stop 同时取消尚在等待旧进程退出的 Restart，已有停止流程时不重复排队。
        guard let tab = tab(for: tabID), !tab.isRefreshingSession else { return }; tab.isRestarting = false; guard tab.runPhase != .stopping else { return }
        Task { [weak self] in await self?.stopActiveJob(tabID, finalOutcome: .cancelled) }
    }

    func stopAll() {
        Task { [weak self] in await self?.stopAllAndWait() }
    }

    func stopAllAndWait() async {
        // 先保存网络录制，再停止目标 App，避免丢失最后的 HTTP 事务。
        await networkCapture.stopAndWait()
        // 退出应用时先撤销重启请求，避免旧任务清理后再创建新任务。
        for tab in tabs { tab.isRestarting = false }
        let activeTabIDs = tabs.filter(\.isBusy).map(\.id)
        for tabID in activeTabIDs { await stopActiveJob(tabID, finalOutcome: .cancelled) }
        await logArchive.drain()
    }

    func clearRuntimeLogs(_ tabID: ProjectID) {
        guard let tab = tab(for: tabID) else { return }
        // 清空同时丢弃尚未发布的旧记录，避免延迟批次把它们重新带回表格。
        tab.discardPendingRuntimeLogs()
        tab.runtimeLogs.removeAll(keepingCapacity: true)
        tab.resetRuntimeSelection()
        tab.runtimePayloadBytes = 0
        tab.droppedRuntimeLogCount = 0
    }

    func clearError(_ tabID: ProjectID) {
        tab(for: tabID)?.errorMessage = nil
    }

    // 直接启动复用作业清理与互斥状态，通过独立分支保证不进入构建安装流程。
    private func beginJob(tab: ProjectTabModel, context: (scheme: String, configuration: String, destination: RunDestination), quickRestartApplication: BuiltApplication?, launchInstalled: Bool = false) {
        tab.processMonitorTask?.cancel()
        tab.processMonitorTask = nil
        // 先取消旧会话的发布任务，再允许新的日志 ID 从 1 开始。
        tab.discardPendingRuntimeLogs()
        tab.generation += 1
        tab.runStartedAt = Date()
        tab.runEndedAt = nil
        tab.showBuildSummary = true
        let job = ActiveJob(id: JobID(), generation: tab.generation, container: tab.container, scheme: context.scheme, configuration: context.configuration, destination: context.destination, bundleIdentifier: quickRestartApplication?.bundleIdentifier, processIdentifier: nil, physicalOwnership: nil)
        tab.activeJob = job
        // 每次实际创建的运行作业单独建档；清空和内存淘汰不影响历史文件。
        tab.logArchiveError = nil
        let archivedRun = ArchivedRun(id: job.id.rawValue, projectName: tab.displayTitle, projectPath: tab.container.url.path, scheme: job.scheme, configuration: job.configuration, deviceName: job.destination.name, operation: launchInstalled ? "直接启动" : (quickRestartApplication == nil ? "Run" : "快速重启"), startedAt: tab.runStartedAt ?? Date(), ownerPID: ProcessInfo.processInfo.processIdentifier, status: "运行中")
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
        tab.statusMessage = launchInstalled ? "正在准备启动已安装 App…" : (quickRestartApplication == nil ? "正在准备 Run…" : "正在准备快速重启…")
        // 直接启动默认展示新一轮 Runtime，避免显示前次编译内容。
        if launchInstalled { tab.showBuildPane = false }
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
        if quickRestartApplication == nil {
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
            if launchInstalled {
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
            setPhase(.installing, message: "正在准备 iOS 26.5 模拟器…", tabID: tabID, job: job)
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
            setPhase(.preflighting, message: "正在准备 iOS 26.5 模拟器…", tabID: tabID, job: job)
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
        let consoleSpec = await simulator.launchConsoleSpec(bundleIdentifier: application.bundleIdentifier, destination: destination, executionID: consoleExecutionID)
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
            try await launchPhysical(tabID: tabID, job: job, destination: destination, application: installedApplication, directory: directory)
            tab(for: tabID)?.statusMessage = "运行中 · \(destination.name)"
        } catch is CancellationError {
            return
        } catch {
            await failJob(tabID: tabID, job: job, error: error, startedAt: startedAt)
        }
    }

    private func launchPhysical(tabID: ProjectID, job: ActiveJob, destination: PhysicalDeviceDestination, application: PhysicalInstalledApplication, directory: URL) async throws {
        try ensureCurrent(tabID: tabID, job: job)
        setPhase(.preparingLogs, message: "正在连接真机控制台日志…", tabID: tabID, job: job)
        let consoleExecutionID = ExecutionID()
        // 真机 App 会把 NSLog、os_log 适配层及部分框架日志写到 stderr；两路必须独立分帧后汇入同一 Console。
        let consoleStdoutFramer = UTF8LineFramer()
        let consoleStderrFramer = UTF8LineFramer()
        let launchJSONURL = directory.appendingPathComponent("Launch.json")
        // 每次启动独立清空错误，旧作业回调通过作业身份和阶段校验隔离。
        tab(for: tabID)?.physicalLaunchError = nil
        register(consoleExecutionID, tabID: tabID)
        tab(for: tabID)?.appProcessState = .launching
        tab(for: tabID)?.consoleSourceState = .connecting
        tab(for: tabID)?.unifiedSourceState = .disabled
        let consoleSpec = await physicalDevice.launchConsoleSpec(bundleIdentifier: application.bundleIdentifier, destination: destination, jsonURL: launchJSONURL, executionID: consoleExecutionID)
        Task { [weak self] in
            guard let self else { return }
            var consoleErrorMessage: String?
            // Console 结束时同时记录启动失败，不能仅走 running 阶段的退出对账。
            var launchError: Error?
            do {
                let result = try await self.supervisor.run(consoleSpec) { [weak self] chunk in
                    let framer = chunk.stream == .stdout ? consoleStdoutFramer : consoleStderrFramer
                    Task { let lines = await framer.append(chunk.data); await self?.appendConsoleLines(lines, tabID: tabID, job: job) }
                }
                if let tail = await consoleStdoutFramer.finish() { self.appendConsoleLines([tail], tabID: tabID, job: job) }
                if let tail = await consoleStderrFramer.finish() { self.appendConsoleLines([tail], tabID: tabID, job: job) }
                // 非零退出优先传递真实原因，避免继续等待不存在的 App 进程。
                if result.exitCode != 0 { launchError = PhysicalDeviceAdapterError.launchFailure(from: result); consoleErrorMessage = launchError?.localizedDescription } else if !Self.isParseableJSONObject(at: launchJSONURL) { consoleErrorMessage = "Launch JSON unavailable" }
            } catch {
                consoleErrorMessage = error.localizedDescription
                // 命令本身无法启动时也结束进程等待。
                launchError = error
            }
            // 用户停止、新作业和已运行的 Console 退出均不回写启动错误；锁屏拒绝明确表示没有启动。
            if let launchError, let tab = self.tab(for: tabID), tab.activeJob?.id == job.id, tab.activeJob?.generation == job.generation, tab.runPhase == .launching { tab.physicalLaunchError = launchError; if let physicalError = launchError as? PhysicalDeviceAdapterError, case .deviceLocked = physicalError { tab.appProcessState = .notRunning } }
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
            if let error = tab(for: tabID)?.physicalLaunchError { throw error }
            do {
                process = try await physicalDevice.processIdentity(application: application, destination: destination)
                break
            } catch PhysicalDeviceAdapterError.processIdentityUnavailable {
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        try ensureCurrent(tabID: tabID, job: job)
        // 进程查询挂起期间也可能收到失败回调，在建立所有权或报超时前再次核对。
        if let error = tab(for: tabID)?.physicalLaunchError { throw error }
        guard let process else { throw PhysicalDeviceAdapterError.processIdentityUnavailable }
        let ownership = PhysicalAppOwnership(deviceID: destination.id, bundleIdentifier: application.bundleIdentifier, installedAppURLPrefix: application.installedURLPrefix, installedExecutablePath: application.installedExecutablePath, process: process, launchGeneration: job.generation)
        tab(for: tabID)?.activeJob?.processIdentifier = process.processIdentifier
        tab(for: tabID)?.activeJob?.physicalOwnership = ownership
        tab(for: tabID)?.appProcessState = .running
        tab(for: tabID)?.consoleSourceState = .streaming
        setPhase(.running, message: "运行中 · \(destination.name)", tabID: tabID, job: job)
        let processMonitorTask = Task { [weak self] in
            guard let self else { return }
            await self.monitorPhysicalProcess(tabID: tabID, job: job, ownership: ownership)
        }
        tab(for: tabID)?.processMonitorTask = processMonitorTask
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

    private func stopActiveJob(_ tabID: ProjectID, finalOutcome: RunOutcome?) async {
        guard let tab = tab(for: tabID), let job = tab.activeJob else { return }
        // 退出等待已开始的停止完成，复用其结果，避免同时释放租约或删除临时目录。
        if tab.runPhase == .stopping { while tab.activeJob?.id == job.id && tab.runPhase == .stopping { try? await Task.sleep(for: .milliseconds(50)) }; return }
        tab.runPhase = .stopping
        tab.statusMessage = "正在停止…"
        tab.processMonitorTask?.cancel()
        tab.processMonitorTask = nil
        tab.orchestrationTask?.cancel()
        tab.orchestrationTask = nil
        let physicalStopError = job.destination.physical == nil ? nil : await stopOwnedApplication(tab: tab, job: job)
        let executionIDs = tab.activeExecutionIDs
        await supervisor.cancelAll(executionIDs)
        let simulatorStopError = job.destination.simulator == nil ? nil : await stopOwnedApplication(tab: tab, job: job)
        let stopError = physicalStopError ?? simulatorStopError
        if let directory = tab.temporaryDirectory { try? await temporaryDirectories.cleanup(directory, for: job.id) }
        tab.activeExecutionIDs.removeAll()
        tab.temporaryDirectory = nil
        tab.leaseKey = nil
        tab.leaseOwner = nil
        // 停止完成前提交本轮余下日志，再撤销作业身份以拒绝旧回调。
        flushRuntimeLogs(tab)
        tab.activeJob = nil
        tab.appProcessState = stopError == nil ? .notRunning : .stateUnknown
        tab.consoleSourceState = .stopped
        tab.unifiedSourceState = .stopped
        tab.runPhase = .finished
        tab.runEndedAt = Date()
        tab.runOutcome = stopError == nil ? finalOutcome : .failed
        tab.errorMessage = stopError?.localizedDescription
        tab.statusMessage = stopError == nil ? (finalOutcome == .cancelled ? "已取消" : "已停止，可以重新运行") : "停止未确认 · \(stopError?.localizedDescription ?? "未知错误")"
        logArchive.finish(job.id.rawValue, status: tab.statusMessage)
    }

    private func failJob(tabID: ProjectID, job: ActiveJob, error: Error, startedAt: Date) async {
        // 取消旧任务时由停止流程负责清理，避免命令退出错误再次进入失败清理。
        guard !Task.isCancelled, let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.runPhase != .stopping else { return }
        tab.processMonitorTask?.cancel()
        tab.processMonitorTask = nil
        let physicalStopError = job.destination.physical == nil ? nil : await stopOwnedApplication(tab: tab, job: job)
        let executionIDs = tab.activeExecutionIDs
        await supervisor.cancelAll(executionIDs)
        let simulatorStopError = job.destination.simulator == nil ? nil : await stopOwnedApplication(tab: tab, job: job)
        let stopError = physicalStopError ?? simulatorStopError
        if let directory = tab.temporaryDirectory { try? await temporaryDirectories.cleanup(directory, for: job.id) }
        tab.activeExecutionIDs.removeAll()
        tab.temporaryDirectory = nil
        tab.leaseKey = nil
        tab.leaseOwner = nil
        flushRuntimeLogs(tab)
        tab.activeJob = nil
        tab.runPhase = .finished
        tab.runEndedAt = Date()
        tab.runOutcome = .failed
        let physicalStateUnknown = job.destination.physical != nil && (tab.appProcessState == .launching || Self.isUncertainPhysicalProcessError(error))
        tab.appProcessState = stopError == nil && !physicalStateUnknown ? .notRunning : .stateUnknown
        tab.consoleSourceState = .stopped
        tab.unifiedSourceState = .stopped
        tab.errorMessage = stopError.map { "\(error.localizedDescription)\n\($0.localizedDescription)" } ?? error.localizedDescription
        tab.statusMessage = "失败"
        tab.showBuildPane = true
        // 构建成功摘要可能已自动隐藏，后续安装或运行失败仍需显示错误摘要。
        tab.showBuildSummary = true
        tab.buildSummary = BuildSummary(outcome: .failed, duration: Date().timeIntervalSince(startedAt), lineCount: tab.buildLines.count, title: "运行失败", completedAt: Date())
        logArchive.finish(job.id.rawValue, status: "失败：\(tab.lastRunError ?? error.localizedDescription)")
    }

    private func stopOwnedApplication(tab: ProjectTabModel, job: ActiveJob) async -> Error? {
        guard let key = tab.leaseKey, let owner = tab.leaseOwner, await registry.owns(key: key, owner: owner) else { return nil }
        var stopError: Error?
        if let simulatorDestination = job.destination.simulator {
            do { try await simulator.terminate(bundleIdentifier: key.bundleIdentifier, destination: simulatorDestination) } catch { stopError = error }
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
        guard let tab = tab(for: tabID), tab.activeJob?.id == job.id, tab.activeJob?.generation == job.generation, tab.activeJob?.processIdentifier == expectedProcessIdentifier, tab.runPhase == .running else { return }
        tab.processMonitorTask?.cancel()
        tab.processMonitorTask = nil
        let executionIDs = tab.activeExecutionIDs
        await supervisor.cancelAll(executionIDs)
        if let key = tab.leaseKey, let owner = tab.leaseOwner, await registry.owns(key: key, owner: owner) { await registry.release(key: key, owner: owner) }
        if let directory = tab.temporaryDirectory { try? await temporaryDirectories.cleanup(directory, for: job.id) }
        tab.activeExecutionIDs.removeAll()
        tab.temporaryDirectory = nil
        tab.leaseKey = nil
        tab.leaseOwner = nil
        flushRuntimeLogs(tab)
        tab.activeJob = nil
        tab.appProcessState = state
        tab.consoleSourceState = .stopped
        tab.unifiedSourceState = .stopped
        tab.runPhase = .finished
        tab.runEndedAt = Date()
        tab.runOutcome = state == .exited ? .succeeded : .failed
        tab.statusMessage = message
        logArchive.finish(job.id.rawValue, status: message)
    }

    private func loadMetadata(for tabID: ProjectID) async {
        guard let tab = tab(for: tabID) else { return }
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
            if current.selectedDestinationID.isEmpty { current.selectedDestinationID = (destinations.first(where: { $0.physical != nil }) ?? destinations.first)?.id ?? "" }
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
        let prefix = stream == .stderr ? "stderr │ " : ""
        let boundedLines = lines.filter { !$0.isEmpty }.map { Self.boundedText(prefix + $0, maximumBytes: 64 * 1_024) }
        logArchive.appendBuild(boundedLines, runID: job.id.rawValue)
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

    private func appendRuntimeEntry(_ entry: RuntimeLogEntry, to tab: ProjectTabModel) {
        let boundedEntry = RuntimeLogEntry(id: entry.id, timestamp: entry.timestamp, level: entry.level, source: entry.source, subsystem: Self.boundedText(entry.subsystem, maximumBytes: 8 * 1_024), category: Self.boundedText(entry.category, maximumBytes: 8 * 1_024), process: Self.boundedText(entry.process, maximumBytes: 8 * 1_024), thread: Self.boundedText(entry.thread, maximumBytes: 8 * 1_024), message: Self.boundedText(entry.message, maximumBytes: 64 * 1_024))
        // 保存采集入口的记录，不等待 UI 发布，确保清空待发布队列也不丢磁盘日志。
        if let job = tab.activeJob {
            logArchive.appendRuntime(boundedEntry, runID: job.id.rawValue)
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
        var removedIDs = Set<UInt64>()
        if total > 300_000 || bytes > 512 * 1_024 * 1_024 {
            let candidates = tab.runtimeLogs + entries
            let batchTarget = min(total, max(1_000, total - 300_000))
            for entry in candidates {
                if removedIDs.count >= batchTarget && bytes <= 512 * 1_024 * 1_024 {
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
        entry.subsystem.utf8.count + entry.category.utf8.count + entry.process.utf8.count + entry.thread.utf8.count + entry.message.utf8.count + 64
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
        tab.consoleSourceState = .degraded
        for attempt in 0..<2 {
            do {
                switch try await physicalDevice.ownershipState(ownership) {
                case .owned:
                    if let message, !message.isEmpty { tab.statusMessage = "运行中 · 控制台日志连接异常" }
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
        guard tab.loadState == .ready, !tab.selectedScheme.isEmpty, !tab.selectedConfiguration.isEmpty, let destination = destinations.first(where: { $0.id == tab.selectedDestinationID }) else { return nil }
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
            // 保留旧存储格式兼容性，但不再保存设备，确保每次启动重新按真机优先选择。
            return PersistedProjectTab(path: tab.container.url.path, kind: tab.container.kind, selectedScheme: tab.selectedScheme.isEmpty ? nil : tab.selectedScheme, selectedConfiguration: tab.selectedConfiguration.isEmpty ? nil : tab.selectedConfiguration, selectedDestinationID: nil, customTitle: tab.customTitle)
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
            return nil
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return ProjectContainer(id: ProjectID(rawValue: resolved.path), url: resolved, kind: kind)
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
