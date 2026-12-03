import AppKit
import SwiftUI

// 抓包阅读器嵌入主窗口，切换面板不影响工作区持有的采集任务。
struct NetworkCaptureView: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    @ObservedObject var capture: NetworkCaptureModel
    @ObservedObject var tab: ProjectTabModel
    @AppStorage("runner-dark-theme-v1") private var darkTheme = false
    @State private var showsScope = false
    @State private var showsBase64Decoder = false
    @State private var showsInstalledCapture = false

    private var runDestination: RunDestination? {
        workspace.destinations.first { $0.id == tab.selectedDestinationID }
    }

    private var isAndroid: Bool { tab.container.kind == .android }

    private var destination: PhysicalDeviceDestination? {
        workspace.destinations.first { $0.id == tab.selectedDestinationID }?.physical
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                requestList.frame(minWidth: 350, idealWidth: 490, maxWidth: 620)
                Group {
                    if let entry = capture.entries.first(where: { $0.id == capture.selectedID }) {
                        HTTPRequestInspector(entry: entry)
                    } else {
                        ContentUnavailableView("选择一条请求", systemImage: "network", description: Text(capture.mode == .sdk ? "连接已接入 SDK 的 App，请求发起后会实时显示。" : "开始抓包后操作目标 App，停止录制即可查看请求。"))
                    }
                }.frame(minWidth: 570, maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack(spacing: 10) {
                if capture.isBusy {
                    ProgressView().controlSize(.small)
                }
                Text(capture.message).lineLimit(2).textSelection(.enabled)
                Spacer(minLength: 8)
                Text("\(capture.entries.count) 条请求 · \(capture.mode == .sdk ? "SDK 实时" : "最长 300 秒")").monospacedDigit().fixedSize()
            }.font(.callout).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical, 10)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(RunnerPalette.window).preferredColorScheme(darkTheme ? .dark : .light)
        .onAppear {
            if isAndroid && !capture.isBusy {
                capture.selectMode(.sdk)
            }
        }
        .onChange(of: isAndroid) { _, android in
            if android && !capture.isBusy {
                capture.selectMode(.sdk)
            }
        }
        .sheet(isPresented: $showsInstalledCapture) {
            InstalledCapturePicker(capture: capture, tab: tab).environmentObject(workspace)
        }
        .sheet(isPresented: $showsBase64Decoder) { Base64DecoderView() }
    }

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Image(systemName: "network").font(.title2).foregroundStyle(RunnerPalette.accent)
                // 标题、目标和说明入口同排，说明使用浮层避免增加工具栏高度。
                Text("网络抓包").font(.headline).fixedSize()
                Text(capture.targetDescription == "尚未选择目标" ? "\(tab.selectedScheme) · \(runDestination?.name ?? "请选择设备")" : capture.targetDescription).font(.callout).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
                Button { showsScope.toggle() } label: {
                    Image(systemName: "info.circle")
                }.buttonStyle(RunnerMotionButtonStyle()).help("采集范围与说明").accessibilityLabel("采集范围与说明")
                    .popover(isPresented: $showsScope) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("采集范围与说明").font(.headline)
                            Text(capture.mode == .sdk ? "需要在 iOS / Android 开发 App 接入 Runner SDK。请求发起即显示，完成后补齐；正文最多保留前 512 KiB。iOS 使用 URLSession/AFNetworking Hook，Android 使用 OkHttp 拦截器。切换 Tab 不会停止采集，断连后需重新开始。" : "适用于可调试 App 的 URLSession／CFNetwork 请求。Apple 会在设备级记录 HTTP 明文并写入设备系统日志，结束后最多持续 60 秒。本页面只展示能确认属于目标进程的请求。切换 Tab 不会停止采集，新录制会清空上次结果。")
                            Text(capture.mode == .sdk ? "无需证书 · 需要接入 SDK · 实时显示" : "无需证书 · 停止后查看").foregroundStyle(.secondary)
                        }.font(.callout).padding(18).frame(width: 360)
                    }
                Spacer()
                // 独立选择设备上的开发包，不依赖当前 Scheme。
                if !isAndroid {
                    Button("已安装 App…") { showsInstalledCapture = true }.disabled(capture.isBusy)
                }
                Button {
                    if capture.mode == .sdk, let runDestination {
                        capture.startSDK(container: tab.container, scheme: tab.selectedScheme, configuration: tab.selectedConfiguration, destination: runDestination, bundleID: isAndroid ? tab.androidConfiguration.packageName : nil)
                    } else if let destination {
                        capture.start(container: tab.container, scheme: tab.selectedScheme, configuration: tab.selectedConfiguration, destination: destination)
                    }
                } label: { Label("开始抓包", systemImage: "record.circle") }
                    .buttonStyle(.borderedProminent).disabled(capture.isBusy || (capture.mode == .sdk ? (runDestination?.physical == nil && runDestination?.android == nil) : destination == nil) || tab.loadState != .ready || tab.isRefreshingSession || (tab.isBusy && tab.runPhase != .running))
                Button(capture.isStopping ? "正在停止…" : "停止抓包", systemImage: "stop.fill") {
                    Task { await capture.stop() }
                }.disabled(!capture.isBusy || capture.isStopping)
                // 解码工具独立于抓包选择，可随时粘贴文本查看结果。
                Button("Base64 解码", systemImage: "character.cursor.ibeam") { showsBase64Decoder = true }
                // 仅在本次保留诊断证据时显示入口，便于直接打开原始 trace。
                if let directory = capture.diagnosticDirectory {
                    Button("诊断文件", systemImage: "folder") { NSWorkspace.shared.open(directory) }
                        .help("包含原始设备级采集记录，可能含敏感内容；排查完成后可手动删除。")
                }
                Button("导出 HAR…", systemImage: "square.and.arrow.up") { capture.exportHAR() }.disabled(capture.isBusy || capture.entries.isEmpty)
            }.controlSize(.large)
            // 两套采集共用阅读器；运行中锁定模式，避免中途切换误解结果来源。
            HStack(spacing: 12) {
                Picker("采集模式", selection: Binding(get: { capture.mode }, set: { capture.selectMode($0) })) {
                    Text("Instruments").tag(NetworkCaptureMode.instruments).disabled(isAndroid)
                    Text("SDK 实时").tag(NetworkCaptureMode.sdk)
                }.pickerStyle(.segmented).frame(width: 250).disabled(capture.isBusy || isAndroid)
                Text(capture.mode == .sdk ? "iOS / Android · 需接入 SDK · 请求发起即显示" : "iOS · 无需接入 SDK · 停止后查看")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 18).padding(.vertical, 10).background(RunnerPalette.chrome)
    }

    private var requestList: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("筛选 URL、方法或状态码", text: $capture.search).textFieldStyle(.plain)
                Text("\(capture.filteredEntries.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(12).background(RunnerPalette.chrome)
            Divider()
            Table(capture.filteredEntries, selection: $capture.selectedID) {
                TableColumn("方法") { entry in
                    Text(entry.method).font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(entry.method == "GET" ? RunnerPalette.teal : RunnerPalette.accent)
                }.width(48)
                TableColumn("状态") { entry in
                    Text(entry.status).font(.callout.monospacedDigit()).foregroundStyle(entry.status.hasPrefix("2") ? RunnerPalette.success : RunnerPalette.warning)
                }.width(62)
                TableColumn("请求") { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(URL(string: entry.url)?.host ?? entry.url).font(.callout.weight(.medium)).lineLimit(1)
                        Text(URL(string: entry.url)?.path ?? entry.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }.padding(.vertical, 5).help(entry.url)
                }
                TableColumn("耗时", value: \.duration).width(82)
            }.alternatingRowBackgrounds(.disabled)
        }
    }
}

// 请求/响应与正文/头部分成两层切换，格式化和嵌套展开均只影响当前阅读副本。
private struct HTTPRequestInspector: View {
    let entry: CapturedHTTPRequest
    @State private var showsResponse = false
    @State private var showsHeaders = false
    @State private var formatted = true
    @State private var expandEmbeddedJSON = true
    @State private var wrapsText = true
    @State private var foldCommand = 0
    @AppStorage("network-reader-font-size") private var fontSize = 14.0

    private var details: HTTPMessageDetails { showsResponse ? entry.responseDetails : entry.requestDetails }
    private var text: String {
        if showsHeaders {
            return details.headers.isEmpty ? "（未记录请求头）" : details.headers
        }
        if formatted && details.isJSON {
            return expandEmbeddedJSON ? details.expandedBody : details.formattedBody
        }
        return details.body
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(entry.method).font(.callout.bold()).foregroundStyle(RunnerPalette.accent)
                    Text("\(entry.source) · \(entry.status) · \(entry.duration)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    Button("复制 URL", systemImage: "link") { copy(entry.url) }.labelStyle(.iconOnly).help("复制完整 URL")
                }
                if !entry.captureNote.isEmpty {
                    Text(entry.captureNote).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Text(entry.url).font(.system(size: 14, weight: .medium)).lineLimit(3).textSelection(.enabled).help(entry.url)
                HStack {
                    Picker("消息", selection: $showsResponse) {
                        Text("请求").tag(false)
                        Text("响应").tag(true)
                    }.pickerStyle(.segmented).frame(width: 180)
                    Spacer()
                    Text(details.mimeType.isEmpty ? (details.isJSON ? "JSON" : "正文") : details.mimeType).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
            }.padding(18)
            Divider()
            HStack(spacing: 12) {
                Picker("内容", selection: $showsHeaders) {
                    Text("正文").tag(false)
                    Text("Headers").tag(true)
                }.pickerStyle(.segmented).frame(width: 160)
                if !showsHeaders && details.isJSON {
                    Picker("显示格式", selection: $formatted) {
                        Text("格式化").tag(true)
                        Text("原文").tag(false)
                    }.pickerStyle(.segmented).frame(width: 160)
                }
                Spacer()
                Button("复制内容", systemImage: "doc.on.doc") { copy(text) }.help("复制当前显示的内容")
            }.padding(.horizontal, 16).padding(.vertical, 10).background(RunnerPalette.chrome)
            HStack(spacing: 14) {
                if !showsHeaders && details.isJSON && formatted {
                    Button("全部展开") { foldCommand = abs(foldCommand) + 1 }
                    Button("全部收起") { foldCommand = -(abs(foldCommand) + 1) }
                    Toggle("展开内嵌 JSON", isOn: $expandEmbeddedJSON).help("把字符串中的 JSON 展开为结构，仅用于阅读；原文和 HAR 中的类型与内容不变。")
                }
                Toggle("自动换行", isOn: $wrapsText)
                Spacer()
                Button("缩小字号", systemImage: "textformat.size.smaller") { fontSize = max(11, fontSize - 1) }.labelStyle(.iconOnly).disabled(fontSize <= 11)
                Text("\(Int(fontSize))").monospacedDigit().frame(width: 20)
                Button("放大字号", systemImage: "textformat.size.larger") { fontSize = min(24, fontSize + 1) }.labelStyle(.iconOnly).disabled(fontSize >= 24)
            }.font(.callout).toggleStyle(.checkbox).padding(.horizontal, 16).padding(.vertical, 8)
            Divider()
            HTTPTextReader(text: text, fontSize: fontSize, wraps: wrapsText, highlightsJSON: !showsHeaders && details.isJSON && formatted, foldCommand: foldCommand)
            HStack {
                Text(showsHeaders ? "Headers" : (formatted && details.isJSON ? "JSON 格式化视图" : "原始正文"))
                if !showsHeaders && formatted && details.isJSON && expandEmbeddedJSON {
                    Text("· 内嵌 JSON 已展开，仅影响展示")
                }
                Spacer()
                Text("\(text.split(separator: "\n", omittingEmptySubsequences: false).count) 行")
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 8)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// 原生只读文本视图支持选取、复制和宽度跟随，避免 SwiftUI Text 将长正文撑成横向长条。
private struct HTTPTextReader: NSViewRepresentable {
    let text: String
    let fontSize: Double
    let wraps: Bool
    let highlightsJSON: Bool
    var foldCommand = 0
    @Environment(\.colorScheme) private var colorScheme

    // 折叠使用格式化文本的行索引，保留原始正文；换请求时重新默认全展开。
    final class Coordinator: NSObject, NSTextViewDelegate {
        var signature = ""
        var fontSize = 0.0
        var highlightsJSON = false
        var colorScheme: ColorScheme?
        var foldCommand = 0
        var collapsed = Set<Int>()
        var ranges: [Int: Int] = [:]
        var original = NSAttributedString(string: "")

        func prepareRanges() {
            ranges = [:]
            var stack: [Int] = []
            for (index, line) in signature.components(separatedBy: "\n").enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed == "}" || trimmed == "}," || trimmed == "]" || trimmed == "]," {
                    if let start = stack.popLast() {
                        ranges[start] = index
                    }
                }
                if trimmed.hasSuffix("{") || trimmed.hasSuffix("[") {
                    stack.append(index)
                }
            }
        }

        func render(in view: NSTextView) {
            let result = NSMutableAttributedString(string: "")
            let lines = signature.components(separatedBy: "\n")
            var offset = 0
            var hiddenThrough = -1
            for (index, line) in lines.enumerated() {
                let length = (line as NSString).length
                defer { offset += length + 1 }
                if index <= hiddenThrough {
                    continue
                }
                if let end = ranges[index] {
                    let arrow = NSMutableAttributedString(string: collapsed.contains(index) ? "▸ " : "▾ ", attributes: [.font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular), .link: "jsonfold:\(index)"])
                    result.append(arrow)
                    result.append(original.attributedSubstring(from: NSRange(location: offset, length: length)))
                    if collapsed.contains(index) {
                        let closing = lines[end].trimmingCharacters(in: .whitespaces)
                        result.append(NSAttributedString(string: " … \(closing)", attributes: [.font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]))
                        hiddenThrough = end
                    }
                } else {
                    result.append(NSAttributedString(string: "  ", attributes: [.font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)]))
                    result.append(original.attributedSubstring(from: NSRange(location: offset, length: length)))
                }
                if index < lines.count - 1 {
                    result.append(NSAttributedString(string: "\n"))
                }
            }
            view.textStorage?.setAttributedString(result)
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let value = (link as? URL)?.absoluteString ?? (link as? String ?? "")
            guard value.hasPrefix("jsonfold:"), let index = Int(value.dropFirst(9)) else { return false }
            if collapsed.contains(index) {
                collapsed.remove(index)
            } else {
                collapsed.insert(index)
            }
            let origin = textView.enclosingScrollView?.contentView.bounds.origin
            render(in: textView)
            if let origin, let scroll = textView.enclosingScrollView {
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = NSTextView(frame: .zero)
        view.delegate = context.coordinator
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.isVerticallyResizable = true
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainerInset = NSSize(width: 18, height: 16)
        view.usesFindBar = true
        view.isAutomaticLinkDetectionEnabled = false
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        scroll.hasHorizontalScroller = !wraps
        view.isHorizontallyResizable = !wraps
        view.autoresizingMask = wraps ? [.width] : []
        view.textContainer?.widthTracksTextView = wraps
        view.textContainer?.containerSize = NSSize(width: wraps ? max(1, scroll.contentSize.width - 36) : CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        if wraps {
            view.setFrameSize(NSSize(width: scroll.contentSize.width, height: view.frame.height))
        }
        let state = context.coordinator
        guard state.signature != text || state.fontSize != fontSize || state.highlightsJSON != highlightsJSON || state.colorScheme != colorScheme || state.foldCommand != foldCommand else { return }
        let changedText = state.signature != text
        state.signature = text
        state.fontSize = fontSize
        state.highlightsJSON = highlightsJSON
        state.colorScheme = colorScheme
        let content = NSMutableAttributedString(string: text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular), .foregroundColor: NSColor.labelColor])
        // 仅对 JSON token 着色，保持文字本身不变；换行与缩进仍来自 JSON 序列化。
        if highlightsJSON {
            let pattern = #""(?:\\.|[^"\\])*"|\b(?:true|false|null)\b|-?\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let nsText = text as NSString
                for match in regex.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
                    let token = nsText.substring(with: match.range)
                    var next = NSMaxRange(match.range)
                    while next < nsText.length && (nsText.character(at: next) == 32 || nsText.character(at: next) == 9) {
                        next += 1
                    }
                    let isKey = next < nsText.length && nsText.character(at: next) == 58
                    let color: NSColor = token.hasPrefix("\"") ? (isKey ? .systemBlue : .systemGreen) : .systemPurple
                    content.addAttribute(.foregroundColor, value: color, range: match.range)
                }
            }
        }
        // 只有格式化 JSON 显示折叠入口；复制按钮仍复制完整正文。
        state.original = content
        if changedText {
            state.collapsed.removeAll()
            state.prepareRanges()
        }
        if state.foldCommand != foldCommand {
            state.collapsed = foldCommand < 0 ? Set(state.ranges.keys) : []
            state.foldCommand = foldCommand
        }
        if highlightsJSON {
            state.render(in: view)
        } else {
            view.textStorage?.setAttributedString(content)
        }
        view.backgroundColor = NSColor.textBackgroundColor
        if changedText {
            view.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
    }
}

// 本地解码 UTF-8 文本；格式化仅用于结果展示，不更改抓包记录。
private struct Base64DecoderView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var output = ""
    @State private var error: String?
    @State private var isJSON = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Base64 解码").font(.title2.bold())
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("粘贴 Base64 内容后点击解码。支持空白和换行；请去掉 v1: 等业务前缀。JSON 结果会自动格式化。")
                .font(.callout).foregroundStyle(.secondary)
            Text("输入文本").font(.headline)
            TextEditor(text: $input).font(.system(size: 14, design: .monospaced))
                .accessibilityLabel("Base64 输入文本").frame(height: 150)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                .onChange(of: input) { _, _ in
                    output = ""
                    error = nil
                    isJSON = false
                }
            HStack {
                Button("解码") { decode() }.buttonStyle(.borderedProminent).disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                }
                Spacer()
                Button("清空") {
                    input = ""
                    output = ""
                    error = nil
                    isJSON = false
                }
            }
            Divider()
            HStack {
                Text(isJSON ? "解码结果 · JSON" : "解码结果").font(.headline)
                Spacer()
                Button("复制结果", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(output, forType: .string)
                }.disabled(output.isEmpty)
            }
            HTTPTextReader(text: output, fontSize: 14, wraps: true, highlightsJSON: isJSON)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
        }.padding(20).frame(width: 840, height: 640)
    }

    // 仅忽略空白，严格校验编码字符，避免把无效输入悄悄解码为错误内容。
    private func decode() {
        output = ""
        error = nil
        isJSON = false
        let normalized = input.components(separatedBy: .whitespacesAndNewlines).joined()
        guard !normalized.isEmpty, let data = Data(base64Encoded: normalized) else {
            error = "无效的 Base64，请检查内容及末尾的 = 填充。"
            return
        }
        guard let decoded = String(data: data, encoding: .utf8) else {
            error = "解码成功，但结果不是 UTF-8 文本，无法作为文本展示。"
            return
        }
        if let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]), let pretty = HTTPBodyFormatter.pretty(object) {
            output = pretty
            isJSON = true
        } else {
            output = decoded
        }
    }
}

// 查询结果按设备刷新，启动时重新核对安装路径与 PID，避免使用过期身份。
private struct InstalledCapturePicker: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var capture: NetworkCaptureModel
    let tab: ProjectTabModel
    @State private var deviceID = ""
    @State private var apps: [(bundleID: String, name: String)] = []
    @State private var selection = ""
    @State private var loading = false
    @State private var message = ""
    private var devices: [PhysicalDeviceDestination] { workspace.destinations.compactMap(\.physical) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("抓取已安装 App").font(.title2.bold())
            Text(capture.mode == .sdk ? "请选择已接入 RunnerCaptureKit 的开发 App，并先在手机上打开；连接时会核对包名与进程。" : "支持 CI／同事提供的开发签名包。请先在手机上打开目标 App；无需本地工程，实际附加权限以设备校验为准。")
                .font(.callout).foregroundStyle(.secondary)
            Picker("设备", selection: $deviceID) {
                Text("请选择设备").tag("")
                ForEach(devices, id: \.id) { device in Text(device.name).tag(device.id) }
            }
            Picker("开发 App", selection: $selection) {
                Text("请选择 App").tag("")
                ForEach(apps, id: \.bundleID) { app in Text("\(app.name) · \(app.bundleID)").tag(app.bundleID) }
            }.disabled(loading)
            HStack {
                if loading { ProgressView().controlSize(.small) }
                Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                Spacer()
                Button("刷新列表") { Task { await refresh() } }.disabled(loading || deviceID.isEmpty)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("开始抓包") {
                    if let device = devices.first(where: { $0.id == deviceID }) {
                        capture.start(container: tab.container, scheme: tab.selectedScheme, configuration: tab.selectedConfiguration, destination: device, installedBundleID: selection)
                        dismiss()
                    }
                }.buttonStyle(.borderedProminent).disabled(loading || selection.isEmpty || capture.isBusy || !devices.contains(where: { $0.id == deviceID }))
            }
        }.padding(24).frame(width: 620)
            .onAppear { deviceID = devices.first(where: { $0.id == tab.selectedDestinationID })?.id ?? devices.first?.id ?? "" }
            .task(id: deviceID) { await refresh() }
    }

    // 设备切换会取消旧查询；结果提交前再次核对设备，防止串用列表。
    private func refresh() async {
        let requestedID = deviceID
        apps = []
        selection = ""
        guard let device = devices.first(where: { $0.id == requestedID }) else { return }
        loading = true
        message = "正在读取开发 App…"
        do {
            let values = try await PhysicalDeviceAdapter(supervisor: CommandSupervisor()).captureApplications(destination: device)
            guard !Task.isCancelled, deviceID == requestedID else { return }
            apps = values
            message = values.isEmpty ? "此设备没有可列出的开发 App。" : "共 \(values.count) 个开发 App"
            loading = false
        } catch {
            guard !Task.isCancelled, deviceID == requestedID else { return }
            message = error.localizedDescription
            loading = false
        }
    }
}
