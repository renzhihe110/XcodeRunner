import SwiftUI
import AppKit

// 历史页只读磁盘，分页与过滤均不触碰当前运行的内存日志和选区。
@MainActor
final class LogHistoryModel: ObservableObject {
    let archive: RunLogArchive
    @Published var runs: [ArchivedRun] = []
    @Published var selectedID: UUID?
    @Published var kind = ArchivedLogKind.runtime
    @Published private(set) var query = ""
    private var refreshTask: Task<Void, Never>?
    private var readTask: Task<Void, Never>?
    @Published var entries: [RuntimeLogEntry] = []
    @Published var loading = false
    @Published var error: String?
    @Published var offsets: [UInt64] = [0]
    @Published var nextOffset: UInt64 = 0
    @Published var hasMore = false
    private var revision = 0

    init(archive: RunLogArchive) { self.archive = archive }
    var selectedRun: ArchivedRun? { runs.first { $0.id == selectedID } }

    func open() {
        // 独立窗口重开时可能复用选中的记录，重新保护它再读磁盘。
        archive.protect(selectedID)
        refresh()
    }

    func refresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            do {
                let history = try await archive.history()
                guard !Task.isCancelled else { return }
                runs = history
                if selectedID == nil || !runs.contains(where: { $0.id == selectedID }) {
                    select(runs.first?.id)
                } else {
                    loadPage()
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    func select(_ id: UUID?) {
        selectedID = id
        archive.protect(id)
        offsets = [0]
        loadPage()
    }

    func changeKind(_ value: ArchivedLogKind) {
        kind = value
        offsets = [0]
        loadPage()
    }

    // 修改搜索词从整份文件开头搜索；短暂防抖并取消旧扫描，避免连续输入堆积任务。
    func changeQuery(_ value: String) {
        guard value != query else { return }
        query = value
        offsets = [0]
        loadPage(debounce: true)
    }

    func nextPage() {
        guard hasMore, !loading else { return }
        offsets.append(nextOffset)
        loadPage()
    }

    func previousPage() {
        guard offsets.count > 1, !loading else { return }
        offsets.removeLast()
        loadPage()
    }

    // 版本号拒绝快速切换记录/日志类型后迟到的读取结果。
    private func loadPage(debounce: Bool = false) {
        readTask?.cancel()
        revision += 1
        let request = revision
        entries = []
        error = nil
        hasMore = false
        guard let selectedID else {
            loading = false
            return
        }
        loading = true
        let kind = kind
        let offset = offsets.last ?? 0
        let query = query
        readTask = Task {
            do {
                if debounce {
                    try await Task.sleep(for: .milliseconds(200))
                }
                let page = try await archive.page(runID: selectedID, kind: kind, offset: offset, query: query)
                guard request == revision else { return }
                entries = page.entries
                nextOffset = page.nextOffset
                hasMore = page.hasMore
            } catch {
                guard request == revision else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }

    func close() {
        refreshTask?.cancel()
        readTask?.cancel()
        revision += 1
        loading = false
        archive.protect(nil)
    }
}

struct LogHistoryView: View {
    static let windowID = "log-history"

    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: LogHistoryModel
    @State private var selectedIDs: Set<UInt64> = []
    @State private var wraps = true
    @AppStorage("log-font-size-v1") private var fontSize = 12.0

    init(archive: RunLogArchive) {
        _model = StateObject(wrappedValue: LogHistoryModel(archive: archive))
    }

    var body: some View {
        HSplitView {
            sessionList.frame(minWidth: 205, idealWidth: 230, maxWidth: 265)
            reader.frame(minWidth: 620, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 840, minHeight: 500)
        .font(.system(size: 13))
        .foregroundStyle(RunnerPalette.text)
        .background(RunnerPalette.window)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("刷新", systemImage: "arrow.clockwise") {
                    model.refresh()
                }
                .disabled(model.loading)
                .help("刷新历史记录和当前日志")
                Button("打开日志目录", systemImage: "folder", action: revealSelectedLog)
                    .help("在 Finder 中定位当前日志")
            }
        }
        .onExitCommand { dismiss() }
        .onAppear { model.open() }
        .onDisappear { model.close() }
        .onChange(of: model.selectedID) { _, _ in selectedIDs = [] }
        .onChange(of: model.kind) { _, _ in selectedIDs = [] }
        .onChange(of: model.offsets) { _, _ in selectedIDs = [] }
        .onChange(of: model.query) { _, _ in selectedIDs = [] }
    }

    private var sessionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            List {
                ForEach(model.runs) { run in
                    Button {
                        model.select(run.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(run.projectName).fontWeight(.semibold).lineLimit(2)
                            Text(run.startedAt.formatted(date: .numeric, time: .standard)).font(.caption).monospacedDigit()
                            Text("\(run.operation) · \(run.deviceName)").font(.caption).lineLimit(1)
                            Text(run.displayStatus).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            if run.archiveError != nil {
                                Label("保存不完整", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(model.selectedID == run.id ? Color.accentColor.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RunnerMotionButtonStyle())
                    .accessibilityAddTraits(model.selectedID == run.id ? .isSelected : [])
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .overlay {
                if model.runs.isEmpty {
                    ContentUnavailableView("暂无历史日志", systemImage: "clock", description: Text("下一次 Run、快速重启或直接启动时自动保存。"))
                }
            }
            Divider()
            Text("保留最近 40 次记录")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .help("运行中和正在查看的记录受保护")
        }
        .background(RunnerPalette.chrome)
    }

    private var reader: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let run = model.selectedRun {
                let details = [run.scheme, run.configuration, run.projectPath].filter { !$0.isEmpty }.joined(separator: " · ")
                VStack(alignment: .leading, spacing: 8) {
                    Text(run.projectName).font(.headline).textSelection(.enabled)
                    if !details.isEmpty {
                        Text(details)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(details)
                    }
                    HStack(spacing: 10) {
                        Picker("日志类型", selection: Binding(get: { model.kind }, set: { model.changeKind($0) })) {
                            ForEach(ArchivedLogKind.allCases, id: \.self) { kind in
                                Text(kind.rawValue).tag(kind)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 152)
                        TextField("搜索本次运行的全部正文", text: Binding(get: { model.query }, set: { model.changeQuery($0) }))
                            .textFieldStyle(.roundedBorder)
                            .frame(minWidth: 150)
                        Toggle("自动换行", isOn: $wraps).toggleStyle(.checkbox).fixedSize()
                        Divider().frame(height: 18)
                        fontControls
                    }
                    if let warning = run.archiveError {
                        Text(warning).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    }
                    if run.isActive {
                        Text("本轮仍在采集；点击刷新读取最新已保存内容。").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(14)
                Divider()
                if model.loading {
                    ProgressView(model.query.isEmpty ? "正在读取日志…" : "正在搜索本次运行的完整日志…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    RuntimeLogTable(
                        entries: model.entries,
                        selectedIDs: $selectedIDs,
                        visibleColumns: ["time", "level", "message"],
                        fontSize: fontSize,
                        wrapsMessages: wraps,
                        followsLatest: false,
                        findText: model.query,
                        currentFindID: nil,
                        findNavigationRevision: 0,
                        isCurrentSession: { true },
                        maximumMetadataFontSize: 13
                    )
                    .id("\(run.id)-\(model.kind)-\(model.offsets.last ?? 0)-\(model.query)")
                    .overlay {
                        if model.entries.isEmpty && model.error == nil {
                            Text(!model.query.isEmpty ? "本次运行的\(model.kind.rawValue)中没有匹配内容" : (model.kind == .build ? "本轮没有构建输出（快速重启或直接启动会跳过构建）" : "本轮尚无运行日志")).foregroundStyle(.secondary)
                        }
                    }
                }
                Divider()
                HStack {
                    Button("上一页") { model.previousPage() }.disabled(model.offsets.count <= 1 || model.loading)
                    Text("第 \(model.offsets.count) 页 · \(model.query.isEmpty ? "显示" : "匹配") \(model.entries.count) 条\(model.hasMore ? " · 还有更多" : " · 已到末尾")").font(.caption).foregroundStyle(.secondary)
                    Button("下一页") { model.nextPage() }.disabled(!model.hasMore || model.loading)
                    Spacer()
                    Button("在 Finder 中显示", action: revealSelectedLog)
                }.padding(12)
            } else {
                ContentUnavailableView("选择一次运行", systemImage: "doc.text.magnifyingglass", description: Text("历史阅读不会改变当前运行和实时日志。"))
            }
            if let error = model.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled).padding(12)
            }
        }
    }

    private func revealSelectedLog() {
        let archive = model.archive
        if let run = model.selectedRun {
            let file = archive.logFileURL(runID: run.id, kind: model.kind)
            if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                NSWorkspace.shared.activateFileViewerSelecting([file])
                return
            }

            // 归档缺少当前日志时，仍可查看这次记录目录中的其他文件。
            let folder = file.deletingLastPathComponent()
            if (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                NSWorkspace.shared.open(folder)
                return
            }
        }
        NSWorkspace.shared.open(archive.directory)
    }

    private var fontControls: some View {
        HStack(spacing: 5) {
            Button("缩小正文字号", systemImage: "textformat.size.smaller") {
                fontSize = max(8, fontSize - 1)
            }
            .labelStyle(.iconOnly)
            .disabled(fontSize <= 8)
            .help("缩小正文字号")

            Text("\(Int(fontSize)) pt")
                .font(.caption)
                .monospacedDigit()
                .frame(width: 35)
                .accessibilityLabel("正文字号")
                .accessibilityValue("\(Int(fontSize)) 磅")

            Button("放大正文字号", systemImage: "textformat.size.larger") {
                fontSize = min(32, fontSize + 1)
            }
            .labelStyle(.iconOnly)
            .disabled(fontSize >= 32)
            .help("放大正文字号")
        }
        .fixedSize()
    }
}
