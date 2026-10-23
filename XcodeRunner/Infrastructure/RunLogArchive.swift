import Foundation
import Darwin

// 每个作业一份持久记录；日志分流保存，历史读取不依赖当前工程或设备。
struct ArchivedRun: Codable, Identifiable, Sendable {
    let id: UUID
    let projectName: String
    let projectPath: String
    let scheme: String
    let configuration: String
    let deviceName: String
    let operation: String
    let startedAt: Date
    let ownerPID: Int32
    var endedAt: Date?
    var status: String
    var archiveError: String?

    var isActive: Bool {
        endedAt == nil && (kill(ownerPID, 0) == 0 || errno != ESRCH)
    }

    var displayStatus: String {
        endedAt == nil && !isActive ? "上次运行未正常结束" : status
    }
}

enum ArchivedLogKind: String, CaseIterable, Sendable {
    case runtime = "运行日志"
    case build = "构建日志"

    var filename: String { self == .runtime ? "runtime.jsonl" : "build.jsonl" }
}

struct ArchivedLogPage: Sendable {
    let entries: [RuntimeLogEntry]
    let nextOffset: UInt64
    let hasMore: Bool
}

// 单串行队列保证 begin/append/finish 顺序；内存预算限制慢磁盘时的待写数据。
final class RunLogArchive: @unchecked Sendable {
    let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("XcodeRunner/RunLogs", isDirectory: true)
    private let queue = DispatchQueue(label: "com.renzhihe.XcodeRunner.log-archive", qos: .utility)
    private let budgetLock = NSLock()
    private var pendingBytes = 0
    private var rejectedRuns: Set<UUID> = []
    private var writers: [UUID: Writer] = [:]
    private var viewedID: UUID?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private final class Writer {
        var run: ArchivedRun
        let build: FileHandle
        let runtime: FileHandle
        let onError: @Sendable (String) -> Void
        var buildSequence: UInt64 = 0

        init(run: ArchivedRun, build: FileHandle, runtime: FileHandle, onError: @escaping @Sendable (String) -> Void) {
            self.run = run
            self.build = build
            self.runtime = runtime
            self.onError = onError
        }
    }

    func begin(_ run: ArchivedRun, onError: @escaping @Sendable (String) -> Void) {
        queue.async {
            do {
                try self.prepareDirectory()
                let folder = self.folder(run.id)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                try self.save(run)
                let build = try self.createLog(in: folder, kind: .build)
                do {
                    let runtime = try self.createLog(in: folder, kind: .runtime)
                    self.writers[run.id] = Writer(run: run, build: build, runtime: runtime, onError: onError)
                } catch {
                    try? build.close()
                    throw error
                }
                try self.cleanUp()
            } catch {
                let message = "日志自动保存失败：\(error.localizedDescription)。实时日志仍可查看。"
                if let writer = self.writers[run.id] {
                    self.fail(writer, message: message)
                } else {
                    var failed = run
                    failed.archiveError = message
                    failed.endedAt = Date()
                    failed.status = "自动保存未启动"
                    try? self.save(failed)
                    onError(message)
                }
            }
        }
    }

    func appendRuntime(_ entry: RuntimeLogEntry, runID: UUID) {
        enqueue(runID: runID, bytes: entry.message.utf8.count + entry.subsystem.utf8.count + entry.category.utf8.count + entry.process.utf8.count + entry.thread.utf8.count + 1024) { writer in
            try self.write([entry], to: writer.runtime)
        }
    }

    func appendBuild(_ lines: [String], runID: UUID) {
        let timestamp = Date()
        enqueue(runID: runID, bytes: lines.reduce(0) { $0 + $1.utf8.count + 1024 }) { writer in
            let entries = lines.map { line in
                writer.buildSequence += 1
                return RuntimeLogEntry(id: writer.buildSequence, timestamp: timestamp, level: .unknown, source: .system, subsystem: "", category: "", process: writer.run.projectName, thread: "", message: line)
            }
            try self.write(entries, to: writer.build)
        }
    }

    // 入队前预留内存；超限后明确标记本轮保存不完整，实时显示不受影响。
    private func enqueue(runID: UUID, bytes: Int, write: @escaping @Sendable (Writer) throws -> Void) {
        budgetLock.lock()
        if rejectedRuns.contains(runID) {
            budgetLock.unlock()
            return
        }
        let accepted = pendingBytes + bytes <= 16 * 1024 * 1024
        if accepted {
            pendingBytes += bytes
        } else {
            rejectedRuns.insert(runID)
        }
        budgetLock.unlock()
        // 拒绝的日志不被队列闭包捕获，避免积压保护本身继续保留大块正文。
        guard accepted else {
            queue.async {
                if let writer = self.writers[runID], writer.run.archiveError == nil {
                    self.fail(writer, message: "磁盘写入积压超过 16 MiB，本轮历史日志保存不完整；实时显示不受影响。")
                }
            }
            return
        }
        queue.async {
            defer {
                self.budgetLock.lock()
                self.pendingBytes -= bytes
                self.budgetLock.unlock()
            }
            guard let writer = self.writers[runID], writer.run.archiveError == nil else { return }
            do {
                try write(writer)
            } catch {
                self.fail(writer, message: "日志写入失败：\(error.localizedDescription)。本轮历史日志可能不完整。")
            }
        }
    }

    private func write(_ entries: [RuntimeLogEntry], to handle: FileHandle) throws {
        var data = Data()
        for entry in entries {
            data.append(try encoder.encode(entry))
            data.append(10)
        }
        try handle.write(contentsOf: data)
    }

    func finish(_ id: UUID, status: String) {
        queue.async {
            self.budgetLock.lock()
            self.rejectedRuns.remove(id)
            self.budgetLock.unlock()
            guard let writer = self.writers[id] else { return }
            writer.run.endedAt = Date()
            writer.run.status = status
            do {
                try writer.build.synchronize()
                try writer.runtime.synchronize()
                try self.save(writer.run)
            } catch {
                self.fail(writer, message: "日志收尾失败：\(error.localizedDescription)。历史记录可能不完整。")
            }
            try? writer.build.close()
            try? writer.runtime.close()
            self.writers.removeValue(forKey: id)
            do {
                try self.cleanUp()
            } catch {
                writer.onError("历史日志自动清理失败：\(error.localizedDescription)")
            }
        }
    }

    private func fail(_ writer: Writer, message: String) {
        writer.run.archiveError = message
        try? save(writer.run)
        writer.onError(message)
    }

    // 退出时即使没有运行中的设备任务，也要等待已排队的写入与收尾。
    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    func history() async throws -> [ArchivedRun] {
        try await perform {
            try self.prepareDirectory()
            try self.cleanUp()
            return try self.records()
        }
    }

    func protect(_ id: UUID?) {
        queue.async { self.viewedID = id }
    }

    // 固定本次读取的文件长度；全文扫描在独立任务执行，不占用实时日志写入队列。
    func page(runID: UUID, kind: ArchivedLogKind, offset: UInt64, query: String) async throws -> ArchivedLogPage {
        let snapshot = try await perform {
            let url = self.folder(runID).appendingPathComponent(kind.filename)
            try self.requireRegularFile(url)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return (url, try handle.seekToEnd())
        }
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Self.readPage(url: snapshot.0, size: snapshot.1, offset: offset, query: query)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    // 连续扫描直到凑满一页匹配项；多看一个命中决定下一页，避免出现空结果尾页。
    private static func readPage(url: URL, size: UInt64, offset: UInt64, query: String) throws -> ArchivedLogPage {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let decoder = JSONDecoder()
        var cursor = min(offset, size)
        var entries: [RuntimeLogEntry] = []
        var resultBytes = 0
        let byteLimit = 4 * 1024 * 1024
        while cursor < size {
            try Task.checkCancellation()
            try handle.seek(toOffset: cursor)
            let data = try handle.read(upToCount: Int(min(UInt64(byteLimit), size - cursor))) ?? Data()
            var start = data.startIndex
            while let newline = data[start...].firstIndex(of: 10) {
                try Task.checkCancellation()
                let entry = try decoder.decode(RuntimeLogEntry.self, from: data[start..<newline])
                let length = newline + 1 - start
                if query.isEmpty || entry.message.localizedCaseInsensitiveContains(query) {
                    if entries.count >= 1000 || (!entries.isEmpty && resultBytes + length > byteLimit) {
                        return ArchivedLogPage(entries: entries, nextOffset: cursor + UInt64(start), hasMore: true)
                    }
                    entries.append(entry)
                    resultBytes += length
                }
                start = newline + 1
            }
            guard start > 0 else {
                throw NSError(domain: "XcodeRunner.LogArchive", code: 1, userInfo: [NSLocalizedDescriptionKey: "日志末尾不完整或单条记录过大，无法读取此页。"])
            }
            // 不完整的块尾留给下一块，从完整记录边界继续，避免漏掉跨块匹配。
            cursor += UInt64(start)
        }
        return ArchivedLogPage(entries: entries, nextOffset: cursor, hasMore: false)
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try operation())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func folder(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString, isDirectory: true) }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let values = try directory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw error("日志目录不是普通文件夹。") }
    }

    private func createLog(in folder: URL, kind: ArchivedLogKind) throws -> FileHandle {
        let url = folder.appendingPathComponent(kind.filename)
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw error("无法创建日志文件。") }
        return try FileHandle(forWritingTo: url)
    }

    private func save(_ run: ArchivedRun) throws {
        let url = folder(run.id).appendingPathComponent("session.json")
        try encoder.encode(run).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func requireRegularFile(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        let parent = try url.deletingLastPathComponent().resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, parent.isDirectory == true, parent.isSymbolicLink != true else { throw error("日志路径不是普通文件。") }
    }

    private func records() throws -> [ArchivedRun] {
        let folders = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return folders.compactMap { folder in
            guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
            let url = folder.appendingPathComponent("session.json")
            guard (try? requireRegularFile(url)) != nil, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024, let data = try? Data(contentsOf: url), let run = try? decoder.decode(ArchivedRun.self, from: data), run.id == id else { return nil }
            return run
        }.sorted { $0.startedAt > $1.startedAt }
    }

    // 只清理本工具可识别的 UUID 会话；最近 40 次之外仍保护运行中和正在查看的记录。
    private func cleanUp() throws {
        for run in try records().dropFirst(40) {
            if writers[run.id] != nil || run.isActive || viewedID == run.id {
                continue
            }
            try FileManager.default.removeItem(at: folder(run.id))
        }
    }

    private func error(_ message: String) -> NSError {
        NSError(domain: "XcodeRunner.LogArchive", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
