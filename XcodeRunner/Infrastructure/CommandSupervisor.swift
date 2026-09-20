@preconcurrency import Foundation
import Darwin

// MARK: - Command values

enum CommandStream: String, Sendable {
    case stdout
    case stderr
}

struct CommandChunk: Sendable {
    let executionID: ExecutionID
    let stream: CommandStream
    let data: Data
    let receivedAt: Date
}

struct CommandSpec: Sendable {
    let id: ExecutionID
    let label: String
    let executableURL: URL
    let arguments: [String]
    let environment: [String: String]
    let currentDirectoryURL: URL?
}

struct CommandResult: Sendable {
    let executionID: ExecutionID
    let exitCode: Int32
    let terminatedBySignal: Bool
    let stdout: Data
    let stderr: Data
    let startedAt: Date
    let finishedAt: Date
    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

enum CommandSupervisorError: LocalizedError {
    case duplicateExecution
    case spawnFailed(label: String, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .duplicateExecution:
            return "同一个 ExecutionID 已经在运行。"
        case let .spawnFailed(label, underlying):
            return "\(label) 启动失败：\(underlying.localizedDescription)"
        }
    }
}

// MARK: - Managed process wrapper

private final class ManagedProcess: @unchecked Sendable {
    let process: Process
    let stdoutPipe: Pipe
    let stderrPipe: Pipe

    init(process: Process, stdoutPipe: Pipe, stderrPipe: Pipe) {
        self.process = process
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
    }
}

// MARK: - Race-free process termination observation

private final class ProcessTerminationWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var result: (exitCode: Int32, terminatedBySignal: Bool)?
    private var continuation: CheckedContinuation<(exitCode: Int32, terminatedBySignal: Bool), Never>?

    var hasFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return result != nil
    }

    func finish(exitCode: Int32, terminatedBySignal: Bool) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        let value = (exitCode: exitCode, terminatedBySignal: terminatedBySignal)
        result = value
        let pendingContinuation = continuation
        continuation = nil
        lock.unlock()
        pendingContinuation?.resume(returning: value)
    }

    func wait() async -> (exitCode: Int32, terminatedBySignal: Bool) {
        await withCheckedContinuation { pendingContinuation in
            lock.lock()
            if let result {
                lock.unlock()
                pendingContinuation.resume(returning: result)
                return
            }
            continuation = pendingContinuation
            lock.unlock()
        }
    }
}

// MARK: - Exact-handle process supervision

actor CommandSupervisor {
    private let retainedByteLimit = 64 * 1024 * 1024
    private var active: [ExecutionID: ManagedProcess] = [:]

    func run(_ spec: CommandSpec, onChunk: @escaping @Sendable (CommandChunk) -> Void = { _ in }) async throws -> CommandResult {
        guard active[spec.id] == nil else { throw CommandSupervisorError.duplicateExecution }
        try Task.checkCancellation()

        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let terminationWaiter = ProcessTerminationWaiter()
        process.executableURL = spec.executableURL
        process.arguments = spec.arguments
        process.environment = spec.environment
        process.currentDirectoryURL = spec.currentDirectoryURL
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        // 必须在启动前注册，避免极短命令在 waitUntilExit 开始前已经退出而丢失完成事件。
        process.terminationHandler = { terminatedProcess in terminationWaiter.finish(exitCode: terminatedProcess.terminationStatus, terminatedBySignal: terminatedProcess.terminationReason == .uncaughtSignal) }
        let managed = ManagedProcess(process: process, stdoutPipe: stdoutPipe, stderrPipe: stderrPipe)
        let startedAt = Date()

        do {
            try process.run()
        } catch {
            throw CommandSupervisorError.spawnFailed(label: spec.label, underlying: error)
        }

        stdoutPipe.fileHandleForWriting.closeFile()
        stderrPipe.fileHandleForWriting.closeFile()
        active[spec.id] = managed

        return await withTaskCancellationHandler {
            let stdoutTask = Task.detached(priority: .utility) { Self.drain(fileDescriptor: stdoutPipe.fileHandleForReading.fileDescriptor, terminationWaiter: terminationWaiter, executionID: spec.id, stream: .stdout, retainedByteLimit: self.retainedByteLimit, onChunk: onChunk) }
            let stderrTask = Task.detached(priority: .utility) { Self.drain(fileDescriptor: stderrPipe.fileHandleForReading.fileDescriptor, terminationWaiter: terminationWaiter, executionID: spec.id, stream: .stderr, retainedByteLimit: self.retainedByteLimit, onChunk: onChunk) }
            let (exitCode, terminatedBySignal) = await terminationWaiter.wait()
            let stdout = await stdoutTask.value
            let stderr = await stderrTask.value
            active.removeValue(forKey: spec.id)
            return CommandResult(executionID: spec.id, exitCode: exitCode, terminatedBySignal: terminatedBySignal, stdout: stdout, stderr: stderr, startedAt: startedAt, finishedAt: Date())
        } onCancel: {
            Task { await self.cancel(spec.id) }
        }
    }

    // Instruments 收到 SIGINT 后需要时间落盘，允许调用方等待正常退出而不升级信号。
    func interrupt(_ id: ExecutionID) -> Bool {
        guard let managed = active[id], managed.process.isRunning else { return false }
        managed.process.interrupt()
        return true
    }

    func cancel(_ id: ExecutionID) async {
        guard let managed = active[id], managed.process.isRunning else { return }
        managed.process.interrupt()
        if await waitForExit(managed, executionID: id, attempts: 10) { return }
        guard active[id] === managed, managed.process.isRunning else { return }
        managed.process.terminate()
        if await waitForExit(managed, executionID: id, attempts: 10) { return }
        guard active[id] === managed, managed.process.isRunning else { return }
        Darwin.kill(managed.process.processIdentifier, SIGKILL)
    }

    func cancelAll(_ ids: Set<ExecutionID>) async {
        await withTaskGroup(of: Void.self) { group in
            for id in ids {
                group.addTask { await self.cancel(id) }
            }
        }
    }

    func isRunning(_ id: ExecutionID) -> Bool {
        active[id]?.process.isRunning == true
    }

    private func waitForExit(_ managed: ManagedProcess, executionID: ExecutionID, attempts: Int) async -> Bool {
        for _ in 0..<attempts {
            if active[executionID] !== managed || !managed.process.isRunning { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return active[executionID] !== managed || !managed.process.isRunning
    }

    private nonisolated static func drain(fileDescriptor: Int32, terminationWaiter: ProcessTerminationWaiter, executionID: ExecutionID, stream: CommandStream, retainedByteLimit: Int, onChunk: @escaping @Sendable (CommandChunk) -> Void) -> Data {
        var retained = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        var rootExitDrainDeadline: Date?

        while true {
            // 子进程偶尔继承 devicectl 的写端；根命令退出后短暂排空，避免永远等待无法到达的 EOF。
            if terminationWaiter.hasFinished, rootExitDrainDeadline == nil { rootExitDrainDeadline = Date().addingTimeInterval(0.5) }
            if let rootExitDrainDeadline, Date() >= rootExitDrainDeadline { break }
            var descriptor = pollfd(fd: fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            let pollResult = Darwin.poll(&descriptor, 1, 100)
            if pollResult == 0 { continue }
            if pollResult == -1 {
                if errno == EINTR { continue }
                break
            }
            let count = Darwin.read(fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                let chunk = Data(buffer.prefix(count))
                let remaining = max(0, retainedByteLimit - retained.count)
                if remaining > 0 { retained.append(chunk.prefix(remaining)) }
                onChunk(CommandChunk(executionID: executionID, stream: stream, data: chunk, receivedAt: Date()))
                continue
            }
            if count == -1 && errno == EINTR { continue }
            break
        }

        return retained
    }
}

// MARK: - Restricted child environment

enum CommandEnvironment {
    static let developerDirectory = "/Applications/Xcode.app/Contents/Developer"

    static func make(extra: [String: String] = [:]) -> [String: String] {
        let source = ProcessInfo.processInfo.environment
        var environment: [String: String] = [
            "DEVELOPER_DIR": developerDirectory,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
            "LANG": source["LANG"] ?? "en_US.UTF-8",
            "LC_ALL": source["LC_ALL"] ?? "en_US.UTF-8"
        ]
        if let home = source["HOME"] { environment["HOME"] = home }
        if let temporary = source["TMPDIR"] { environment["TMPDIR"] = temporary }
        for (key, value) in extra { environment[key] = value }
        return environment
    }
}
