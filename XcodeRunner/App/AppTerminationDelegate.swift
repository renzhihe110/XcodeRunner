import AppKit

// MARK: - Graceful application termination

@MainActor
final class AppTerminationDelegate: NSObject, NSApplicationDelegate {
    weak var workspace: WorkspaceModel?
    private var terminationInProgress = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let workspace, workspace.hasActiveJobs else { return .terminateNow }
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
