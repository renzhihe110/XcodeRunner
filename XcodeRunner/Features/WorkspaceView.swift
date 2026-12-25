import SwiftUI
import AppKit
import Carbon.HIToolbox
// 读取 Runner 自身进程的 CPU 时间，不启动外部采样进程。
import Darwin

// 自绘按钮共享短促的悬停和按下反馈，不改变尺寸、命中区域或业务状态。
struct RunnerMotionButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RunnerPalette.accent.opacity(isEnabled && hovering ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 5))
            .opacity(isEnabled ? (configuration.isPressed ? 0.65 : 1) : 0.45)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}

// MARK: - Native window composition, matching the selected reference.
struct WorkspaceView: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    @Environment(\.openWindow) private var openWindow
    // 每个窗口独立管理置顶与放大还原，菜单跟随当前聚焦窗口。
    @StateObject private var windowControls = RunnerWindowControls()
    // 拖入反馈覆盖整个工作区，空白页与已有工程共用打开入口。
    @State private var isDropTarget = false
    var body: some View {
        VStack(spacing: 0) {
            ProjectTabBar(openLogHistory: { openWindow(id: LogHistoryView.windowID) })
            // 保存失败不打断运行，用独立提示保留排查入口。
            if let error = workspace.logHistoryError {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(RunnerPalette.warning)
                    Spacer()
                    Button("历史日志") { openWindow(id: LogHistoryView.windowID) }
                    Button("关闭提示") { workspace.logHistoryError = nil }
                }.padding(8)
            }
            // 复用工作区外壳和工具栏；项目私有面板在内部按 ID 隔离。
            if let tab = workspace.selectedTab {
                ProjectWorkspace(tab: tab)
            } else {
                EmptyWorkspaceView()
            }
        }.font(.system(size: 13)).foregroundStyle(RunnerPalette.text).background(RunnerPalette.window).background(WindowChrome(controls: windowControls)).environmentObject(windowControls).focusedSceneValue(\.runnerWindowControls, windowControls).ignoresSafeArea(.container, edges: .top).onAppear { windowControls.workspace = workspace }.dropDestination(for: URL.self) { urls, _ in workspace.openDroppedProjects(urls); return !urls.isEmpty } isTargeted: { isDropTarget = $0 }.overlay { if isDropTarget { RoundedRectangle(cornerRadius: 8).stroke(RunnerPalette.teal, lineWidth: 3).overlay { Label("松开以打开 Xcode 或 Gradle 工程", systemImage: "plus.square.on.square").padding(18).background(RunnerPalette.chrome, in: RoundedRectangle(cornerRadius: 10)) }.allowsHitTesting(false) } }.onDisappear { workspace.stopAll() }
    }
}

// 快捷键请求带唯一序号，重复聚焦和从 Build 返回时均能交给当前 Runtime 视图。
enum RunnerLogAction { case find, filter, clear, pause, save, nextTab }
struct RunnerFocusRequest { let id = UUID(); let tabID: ProjectID; let action: RunnerLogAction }

// 窗口级状态不写入工作区；放大使用屏幕可用区域，保留菜单栏和 Dock 空间。
@MainActor final class RunnerWindowControls: ObservableObject {
    weak var window: NSWindow? {
        didSet {
            if window !== oldValue {
                RunnerBackgroundClearShortcut.shared.windowDidChange(self)
            }
        }
    }
    weak var workspace: WorkspaceModel?
    @Published var focusRequest: RunnerFocusRequest?
    // 菜单与本地快捷键共用窗口校验，弹出的保存面板不触发底层日志操作。
    var acceptsCommands: Bool { window?.isKeyWindow == true && window?.attachedSheet == nil && NSApp.modalWindow == nil }
    // 当前构建文本视图提供原生查找入口，弱引用避免延长视图生命周期。
    weak var buildOutputTextView: NSTextView?

    var acceptsBackgroundClear: Bool {
        guard let window, window.isVisible, !window.isMiniaturized, window.isOnActiveSpace,
              window.occlusionState.contains(.visible), window.attachedSheet == nil, NSApp.modalWindow == nil,
              let tab = workspace?.selectedTab else {
            return false
        }
        return !tab.showBuildPane && !tab.showNetworkPane
    }

    func perform(_ action: RunnerLogAction, fromBackground: Bool = false) {
        guard fromBackground ? (action == .clear && acceptsBackgroundClear) : acceptsCommands,
              let workspace else {
            return
        }
        if action == .nextTab {
            workspace.selectNextTab()
            return
        }
        guard let tab = workspace.selectedTab else { return }
        // 构建页就地查找，并停止跟随，避免新增输出覆盖匹配项的位置。
        if action == .find && tab.showBuildPane && !tab.showNetworkPane {
            guard let text = buildOutputTextView, text.window === window else { return }
            tab.followBuildLogs = false
            let item = NSMenuItem()
            item.tag = NSTextFinder.Action.showFindInterface.rawValue
            text.performTextFinderAction(item)
            return
        }
        if action == .find || action == .filter {
            tab.showBuildPane = false
            let logTab = workspace.runtimeLogTab(for: tab)
            if action == .find {
                logTab.showsFindBar = true
            }
            focusRequest = RunnerFocusRequest(tabID: logTab.id, action: action)
            return
        }
        guard !tab.showBuildPane && !tab.showNetworkPane else { return }
        let logTab = workspace.runtimeLogTab(for: tab)
        switch action {
        case .clear:
            workspace.clearRuntimeLogs(logTab.id)
        case .pause:
            logTab.followLogs.toggle()
        case .save:
            if let window {
                workspace.saveRuntimeLogs(logTab.id, window: window)
            }
        default:
            break
        }
    }

    @Published var isAlwaysOnTop = false { didSet { window?.level = isAlwaysOnTop ? .floating : .normal } }
    private var restoreFrame: NSRect?
    // 以实际窗口尺寸判断放大状态，避免重启或手工调整窗口后内存记录与界面脱节。
    func toggleZoom() { guard let window, !window.styleMask.contains(.fullScreen), let screen = window.screen else { return }; let visible = screen.visibleFrame; let frame = window.frame; let isMaximized = abs(frame.minX - visible.minX) < 1 && abs(frame.minY - visible.minY) < 1 && abs(frame.width - visible.width) < 1 && abs(frame.height - visible.height) < 1; if isMaximized { let width = min(visible.width, max(1_040, min(1_487, visible.width * 0.8))); let height = min(visible.height, max(680, min(1_058, visible.height * 0.8))); let fallback = NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height); let target = restoreFrame ?? fallback; restoreFrame = nil; window.setFrame(target, display: true, animate: true) } else { restoreFrame = frame; window.setFrame(visible, display: true, animate: true) } }
}

// 应用内多个工作区共用一个系统热键，按下时仍核对窗口与当前面板。
@MainActor private final class RunnerBackgroundClearShortcut: NSObject {
    static let shared = RunnerBackgroundClearShortcut()
    private static let hotKeyID = EventHotKeyID(signature: 0x5852434C, id: 1) // XRCL
    private let workspaces = NSHashTable<RunnerWindowControls>.weakObjects()
    private var eventHandler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?

    private override init() {
        super.init()
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else {
                return OSStatus(eventNotHandledErr)
            }
            var identifier = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            guard status == noErr else {
                return OSStatus(eventNotHandledErr)
            }
            return MainActor.assumeIsolated {
                let shortcut = RunnerBackgroundClearShortcut.shared
                let expectedID = RunnerBackgroundClearShortcut.hotKeyID
                guard identifier.signature == expectedID.signature, identifier.id == expectedID.id, let target = shortcut.target else {
                    return OSStatus(eventNotHandledErr)
                }
                target.perform(.clear, fromBackground: true)
                return noErr
            }
        }, 1, &eventType, nil, &eventHandler)

        let windowNotifications = [
            NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification, NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
            NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification
        ]
        for name in windowNotifications {
            NotificationCenter.default.addObserver(self, selector: #selector(contextDidChange(_:)), name: name, object: nil)
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            workspaceCenter.addObserver(self, selector: #selector(contextDidChange(_:)), name: name, object: nil)
        }
    }

    private var target: RunnerWindowControls? {
        // 热键随运行日志窗口的可见状态注册和释放。
        guard !NSApp.isHidden else {
            return nil
        }
        return workspaces.allObjects.first(where: \.acceptsBackgroundClear)
    }

    func windowDidChange(_ controls: RunnerWindowControls) {
        if controls.window == nil {
            workspaces.remove(controls)
        } else {
            workspaces.add(controls)
        }
        updateRegistration()
    }

    func updateRegistration() {
        guard eventHandler != nil else {
            return
        }
        if target != nil {
            if hotKey == nil {
                RegisterEventHotKey(UInt32(kVK_ANSI_D), UInt32(cmdKey), Self.hotKeyID, GetApplicationEventTarget(), 0, &hotKey)
            }
        } else if let hotKey {
            UnregisterEventHotKey(hotKey)
            self.hotKey = nil
        }
    }

    @objc private nonisolated func contextDidChange(_ notification: Notification) {
        Task { @MainActor in
            updateRegistration()
        }
    }
}

// 将当前窗口状态提供给 Window 菜单，避免操作到其他窗口或弹出的面板。
private struct RunnerWindowControlsKey: FocusedValueKey { typealias Value = RunnerWindowControls }
extension FocusedValues { var runnerWindowControls: RunnerWindowControls? { get { self[RunnerWindowControlsKey.self] } set { self[RunnerWindowControlsKey.self] = newValue } } }

// Keep real macOS window buttons in the same row as project tabs, not painted substitutes.
private struct WindowChrome: NSViewRepresentable {
    let controls: RunnerWindowControls
    // 显式观察外观，让原生窗口背景在切换主题时同步刷新。
    @Environment(\.colorScheme) private var colorScheme
    func makeNSView(context: Context) -> ChromeView { ChromeView() }
    // AppKit 挂载可能晚于 SwiftUI 更新，通过视图生命周期绑定实际窗口。
    func updateNSView(_ nsView: ChromeView, context: Context) { nsView.controls = controls; nsView.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua); nsView.bindWindow() }
    final class ChromeView: NSView {
        weak var controls: RunnerWindowControls?
        private var keyMonitor: Any?
        // 每个工作区窗口只在首次挂载时最大化，之后允许手动调整尺寸。
        private var didRequestInitialMaximize = false
        // 在焦点控件之前处理工作区快捷键，包括系统窗口循环快捷键所用的反引号键。
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow !== window, let controls, controls.window === window {
                controls.window = nil
            }
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
            guard newWindow != nil else {
                return
            }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.window, let controls = self.controls, controls.acceptsCommands else {
                    return event
                }
                let flags = event.modifierFlags.intersection([.command, .control, .shift, .option])
                guard flags == .command else {
                    return event
                }
                let key = event.charactersIgnoringModifiers?.lowercased()
                if key == "r" {
                    // 长按只提交一次，避免按键重复不断取消刚开始的新构建。
                    if !event.isARepeat, let workspace = controls.workspace, let tab = workspace.selectedTab, workspace.canRun(tab.id) {
                        workspace.run(tab.id)
                    }
                    return nil
                }
                let action: RunnerLogAction?
                if key == "`" || key == "~" {
                    action = .nextTab
                } else {
                    action = ["f": .find, "g": .filter, "k": .filter, "d": .clear, "p": .pause, "s": .save][key ?? ""]
                }
                guard let action else {
                    return event
                }
                controls.perform(action)
                return nil
            }
        }
        func bindWindow() { guard let window, let controls else { return }; controls.window = window; window.level = controls.isAlwaysOnTop ? .floating : .normal; effectiveAppearance.performAsCurrentDrawingAppearance { window.backgroundColor = NSColor(RunnerPalette.window) } }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            bindWindow()
            window?.titlebarAppearsTransparent = true
            window?.backgroundColor = NSColor(RunnerPalette.window)
            // 固定预览视口便于与稿子对照，不改变正常工作区的窗口恢复行为。
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--design-preview") {
                DispatchQueue.main.async { [weak self] in
                    guard let window = self?.window else { return }
                    let compact = ProcessInfo.processInfo.arguments.contains("--compact")
                    window.setFrame(NSRect(x: window.frame.minX, y: window.frame.minY, width: compact ? 1040 : 1487, height: compact ? 760 : 1058), display: true)
                    window.center()
                }
            }
            #endif
            // 启动时铺满屏幕可用区域，保留菜单栏和程序坞；设计预览使用固定视口。
            if let window, !didRequestInitialMaximize {
                didRequestInitialMaximize = true
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--design-preview") {
                    return
                }
                #endif
                DispatchQueue.main.async { [weak window] in
                    if let window, let screen = window.screen {
                        window.setFrame(screen.visibleFrame, display: true)
                    }
                }
            }
        }
        override func layout() {
            super.layout()
            guard let window, let container = window.standardWindowButton(.closeButton)?.superview else { return }
            container.setFrameSize(NSSize(width: container.frame.width, height: 55))
            container.setFrameOrigin(NSPoint(x: container.frame.minX, y: (container.superview?.bounds.height ?? 55) - 55))
            for (index, kind) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() { window.standardWindowButton(kind)?.setFrameOrigin(NSPoint(x: 21 + index * 24, y: 20)) }
        }
    }
}

// MARK: - Project tabs show independent live status.
private struct ProjectTabBar: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    @EnvironmentObject private var windowControls: RunnerWindowControls
    let openLogHistory: () -> Void
    // 跟踪横向滚动后的按钮区域，透明交互层只接收真正的标题栏空白处。
    @State private var buttonFrame = CGRect.zero
    // 同一命名空间只共享选中背景，工程内容仍按既有身份管理。
    @Namespace private var selectionAnimation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        // 开关固定在滚动区域之外，标题栏拖动层不会拦截主题按钮。
        HStack(spacing: 0) { ScrollViewReader { proxy in ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(workspace.tabs) { tab in ProjectTabButton(tab: tab, selected: tab.id == workspace.selectedTabID, selectionAnimation: selectionAnimation).id(tab.id).zIndex(tab.id == workspace.selectedTabID ? 1 : 0) }
                Button { workspace.chooseAndOpenProject() } label: { Image(systemName: "plus").font(.system(size: 21, weight: .light)).frame(width: 42, height: 36).runnerBorder() }.buttonStyle(RunnerMotionButtonStyle()).accessibilityLabel("打开工程")
            }.animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: workspace.selectedTabID).padding(.trailing, 14).onGeometryChange(for: CGRect.self) { $0.frame(in: .named("runner-titlebar")) } action: { buttonFrame = $0 }
        }.onChange(of: workspace.selectedTabID) { _, id in if let id { proxy.scrollTo(id) } }.onAppear { if let id = workspace.selectedTabID { proxy.scrollTo(id) } } }.padding(.leading, 110).frame(height: 55).background(RunnerPalette.tabs).coordinateSpace(name: "runner-titlebar").overlay { TitlebarInteraction(controls: windowControls, buttonFrame: buttonFrame) }.layoutPriority(1)
            // 历史入口保留图文的固有宽度，避免被高优先级项目滚动区压缩并挤偏图标。
            Button(action: openLogHistory) {
                Label("历史日志", systemImage: "clock.arrow.circlepath").labelStyle(.titleAndIcon).fixedSize().frame(height: 30)
            }
            .buttonStyle(RunnerMotionButtonStyle())
            .padding(.horizontal, 12)
            .help("查看每次运行自动保存的构建和运行日志")
            RunnerCPUUsageView().padding(.leading, 12); RunnerThemePicker().padding(.horizontal, 14) }.frame(height: 55).background(RunnerPalette.tabs).overlay(alignment: .bottom) { RunnerPalette.border.frame(height: 1) }
    }
}

// 自身 CPU 常驻标题栏；状态仅归属这个小视图，采样不会触发日志工作区刷新。
private struct RunnerCPUUsageView: View {
    @State private var cpuPercent: Double?
    var body: some View { Text(cpuPercent.map { String(format: "CPU %.1f%%", $0) } ?? "CPU —").font(.system(size: 12, weight: .medium, design: .monospaced)).foregroundStyle(RunnerPalette.secondary).frame(width: 104, alignment: .trailing).accessibilityLabel("Xcode Runner CPU 占用").accessibilityValue(cpuPercent.map { String(format: "%.1f%%", $0) } ?? "正在采样").help("Xcode Runner 自身进程的 CPU 占用，每秒更新；单核满载为 100%，多核可超过 100%。不包含编译器或运行的目标 App。").task { await monitorCPU() } }
    // 使用单调时钟与用户态、内核态累计时间差；失败后重新建立基线，视图移除即取消采样。
    @MainActor private func monitorCPU() async { cpuPercent = nil; var previous = Self.sample(); while !Task.isCancelled { do { try await Task.sleep(for: .seconds(1)) } catch { return }; guard !Task.isCancelled else { return }; let current = Self.sample(); if let current, let previous, current.wallTime > previous.wallTime, current.cpuTime >= previous.cpuTime { cpuPercent = (1_000 * (current.cpuTime - previous.cpuTime) / (current.wallTime - previous.wallTime)).rounded() / 10 } else { cpuPercent = nil }; previous = current } }
    // RUSAGE_SELF 覆盖本进程所有线程及已退出线程，不把子进程 CPU 累加进来。
    private static func sample() -> (wallTime: Double, cpuTime: Double)? { var usage = rusage(); guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }; let cpuTime = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000 + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000; return (Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000, cpuTime) }
}

// 手动主题选择立即生效，AppStorage 保证跨窗口及重启后的偏好一致。
private struct RunnerThemePicker: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("runner-dark-theme-v1") private var darkTheme = false
    var body: some View { HStack(spacing: 2) { themeButton("白天", symbol: "sun.max", dark: false); themeButton("深色", symbol: "moon", dark: true) }.padding(3).background(RunnerPalette.chrome, in: RoundedRectangle(cornerRadius: 7)).overlay { RoundedRectangle(cornerRadius: 7).stroke(RunnerPalette.border, lineWidth: 1) }.fixedSize().accessibilityElement(children: .contain).accessibilityLabel("外观主题") }
    // 选中项保持浅底与清晰边框，点击主题不会重建工作区或中断运行。
    private func themeButton(_ title: String, symbol: String, dark: Bool) -> some View { Button { darkTheme = dark } label: { Label(title, systemImage: symbol).font(.system(size: 12, weight: darkTheme == dark ? .medium : .regular)).foregroundStyle(darkTheme == dark ? RunnerPalette.text : RunnerPalette.secondary).frame(width: 76, height: 30).background(darkTheme == dark ? RunnerPalette.selectedTab : .clear, in: RoundedRectangle(cornerRadius: 5)).overlay { RoundedRectangle(cornerRadius: 5).stroke(darkTheme == dark ? RunnerPalette.border : .clear, lineWidth: 1) } }.animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: darkTheme).buttonStyle(RunnerMotionButtonStyle()).accessibilityLabel(title + "主题").accessibilityAddTraits(darkTheme == dark ? .isSelected : []).help("切换到" + title + "主题，并记住选择") }
}

// 原生透明命中层绕过 ScrollView 的空白事件拦截，保留按钮和系统红绿灯的原有操作。
private struct TitlebarInteraction: NSViewRepresentable {
    let controls: RunnerWindowControls
    let buttonFrame: CGRect
    func makeNSView(context: Context) -> InteractionView { InteractionView() }
    func updateNSView(_ view: InteractionView, context: Context) { view.controls = controls; view.buttonFrame = buttonFrame }
    final class InteractionView: NSView {
        weak var controls: RunnerWindowControls?
        var buttonFrame = CGRect.zero
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { let local = convert(point, from: superview); return bounds.contains(local) && local.x >= 110 && !buttonFrame.contains(local) ? self : nil }
        // 连续点击可能累计到 4、6 次，每满两次均响应；奇数次仍保留原生窗口拖动。
        override func mouseDown(with event: NSEvent) { if event.clickCount > 0 && event.clickCount.isMultiple(of: 2) { controls?.toggleZoom() } else { window?.performDrag(with: event) } }
    }
}

// 标题编辑不嵌在 Button 内，避免双击与文本输入被按钮手势截获。
private struct ProjectTabButton: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    @ObservedObject var tab: ProjectTabModel
    let selected: Bool
    let selectionAnimation: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @FocusState private var titleFocused: Bool
    var body: some View {
        // 工程选中态使用独立的浅蓝底与深蓝文字，避免影响主题按钮和过滤历史。
        HStack(spacing: 11) {
            Image(systemName: "a.square").font(.system(size: 21, weight: .light)).foregroundStyle(selected ? RunnerPalette.accent : RunnerPalette.secondary)
            // 项目名与分支共用标题区域，长分支截断后仍可通过悬停读取全文。
            VStack(alignment: .leading, spacing: 2) {
                if editingTitle {
                    TextField("工程标题", text: $titleDraft).textFieldStyle(.plain).focused($titleFocused).onSubmit { finishEditing() }.onExitCommand { editingTitle = false; titleFocused = false }.onChange(of: titleFocused) { _, focused in
                        if !focused {
                            finishEditing()
                        }
                    }.accessibilityLabel("编辑 Tab 标题")
                } else {
                    // 单击与双击同时识别，首次点击立即切换，不等待双击改名判定。
                    Text(tab.displayTitle).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()).onTapGesture(count: 2) {
                        workspace.selectTab(tab.id)
                        titleDraft = tab.displayTitle
                        editingTitle = true
                        titleFocused = true
                    }.simultaneousGesture(TapGesture().onEnded {
                        workspace.selectTab(tab.id)
                    })
                }
                if let branch = tab.gitBranchLabel {
                    // 空间不足时省略分支名前缀，优先保留末尾的版本号或功能名称。
                    Text(branch).font(.system(size: 10)).foregroundStyle(selected ? RunnerPalette.activeTabText.opacity(0.75) : RunnerPalette.secondary).lineLimit(1).truncationMode(.head).help(branch).accessibilityLabel("Git 分支：\(branch)")
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Circle().fill(tab.displayStatusColor).frame(width: 8, height: 8)
            Text(tab.displayStatus).foregroundStyle(RunnerPalette.secondary).fixedSize()
        }.foregroundStyle(selected ? RunnerPalette.activeTabText : RunnerPalette.text).padding(.horizontal, 14).frame(width: tab.displayTitle.count > 14 ? 260 : 222, height: 42).background {
            // 减少动态效果时就地切换背景，避免跨 Tab 位移。
            if selected {
                if reduceMotion {
                    UnevenRoundedRectangle(topLeadingRadius: 7, topTrailingRadius: 7).fill(RunnerPalette.activeTabBackground)
                } else {
                    UnevenRoundedRectangle(topLeadingRadius: 7, topTrailingRadius: 7).fill(RunnerPalette.activeTabBackground).matchedGeometryEffect(id: "project-selection", in: selectionAnimation).transition(.identity)
                }
            }
        }.background(RunnerPalette.chrome, in: UnevenRoundedRectangle(topLeadingRadius: 7, topTrailingRadius: 7)).overlay(alignment: .bottom) { (selected ? RunnerPalette.accent : RunnerPalette.border).frame(height: selected ? 2 : 1) }.contentShape(Rectangle()).onTapGesture { if !editingTitle { workspace.selectTab(tab.id) } }.accessibilityElement(children: .contain).accessibilityLabel("选择工程：\(tab.displayTitle)").help([tab.displayTitle, tab.gitBranchLabel, tab.container.url.path].compactMap { $0 }.joined(separator: "\n")).onHover { hovering = $0 }.contextMenu { Button("关闭") { workspace.closeTab(tab.id) }.disabled(tab.isBusy || tab.isRefreshingSession); if tab.isBusy { Text("请先停止当前任务，再关闭项目") } }.overlay(alignment: .topTrailing) {
            if hovering && !tab.isBusy && !editingTitle { Button { workspace.closeTab(tab.id) } label: { Image(systemName: "xmark").font(.system(size: 8)).padding(4).background(RunnerPalette.chrome, in: Circle()) }.buttonStyle(RunnerMotionButtonStyle()).offset(x: -2, y: 1).accessibilityLabel("关闭工程：\(tab.displayTitle)") }
        }.onChange(of: selected) { _, selected in if !selected { finishEditing() } }.onDisappear { finishEditing() }
        // 刷新生命周期绑定 Tab，持续跟随外部切分支且不阻塞界面。
        .task(id: tab.id) { await workspace.monitorGitBranch(tab.id) }
    }
    // Esc 先撤销编辑标记，随后的失焦不会误保存草稿。
    private func finishEditing() { guard editingTitle else { return }; editingTitle = false; titleFocused = false; workspace.renameTab(tab.id, title: titleDraft) }
}

// MARK: - Runtime and Build are two views of the same run.
private struct ProjectWorkspace: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var workspace: WorkspaceModel
    @ObservedObject var tab: ProjectTabModel
    var body: some View {
        let logTab = workspace.runtimeLogTab(for: tab)
        VStack(spacing: 0) {
            RunToolbar(tab: tab)
            // 日志连接单独占一行，避免挤压构建工具栏；在所有 Android 面板中可访问。
            if tab.container.kind == .android {
                AndroidLogConnectionBar(tab: tab)
            }
            // 只重建项目私有阅读面板，防止日志编号、选区、弹窗和焦点跨项目复用。
            Group {
                if tab.showNetworkPane {
                    NetworkCaptureView(capture: workspace.networkCapture, tab: tab)
                } else if tab.showBuildPane {
                    BuildDrawer(tab: tab)
                } else {
                    RuntimePane(tab: logTab, project: tab).id(logTab.id)
                }
            }.id(tab.id)
            if !tab.showNetworkPane, tab.showBuildSummary, tab.buildSummary != nil || !tab.buildLines.isEmpty {
                BuildSummaryCard(tab: tab).id(tab.id).padding(.horizontal, 8).padding(.vertical, 6)
            }
            StatusBar(tab: tab.showBuildPane || tab.showNetworkPane ? tab : logTab)
        }
        // 仅改变已有内容的透明度，不通过新增 id 重建工具栏、弹窗或日志视图。
        .keyframeAnimator(initialValue: 1.0, trigger: tab.id) { [reduceMotion] content, opacity in
            content.opacity(reduceMotion ? 1 : opacity)
        } keyframes: { _ in
            MoveKeyframe(0.45)
            LinearKeyframe(1, duration: 0.2, timingCurve: .easeOut)
        }
        .alert("运行失败", isPresented: Binding(get: { tab.errorMessage != nil }, set: { if !$0 { tab.errorMessage = nil } })) { Button("确定") { tab.errorMessage = nil } } message: { Text(tab.errorMessage ?? "未知错误") }
    }
}

// MARK: - Event-driven progress; no estimated percentage or timer-based completion.
private struct RunProgressStatus: View {
    @ObservedObject var tab: ProjectTabModel
    var body: some View {
        // 状态栏只展示阶段、真实进度和耗时，详细状态通过悬停查看。
        HStack(spacing: 8) {
            Label(title, systemImage: symbol).foregroundStyle(color).lineLimit(1)
            if let fraction = buildFraction {
                ProgressView(value: fraction, total: 1).progressViewStyle(.linear).tint(color).frame(width: 64).accessibilityLabel("编译进度")
                Text(tab.buildProgress?.percentageText ?? "").monospacedDigit().foregroundStyle(color)
            } else if isIndeterminate {
                ProgressView().controlSize(.mini).accessibilityLabel("当前阶段进行中")
            }
            RunDuration(tab: tab).foregroundStyle(RunnerPalette.secondary)
        }.fixedSize().help(tab.errorMessage ?? (tab.runPhase == .building ? (tab.buildProgress?.status ?? tab.statusMessage) : tab.statusMessage))
    }

    private var isIndeterminate: Bool {
        if tab.maintenanceOperation != nil {
            return true
        }
        switch tab.runPhase {
        case .preflighting, .building, .resolvingArtifact, .installing, .preparingLogs, .launching, .stopping:
            return true
        case .none, .running, .finished:
            return false
        }
    }
    private var buildFraction: Double? { tab.runPhase == .building ? tab.buildProgress?.fraction : nil }
    private var isComplete: Bool { tab.appProcessState != .stateUnknown && ((tab.runPhase == .running && tab.appProcessState == .running) || (tab.runPhase == .finished && tab.runOutcome == .succeeded)) }
    private var title: String {
        // 构建维护使用独立状态，不把清理或同步展示为 App 构建或设备运行。
        if let operation = tab.maintenanceOperation {
            return operation.progressTitle
        }
        // 监听状态不等于 App 运行状态，等待手动启动时仍显示连接有效。
        if tab.container.kind == .android && tab.runPhase == .running {
            return tab.consoleSourceState == .streaming ? "日志监听中" : "日志连接异常"
        }
        if tab.runPhase != .stopping && tab.appProcessState == .stateUnknown { return "进程待确认" }
        if tab.runOutcome == .failed { return "运行失败" }
        switch tab.runPhase {
        case .none: return "等待运行"
        case .preflighting: return "准备运行"
        case .building: return "编译中"
        case .resolvingArtifact: return "核验构建产物"
        case .installing: return "安装中"
        case .preparingLogs: return "连接运行日志"
        case .launching: return "启动中"
        case .running: return isComplete ? "运行中" : "确认运行状态"
        case .stopping: return "正在停止"
        case .finished: return tab.runOutcome == .cancelled ? "已取消" : (tab.runOutcome == .succeeded ? "运行已结束" : "已停止")
        }
    }
    private var color: Color { if tab.appProcessState == .stateUnknown { return RunnerPalette.warning }; if tab.runOutcome == .failed { return RunnerPalette.danger }; return isComplete ? RunnerPalette.success : (isIndeterminate ? RunnerPalette.accent : RunnerPalette.muted) }
    private var symbol: String { if tab.appProcessState == .stateUnknown { return "exclamationmark.triangle" }; if tab.runOutcome == .failed { return "xmark.circle.fill" }; if isComplete { return "checkmark.circle.fill" }; if tab.runPhase == .building || tab.runPhase == .resolvingArtifact { return "hammer.fill" }; return isIndeterminate ? "arrow.triangle.2.circlepath" : "stop.circle" }
}

private struct RunToolbar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var workspace: WorkspaceModel
    @ObservedObject var tab: ProjectTabModel
    @State private var showsAndroidConfiguration = false
    @State private var showsSigningSettings = false
    var body: some View {
        GeometryReader { geometry in
            // 按窗口宽度分配配置选择器空间，工程选择由顶部 Tab 统一负责。
            let wide = geometry.size.width >= 1_580
            // 窄窗口允许横向滚动，保持按钮顺序并避免新增说明裁掉右侧入口。
            ScrollView(.horizontal) {
            HStack(spacing: wide ? 12 : 8) {
                // 工程切换统一使用顶部 Tab，宽窗口不再重复展示工程选择器。
                // 直接启动增加一个操作；最窄窗口收紧选择器，确保 Run/Stop 仍完整可见。
                // Android 使用独立配置表单，保留 iOS 原有 Scheme 与 Configuration。
                if tab.container.kind == .android {
                    androidProfileMenu.frame(width: wide ? 190 : 160)
                    Button {
                        showsAndroidConfiguration = true
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("构建参数").font(.system(size: 10)).foregroundStyle(RunnerPalette.secondary)
                            Text(tab.androidConfiguration.packageName.isEmpty ? "填写包名与构建任务…" : tab.androidConfiguration.task).lineLimit(1)
                        }.padding(.horizontal, 12).frame(width: wide ? 180 : 140, height: 46, alignment: .leading).runnerBorder()
                    }.buttonStyle(RunnerMotionButtonStyle()).disabled(tab.isBusy || tab.isRefreshingSession).sheet(isPresented: $showsAndroidConfiguration) {
                        AndroidConfigurationView(configuration: tab.androidConfiguration, studio: tab.selectedAndroidStudioConfiguration, syncError: tab.androidStudioConfigurationError) { workspace.setAndroidConfiguration($0, for: tab.id) }
                    }
                } else {
                selectionMenu("Scheme", value: tab.selectedScheme, width: wide ? 220 : (geometry.size.width < 1_180 ? 168 : 200), values: tab.metadata?.schemes ?? []) { workspace.setScheme($0, for: tab.id) }
                selectionMenu("配置", value: tab.selectedConfiguration, width: 112, values: tab.metadata?.configurations ?? []) { workspace.setConfiguration($0, for: tab.id) }
                }
                // 为完整设备名称预留空间，窄窗口继续保持原有工具栏布局。
                destinationMenu.frame(width: wide ? 340 : (geometry.size.width < 1_180 ? 176 : 280))
                toolbarDivider
                HStack(spacing: 8) {
                    // 使用当前标签页的原始工程容器，兼容 project 和 workspace。
                    if tab.container.kind != .android {
                        // 签名直接写入所选工程配置；任务执行期间禁止修改。
                        action("签名", icon: "signature", color: RunnerPalette.accent, enabled: !tab.isBusy && !tab.isRefreshingSession) { showsSigningSettings = true }.sheet(isPresented: $showsSigningSettings) {
                            SigningSettingsView(container: tab.container, initialScheme: tab.selectedScheme, runConfiguration: tab.selectedConfiguration, device: destination?.physical, schemes: tab.metadata?.schemes ?? []) { workspace.refreshSchemes(for: tab.id) }
                        }
                        // 工程入口独立保留，直接打开当前 workspace/project，不使用仓库目录或上次应用偏好。
                        action("Xcode", icon: "hammer", color: RunnerPalette.accent, enabled: true) { workspace.openProjectInXcode(tab.id) }.help("使用 Xcode 打开当前 .xcworkspace 或 .xcodeproj").accessibilityLabel("使用 Xcode 打开当前工程")
                    }
                    repositoryMenu
                    // 两端共用清理入口；主按钮执行，右侧菜单只切换当前标签的清理模式。
                    cleanBuildControl
                    // Gradle 操作仅在 Android 项目显示，沿用当前工程的 Wrapper 和构建参数。
                    if tab.container.kind == .android {
                        action(tab.maintenanceOperation == .sync ? "同步中" : "同步", icon: "arrow.triangle.2.circlepath", color: RunnerPalette.accent, enabled: workspace.canSyncGradle(tab.id)) { workspace.syncGradle(tab.id) }.help("Sync Project with Gradle Files：同步当前构建变体的 Gradle 配置和依赖，不生成 APK；日志显示在构建日志中。").accessibilityLabel("Sync Project with Gradle Files")
                        action(workspace.isKillingGradle ? "结束中" : "Kill Gradle", icon: "bolt.slash", color: RunnerPalette.danger, enabled: !workspace.isKillingGradle && !tab.isRefreshingSession) { workspace.killGradle(tab.id) }.help("强制结束当前用户的所有 Gradle Daemon、构建和 Worker 进程，会中断其他工程或 Android Studio 的 Gradle 任务。").accessibilityLabel("Kill Gradle")
                        action(runButtonTitle, icon: "play.fill", color: RunnerPalette.success, enabled: workspace.canRun(tab.id), subtitle: runButtonSubtitle) { workspace.run(tab.id) }
                            .help(runButtonHelp)
                    } else {
                        // 窄窗口收紧卡片横向间距，让清除构建后的 Run 和开关完整可见。
                        iosRunControl(compact: geometry.size.width < 1_220)
                    }
                    // 直接接入 Xcode 已安装的真机 App，并通过独立入口明确跳过构建和安装。
                    action("直接启动", icon: "play.square", color: RunnerPalette.success, enabled: workspace.canLaunchInstalledApplication(tab.id), subtitle: "设备已有版本") { workspace.launchInstalledApplication(tab.id) }.help("启动当前配置对应的已安装 App，跳过编译和安装并采集日志；已有进程会先停止再启动。").accessibilityLabel("启动已安装 App")
                    // 真机与模拟器共用安装记录门禁；准备、启动和停止期间禁止重复重启。
                    if tab.container.kind != .android {
                    action("快速重启", icon: "arrow.clockwise", color: RunnerPalette.secondary, enabled: workspace.canQuickRestart(tab.id), subtitle: "复用本次安装") { workspace.quickRestart(tab.id) }.help("复用本次会话成功安装的 App，跳过编译和安装；请先使用当前配置完成 Run。")
                    }
                    action("停止", icon: "stop.fill", color: RunnerPalette.danger, enabled: tab.isBusy && !tab.isRefreshingSession) { workspace.stop(tab.id) }
                    // 刷新常驻工具栏，旧会话状态未知或失败时仍可重新初始化。
                    action(tab.isRefreshingSession ? "刷新中" : "刷新", icon: "arrow.triangle.2.circlepath", color: RunnerPalette.accent, enabled: !tab.isRefreshingSession && tab.loadState != .loading && !(tab.container.kind == .android && workspace.isKillingGradle)) { workspace.refreshSession(tab.id) }.help("停止当前任务并刷新工程、设备和运行状态，保留日志；设备与工程正常时恢复运行入口。")
                    // 截取所选设备，无需先启动当前工程。
                    action(tab.isTakingScreenshot ? "截屏中" : "截屏", icon: "camera", color: RunnerPalette.accent, enabled: tab.container.kind != .android && !tab.isTakingScreenshot && workspace.destinations.contains(where: { $0.id == tab.selectedDestinationID })) { workspace.captureScreenshot(tab.id) }.help("截取当前设备屏幕，预览、复制或保存图片")
                }
                toolbarDivider
                HStack(spacing: 0) {
                    modeButton("构建日志", active: !tab.showNetworkPane && tab.showBuildPane) { tab.showBuildPane = true }
                    modeButton("运行日志", active: !tab.showNetworkPane && !tab.showBuildPane) { tab.showBuildPane = false }
                    // iOS 与 Android 共用抓包界面，模式能力由抓包面板控制。
                    modeButton("抓包", active: tab.showNetworkPane) { tab.showNetworkPane = true }
                }.clipShape(RoundedRectangle(cornerRadius: 5)).runnerBorder()
                Spacer(minLength: 0)
                if geometry.size.width >= 1_180 { toolbarDivider; HStack(alignment: .top, spacing: 10) { Circle().fill(tab.displayStatusColor).frame(width: 8, height: 8).padding(.top, 5); VStack(alignment: .leading, spacing: 3) { Text(tab.displayStatus); RunDuration(tab: tab).foregroundStyle(RunnerPalette.secondary) } }.frame(width: wide ? 130 : 85, alignment: .leading).help(tab.statusMessage) }
            }.padding(.horizontal, 20).frame(minWidth: geometry.size.width, alignment: .leading).frame(height: 76)
            }
        }.frame(height: 76).background(RunnerPalette.chrome).overlay(alignment: .bottom) { RunnerPalette.border.frame(height: 1) }.onChange(of: tab.id) { _, _ in
            // 工具栏复用时关闭上一项目的编辑弹窗，避免把旧编辑状态带到新项目。
            showsAndroidConfiguration = false
            showsSigningSettings = false
        }
    }

    // 运行与调试开关共享一块底板，两边分别保留自己的点击区域和辅助功能。
    private func iosRunControl(compact: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        let iconSize: CGFloat = compact ? 22 : 26
        return HStack(spacing: 0) {
            Button {
                workspace.run(tab.id)
            } label: {
                HStack(spacing: compact ? 6 : 8) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(RunnerPalette.success)
                        .frame(width: iconSize, height: iconSize)
                        .background(RunnerPalette.success.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(runButtonTitle).font(.system(size: 13, weight: .semibold)).foregroundStyle(RunnerPalette.text)
                        Text(runButtonSubtitle).font(.system(size: 10)).foregroundStyle(RunnerPalette.secondary)
                    }
                    .lineLimit(1)
                    .frame(minWidth: 69, alignment: .leading)
                }
                .padding(.horizontal, compact ? 6 : 10)
                .frame(height: 46)
                .contentShape(Rectangle())
            }
            .buttonStyle(RunnerMotionButtonStyle())
            .disabled(!workspace.canRun(tab.id))
            .accessibilityLabel(runButtonTitle)
            .accessibilityValue(runButtonSubtitle)
            .help(runButtonHelp)

            RunnerPalette.border.frame(width: 1, height: 26).accessibilityHidden(true)

            VStack(spacing: 3) {
                Text("自动 Attach")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(tab.autoAttachDebugger ? RunnerPalette.teal : RunnerPalette.secondary)
                    .accessibilityHidden(true)
                Toggle("自动 Attach", isOn: Binding(get: { tab.autoAttachDebugger }, set: { workspace.setAutoAttachDebugger($0, for: tab.id) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .tint(RunnerPalette.teal)
            }
            .frame(width: compact ? 64 : 76, height: 46)
            .background(tab.autoAttachDebugger ? RunnerPalette.teal.opacity(0.09) : .clear)
            .help("开启后，下次普通 Run 会在 App 开始执行前附加 LLDB，并在崩溃时保存现场调用栈。")
        }
        .background(RunnerPalette.controlFill, in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(RunnerPalette.border, lineWidth: 1).allowsHitTesting(false) }
        .fixedSize()
    }

    // 默认标准 Clean，模式按标签独立选择，切换菜单不会自动执行。
    private var cleanBuildControl: some View {
        HStack(spacing: 0) {
            action(tab.maintenanceOperation == .clean(tab.cleanMode) ? "清理中" : "清除构建", icon: "trash", color: RunnerPalette.accent, enabled: workspace.canCleanBuild(tab.id), subtitle: tab.cleanMode.title) { workspace.cleanBuild(tab.id) }.accessibilityLabel("清除构建").help(tab.cleanMode == .standard ? "执行当前工程的标准 Clean，保留工程缓存；无需连接设备。" : "先执行标准 Clean；iOS 将当前工程 DerivedData 移到废纸篓，Android 删除工程 .gradle；保留全局依赖缓存。")
            Menu {
                ForEach(BuildCleanMode.allCases) { mode in
                    Button {
                        tab.cleanMode = mode
                    } label: {
                        if tab.cleanMode == mode {
                            Label(mode.title, systemImage: "checkmark")
                        } else {
                            Text(mode.title)
                        }
                    }
                }
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(RunnerPalette.secondary).frame(width: 16, height: 62).contentShape(Rectangle())
            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().disabled(tab.maintenanceOperation != nil || tab.isRefreshingSession || tab.isRestarting).accessibilityLabel("选择构建清理方式").accessibilityValue(tab.cleanMode.title).help("切换标准 Clean 或深度清理；主按钮执行当前模式")
        }
    }

    // 所有平台共用仓库打开入口；原有 Xcode 工程打开操作单独保留。
    private var repositoryMenu: some View {
        // 主按钮复用上次应用，右侧独立箭头切换；名称常驻显示且保留完整悬停提示。
        HStack(spacing: 0) {
            Button {
                workspace.openRepository(tab.id)
            } label: {
                VStack(spacing: 6) {
                    Image(systemName: "folder").font(.system(size: 21)).foregroundStyle(RunnerPalette.accent)
                    Text(workspace.repositoryApplicationName).font(.system(size: 12)).foregroundStyle(RunnerPalette.secondary).lineLimit(1).truncationMode(.tail)
                }.frame(width: 72, height: 52).contentShape(Rectangle())
            }.buttonStyle(RunnerMotionButtonStyle()).help("使用 \(workspace.repositoryApplicationName) 打开仓库目录").accessibilityLabel("使用 \(workspace.repositoryApplicationName) 打开仓库目录")
            Menu {
                Section("打开仓库目录") {
                    Button("Finder", systemImage: "folder") { workspace.openRepository(tab.id, bundleIdentifier: "com.apple.finder") }
                    Button("VS Code") { workspace.openRepository(tab.id, bundleIdentifier: "com.microsoft.VSCode") }
                    Button("Terminal", systemImage: "terminal") { workspace.openRepository(tab.id, bundleIdentifier: "com.apple.Terminal") }
                    Button("Warp") { workspace.openRepository(tab.id, bundleIdentifier: "dev.warp.Warp-Stable") }
                    Button("Xcode") { workspace.openRepository(tab.id, bundleIdentifier: "com.apple.dt.Xcode") }
                    Button("Android Studio") { workspace.openRepository(tab.id, bundleIdentifier: "com.google.android.studio") }
                    Button("其他应用…") { workspace.openRepository(tab.id, chooseApplication: true) }
                }
                if tab.container.kind != .android {
                    Divider()
                    Button("使用 Xcode 打开工程", systemImage: "hammer") { workspace.openProjectInXcode(tab.id) }
                }
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(RunnerPalette.secondary).frame(width: 16, height: 52).contentShape(Rectangle())
            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help("选择打开仓库的应用；成功后自动记住").accessibilityLabel("选择打开仓库的应用")
        }
    }

    // 与 Studio 名称一致的选择器；刷新仅导入文件，不执行 Gradle 或 IDE 前置任务。
    private var androidProfileMenu: some View {
        Menu {
            Button("手动配置") { workspace.selectAndroidProfile("", for: tab.id) }
            ForEach(tab.androidStudioConfigurations) { profile in
                Button {
                    workspace.selectAndroidProfile(profile.id, for: tab.id)
                } label: {
                    if profile.id == tab.selectedAndroidProfileID {
                        Label(profile.name, systemImage: "checkmark")
                    } else {
                        Text(profile.name)
                    }
                }
            }
            Divider()
            Button("刷新 Studio 配置", systemImage: "arrow.clockwise") { workspace.refreshAndroidStudioConfigurations(tab.id) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text("运行配置").font(.system(size: 10)).foregroundStyle(RunnerPalette.secondary)
                HStack {
                    Text(tab.selectedAndroidProfileID.isEmpty ? "手动配置" : tab.selectedAndroidProfileID).lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: tab.canUseAndroidProfile ? "chevron.down" : "exclamationmark.triangle").font(.system(size: 10))
                }
            }.padding(.horizontal, 12).frame(height: 46).runnerBorder()
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).disabled(tab.isBusy || tab.isRefreshingSession || tab.loadState == .loading).accessibilityLabel("Android 运行配置").accessibilityValue(tab.selectedAndroidProfileID.isEmpty ? "手动配置" : tab.selectedAndroidProfileID).help(tab.androidStudioConfigurationError ?? "读取 Android Studio 保存的 Android App Run Configurations；构建参数按配置独立保存。")
    }

    private var destination: RunDestination? { workspace.destinations.first { $0.id == tab.selectedDestinationID } }
    private var toolbarDivider: some View { RunnerPalette.border.frame(width: 1, height: 50) }
    private var runButtonHelp: String {
        tab.hasRequestedRun ? "停止当前任务后重新编译、安装并启动（⌘R）；清理期间的重复点击不会叠加任务。" : "编译、安装并启动当前工程（⌘R）"
    }

    // 主按钮显示当前阶段；名称变化不改变 Run 的安全停止、重跑和重复点击合并逻辑。
    private var runButtonTitle: String {
        if let operation = tab.maintenanceOperation {
            return operation.progressTitle
        }
        if tab.isRefreshingSession {
            return "正在刷新"
        }
        switch tab.runPhase {
        case .preflighting:
            return "正在准备"
        case .building:
            return "正在编译"
        case .resolvingArtifact:
            return "核验产物"
        case .installing:
            return "正在安装"
        case .preparingLogs:
            return "连接日志"
        case .launching:
            return "正在启动"
        case .running:
            return tab.appProcessState == .stateUnknown ? "状态待确认" : "运行中"
        case .stopping:
            return "正在停止"
        case .none, .finished:
            return tab.hasRequestedRun ? "重新 Run" : "Run"
        }
    }

    // 操作说明常驻；完整重跑与快速重启共用准备提示，避免把阶段标题误认为不可点击的进度。
    private var runButtonSubtitle: String {
        if tab.isRefreshingSession {
            return "等待刷新完成"
        }
        if tab.isRestarting {
            return "正在准备重启"
        }
        if tab.runPhase == .stopping {
            return "等待停止完成"
        }
        if tab.isBusy, workspace.canRun(tab.id) {
            return "点击重新 Run"
        }
        return "编译·安装·启动"
    }

    // 只给三种运行入口增加第二行说明，其他工具按钮保持原有尺寸。
    private func action(_ title: String, icon: String, color: Color, enabled: Bool, subtitle: String? = nil, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            VStack(spacing: subtitle == nil ? 6 : 3) {
                Image(systemName: icon).font(.system(size: 21)).foregroundStyle(color)
                Text(title).font(.system(size: 12)).foregroundStyle(RunnerPalette.secondary)
                if let subtitle {
                    Text(subtitle).font(.system(size: 10)).foregroundStyle(RunnerPalette.secondary)
                }
            }.lineLimit(1).frame(width: subtitle == nil ? 58 : 92, height: subtitle == nil ? 52 : 62).contentShape(Rectangle())
        }.buttonStyle(RunnerMotionButtonStyle()).disabled(!enabled).accessibilityLabel(title).accessibilityValue(subtitle ?? "")
    }
    // 白天模式以蓝底白字突出当前日志面板，深色模式沿用原来的颜色。
    private func modeButton(_ title: String, active: Bool, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title).foregroundStyle(active ? RunnerPalette.activeModeText : RunnerPalette.text).frame(width: 88, height: 34).background(active ? RunnerPalette.activeModeBackground : .clear)
        }.animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active).buttonStyle(RunnerMotionButtonStyle()).accessibilityLabel("显示\(title)").accessibilityAddTraits(active ? .isSelected : [])
    }
    private func selectionMenu(_ title: String, value: String, width: CGFloat, values: [String], selected: @escaping (String) -> Void) -> some View {
        // 与 Xcode 一致标明当前选择，完整名称也供辅助功能及悬停读取。
        Menu { ForEach(values, id: \.self) { item in Button { selected(item) } label: { if item == value { Label(item, systemImage: "checkmark") } else { Text(item) } }.disabled(tab.isBusy || tab.isRefreshingSession || tab.loadState != .ready) }; if title == "Scheme" { Divider(); Button("刷新 Scheme 列表", systemImage: "arrow.clockwise") { workspace.refreshSchemes(for: tab.id) }.disabled(tab.isBusy || tab.isRefreshingSession || tab.loadState == .loading) } } label: { VStack(alignment: .leading, spacing: 6) { Text(title).font(.system(size: 10)).foregroundStyle(RunnerPalette.secondary); HStack { Text(value.isEmpty ? "—" : value).lineLimit(1); Spacer(minLength: 4); Image(systemName: "chevron.down").font(.system(size: 10)) } }.padding(.horizontal, 12).frame(width: width, height: 46).runnerBorder() }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel(title).accessibilityValue(value.isEmpty ? "—" : value).help(value.isEmpty ? title : "\(title): \(value)")
    }
    private var destinationMenu: some View {
        // 顶部与下拉列表共用完整文案，空间不足时缩小字号并保留完整辅助功能值。
        // 真机独立分组；手动刷新不启动任务，也不改变当前项目的运行目标。
        Menu {
            // Android 真机与已启动模拟器统一来自 adb，不隐式切换到其他设备。
            if tab.container.kind == .android {
                Section("Android 设备") {
                    ForEach(workspace.destinationsFor(tab)) { item in
                        Button(item.displayName) { workspace.setDestination(item.id, for: tab.id) }.disabled(tab.isBusy || tab.isRefreshingSession)
                    }
                    if workspace.destinationsFor(tab).isEmpty {
                        Text("无在线设备，请开启 USB 调试或启动模拟器")
                    }
                }
            }
            if tab.container.kind != .android {
                Section("真机") {
                    ForEach(workspace.destinationsFor(tab).filter { $0.physical != nil }) { item in
                        Button(item.displayName) { workspace.setDestination(item.id, for: tab.id) }.disabled(tab.isBusy || tab.isRefreshingSession)
                    }
                    // 部分记录异常时，仍可选择已成功识别的设备。
                    ForEach(Array(workspace.physicalDeviceNotices.enumerated()), id: \.offset) { _, notice in
                        Text(notice)
                    }
                }
                Section("模拟器") { ForEach(workspace.destinationsFor(tab).filter { $0.simulator != nil }) { item in Button(item.displayName) { workspace.setDestination(item.id, for: tab.id) }.disabled(tab.isBusy || tab.isRefreshingSession) } }
            }
            Divider()
            Button(workspace.isRefreshingDestinations ? "正在刷新设备…" : "刷新设备列表", systemImage: "arrow.clockwise") { Task { await workspace.refreshEnvironment() } }.disabled(workspace.isRefreshingDestinations)
            if let updatedAt = workspace.destinationsRefreshedAt { Text("上次查询 \(updatedAt.formatted(date: .omitted, time: .standard))") }
        } label: { VStack(alignment: .leading, spacing: 6) { Text("设备").font(.system(size: 10)).foregroundStyle(RunnerPalette.secondary); HStack(spacing: 7) { Image(systemName: "iphone").foregroundStyle(RunnerPalette.accent); Text(destination?.displayName ?? (tab.selectedDestinationID.isEmpty ? "未选择设备" : "所选设备不可用")).lineLimit(1).minimumScaleFactor(0.7); Spacer(minLength: 0); Image(systemName: "chevron.down").font(.system(size: 10)) } }.padding(.horizontal, 12).frame(height: 46).runnerBorder() }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel("设备").accessibilityValue(destination?.displayName ?? (tab.selectedDestinationID.isEmpty ? "未选择设备" : "所选设备不可用")).help(destination?.displayName ?? "所选设备暂不可用；请连接设备或刷新列表。\n\(workspace.environmentMessage)")
    }
}

// 已安装包名按当前设备读取，搜索只过滤列表，选中后立即记住选择。
private struct AndroidLogConnectionBar: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    @ObservedObject var tab: ProjectTabModel
    @State private var showsPackages = false

    var body: some View {
        let automaticStatus = workspace.automaticAndroidLogStatus(for: tab)
        let connected = automaticStatus != nil || (tab.isBusy && (tab.runPhase == .running || tab.activeJob?.androidLogsOnly == true))
        let manualStatus = connected ? "正在监听 · \(tab.activeJob?.androidConfiguration?.packageName ?? tab.androidLogPackageName)" : "使用上方所选设备 · 设备和包名自动记忆"
        let connectionStatus = automaticStatus ?? manualStatus
        HStack(spacing: 12) {
            Text("日志包名").foregroundStyle(RunnerPalette.secondary)
            Button {
                showsPackages = true
            } label: {
                HStack {
                    Text(tab.androidLogPackageName.isEmpty ? "搜索已安装应用…" : tab.androidLogPackageName).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption)
                }.padding(.horizontal, 10).frame(height: 30).runnerBorder()
            }.buttonStyle(RunnerMotionButtonStyle()).disabled(tab.isBusy || tab.isRefreshingSession).accessibilityLabel("日志包名").accessibilityValue(tab.androidLogPackageName).popover(isPresented: $showsPackages) {
                AndroidLogPackagePicker(tab: tab)
            }
            Button(connected ? "断开日志" : "连接日志", systemImage: connected ? "stop.circle" : "link") {
                if connected {
                    workspace.disconnectAndroidLogs(tab.id)
                } else {
                    workspace.connectAndroidLogs(tab.id)
                }
            }.disabled(tab.runPhase == .stopping || tab.isRefreshingSession || (!connected && !workspace.canConnectAndroidLogs(tab.id))).help("仅连接或断开所选设备的应用日志，不启动或停止 App。手动重启 App 后继续接收日志。")
            Text(connectionStatus).font(.caption).foregroundStyle(RunnerPalette.secondary).lineLimit(1).help(connectionStatus)
            Spacer(minLength: 0)
        }.padding(.horizontal, 20).padding(.vertical, 8).background(RunnerPalette.chrome)
    }
}

// 弹层任务随关闭或设备变化取消，旧设备返回结果不会覆盖新选择。
private struct AndroidLogPackagePicker: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var tab: ProjectTabModel
    @State private var search = ""
    @State private var packages: [String] = []
    @State private var loading = false
    @State private var error: String?
    @State private var revision = 0
    @FocusState private var searchFocused: Bool
    private var matches: [String] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return packages.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("选择日志包名").font(.headline)
            TextField("搜索包名…", text: $search).textFieldStyle(.roundedBorder).focused($searchFocused).accessibilityLabel("搜索包名")
            if loading {
                ProgressView("正在读取已安装应用…").frame(maxWidth: .infinity, minHeight: 180)
            } else if let error {
                Text(error).foregroundStyle(RunnerPalette.danger).frame(maxWidth: .infinity, minHeight: 180)
            } else if matches.isEmpty {
                Text("没有匹配的已安装应用").foregroundStyle(RunnerPalette.secondary).frame(maxWidth: .infinity, minHeight: 180)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(matches, id: \.self) { package in
                            Button {
                                workspace.setAndroidLogPackage(package, for: tab.id)
                                dismiss()
                            } label: {
                                HStack {
                                    Text(package).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    if package == tab.androidLogPackageName {
                                        Image(systemName: "checkmark").foregroundStyle(RunnerPalette.accent)
                                    }
                                }.padding(7).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(RunnerMotionButtonStyle()).help(package)
                        }
                    }
                }.frame(height: 260)
            }
            HStack {
                Text("\(matches.count) / \(packages.count) 个应用").font(.caption).foregroundStyle(RunnerPalette.secondary)
                Spacer()
                Button("刷新列表", systemImage: "arrow.clockwise") {
                    revision += 1
                }.disabled(loading)
            }
        }.padding(16).frame(width: 460).task(id: "\(tab.selectedDestinationID):\(revision)") {
            loading = true
            error = nil
            packages = []
            searchFocused = true
            do {
                let result = try await workspace.androidLogPackages(for: tab.id)
                try Task.checkCancellation()
                packages = result
                loading = false
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                    loading = false
                }
            }
        }
    }
}

// 表单编辑副本，保存后才更新工程配置；取消不会改变下次运行。
private struct AndroidConfigurationView: View {
    @Environment(\.dismiss) private var dismiss
    @State var configuration: AndroidRunConfiguration
    let studio: AndroidStudioRunConfiguration?
    let syncError: String?
    let save: (AndroidRunConfiguration) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Android 构建参数").font(.title2)
            if let studio {
                Text("\(studio.name) · \(studio.moduleName)").font(.headline)
                Text("来源：\(studio.source)；启动入口由 Studio 配置同步。").font(.caption).foregroundStyle(.secondary)
            }
            if let syncError {
                Text(syncError).font(.caption).foregroundStyle(.red)
            }
            Form {
                TextField("Gradle 构建任务", text: $configuration.task)
                TextField("APK 路径", text: $configuration.apkPath)
                TextField("应用包名", text: $configuration.packageName)
                TextField("启动 Activity", text: $configuration.activity).disabled(studio != nil)
                TextField("JAVA_HOME", text: $configuration.javaHome)
            }.textFieldStyle(.roundedBorder)
            Text("使用工程根目录的 Gradle Wrapper。填写单个 assemble 任务及对应 APK 路径（相对于根目录或绝对路径）。当前支持单 APK 安装。\nStudio 配置不包含完整构建任务、APK 路径和包名，首次使用请按所选模块补齐。Activity 留空自动解析 Launcher；手动配置可填写类名。JAVA_HOME 留空使用系统 JDK。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    configuration.task = configuration.task.trimmingCharacters(in: .whitespacesAndNewlines)
                    configuration.apkPath = configuration.apkPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    configuration.packageName = configuration.packageName.trimmingCharacters(in: .whitespacesAndNewlines)
                    configuration.activity = configuration.activity.trimmingCharacters(in: .whitespacesAndNewlines)
                    configuration.javaHome = configuration.javaHome.trimmingCharacters(in: .whitespacesAndNewlines)
                    save(configuration)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 580)
    }
}

// 日志刷新只更新下一次打开菜单的工厂，不修改 AppKit 正在跟踪的菜单树。
private struct RuntimeLogMenuButton: NSViewRepresentable {
    let makeMenu: () -> NSMenu

    func makeCoordinator() -> Coordinator { Coordinator(makeMenu: makeMenu) }
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "运行日志操作")!, target: context.coordinator, action: #selector(Coordinator.showMenu(_:)))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel("运行日志操作")
        button.toolTip = "运行日志更多操作"
        return button
    }
    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.makeMenu = makeMenu
        button.contentTintColor = NSColor(RunnerPalette.secondary)
    }

    @MainActor final class Coordinator: NSObject {
        var makeMenu: () -> NSMenu
        init(makeMenu: @escaping () -> NSMenu) { self.makeMenu = makeMenu }

        // 菜单由本次跟踪持有；更新 SwiftUI 视图不会重建或关闭子菜单。
        @objc func showMenu(_ sender: NSButton) {
            let menu = makeMenu()
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY : sender.bounds.minY), in: sender)
        }
    }
}

// 菜单项自己持有动作，避免刷新时改变 target 或失去回调。
private final class RuntimeLogMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    @objc private func invoke() { handler() }
}

// MARK: - Session and filters. Pause stops auto-scroll only; collection stays live.
private struct RuntimePane: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var workspace: WorkspaceModel
    @ObservedObject var tab: ProjectTabModel
    @ObservedObject var project: ProjectTabModel
    @EnvironmentObject private var windowControls: RunnerWindowControls
    // 筛选和会话详情使用浮层，工具栏始终保持单行。
    @State private var showsFilters = false
    @State private var showsSession = false
    @State private var editingInclude = false
    @State private var editingExclude = false
    // iOS 与 Android 共用列偏好，默认显示时间、等级和正文，切换项目或重启后继续沿用。
    @AppStorage("runtime-log-visible-columns-v1") private var visibleColumnNames = "time,level,message"
    // 旧版偏好只补齐一次默认列，之后保留用户手动隐藏或显示的选择。
    @AppStorage("runtime-log-default-columns-migrated-v2") private var defaultColumnsMigrated = false
    // Runtime 和 Build 日志共享字号，快捷键修改后立即刷新当前视图。
    @AppStorage("log-font-size-v1") private var logFontSize = 12.0
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Text("运行日志").fontWeight(.semibold).fixedSize()
                Button {
                    showsSession.toggle()
                } label: {
                    HStack { Text(sessionTitle); Spacer(minLength: 6); Image(systemName: "chevron.down").font(.system(size: 10)).foregroundStyle(RunnerPalette.secondary) }.padding(.horizontal, 11).frame(width: 130, height: 30).runnerBorder()
                }.buttonStyle(RunnerMotionButtonStyle()).accessibilityLabel("运行会话详情").popover(isPresented: $showsSession) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(sessionTitle).fontWeight(.semibold)
                        HStack { Text("开始时间"); Spacer(); Text(tab.runStartedAt?.formatted(date: .omitted, time: .standard) ?? "—").monospacedDigit() }
                        HStack { Text("运行时长"); Spacer(); RunDuration(tab: tab) }
                        // 最近错误独立于弹窗保留，关闭提示后仍可复制排查。
                        if let error = tab.lastRunError {
                            ScrollView {
                                Text(error).font(.caption).foregroundStyle(RunnerPalette.danger).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }.frame(maxHeight: 160)
                        }
                        Text(tab.logArchiveError == nil ? "每次运行自动保存，保留最近 40 次" : "历史保存异常，实时日志仍可查看").font(.caption).foregroundStyle(RunnerPalette.secondary)
                    }.padding(16).frame(width: 280)
                }
                sessionPicker
                RuntimeFilterField(tab: tab).frame(minWidth: 200, maxWidth: .infinity).zIndex(2)
                Button {
                    showsFilters.toggle()
                } label: {
                    Label(activeFilterCount > 0 ? "筛选 · \(activeFilterCount)" : "筛选", systemImage: "line.3.horizontal.decrease").padding(.horizontal, 12).frame(height: 30).runnerBorder(active: activeFilterCount > 0)
                }.buttonStyle(RunnerMotionButtonStyle()).fixedSize().accessibilityLabel("日志筛选").popover(isPresented: $showsFilters) { filterPanel }
                // Wrap 仅切换阅读方式，选择与快捷键复制的正文保持不变。
                Button { tab.wrapLogs.toggle() } label: { Label("自动换行", systemImage: "text.wordwrap").foregroundStyle(tab.wrapLogs ? RunnerPalette.teal : RunnerPalette.secondary).padding(.horizontal, 10).frame(height: 30).runnerBorder(active: tab.wrapLogs) }.animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: tab.wrapLogs).buttonStyle(RunnerMotionButtonStyle()).accessibilityLabel("自动换行").accessibilityValue(tab.wrapLogs ? "开启" : "关闭").help("自动换行显示日志正文")
                // 单个开关统一滚动行为，关闭仅暂停跟随，不影响日志采集。
                Toggle("自动跟随", isOn: $tab.followLogs).toggleStyle(.switch).controlSize(.small).tint(RunnerPalette.teal).fixedSize().help("自动滚动到最新日志；关闭后可查看历史，日志采集不受影响（⌘P）")
                // 原生菜单仅在点击时创建，日志刷新不替换正在跟踪的子菜单。
                RuntimeLogMenuButton(makeMenu: makeRuntimeLogMenu).frame(width: 30, height: 30)
            }.padding(.horizontal, 20).frame(height: 52).zIndex(2)
            // 查看历史时持续显示真实采集状态；返回最新沿用开启跟随时的清理选区与滚动逻辑。
            if !tab.followLogs {
                HStack(spacing: 12) {
                    Label(historyStatus, systemImage: "clock.arrow.circlepath").foregroundStyle(RunnerPalette.secondary)
                    Spacer(minLength: 8)
                    Button("回到最新") {
                        tab.followLogs = true
                    }.buttonStyle(RunnerMotionButtonStyle()).foregroundStyle(RunnerPalette.accent).help("回到当前筛选结果的最新日志，并开启自动跟随")
                }.font(.system(size: 12)).padding(.horizontal, 20).frame(height: 36).background(RunnerPalette.chrome)
            }
            // 超限提示与累计淘汰数同步；清空日志或开始新会话后自动消失。
            if tab.droppedRuntimeLogCount > 0 {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text("日志超过缓冲上限，已按时间顺序淘汰最早的 \(tab.droppedRuntimeLogCount.formatted()) 条。过滤匹配的日志也可能被淘汰，已淘汰内容无法恢复。")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }.font(.system(size: 12)).foregroundStyle(RunnerPalette.warning).padding(.horizontal, 20).padding(.vertical, 8).background(RunnerPalette.warning.opacity(0.08))
            }
            // 查找栏保留原有焦点逻辑，布局过渡只跟随显示开关。
            if tab.showsFindBar {
                RuntimeFindBar(tab: tab).zIndex(1).transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
            }
            // 传输状态独立显示，保持当前日志筛选、选区和阅读位置。
            if tab.isExportingLogFile {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在导出到“下载”…")
                    Spacer()
                }.font(.system(size: 12)).padding(.horizontal, 20).frame(height: 32).background(RunnerPalette.chrome)
            }
            RuntimeLogTable(entries: tab.filteredRuntimeLogs, selectedIDs: $tab.selectedLogIDs, visibleColumns: visibleColumns, fontSize: logFontSize, wrapsMessages: tab.wrapLogs, followsLatest: tab.followLogs, findText: tab.showsFindBar ? tab.findText : "", currentFindID: tab.currentFindID, findNavigationRevision: tab.findNavigationRevision, isCurrentSession: { [generation = tab.generation] in tab.generation == generation }, exportFile: { path, entry in workspace.exportLogFile(path, entry: entry, tabID: tab.id) }, isExportingFile: tab.isExportingLogFile).id(tab.generation).transaction { $0.animation = nil }
        }.background(RunnerPalette.content)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: tab.showsFindBar)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: tab.followLogs)
        .alert("文件导出失败", isPresented: Binding(get: { tab.logFileExportError != nil }, set: { presented in
            if !presented {
                tab.logFileExportError = nil
            }
        })) {
            Button("确定") { tab.logFileExportError = nil }
        } message: {
            Text(tab.logFileExportError ?? "未知错误")
        }
        .onAppear {
            RunnerBackgroundClearShortcut.shared.updateRegistration()
            // 保留已有的其他列，在首次升级展示日志时补齐时间与等级。
            if !defaultColumnsMigrated {
                let columns = visibleColumns.union(["time", "level"])
                visibleColumnNames = RuntimeLogTable.columns.map(\.identifier).filter { columns.contains($0) }.joined(separator: ",")
                defaultColumnsMigrated = true
            }
        }
        .onDisappear {
            RunnerBackgroundClearShortcut.shared.updateRegistration()
        }
    }

    private var sessionTitle: String {
        if let deviceLogSource = tab.deviceLogSource {
            return deviceLogSource.title
        }
        return tab.generation > 0 ? "第 \(tab.generation) 次运行" : "尚未运行"
    }

    @ViewBuilder private var sessionPicker: some View {
        let sessions = workspace.runtimeLogSessions(for: project)
        let canCollect = workspace.destinations.contains { device in
            device.id == project.selectedDestinationID && (device.physical != nil || (device.android != nil && !project.androidLogPackageName.isEmpty))
        }
        if !sessions.isEmpty || canCollect {
            Menu {
                Picker("日志会话", selection: $project.selectedDeviceLogSessionID) {
                    Text("当前运行").tag(nil as UUID?)
                    ForEach(sessions) { session in
                        Text("\(session.logTab.displayTitle) · \(session.startedAt.formatted(date: .omitted, time: .standard))").tag(Optional(session.id))
                    }
                }
            } label: {
                Label("日志会话", systemImage: "rectangle.stack")
            }
            .fixedSize()
            .accessibilityLabel("日志会话")
            .accessibilityValue(tab.deviceLogSource == nil ? "当前运行" : tab.displayTitle)
        }
    }

    // 筛选绑定沿用当前会话；激活数量提示隐藏在浮层中的条件。
    private var activeFilterCount: Int {
        [tab.selectedLevel != nil, tab.selectedSource != nil, tab.selectedSubsystem != nil, tab.selectedProcess != nil, tab.selectedThread != nil, !tab.includeText.isEmpty, !tab.excludeText.isEmpty].filter { $0 }.count
    }
    private var filterPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("筛选日志").fontWeight(.semibold)
            HStack {
                Text("等级")
                Spacer()
                Menu { Button("全部等级") { tab.selectedLevel = nil }; ForEach(RuntimeLogLevel.allCases, id: \.self) { level in Button(level.displayName) { tab.selectedLevel = level } } } label: { filterLabel("等级", value: tab.selectedLevel?.displayName ?? "全部") }.filterMenu()
            }
            HStack {
                Text("来源")
                Spacer()
                Menu { Button("全部来源") { tab.selectedSource = nil }; ForEach(RuntimeLogSource.allCases, id: \.self) { source in Button(source.displayName) { tab.selectedSource = source } } } label: { filterLabel("来源", value: tab.selectedSource?.displayName ?? "全部") }.filterMenu()
            }
            fieldMenu("子系统", keyPath: \.subsystem, selection: $tab.selectedSubsystem)
            fieldMenu("进程", keyPath: \.process, selection: $tab.selectedProcess)
            fieldMenu("线程", keyPath: \.thread, selection: $tab.selectedThread)
            Divider()
            HStack(spacing: 12) {
                Button { editingInclude.toggle() } label: { Label("包含", systemImage: "plus") }.buttonStyle(.bordered).tint(tab.includeText.isEmpty ? RunnerPalette.secondary : RunnerPalette.teal)
                Button { editingExclude.toggle() } label: { Label("排除", systemImage: "minus") }.buttonStyle(.bordered).tint(tab.excludeText.isEmpty ? RunnerPalette.secondary : RunnerPalette.teal)
                Spacer()
                Button("重置") { clearFilters(); editingInclude = false; editingExclude = false }.buttonStyle(RunnerMotionButtonStyle()).foregroundStyle(RunnerPalette.accent)
            }
            if editingInclude || !tab.includeText.isEmpty {
                TextField("包含指定文本", text: $tab.includeText).textFieldStyle(.roundedBorder).accessibilityLabel("包含指定文本")
            }
            if editingExclude || !tab.excludeText.isEmpty {
                TextField("排除指定文本", text: $tab.excludeText).textFieldStyle(.roundedBorder).accessibilityLabel("排除指定文本")
            }
        }.padding(20).frame(width: 340)
        // 仅在条件输入框显示状态变化时调整浮层布局，输入文本不触发动画。
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: editingInclude || !tab.includeText.isEmpty)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: editingExclude || !tab.excludeText.isEmpty)
    }

    // 采集停止、异常或尚未开始时不声称仍在接收日志。
    private var historyStatus: String {
        let states = [tab.consoleSourceState, tab.unifiedSourceState]
        if states.contains(.streaming) {
            return "正在查看历史，日志仍在接收"
        }
        if states.contains(.connecting) {
            return "正在查看历史，日志正在连接"
        }
        if states.contains(.degraded) {
            return "正在查看历史，日志连接异常"
        }
        if states.contains(.stopped) {
            return "正在查看历史，日志采集已停止"
        }
        return "自动跟随已关闭，尚未开始采集日志"
    }

    // 以固定列顺序保存勾选状态；即使旧偏好缺少正文，也保证 Message 可见。
    private var visibleColumns: Set<String> { Set(visibleColumnNames.split(separator: ",").map(String.init)).union(["message"]) }
    // 每次打开读取最新偏好；菜单存续期间固定结构，动作仍作用于当前会话。
    private func makeRuntimeLogMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let columnsMenu = NSMenu(title: "显示列")
        columnsMenu.autoenablesItems = false
        for column in RuntimeLogTable.columns {
            let item = RuntimeLogMenuItem(column.title) {
                var columns = visibleColumns
                if columns.contains(column.identifier) {
                    columns.remove(column.identifier)
                } else {
                    columns.insert(column.identifier)
                }
                visibleColumnNames = RuntimeLogTable.columns.map(\.identifier).filter { columns.contains($0) }.joined(separator: ",")
            }
            item.state = visibleColumns.contains(column.identifier) ? .on : .off
            item.isEnabled = column.identifier != "message"
            columnsMenu.addItem(item)
        }
        columnsMenu.addItem(.separator())
        columnsMenu.addItem(RuntimeLogMenuItem("仅显示正文") { visibleColumnNames = "message" })
        let columnsItem = NSMenuItem(title: "显示列", action: nil, keyEquivalent: "")
        columnsItem.submenu = columnsMenu
        menu.addItem(columnsItem)
        menu.addItem(.separator())
        let clearItem = RuntimeLogMenuItem("清空日志") { workspace.clearRuntimeLogs(tab.id) }
        clearItem.toolTip = "清空当前会话的运行日志（⌘D）"
        menu.addItem(clearItem)
        menu.addItem(RuntimeLogMenuItem("重置筛选") { clearFilters() })
        let saveItem = RuntimeLogMenuItem("保存日志…（⌘S）") { windowControls.perform(.save) }
        saveItem.isEnabled = !tab.filteredRuntimeLogs.isEmpty
        menu.addItem(saveItem)
        menu.addItem(RuntimeLogMenuItem("复制筛选结果") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(tab.filteredRuntimeLogs.map(\.message).joined(separator: "\n"), forType: .string)
        })
        // 保留隔离预览的现有验收入口，不加入真实工程菜单。
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--design-preview"), ProcessInfo.processInfo.arguments.contains("--selection-preview") {
            menu.addItem(RuntimeLogMenuItem("Append preview log") { workspace.appendSelectionPreviewLog(tab) })
            if ProcessInfo.processInfo.arguments.contains("--log-performance-preview") {
                menu.addItem(RuntimeLogMenuItem("Append preview burst") { workspace.appendRuntimePerformancePreviewBurst(tab) })
                menu.addItem(RuntimeLogMenuItem("Refresh preview status") { tab.statusMessage = "Preview refresh \(Date().timeIntervalSinceReferenceDate)" })
            }
            menu.addItem(RuntimeLogMenuItem("Reset preview session") { workspace.resetSelectionPreviewSession(tab) })
            menu.addItem(RuntimeLogMenuItem("Evict preview buffer") { workspace.evictSelectionPreviewLogs(tab) })
        }
        #endif
        return menu
    }
    private func clearFilters() { tab.searchText = ""; tab.selectedLevel = nil; tab.selectedSource = nil; tab.selectedSubsystem = nil; tab.selectedProcess = nil; tab.selectedThread = nil; tab.includeText = ""; tab.excludeText = "" }
    // 等宽菜单与左侧名称分列，长筛选值保留悬停全文。
    private func filterLabel(_ title: String, value: String) -> some View {
        HStack { Text(value).lineLimit(1); Spacer(minLength: 8); Image(systemName: "chevron.down").font(.system(size: 9)) }.foregroundStyle(RunnerPalette.secondary).padding(.horizontal, 10).frame(width: 210, height: 30).runnerBorder().accessibilityLabel("\(title)：\(value)").help(value)
    }
    private func fieldMenu(_ title: String, keyPath: KeyPath<RuntimeLogEntry, String>, selection: Binding<String?>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Menu {
                Button("全部") { selection.wrappedValue = nil }
                ForEach(Array(Set(tab.runtimeLogs.map { $0[keyPath: keyPath] }.filter { !$0.isEmpty })).sorted(), id: \.self) { value in
                    Button(value) { selection.wrappedValue = value }
                }
            } label: { filterLabel(title, value: selection.wrappedValue ?? "全部") }.filterMenu()
        }
    }
}

// 补全和历史共用下拉层及键盘选择，不改变日志表格高度。
private struct RuntimeFilterField: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var workspace: WorkspaceModel
    @EnvironmentObject private var controls: RunnerWindowControls
    @ObservedObject var tab: ProjectTabModel
    @FocusState private var focused: Bool
    @State private var showsHistory = false
    @State private var historyIndex: Int?
    @State private var hoveringHistory = false
    @State private var hoveredHistory: String?
    @State private var appliedSuggestion: String?

    private struct Suggestion: Identifiable {
        let value: String
        let label: String
        let isCompletion: Bool
        var id: String { value }
    }

    // 仅替换查询末尾的未完成词；引号内不补全，避免改写正文短语。
    private var suggestions: [Suggestion] {
        let input = tab.searchText
        var start = input.startIndex
        var quote: Character?
        for index in input.indices {
            let character = input[index]
            if let current = quote {
                if character == current {
                    quote = nil
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character.isWhitespace {
                start = input.index(after: index)
            }
        }
        let prefix = String(input[..<start])
        let token = String(input[start...]).lowercased()
        let commands = ["package:mine", "level:verbose", "level:debug", "level:info", "level:warn", "level:error", "level:assert", "tag:", "message:", "-tag:", "-message:", "-package:"]
        let defaults = ["package:mine", "level:error", "level:warn", "tag:", "message:", "-tag:"]
        let candidates = token.isEmpty ? defaults : commands
        var result: [Suggestion] = []
        if quote == nil {
            for command in candidates where command.hasPrefix(token) && command != token {
                result.append(Suggestion(value: prefix + command, label: command, isCompletion: true))
            }
        }
        // 历史仍应用整条查询；同一结果不重复列出。
        for value in workspace.filterHistory where !result.contains(where: { $0.value == value }) {
            result.append(Suggestion(value: value, label: value, isCompletion: false))
        }
        return result
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease").font(.system(size: 16)).foregroundStyle(RunnerPalette.secondary)
            TextField("过滤日志 / package:mine level:error（⌘G）", text: $tab.searchText)
                .help("支持 package:mine、package:包名、level:error、tag:标签、message:正文和 -tag:排除。输入末尾词可补全，↑↓ 选择，Tab 接受补全，Enter 应用选中项，Esc 关闭。level 匹配该级别及更严重日志。包名仅对新采集的 Android 日志可用。暂不支持 OR、括号或正则。筛选面板条件同时生效。")
                .textFieldStyle(.plain).focused($focused).accessibilityLabel("过滤日志")
                .simultaneousGesture(TapGesture().onEnded { showsHistory = true; historyIndex = nil })
                .onSubmit { submit() }
                .onKeyPress(.downArrow) { moveHistory(1) }
                .onKeyPress(.upArrow) { moveHistory(-1) }
                .onKeyPress(.tab) { complete() }
                .onKeyPress(.escape) {
                    showsHistory = false
                    historyIndex = nil
                    return .handled
                }
            if !tab.searchText.isEmpty {
                Button { tab.searchText = ""; historyIndex = nil } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(RunnerMotionButtonStyle()).accessibilityLabel("清除过滤文本")
            } else {
                Text("⌘G").foregroundStyle(RunnerPalette.secondary).font(.system(size: 11))
            }
        }.padding(.horizontal, 12).frame(height: 40).background(RunnerPalette.content, in: RoundedRectangle(cornerRadius: 6)).overlay {
            RoundedRectangle(cornerRadius: 6).stroke(focused ? RunnerPalette.teal : RunnerPalette.border, lineWidth: 1)
        }.overlay(alignment: .topLeading) {
            if showsHistory && !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("查询补全 · ↑↓ 选择 · Tab 补全 · Enter 应用").font(.system(size: 11)).foregroundStyle(RunnerPalette.secondary).padding(.horizontal, 10).padding(.vertical, 4)
                    ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, item in
                        Button { apply(item) } label: {
                            HStack {
                                Text(item.label).lineLimit(1).truncationMode(.tail)
                                Spacer()
                                Text(item.isCompletion ? "补全" : "历史").font(.system(size: 11)).foregroundStyle(RunnerPalette.secondary)
                            }.padding(.horizontal, 10).padding(.vertical, 7).background(historyIndex == index || hoveredHistory == item.id ? RunnerPalette.selectedTab : Color.clear, in: RoundedRectangle(cornerRadius: 4)).contentShape(Rectangle())
                        }.buttonStyle(RunnerMotionButtonStyle()).onHover { hovering in
                            if hovering {
                                hoveredHistory = item.id
                            } else if hoveredHistory == item.id {
                                hoveredHistory = nil
                            }
                        }.help(item.value).accessibilityLabel("\(item.isCompletion ? "补全" : "历史过滤")：\(item.label)")
                    }
                }.padding(5).frame(maxWidth: .infinity).background(RunnerPalette.chrome, in: RoundedRectangle(cornerRadius: 6)).overlay {
                    RoundedRectangle(cornerRadius: 6).stroke(RunnerPalette.border, lineWidth: 1)
                }.shadow(color: RunnerPalette.popoverShadow, radius: 8, y: 4).transition(reduceMotion ? .identity : .opacity).offset(y: 44).onHover { hoveringHistory = $0 }.onDisappear { hoveredHistory = nil }
            }
        }
        // 只在补全浮层显示或隐藏时淡入淡出，不动画化每次输入的候选变化。
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showsHistory && !suggestions.isEmpty)
        .onChange(of: focused) { _, value in
            if value {
                showsHistory = true
            } else {
                workspace.rememberFilter(tab.searchText)
                if !hoveringHistory {
                    showsHistory = false
                    historyIndex = nil
                }
            }
        }.onChange(of: tab.searchText) { _, value in
            historyIndex = nil
            showsHistory = focused && appliedSuggestion != value
            appliedSuggestion = nil
        }.onDisappear { workspace.rememberFilter(tab.searchText) }.task(id: controls.focusRequest?.id) {
            guard let request = controls.focusRequest, request.tabID == tab.id, request.action == .filter else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            focused = true
            showsHistory = true
            historyIndex = nil
            controls.focusRequest = nil
        }
    }

    // 方向键只移动选中项，用户确认后才更新查询；Tab 无候选时保留系统焦点行为。
    private func moveHistory(_ direction: Int) -> KeyPress.Result {
        guard !suggestions.isEmpty else { return .ignored }
        showsHistory = true
        let count = suggestions.count
        historyIndex = ((historyIndex ?? (direction > 0 ? -1 : 0)) + direction + count) % count
        return .handled
    }

    private func complete() -> KeyPress.Result {
        guard showsHistory else { return .ignored }
        let items = suggestions
        let index = historyIndex ?? items.firstIndex(where: \.isCompletion)
        guard let index, items.indices.contains(index) else { return .ignored }
        apply(items[index])
        return .handled
    }

    private func submit() {
        let items = suggestions
        if showsHistory, let historyIndex, items.indices.contains(historyIndex) {
            apply(items[historyIndex])
        } else {
            workspace.rememberFilter(tab.searchText)
            showsHistory = false
            historyIndex = nil
        }
    }

    private func apply(_ item: Suggestion) {
        appliedSuggestion = item.value
        tab.searchText = item.value
        if !item.isCompletion {
            workspace.rememberFilter(item.value)
        }
        showsHistory = false
        historyIndex = nil
        focused = true
    }
}

// 查找按匹配日志行导航；不会设置行选区或改变复制范围。
private struct RuntimeFindBar: View {
    @EnvironmentObject private var controls: RunnerWindowControls
    @ObservedObject var tab: ProjectTabModel
    @FocusState private var focused: Bool
    var body: some View { HStack(spacing: 10) { Image(systemName: "magnifyingglass").foregroundStyle(RunnerPalette.teal); TextField("查找当前过滤结果的正文（⌘F）", text: $tab.findText).textFieldStyle(.plain).focused($focused).accessibilityLabel("查找日志正文").onKeyPress(.return, phases: .down) { key in tab.moveFindMatch(backwards: key.modifiers.contains(.shift)); return .handled }.onExitCommand { tab.closeFind() }; Text("\(tab.findPosition) / \(tab.findMatchIDs.count)").monospacedDigit().foregroundStyle(RunnerPalette.secondary).accessibilityLabel("匹配日志 \(tab.findPosition) / \(tab.findMatchIDs.count)"); Button { tab.moveFindMatch(backwards: true) } label: { Image(systemName: "chevron.up") }.disabled(tab.findMatchIDs.isEmpty).help("上一个匹配（Shift+Enter）"); Button { tab.moveFindMatch() } label: { Image(systemName: "chevron.down") }.disabled(tab.findMatchIDs.isEmpty).help("下一个匹配（Enter）"); Button { tab.closeFind() } label: { Image(systemName: "xmark") }.help("关闭查找（Esc）") }.buttonStyle(RunnerMotionButtonStyle()).padding(.horizontal, 20).frame(height: 40).background(RunnerPalette.chrome).task(id: controls.focusRequest?.id) { guard let request = controls.focusRequest, request.tabID == tab.id, request.action == .find else { return }; await Task.yield(); guard !Task.isCancelled else { return }; focused = true; controls.focusRequest = nil } }
}

// 构建摘要仅展示结果；页面切换统一使用顶部“构建日志 / 运行日志”。
private struct BuildSummaryCard: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    @ObservedObject var tab: ProjectTabModel
    var body: some View {
        HStack(spacing: 20) {
            Image(systemName: tab.buildSummary?.outcome == .succeeded ? "checkmark.circle.fill" : (tab.buildSummary?.outcome == .failed ? "xmark.circle.fill" : "hammer.circle.fill")).font(.system(size: 30)).foregroundStyle(tab.buildSummary?.outcome == .succeeded ? RunnerPalette.success : (tab.buildSummary?.outcome == .failed ? RunnerPalette.danger : RunnerPalette.warning))
            VStack(alignment: .leading, spacing: 6) { Text(summaryTitle).font(.system(size: 15)); Text(tab.buildSummary?.completedAt.formatted(date: .abbreviated, time: .standard) ?? tab.statusMessage).foregroundStyle(RunnerPalette.secondary).font(.system(size: 12)) }.frame(minWidth: 220, alignment: .leading)
            ViewThatFits(in: .horizontal) { Text("Scheme \(tab.selectedScheme)  ·  配置 \(tab.selectedConfiguration)  ·  \(destinationLabel)").foregroundStyle(RunnerPalette.secondary).font(.system(size: 12)).fixedSize(); Text("\(tab.selectedScheme) · \(tab.selectedConfiguration)").foregroundStyle(RunnerPalette.secondary).font(.system(size: 12)).lineLimit(1) }
            Spacer(minLength: 8)
            Button { tab.showBuildSummary = false } label: { Image(systemName: "xmark").font(.system(size: 16)).frame(width: 26) }.buttonStyle(RunnerMotionButtonStyle()).accessibilityLabel("隐藏构建摘要")
        }.padding(.horizontal, 20).frame(height: 78).background(RunnerPalette.detail, in: RoundedRectangle(cornerRadius: 13)).overlay { RoundedRectangle(cornerRadius: 13).stroke(RunnerPalette.border, lineWidth: 1) }
        // 成功摘要显示三秒后收起；结果变化或视图退出会取消旧计时。
        .task(id: tab.buildSummary?.completedAt) {
            guard let summary = tab.buildSummary, summary.outcome == .succeeded else { return }
            let generation = tab.generation
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            guard !Task.isCancelled, tab.generation == generation, tab.buildSummary?.completedAt == summary.completedAt, tab.buildSummary?.outcome == .succeeded else { return }
            tab.showBuildSummary = false
        }
    }
    private var summaryTitle: String { guard let summary = tab.buildSummary else { return tab.maintenanceOperation.map { "正在执行\($0.title)" } ?? "正在构建" }; return "\(summary.title)  ·  \(String(format: "%.1fs", summary.duration))" }
    private var destinationLabel: String { workspace.destinations.first { $0.id == tab.selectedDestinationID }.map { $0.simulator != nil ? "\($0.name) 模拟器" : $0.name } ?? "未选择设备" }
}

private struct BuildDrawer: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var workspace: WorkspaceModel
    @EnvironmentObject private var windowControls: RunnerWindowControls
    @ObservedObject var tab: ProjectTabModel
    // 编译输出沿用全局日志字号，保持切换日志面板前后的阅读大小一致。
    @AppStorage("log-font-size-v1") private var logFontSize = 12.0
    // 诊断区可收起，为长编译输出保留阅读空间。
    @State private var showsDiagnostics = true
    var body: some View {
        let lines = tab.buildLines
        let firstLine = tab.droppedBuildLineCount
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label("构建输出", systemImage: "hammer").fontWeight(.semibold); Text("\(lines.count) 行").foregroundStyle(RunnerPalette.secondary); if firstLine > 0 { Text("已淘汰 \(firstLine) 行").foregroundStyle(RunnerPalette.warning) }; Spacer()
                Button {
                    showsDiagnostics.toggle()
                } label: {
                    Label("诊断 \(tab.buildDiagnostics.count)", systemImage: showsDiagnostics ? "list.bullet.rectangle.fill" : "list.bullet.rectangle")
                }.buttonStyle(RunnerMotionButtonStyle()).accessibilityLabel("显示或收起构建诊断")
                Button("导出日志…") {
                    if let window = windowControls.window {
                        workspace.saveBuildLogs(tab.id, window: window)
                    }
                }.buttonStyle(RunnerMotionButtonStyle()).disabled(lines.isEmpty).help("导出当前保留的构建原始输出，包括错误、警告和普通日志")
                // 预览按钮只追加或淘汰合成行，用于原生交互验收，不出现在真实工作区。
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--design-preview"), ProcessInfo.processInfo.arguments.contains("--build-follow-preview") { Button("追加预览日志") { appendPreviewLines(evict: false) }; Button("淘汰预览日志") { appendPreviewLines(evict: true) } }
                #endif
                Button { tab.followBuildLogs.toggle() } label: { Label("自动滚动", systemImage: "arrow.down.to.line").foregroundStyle(tab.followBuildLogs ? RunnerPalette.teal : RunnerPalette.secondary).padding(.horizontal, 12).frame(height: 30).runnerBorder(active: tab.followBuildLogs) }.animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: tab.followBuildLogs).buttonStyle(RunnerMotionButtonStyle()).accessibilityLabel("构建日志自动滚动").accessibilityValue(tab.followBuildLogs ? "开启" : "关闭").help("开启后跟随最新编译日志；关闭后可查看前面的输出，日志仍继续采集。")
            }.padding(.horizontal, 20).frame(height: 52)
            Divider()
            if showsDiagnostics {
                BuildDiagnosticsPanel(tab: tab, dismiss: { showsDiagnostics = false }).transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
                Divider()
            }
            // 原生文本存储共享跨行选区，绝对行号继续用于诊断定位。
            BuildOutputTextView(lines: lines, firstLine: firstLine, generation: tab.generation, fontSize: logFontSize, followsLatest: tab.followBuildLogs, diagnosticID: tab.selectedBuildDiagnosticID, navigationRevision: tab.buildNavigationRevision).id(tab.id).transaction { $0.animation = nil }
        }.background(RunnerPalette.content)
        // 诊断数据仍即时刷新，只有用户展开、收起时改变布局。
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: showsDiagnostics)
    }
    // 合成追加覆盖“行数不变但缓冲已淘汰”的场景，不改变正式采集逻辑。
    #if DEBUG
    private func appendPreviewLines(evict: Bool) { let next = tab.droppedBuildLineCount + tab.buildLines.count + 1; if evict { let count = min(40, tab.buildLines.count); tab.buildLines.removeFirst(count); tab.droppedBuildLineCount += count }; tab.buildLines.append(contentsOf: (next..<(next + 40)).map { "Build preview \($0) · 新增合成编译输出" }) }
    #endif
}

// 构建输出使用统一的只读文本缓冲，原生拖选、全选和复制共享同一个响应者。
private struct BuildOutputTextView: NSViewRepresentable {
    @EnvironmentObject private var windowControls: RunnerWindowControls
    @Environment(\.colorScheme) private var colorScheme
    let lines: [String]
    let firstLine: Int
    let generation: Int
    let fontSize: CGFloat
    let followsLatest: Bool
    let diagnosticID: Int?
    let navigationRevision: Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.isAutomaticLinkDetectionEnabled = false
        // 使用系统查找栏提供匹配高亮和前后导航。
        text.usesFindBar = true
        // 文本宽度跟随视口，长路径自动折行且不修改复制出的原文。
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainerInset = NSSize(width: 20, height: 20)
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        // 连续布局保证长日志滚动坐标准确；追加只使末尾布局失效。
        text.layoutManager?.allowsNonContiguousLayout = false
        text.setAccessibilityLabel("构建原始输出")
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        // 切换工程或重新挂载时，将查找命令绑定到当前构建输出。
        windowControls.buildOutputTextView = scroll.documentView as? NSTextView
        scroll.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        scroll.effectiveAppearance.performAsCurrentDrawingAppearance {
            context.coordinator.update(self, scroll: scroll)
        }
    }

    @MainActor final class Coordinator {
        private var lines: [String] = []
        private var firstLine = 0
        private var generation = -1
        private var offsets: [Int] = [0]
        private var fontSize: CGFloat = 0
        private var dark = false
        private var followsLatest = false
        private var navigationRevision = -1
        private var diagnosticID: Int?

        func update(_ value: BuildOutputTextView, scroll: NSScrollView) {
            guard let text = scroll.documentView as? NSTextView, let storage = text.textStorage, let layout = text.layoutManager else { return }
            let contentChanged = generation != value.generation || firstLine != value.firstLine || lines != value.lines
            let styleChanged = fontSize != value.fontSize || dark != (value.colorScheme == .dark)
            let oldOrigin = scroll.contentView.bounds.origin
            let oldSelection = text.selectedRanges.map { $0.rangeValue }
            let font = NSFont.monospacedSystemFont(ofSize: value.fontSize, weight: .regular)
            let lineHeight = ceil(font.ascender - font.descender + font.leading) + 8
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = lineHeight
            paragraph.maximumLineHeight = lineHeight
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(RunnerPalette.text), .paragraphStyle: paragraph]
            var removedCharacters = 0
            var removedRows = 0
            var removedHeight: CGFloat = 0
            var reset = false
            if contentChanged {
                // 只删除已淘汰的前缀并追加新增后缀；遇到新构建或内容替换才重建。
                removedRows = value.firstLine - firstLine
                let overlap = lines.count - removedRows
                reset = generation != value.generation || removedRows < 0 || overlap < 0 || overlap > value.lines.count
                if !reset {
                    reset = !lines.dropFirst(removedRows).elementsEqual(value.lines.prefix(overlap))
                }
                // 淘汰前计算保留文本的真实纵坐标，折行后不能再按逻辑行数补偿。
                if !reset && removedRows > 0 && offsets[removedRows] < storage.length {
                    let glyph = layout.glyphIndexForCharacter(at: offsets[removedRows])
                    removedHeight = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
                } else if !reset && removedRows > 0 {
                    removedHeight = text.frame.height
                }
                storage.beginEditing()
                if reset {
                    storage.setAttributedString(NSAttributedString(string: "", attributes: attributes))
                    removedRows = 0
                } else if removedRows > 0 {
                    removedCharacters = offsets[removedRows]
                    storage.deleteCharacters(in: NSRange(location: 0, length: removedCharacters))
                }
                let appendFrom = reset ? 0 : overlap
                for line in value.lines.dropFirst(appendFrom) {
                    var lineAttributes = attributes
                    if line.contains("error:") {
                        lineAttributes[.foregroundColor] = NSColor(RunnerPalette.danger)
                    }
                    storage.append(NSAttributedString(string: line + "\n", attributes: lineAttributes))
                }
                storage.endEditing()
                lines = value.lines
                firstLine = value.firstLine
                generation = value.generation
                offsets = [0]
                for line in lines {
                    offsets.append(offsets.last! + (line as NSString).length + 1)
                }
                // UTF-16 偏移与 NSTextView 保持一致，保留仍在缓冲内的选区。
                text.selectedRanges = reset ? [NSValue(range: NSRange(location: 0, length: 0))] : oldSelection.map { range in
                    let start = min(storage.length, max(0, range.location - removedCharacters))
                    let end = min(storage.length, max(start, NSMaxRange(range) - removedCharacters))
                    return NSValue(range: NSRange(location: start, length: end - start))
                }
            }
            if styleChanged {
                storage.beginEditing()
                storage.addAttributes(attributes, range: NSRange(location: 0, length: storage.length))
                for (index, line) in lines.enumerated() {
                    if line.contains("error:") {
                        storage.addAttribute(.foregroundColor, value: NSColor(RunnerPalette.danger), range: NSRange(location: offsets[index], length: offsets[index + 1] - offsets[index]))
                    }
                }
                storage.endEditing()
                text.backgroundColor = NSColor(RunnerPalette.content)
                text.insertionPointColor = NSColor(RunnerPalette.text)
                scroll.backgroundColor = text.backgroundColor
            }
            if contentChanged || styleChanged || diagnosticID != value.diagnosticID {
                layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: storage.length))
                if let id = value.diagnosticID, (firstLine..<(firstLine + lines.count)).contains(id) {
                    let index = id - firstLine
                    layout.addTemporaryAttribute(.backgroundColor, value: NSColor(RunnerPalette.accent.opacity(0.16)), forCharacterRange: NSRange(location: offsets[index], length: offsets[index + 1] - offsets[index]))
                }
            }
            // 布局与滚动同步完成，避免异步旧请求覆盖诊断跳转或手动选区。
            if contentChanged || styleChanged {
                if let container = text.textContainer {
                    layout.ensureLayout(for: container)
                }
                text.sizeToFit()
                let origin = NSPoint(x: oldOrigin.x, y: max(0, oldOrigin.y - removedHeight))
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            if value.followsLatest && (contentChanged || styleChanged || !followsLatest) {
                let bottom = max(0, text.frame.height - scroll.contentSize.height)
                scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.origin.x, y: bottom))
                scroll.reflectScrolledClipView(scroll.contentView)
            } else if !value.followsLatest && navigationRevision != value.navigationRevision, let id = value.diagnosticID, (firstLine..<(firstLine + lines.count)).contains(id) {
                text.scrollRangeToVisible(NSRange(location: offsets[id - firstLine], length: 1))
            }
            fontSize = value.fontSize
            dark = value.colorScheme == .dark
            followsLatest = value.followsLatest
            navigationRevision = value.navigationRevision
            diagnosticID = value.diagnosticID
        }
    }
}

// 诊断列表与原始输出分区；没有文件和行号时禁用源码动作，仍可定位日志。
private struct BuildDiagnosticsPanel: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    @ObservedObject var tab: ProjectTabModel
    @State private var severity: BuildDiagnostic.Severity?
    // 收起状态由构建抽屉统一管理，Esc 和诊断按钮共用同一状态。
    let dismiss: () -> Void

    var body: some View {
        let diagnostics = tab.buildDiagnostics.filter { severity == nil || $0.severity == severity }
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("构建诊断").fontWeight(.medium)
                Picker("诊断等级", selection: $severity) {
                    Text("全部 \(tab.buildDiagnostics.count)").tag(Optional<BuildDiagnostic.Severity>.none)
                    ForEach(BuildDiagnostic.Severity.allCases, id: \.self) { value in
                        Text("\(value.rawValue) \(tab.buildDiagnostics.filter { $0.severity == value }.count)").tag(Optional(value))
                    }
                }.pickerStyle(.segmented).frame(width: 280)
                Spacer()
                Text("拖选文字复制 · 右键定位或打开源码").font(.caption).foregroundStyle(RunnerPalette.secondary)
            }.padding(.horizontal, 20).frame(height: 40)
            if diagnostics.isEmpty {
                Text(tab.buildDiagnostics.isEmpty ? "当前保留日志中尚未发现错误或警告" : "没有符合等级的诊断").foregroundStyle(RunnerPalette.secondary).frame(maxWidth: .infinity, minHeight: 38, alignment: .leading).padding(.horizontal, 20)
            } else {
                // 统一文本区域允许跨多条诊断拖选，定位和源码操作放在右键菜单。
                DiagnosticSelectionView(diagnostics: diagnostics, selectedID: tab.selectedBuildDiagnosticID, locate: { tab.selectBuildDiagnostic($0) }, openSource: { workspace.openBuildDiagnostic($0, tabID: tab.id) }, dismiss: dismiss).frame(height: 156)
            }
        }.background(RunnerPalette.chrome)
    }

}

// 诊断共享一个原生选区，按窗口宽度折行，复制时保留原始消息和位置。
private struct DiagnosticSelectionView: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    let diagnostics: [BuildDiagnostic]
    let selectedID: Int?
    let locate: (BuildDiagnostic) -> Void
    let openSource: (BuildDiagnostic) -> Void
    let dismiss: () -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let text = DiagnosticTextView(frame: scroll.contentView.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainerInset = NSSize(width: 20, height: 12)
        text.textContainer?.widthTracksTextView = true
        text.setAccessibilityLabel("构建诊断正文")
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? DiagnosticTextView, let storage = text.textStorage else { return }
        scroll.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        text.locate = locate
        text.openSource = openSource
        text.dismiss = dismiss
        let messages = diagnostics.map { "\($0.severity.rawValue)：\($0.message)\n\($0.location) · 输出第 \($0.id + 1) 行\n\n" }
        let content = messages.joined()
        // 未变化的正文不重建，避免状态刷新打断鼠标选区。
        if text.string != content {
            let previousRanges = text.selectedRanges
            let previousOrigin = scroll.contentView.bounds.origin
            text.string = content
            text.diagnosticRanges = []
            var offset = 0
            for (diagnostic, message) in zip(diagnostics, messages) {
                let range = NSRange(location: offset, length: (message as NSString).length)
                text.diagnosticRanges.append((range, diagnostic))
                offset += range.length
            }
            text.selectedRanges = previousRanges.map { value in
                let range = value.rangeValue
                let start = min(range.location, storage.length)
                return NSValue(range: NSRange(location: start, length: min(range.length, storage.length - start)))
            }
            scroll.contentView.scroll(to: previousOrigin)
        }
        // 样式更新不改变正文或选区；当前定位诊断使用背景高亮。
        scroll.effectiveAppearance.performAsCurrentDrawingAppearance {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byWordWrapping
            storage.addAttributes([.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor(RunnerPalette.text), .paragraphStyle: paragraph], range: NSRange(location: 0, length: storage.length))
            text.backgroundColor = NSColor(RunnerPalette.chrome)
            scroll.backgroundColor = text.backgroundColor
            text.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: storage.length))
            for (range, diagnostic) in text.diagnosticRanges {
                if diagnostic.id == selectedID {
                    text.layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor(RunnerPalette.accent.opacity(0.12)), forCharacterRange: range)
                }
            }
        }
    }
}

// 右键命中具体诊断，仅菜单执行定位，不用鼠标单击或拖动触发跳转。
private final class DiagnosticTextView: NSTextView {
    var diagnosticRanges: [(NSRange, BuildDiagnostic)] = []
    var locate: ((BuildDiagnostic) -> Void)?
    var openSource: ((BuildDiagnostic) -> Void)?
    var dismiss: (() -> Void)?
    private var menuDiagnostic: BuildDiagnostic?

    // 原生文本响应 Esc，即使正在选择文字也能收起诊断区。
    override func cancelOperation(_ sender: Any?) {
        dismiss?()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let index = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        menuDiagnostic = diagnosticRanges.first { NSLocationInRange(index, $0.0) }?.1
        if let diagnostic = menuDiagnostic {
            menu.addItem(.separator())
            let locateItem = menu.addItem(withTitle: "定位原始输出", action: #selector(locateDiagnostic(_:)), keyEquivalent: "")
            locateItem.target = self
            if diagnostic.fileURL != nil && diagnostic.line != nil {
                let sourceItem = menu.addItem(withTitle: "打开源码", action: #selector(openDiagnostic(_:)), keyEquivalent: "")
                sourceItem.target = self
            }
        }
        return menu
    }

    @objc private func locateDiagnostic(_ sender: Any?) {
        if let diagnostic = menuDiagnostic {
            locate?(diagnostic)
        }
    }

    @objc private func openDiagnostic(_ sender: Any?) {
        if let diagnostic = menuDiagnostic {
            openSource?(diagnostic)
        }
    }
}

private struct StatusBar: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    @ObservedObject var tab: ProjectTabModel
    var body: some View {
        // 数量与表格共用当前筛选结果，新增日志不会被误算为已有选区的一部分。
        let visibleLogCount = tab.filteredRuntimeLogs.count
        let selectedLogCount = tab.selectedLogIDs.count
        HStack(spacing: 16) {
            Label(tab.logArchiveError == nil ? "日志自动保存" : "历史保存不完整", systemImage: tab.logArchiveError == nil ? "internaldrive" : "exclamationmark.triangle").foregroundStyle(tab.logArchiveError == nil ? RunnerPalette.secondary : RunnerPalette.warning).help("每次运行单独保存；历史日志入口可查看最近 40 次。清空只影响实时视图。")
            RunnerPalette.border.frame(width: 1, height: 18)
            Text("显示 \(visibleLogCount.formatted()) / \(tab.runtimeLogs.count.formatted()) 条日志").lineLimit(1).foregroundStyle(RunnerPalette.secondary)
            // 运行日志的选区提示紧邻总数；全选明确指向当前筛选结果。
            if !tab.showBuildPane && !tab.showNetworkPane && selectedLogCount > 0 {
                let allSelected = selectedLogCount == visibleLogCount
                Label("\(allSelected ? "已全选" : "已选中") \(selectedLogCount.formatted()) 条日志", systemImage: allSelected ? "checkmark.circle.fill" : "checkmark.circle").fontWeight(.medium).foregroundStyle(RunnerPalette.accent).padding(.horizontal, 8).padding(.vertical, 4).background(RunnerPalette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 5)).lineLimit(1).fixedSize().help("选中范围为当前筛选结果；⌘C 复制所选日志。")
            }
            if tab.droppedRuntimeLogCount > 0 { Text("已淘汰 \(tab.droppedRuntimeLogCount.formatted()) 条").foregroundStyle(RunnerPalette.warning).help("达到缓冲上限后，最早的日志会被淘汰") }
            Spacer(minLength: 0)
            // 构建和运行共用底部状态展示，不再占用日志上方的独立区域。
            if tab.runPhase != .none || tab.runOutcome != nil {
                RunProgressStatus(tab: tab)
                RunnerPalette.border.frame(width: 1, height: 18)
            }
            Circle().fill(sourceColor).frame(width: 8, height: 8)
            Text(sourceLabel).foregroundStyle(RunnerPalette.secondary).lineLimit(1)
        }.font(.system(size: 12)).padding(.horizontal, 22).frame(height: 50).background(RunnerPalette.chrome).overlay(alignment: .top) { RunnerPalette.border.frame(height: 1) }.help("\(workspace.environmentMessage) · \(tab.statusMessage)")
    }
    private var sourceColor: Color { tab.unifiedSourceState == .streaming || tab.consoleSourceState == .streaming ? RunnerPalette.teal : (tab.consoleSourceState == .degraded || tab.unifiedSourceState == .degraded ? RunnerPalette.warning : RunnerPalette.muted) }
    private var sourceLabel: String {
        let device = workspace.destinations.first { $0.id == tab.selectedDestinationID }.map { $0.simulator != nil ? "模拟器" : $0.name } ?? "未选择设备"
        if tab.usesTailoLogSource {
            let status = switch tab.consoleSourceState {
            case .streaming: "Tailo 日志采集中"
            case .connecting: "等待 Tailo 重连"
            case .degraded: "Tailo 日志连接异常"
            default: "Tailo 日志采集已停止"
            }
            return "\(device)   ·   \(status)"
        }
        if case .android? = tab.deviceLogSource {
            let status = switch tab.consoleSourceState {
            case .streaming: "adb logcat 采集中"
            case .degraded: "adb logcat 连接中断"
            default: "adb logcat 已断开"
            }
            return "\(device)   ·   \(status)"
        }
        if tab.physicalLogRoute?.source == .waiting, tab.consoleSourceState == .connecting {
            return "\(device)   ·   正在连接真机日志"
        }
        let source = tab.unifiedSourceState == .streaming ? "统一日志采集中" : (tab.consoleSourceState == .streaming ? "控制台日志采集中" : (tab.consoleSourceState == .degraded ? "控制台日志连接异常" : "日志采集已停止"))
        return "\(device)   ·   \(source)"
    }
}

private struct RunDuration: View {
    @ObservedObject var tab: ProjectTabModel
    var body: some View { TimelineView(.periodic(from: .now, by: 1)) { timeline in Text(duration(at: timeline.date)).monospacedDigit() } }
    private func duration(at date: Date) -> String { guard let start = tab.runStartedAt else { return "—" }; let seconds = max(0, Int((tab.runEndedAt ?? date).timeIntervalSince(start))); return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60) }
}

private struct EmptyWorkspaceView: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    var body: some View { VStack(spacing: 16) { Image(systemName: "a.square").font(.system(size: 48, weight: .light)).foregroundStyle(RunnerPalette.accent); Text("打开 Xcode 或 Gradle 工程").font(.title2); Text("在这里编译、运行工程并查看日志。").foregroundStyle(RunnerPalette.secondary); Button("打开工程…") { workspace.chooseAndOpenProject() }.buttonStyle(.bordered); Text(workspace.environmentMessage).font(.caption).foregroundStyle(RunnerPalette.secondary) }.frame(maxWidth: .infinity, maxHeight: .infinity).background(RunnerPalette.content) }
}

// MARK: - Shared SF Pro/SF Mono styling and native symbols.
enum RunnerPalette {
    // 实际窗口外观决定颜色，SwiftUI 与原生日志共用配色，保留原有深色值。
    private static func adaptive(_ light: (Double, Double, Double), _ dark: (Double, Double, Double), lightAlpha: Double = 1, darkAlpha: Double = 1) -> Color { Color(nsColor: NSColor(name: nil) { appearance in let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua; let rgb = isDark ? dark : light; return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: isDark ? darkAlpha : lightAlpha) }) }
    // 近白阅读区、浅灰操作区与深色文字对应已确认的白天主题稿。
    static let window = adaptive((0.945, 0.953, 0.961), (0.075, 0.094, 0.105))
    static let tabs = adaptive((0.922, 0.937, 0.949), (0.054, 0.066, 0.075))
    static let chrome = adaptive((0.941, 0.953, 0.965), (0.105, 0.124, 0.138))
    static let content = adaptive((0.988, 0.992, 0.996), (0.088, 0.109, 0.122))
    static let filter = adaptive((1, 1, 1), (0.072, 0.093, 0.105))
    static let detail = adaptive((0.867, 0.918, 0.969), (0.13, 0.151, 0.17))
    // 专用于日志整行选择，白天使用浅蓝、深色使用深蓝，避免全选与普通底色混淆。
    static let logSelectionBackground = adaptive((0.78, 0.88, 0.98), (0.10, 0.22, 0.35))
    static let selectedTab = adaptive((0.992, 0.996, 1), (0.15, 0.17, 0.19))
    // 仅增强工程 Tab 与 Build / Runtime 的白天选中对比度，保留各自深色值。
    static let activeTabBackground = adaptive((0.80, 0.88, 0.98), (0.15, 0.17, 0.19))
    static let activeTabText = adaptive((0.067, 0.29, 0.51), (0.86, 0.88, 0.89))
    static let activeModeBackground = adaptive((0.067, 0.365, 0.592), (0.15, 0.17, 0.19))
    static let activeModeText = adaptive((1, 1, 1), (0.86, 0.88, 0.89))
    static let text = adaptive((0.145, 0.184, 0.224), (0.86, 0.88, 0.89))
    static let secondary = adaptive((0.345, 0.396, 0.447), (0.65, 0.69, 0.72))
    static let accent = adaptive((0.067, 0.365, 0.592), (0.22, 0.6, 0.77))
    static let teal = adaptive((0.02, 0.404, 0.424), (0.15, 0.7, 0.71))
    static let success = adaptive((0.133, 0.427, 0.247), (0.2, 0.62, 0.32))
    static let warning = adaptive((0.569, 0.337, 0.043), (0.95, 0.65, 0.2))
    static let danger = adaptive((0.729, 0.188, 0.196), (0.93, 0.37, 0.36))
    static let muted = adaptive((0.396, 0.439, 0.482), (0.4, 0.43, 0.46))
    static let syntaxKey = adaptive((0.153, 0.345, 0.612), (0.55, 0.78, 0.94))
    static let syntaxString = adaptive((0.227, 0.42, 0.18), (0.65, 0.8, 0.55))
    static let syntaxNumber = adaptive((0.573, 0.325, 0.078), (0.9, 0.74, 0.49))
    static let syntaxLiteral = adaptive((0.478, 0.267, 0.647), (0.78, 0.65, 0.92))
    static let syntaxLocation = adaptive((0.063, 0.416, 0.447), (0.41, 0.78, 0.81))
    // 半透明表面和文字选区分别适配两种底色，浅色选区使用深蓝配白字。
    static let border = adaptive((0.16, 0.23, 0.30), (1, 1, 1), lightAlpha: 0.16, darkAlpha: 0.09)
    static let rowSeparator = adaptive((0.16, 0.23, 0.30), (1, 1, 1), lightAlpha: 0.065, darkAlpha: 0.045)
    static let controlFill = adaptive((1, 1, 1), (1, 1, 1), lightAlpha: 0.55, darkAlpha: 0.015)
    static let selectionBackground = adaptive((0.067, 0.365, 0.592), (0.22, 0.60, 0.77), darkAlpha: 0.45)
    static let popoverShadow = adaptive((0.16, 0.23, 0.30), (0, 0, 0), lightAlpha: 0.14, darkAlpha: 0.35)
}

private extension View {
    func runnerBorder(active: Bool = false) -> some View { background(active ? RunnerPalette.teal.opacity(0.1) : RunnerPalette.controlFill, in: RoundedRectangle(cornerRadius: 5)).overlay { RoundedRectangle(cornerRadius: 5).stroke(active ? RunnerPalette.teal.opacity(0.22) : RunnerPalette.border, lineWidth: 1) } }
    func filterMenu() -> some View { menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize() }
}

extension ProjectTabModel {
    // Tab 同样反映维护状态，后台清理或同步不会显示为空闲。
    var displayStatus: String {
        if let maintenanceOperation {
            return maintenanceOperation.progressTitle
        }
        if runPhase == .running && appProcessState == .stateUnknown {
            return "状态未知"
        }
        if loadState == .invalid || runOutcome == .failed {
            return "失败"
        }
        switch runPhase {
        case .running: return "运行中"
        case .building, .resolvingArtifact: return "构建中"
        case .preflighting, .installing, .preparingLogs, .launching: return "准备中"
        case .stopping: return "停止中"
        case .none, .finished: return loadState == .loading ? "加载中" : "空闲"
        }
    }
    var displayStatusColor: Color { if runPhase == .running && appProcessState == .stateUnknown { return RunnerPalette.warning }; if loadState == .invalid || runOutcome == .failed { return RunnerPalette.danger }; if runPhase == .running { return RunnerPalette.success }; return isBusy ? RunnerPalette.warning : RunnerPalette.muted }
}

extension RuntimeLogLevel {
    // 只转换展示名称，日志解码与筛选继续使用原有枚举值。
    var displayName: String {
        switch self {
        case .trace: return "跟踪"
        case .debug: return "调试"
        case .info: return "信息"
        case .notice: return "通知"
        case .warning: return "警告"
        case .error: return "错误"
        case .fault: return "严重错误"
        case .unknown: return "未知"
        }
    }
    var displayColor: Color { switch self { case .error, .fault: return RunnerPalette.danger; case .warning: return RunnerPalette.warning; case .debug, .trace: return RunnerPalette.accent; case .info, .notice: return RunnerPalette.success; case .unknown: return RunnerPalette.secondary } }
}

// 来源名称与筛选菜单统一，历史记录沿用原有来源标识。
extension RuntimeLogSource {
    var displayName: String {
        switch self {
        case .console: return "控制台"
        case .tailo: return "Tailo"
        case .unified: return "统一日志"
        case .system: return "系统"
        }
    }
}

// 截图独立预览窗口只持有原始 PNG；预览缩放不会改变复制和保存的数据。
// 标题栏双击统一切换可用屏幕尺寸，不受系统“最小化”偏好影响。
private final class ScreenshotPreviewWindow: NSWindow {
    private var restoredFrame: NSRect?

    override func sendEvent(_ event: NSEvent) {
        let titleBarBottom = contentRect(forFrameRect: frame).height
        if event.type == .leftMouseUp && event.clickCount == 2 && event.locationInWindow.y >= titleBarBottom && event.locationInWindow.x > 80 {
            if let restoredFrame {
                setFrame(restoredFrame, display: true, animate: true)
                self.restoredFrame = nil
            } else if let screen {
                restoredFrame = frame
                setFrame(screen.visibleFrame, display: true, animate: true)
            }
            return
        }
        super.sendEvent(event)
    }
}

@MainActor final class ScreenshotPreviewController: NSWindowController {
    init(data: Data, deviceName: String, filename: String, refresh: @escaping @MainActor () async throws -> (data: Data, filename: String)) {
        // 按当前屏幕与图片比例计算初始尺寸，为标题栏、工具栏和状态栏预留空间。
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        let available = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 900)
        // 截图流程已验证 PNG 有效，此处解码一次供尺寸计算和画布复用。
        let image = NSImage(data: data)!
        let imageSize = image.size
        let maxWidth = available.width * 0.92
        let maxHeight = available.height * 0.94
        let imageScale = min((maxWidth - 24) / imageSize.width, (maxHeight - 118) / imageSize.height)
        let contentSize = NSSize(width: min(maxWidth, max(560, imageSize.width * imageScale + 24)), height: maxHeight - 28)
        let window = ScreenshotPreviewWindow(contentRect: NSRect(origin: .zero, size: contentSize), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "截屏预览 · \(deviceName)"
        window.minSize = NSSize(width: 560, height: 420)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.contentView = NSHostingView(rootView: ScreenshotPreview(data: data, image: image, filename: filename, refresh: refresh, window: window))
        window.setFrameOrigin(NSPoint(x: available.midX - window.frame.width / 2, y: available.midY - window.frame.height / 2))
    }

    required init?(coder: NSCoder) { nil }
}

// 工具栏命令只改变预览变换，原始图片字节保持不变。
private enum ScreenshotZoomAction { case fit, zoomIn, zoomOut, actualSize }

private struct ScreenshotPreview: View {
    // 刷新只替换当前截图，保留窗口和用户正在使用的缩放状态。
    @State var data: Data
    @State var image: NSImage
    @State var filename: String
    // 截屏命令由工作区注入，闭包始终绑定首次截图的真机或模拟器。
    let refresh: @MainActor () async throws -> (data: Data, filename: String)
    // 弱引用避免窗口与 SwiftUI 内容相互持有。
    weak var window: NSWindow?
    @State private var zoom = 1.0
    @State private var zoomRevision = 0
    @State private var zoomAction: ScreenshotZoomAction = .fit
    @State private var feedback = "尚未保存"
    @State private var isRefreshing = false
    @State private var hasCopiedInitialImage = false
    @State private var toastMessage: String?
    @State private var toastIsError = false
    @State private var toastRevision = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 0) {
                    Button { requestZoom(.zoomOut) } label: { Image(systemName: "minus").frame(width: 28, height: 28) }.accessibilityLabel("缩小图片")
                    Divider().frame(height: 18)
                    Button("适应") { requestZoom(.fit) }.frame(width: 50, height: 28).help("完整显示图片并尽量放大")
                    Divider().frame(height: 18)
                    Button { requestZoom(.zoomIn) } label: { Image(systemName: "plus").frame(width: 28, height: 28) }.accessibilityLabel("放大图片")
                }.buttonStyle(RunnerMotionButtonStyle()).padding(.horizontal, 4).background(RunnerPalette.content, in: RoundedRectangle(cornerRadius: 6)).overlay { RoundedRectangle(cornerRadius: 6).stroke(RunnerPalette.border, lineWidth: 1) }
                Button("100%") { requestZoom(.actualSize) }.buttonStyle(RunnerMotionButtonStyle()).help("恢复原始大小")
                Text("\(Int(zoom * 100))%").monospacedDigit().foregroundStyle(RunnerPalette.secondary).font(.system(size: 11)).frame(width: 42)
                Spacer(minLength: 8)
                // 使用图标按钮保留窄窗口空间，并支持 Command-R 刷新同一设备。
                Button(isRefreshing ? "正在截屏" : "刷新截屏", systemImage: isRefreshing ? "hourglass" : "arrow.clockwise", action: refreshScreenshot).labelStyle(.iconOnly).keyboardShortcut("r", modifiers: .command).disabled(isRefreshing).help("刷新截屏（⌘R）")
                Button("复制图片", systemImage: "doc.on.doc", action: copyImage).keyboardShortcut("c", modifiers: .command)
                Button("保存…", systemImage: "square.and.arrow.down", action: saveImage).keyboardShortcut("s", modifiers: .command).buttonStyle(.borderedProminent).tint(RunnerPalette.accent)
            }.controlSize(.large).padding(.horizontal, 16).frame(height: 56).background(RunnerPalette.chrome)
            Divider()
            ScreenshotCanvas(image: image, zoomRevision: zoomRevision, zoomAction: zoomAction, zoomChanged: { zoom = $0 }, refresh: refreshScreenshot, copy: copyImage, save: saveImage, close: { window?.close() })
                .overlay(alignment: .top) {
                    // 提示覆盖在画布上方，自动消失且不阻挡图片拖动或缩放。
                    if let toastMessage {
                        Label(toastMessage, systemImage: toastIsError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .medium)).lineLimit(3).padding(.horizontal, 16).padding(.vertical, 10)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10)).shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                            .padding(16).allowsHitTesting(false).transition(.opacity)
                    }
                }
            Divider()
            HStack {
                Text("滚轮缩放 · 拖动查看")
                Spacer()
                Text(feedback).lineLimit(1).help(feedback)
            }.font(.system(size: 11)).foregroundStyle(RunnerPalette.secondary).padding(.horizontal, 16).frame(height: 28).background(RunnerPalette.chrome)
        }.frame(minWidth: 560, minHeight: 420)
        .onAppear {
            // 首次截图和刷新共用复制提示，每个预览只自动复制初始图片一次。
            guard !hasCopiedInitialImage else {
                return
            }
            hasCopiedInitialImage = true
            copyImage(successMessage: "截屏成功，已复制到剪贴板")
        }
        .task(id: toastRevision) {
            // 新提示会取消旧计时，连续复制时仍保留完整的展示时间。
            guard toastMessage != nil else {
                return
            }
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            withAnimation { toastMessage = nil }
        }
    }

    // 截图成功后才替换预览并复制；失败保留原图，关闭窗口后忽略迟到的结果。
    private func refreshScreenshot() {
        guard !isRefreshing else {
            return
        }
        isRefreshing = true
        Task {
            defer { isRefreshing = false }
            do {
                let screenshot = try await refresh()
                guard let window, window.isVisible else {
                    return
                }
                guard let refreshedImage = NSImage(data: screenshot.data) else {
                    showToast("刷新失败，无法读取截屏图片", isError: true)
                    return
                }
                data = screenshot.data
                image = refreshedImage
                filename = screenshot.filename
                copyImage(successMessage: "截屏已刷新，已复制到剪贴板")
            } catch {
                guard let window, window.isVisible else {
                    return
                }
                showToast("刷新截屏失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    // 底部状态保留结果，浮层只做短暂提示，复制失败不会误报成功。
    private func showToast(_ message: String, isError: Bool = false) {
        feedback = message
        toastIsError = isError
        withAnimation { toastMessage = message }
        toastRevision += 1
    }

    private func requestZoom(_ action: ScreenshotZoomAction) {
        zoomAction = action
        zoomRevision += 1
    }

    // 复制原始 PNG，并附带 TIFF 以兼容常用聊天和文档应用。
    private func copyImage() {
        copyImage(successMessage: "已复制图片到剪贴板")
    }

    // 自动复制和手动复制共用写入逻辑，只有写入成功才显示成功 toast。
    private func copyImage(successMessage: String) {
        let item = NSPasteboardItem()
        item.setData(data, forType: .png)
        if let tiff = image.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        NSPasteboard.general.clearContents()
        let copied = NSPasteboard.general.writeObjects([item])
        showToast(copied ? successMessage : "复制失败，请重试", isError: !copied)
    }

    // 原生保存面板负责路径选择和覆盖确认，取消不会写入文件。
    private func saveImage() {
        guard let window, window.attachedSheet == nil else {
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = filename
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        // 保存使用点击时的图片，避免后台刷新完成后改变保存面板对应的内容。
        let imageData = data
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else {
                return
            }
            do {
                try imageData.write(to: url, options: .atomic)
                feedback = "已保存：\(url.lastPathComponent)"
            } catch {
                let alert = NSAlert()
                alert.messageText = "保存截图失败"
                alert.informativeText = error.localizedDescription
                alert.beginSheetModal(for: window)
            }
        }
    }
}

// 原生画布处理滚轮与拖动，围绕鼠标锚点缩放，不对原图反复采样。
private struct ScreenshotCanvas: NSViewRepresentable {
    let image: NSImage
    let zoomRevision: Int
    let zoomAction: ScreenshotZoomAction
    let zoomChanged: (Double) -> Void
    // 画布拥有焦点时也将刷新交给预览，避免落到主工作区的 Run 快捷键。
    let refresh: () -> Void
    let copy: () -> Void
    let save: () -> Void
    let close: () -> Void

    func makeNSView(context: Context) -> ScreenshotCanvasView {
        let view = ScreenshotCanvasView()
        view.image = image
        view.setAccessibilityLabel("截图预览，滚轮缩放，拖动查看")
        return view
    }

    func updateNSView(_ view: ScreenshotCanvasView, context: Context) {
        // 刷新后同步原生画布；适应模式重新计算尺寸，手动缩放保留当前视角。
        if view.image !== image {
            view.image = image
            view.needsLayout = true
            view.needsDisplay = true
        }
        view.zoomChanged = zoomChanged
        view.refreshScreenshot = refresh
        view.copyImage = copy
        view.saveImage = save
        view.closePreview = close
        if view.zoomRevision != zoomRevision {
            view.zoomRevision = zoomRevision
            // 推迟到布局周期处理命令，避免在 SwiftUI 更新中同步修改状态。
            view.pendingZoom = zoomAction
            view.needsLayout = true
        }
    }
}

private final class ScreenshotCanvasView: NSView {
    var image: NSImage?
    var zoomChanged: ((Double) -> Void)?
    var refreshScreenshot: (() -> Void)?
    var copyImage: (() -> Void)?
    var saveImage: (() -> Void)?
    var closePreview: (() -> Void)?
    var zoomRevision = -1
    var pendingZoom: ScreenshotZoomAction?
    private var fitsWindow = true
    private var scale: CGFloat = 1
    private var origin = NSPoint.zero
    private var dragPoint = NSPoint.zero
    private var previousSize = NSSize.zero
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        guard let image, bounds.width > 0, bounds.height > 0 else { return }
        let action = pendingZoom
        pendingZoom = nil
        if action == .fit {
            fitsWindow = true
        }
        if fitsWindow && (action == nil || action == .fit) {
            scale = min((bounds.width - 24) / image.size.width, (bounds.height - 24) / image.size.height)
            origin = NSPoint(x: (bounds.width - image.size.width * scale) / 2, y: (bounds.height - image.size.height * scale) / 2)
        } else {
            origin.x += (bounds.width - previousSize.width) / 2
            origin.y += (bounds.height - previousSize.height) / 2
        }
        if let action, action != .fit {
            let next = action == .actualSize ? 1 : scale * (action == .zoomIn ? 1.25 : 0.8)
            applyZoom(next, at: NSPoint(x: bounds.midX, y: bounds.midY))
        }
        let value = scale
        DispatchQueue.main.async { [weak self] in self?.zoomChanged?(value) }
        previousSize = bounds.size
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.blended(withFraction: 0.07, of: .labelColor)?.setFill()
        bounds.fill()
        guard let image else { return }
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(origin: origin, size: NSSize(width: image.size.width * scale, height: image.size.height * scale)))
    }

    override func scrollWheel(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.08)
        applyZoom(scale * exp(delta), at: point)
        zoomChanged?(scale)
    }

    // 同一变换用于滚轮和按钮，放大后保持鼠标下或画布中心的内容位置。
    private func applyZoom(_ proposed: CGFloat, at point: NSPoint) {
        fitsWindow = false
        let next = min(8, max(0.02, proposed))
        let ratio = next / scale
        origin = NSPoint(x: point.x - (point.x - origin.x) * ratio, y: point.y - (point.y - origin.y) * ratio)
        scale = next
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        fitsWindow = false
        dragPoint = convert(event.locationInWindow, from: nil)
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        origin.x += point.x - dragPoint.x
        origin.y += point.y - dragPoint.y
        dragPoint = point
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) { NSCursor.pop() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func cancelOperation(_ sender: Any?) { closePreview?() }

    // 画布获得焦点后仍将图片操作交给预览，不触发主窗口日志快捷键。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            // 刷新中的重复快捷键也在预览内消费，不触发主窗口构建。
            if event.charactersIgnoringModifiers == "r" {
                refreshScreenshot?()
                return true
            }
            if event.charactersIgnoringModifiers == "c" {
                copyImage?()
                return true
            }
            if event.charactersIgnoringModifiers == "s" {
                saveImage?()
                return true
            }
        }
        if event.keyCode == 53 {
            closePreview?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
