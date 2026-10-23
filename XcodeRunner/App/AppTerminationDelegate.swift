import AppKit

// MARK: - Graceful application termination

@MainActor
final class AppTerminationDelegate: NSObject, NSApplicationDelegate {
    weak var workspace: WorkspaceModel?
    private var terminationInProgress = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 空闲时也可能有最后一批日志正在写盘，统一等待后台队列排空。
        guard let workspace else { return .terminateNow }
        guard !terminationInProgress else { return .terminateLater }
        terminationInProgress = true
        Task { [weak self] in
            await workspace.stopAllAndWait()
            self?.terminationInProgress = false
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
