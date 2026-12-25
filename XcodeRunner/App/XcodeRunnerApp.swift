import SwiftUI

// MARK: - Application entry point

struct XcodeRunnerApp: App {
    @NSApplicationDelegateAdaptor(AppTerminationDelegate.self) private var applicationDelegate
    @StateObject private var workspace = WorkspaceModel()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow
    // 日志字号为全局阅读偏好，由 AppStorage 自动保存并在重启后恢复。
    @AppStorage("log-font-size-v1") private var logFontSize = 12.0

    // 全局主题与标题栏开关共用持久化偏好，首次使用默认展示白天主题。
    @AppStorage("runner-dark-theme-v1") private var darkTheme = false

    var body: some Scene {
        WindowGroup {
            WorkspaceView()
                .environmentObject(workspace)
                .preferredColorScheme(darkTheme ? .dark : .light)
                .frame(minWidth: 1_040, minHeight: 680)
                .onAppear { applicationDelegate.workspace = workspace }
                // 首次前台展示和重新激活均即时枚举，SwiftUI 在后台自动取消轮询 task。
                .task(id: scenePhase) { if scenePhase == .active { await workspace.monitorDestinations() } }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1_487, height: 1_058)
        .commands {
            RunnerWindowCommands()
            RunnerLogCommands()
            // 同时支持加号与无需 Shift 的等号键，每次调整一磅并限制可读字号范围。
            CommandMenu("日志") { Button("放大日志字体") { logFontSize = min(32, logFontSize + 1) }.keyboardShortcut("+", modifiers: .command).disabled(logFontSize >= 32); Button("放大日志字体（等号键）") { logFontSize = min(32, logFontSize + 1) }.keyboardShortcut("=", modifiers: .command).disabled(logFontSize >= 32); Button("缩小日志字体") { logFontSize = max(8, logFontSize - 1) }.keyboardShortcut("-", modifiers: .command).disabled(logFontSize <= 8) }
            CommandGroup(after: .newItem) {
                // 无工程时也能从菜单打开历史记录。
                Button("历史日志…") { openWindow(id: LogHistoryView.windowID) }
                Button("打开工程…") { workspace.chooseAndOpenProject() }
                    .keyboardShortcut("o", modifiers: [.command])
            }
        }

        Window("历史日志", id: LogHistoryView.windowID) {
            LogHistoryView(archive: workspace.logArchive)
                .preferredColorScheme(darkTheme ? .dark : .light)
        }
        .defaultSize(width: 1_180, height: 760)
        .windowResizability(.contentMinSize)
    }
}

// 操作菜单随当前窗口与 Tab 变化，正文动作只在 Runtime 页面可用。
private struct RunnerLogCommands: Commands {
    @FocusedValue(\.runnerWindowControls) private var controls
    var body: some Commands { CommandMenu("日志操作") { if let controls, let workspace = controls.workspace { RunnerWorkspaceActions(workspace: workspace, controls: controls) } else { Button("查找日志…") {}.keyboardShortcut("f", modifiers: .command).disabled(true); Button("过滤日志…") {}.keyboardShortcut("g", modifiers: .command).disabled(true) } } }
}
private struct RunnerWorkspaceActions: View {
    @ObservedObject var workspace: WorkspaceModel
    @ObservedObject var controls: RunnerWindowControls
    var body: some View {
        Group {
            if let tab = workspace.selectedTab {
                RunnerTabLogActions(tab: tab, workspace: workspace, controls: controls)
            } else {
                Button("查找日志…") {}.keyboardShortcut("f", modifiers: .command).disabled(true)
                Button("过滤日志…") {}.keyboardShortcut("g", modifiers: .command).disabled(true)
            }
            Divider()
            Button("下一个工程 Tab") { controls.perform(.nextTab) }
                .keyboardShortcut("`", modifiers: .command)
                .disabled(workspace.tabs.count < 2 || !controls.acceptsCommands)
        }
    }
}

private struct RunnerTabLogActions: View {
    @ObservedObject var tab: ProjectTabModel
    let workspace: WorkspaceModel
    @ObservedObject var controls: RunnerWindowControls

    var body: some View {
        RunnerVisibleLogActions(logTab: workspace.runtimeLogTab(for: tab), controls: controls, showsBuild: tab.showBuildPane)
    }
}

private struct RunnerVisibleLogActions: View {
    @ObservedObject var logTab: ProjectTabModel
    @ObservedObject var controls: RunnerWindowControls
    let showsBuild: Bool

    var body: some View {
        Group {
            Button("查找日志…") { controls.perform(.find) }.keyboardShortcut("f", modifiers: .command)
            Button("过滤日志…") { controls.perform(.filter) }.keyboardShortcut("g", modifiers: .command)
            Button("过滤日志（兼容快捷键）") { controls.perform(.filter) }.keyboardShortcut("k", modifiers: .command)
            Divider()
            Button("清除日志") { controls.perform(.clear) }.keyboardShortcut("d", modifiers: .command).disabled(showsBuild)
            Button(logTab.followLogs ? "关闭自动跟随" : "开启自动跟随") { controls.perform(.pause) }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(showsBuild)
            Button("保存日志…") { controls.perform(.save) }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(showsBuild || logTab.filteredRuntimeLogs.isEmpty)
        }
        .disabled(!controls.acceptsCommands)
    }
}

// Window 菜单对当前窗口提供可勾选的置顶开关，失去工作区窗口时禁用。
private struct RunnerWindowCommands: Commands {
    @FocusedValue(\.runnerWindowControls) private var controls
    var body: some Commands { CommandGroup(after: .windowArrangement) { if let controls { RunnerWindowPinToggle(controls: controls) } else { Toggle("窗口置顶", isOn: .constant(false)).disabled(true) } } }
}

// 观察窗口状态以同步菜单勾选；关闭置顶恢复正常窗口层级。
private struct RunnerWindowPinToggle: View {
    @ObservedObject var controls: RunnerWindowControls
    var body: some View { Toggle("窗口置顶", isOn: $controls.isAlwaysOnTop) }
}

// 构建服务代理与普通 App 共用产物，但代理必须在任何 SwiftUI/工作区初始化前分流。
@main
enum XcodeRunnerMain {
    static func main() { if ProcessInfo.processInfo.environment[BuildProgressTransport.proxyKey] == "1" { exit(BuildProgressProxy.run()) }; XcodeRunnerApp.main() }
}
