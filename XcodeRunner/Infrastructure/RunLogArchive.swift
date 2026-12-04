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

// 锁保护待写批次和预算，串行队列独占编码与文件句柄；正在写入的批次也计入预算。
final class RunLogArchive: @unchecked Sendable {
    let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("XcodeRunner/RunLogs", isDirectory: true)
    private let queue = DispatchQueue(label: "com.renzhihe.XcodeRunner.log-archive", qos: .utility)
    private let budgetLock = NSLock()
    private var pendingBytes = 0
    private var pendingBatches: [UUID: PendingBatch] = [:]
    private var failedRuns: Set<UUID> = []
    private var overflowReportedRuns: Set<UUID> = []
    private var scheduledFlushID: UUID?
    private var scheduledFlushIsImmediate = false
    private let pendingByteLimit = 16 * 1024 * 1024
    private let batchByteLimit = 256 * 1024
    private var writers: [UUID: Writer] = [:]
    private var viewedID: UUID?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    // 在采集线程只保留原始值，构建日志的序号与 JSON 编码仍由写入队列负责。
    private enum PendingLog {
        case runtime(RuntimeLogEntry)
        case build(String, Date)
    }

    private struct PendingBatch {
        var logs: [PendingLog] = []
        var bytes = 0
        var overflowed = false
    }

    private final class Writer {
        var run: ArchivedRun
        let build: FileHandle
        let runtime: FileHandle
        let onError: @Sendable (String) -> Void
        var buildSequence: UInt64 = 0
        // 部分日志丢失只保留警告；实际文件错误才禁止后续写入。
        var hasWriteFailure = false

        init(run: ArchivedRun, build: FileHandle, runtime: FileHandle, onError: @escaping @Sendable (String) -> Void) {
            self.run = run
            self.build = build
            self.runtime = runtime
            self.onError = onError
        }
    }

    func begin(_ run: ArchivedRun, onError: @escaping @Sendable (String) -> Void) {
        queue.async {
            // 文件创建期间采集到的日志留在待写队列，初始化完成后统一处理。
            defer { self.flushPending() }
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
                    self.budgetLock.lock()
                    self.failedRuns.insert(run.id)
                    self.budgetLock.unlock()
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
        enqueue(.runtime(entry), runID: runID, bytes: entry.message.utf8.count + entry.subsystem.utf8.count + entry.category.utf8.count + entry.process.utf8.count + entry.thread.utf8.count + (entry.packageName?.utf8.count ?? 0) + 1024)
    }

    func appendBuild(_ lines: [String], runID: UUID) {
        let timestamp = Date()
        for line in lines {
            enqueue(.build(line, timestamp), runID: runID, bytes: line.utf8.count + 1024)
        }
    }

    // 超限只拒绝当前记录，后续记录重新检查预算；每轮只报告一次缺失，避免警告挤满队列。
    private func enqueue(_ log: PendingLog, runID: UUID, bytes: Int) {
        budgetLock.lock()
        defer { budgetLock.unlock() }
        if failedRuns.contains(runID) {
            return
        }
        if pendingBytes + bytes <= pendingByteLimit {
            pendingBatches[runID, default: PendingBatch()].logs.append(log)
            pendingBatches[runID, default: PendingBatch()].bytes += bytes
            pendingBytes += bytes
        } else if overflowReportedRuns.insert(runID).inserted {
            pendingBatches[runID, default: PendingBatch()].overflowed = true
        } else if pendingBatches.isEmpty {
            return
        }
        // 小流量最多合并 50 ms，达到 256 KiB 提前刷新；令牌使旧定时回调失效。
        let immediate = pendingBytes >= batchByteLimit
        if scheduledFlushID == nil || (immediate && !scheduledFlushIsImmediate) {
            let id = UUID()
            scheduledFlushID = id
            scheduledFlushIsImmediate = immediate
            if immediate {
                queue.async { self.flushPending(expectedID: id) }
            } else {
                queue.asyncAfter(deadline: .now() + .milliseconds(50)) { self.flushPending(expectedID: id) }
            }
        }
    }

    // 取出已初始化作业的整批数据，释放锁后再编码和写盘，写完后才归还预算。
    private func flushPending(expectedID: UUID? = nil) {
        budgetLock.lock()
        if let expectedID, scheduledFlushID != expectedID {
            budgetLock.unlock()
            return
        }
        var batches: [UUID: PendingBatch] = [:]
        for id in Array(pendingBatches.keys) {
            // 其他作业的 begin 可能仍在队列中，不能提前取走它们的日志。
            if writers[id] != nil || failedRuns.contains(id) {
                batches[id] = pendingBatches.removeValue(forKey: id)
            }
        }
        scheduledFlushID = nil
        scheduledFlushIsImmediate = false
        budgetLock.unlock()
        for id in Array(batches.keys) {
            guard let batch = batches.removeValue(forKey: id) else {
                continue
            }
            defer {
                budgetLock.lock()
                pendingBytes -= batch.bytes
                budgetLock.unlock()
            }
            guard let writer = writers[id], !writer.hasWriteFailure else {
                continue
            }
            do {
                if batch.overflowed {
                    let message = "日志写入积压超过 16 MiB，部分日志未保存；队列腾出空间后自动继续保存，实时显示不受影响。"
                    writer.run.archiveError = message
                    try save(writer.run)
                    writer.onError(message)
                }
                try write(batch.logs, to: writer)
            } catch {
                fail(writer, message: "日志写入失败：\(error.localizedDescription)。本轮历史日志可能不完整。")
            }
        }
    }

    // 构建与运行日志各自保持顺序，合并成连续 JSONL 数据后写入，减少系统调用。
    private func write(_ logs: [PendingLog], to writer: Writer) throws {
        var runtimeData = Data()
        var buildData = Data()
        for log in logs {
            switch log {
            case let .runtime(entry):
                try append(entry, to: &runtimeData, handle: writer.runtime)
            case let .build(line, timestamp):
                writer.buildSequence += 1
                let entry = RuntimeLogEntry(id: writer.buildSequence, timestamp: timestamp, level: .unknown, source: .system, subsystem: "", category: "", process: writer.run.projectName, thread: "", message: line)
                try append(entry, to: &buildData, handle: writer.build)
            }
        }
        if !runtimeData.isEmpty {
            try writer.runtime.write(contentsOf: runtimeData)
        }
        if !buildData.isEmpty {
            try writer.build.write(contentsOf: buildData)
        }
    }

    // 单次写入在完整记录边界切分，避免高流量时编码缓冲随整批数据无限增长。
    private func append(_ entry: RuntimeLogEntry, to data: inout Data, handle: FileHandle) throws {
        data.append(try encoder.encode(entry))
        data.append(10)
        if data.count >= batchByteLimit {
            try handle.write(contentsOf: data)
            data.removeAll(keepingCapacity: true)
        }
    }

    func saveCrashReport(_ data: Data, runID: UUID) async throws -> URL {
        try await perform {
            let folder = self.folder(runID)
            try self.requireRegularFile(folder.appendingPathComponent(ArchivedLogKind.runtime.filename))
            let url = folder.appendingPathComponent("Crash.ips")
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url
        }
    }

    func markCrashed(_ id: UUID, status: String, endedAt: Date) {
        queue.async {
            guard let writer = self.writers[id] else {
                return
            }
            writer.run.status = status
            writer.run.endedAt = endedAt
            do {
                try self.save(writer.run)
            } catch {
                writer.onError("暂时无法保存崩溃状态 · \(error.localizedDescription)")
            }
        }
    }

    func finish(_ id: UUID, status: String, endedAt: Date? = nil) {
        queue.async {
            // 尾批次可能还在等待合并定时器，必须先落盘再关闭本轮文件。
            self.flushPending()
            defer {
                self.budgetLock.lock()
                self.failedRuns.remove(id)
                self.overflowReportedRuns.remove(id)
                self.budgetLock.unlock()
            }
            guard let writer = self.writers[id] else { return }
            writer.run.endedAt = endedAt ?? Date()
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
        writer.hasWriteFailure = true
        budgetLock.lock()
        failedRuns.insert(writer.run.id)
        budgetLock.unlock()
        writer.run.archiveError = message
        try? save(writer.run)
        writer.onError(message)
    }

    // 退出时即使没有运行中的设备任务，也要等待已排队的写入与收尾。
    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.flushPending()
                continuation.resume()
            }
        }
    }

    func history() async throws -> [ArchivedRun] {
        try await perform {
            self.flushPending()
            try self.prepareDirectory()
            try self.cleanUp()
            return try self.records()
        }
    }

    func protect(_ id: UUID?) {
        queue.async { self.viewedID = id }
    }

    func logFileURL(runID: UUID, kind: ArchivedLogKind) -> URL {
        folder(runID).appendingPathComponent(kind.filename)
    }

    // 固定本次读取的文件长度；全文扫描在独立任务执行，不占用实时日志写入队列。
    func page(runID: UUID, kind: ArchivedLogKind, offset: UInt64, query: String) async throws -> ArchivedLogPage {
        let snapshot = try await perform {
            self.flushPending()
            let url = self.logFileURL(runID: runID, kind: kind)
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
