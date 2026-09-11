@preconcurrency import Foundation
import Darwin

// 固定 Xcode 26.5 的进程局部进度快照；数值来自构建服务，不按日志数或耗时估算。
struct BuildProgressSnapshot: Codable, Equatable, Sendable {
    let executionID: String
    let fraction: Double?
    let status: String
    var percentageText: String? { fraction.map { String(format: "%.1f%%", $0 * 100) } }
}

enum BuildProgressTransport {
    static let proxyKey = "XCODE_RUNNER_BUILD_SERVICE_PROXY"
    static let fileKey = "XCODE_RUNNER_BUILD_PROGRESS_FILE"
    static let executionKey = "XCODE_RUNNER_BUILD_PROGRESS_EXECUTION"
    static let servicePath = "/Applications/Xcode.app/Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService"

    // 文件仅创建在本次任务的私有目录；观察不可用时不改变原构建路径。
    static func prepare(directory: URL, executionID: ExecutionID) -> (url: URL, environment: [String: String])? {
        guard let executable = Bundle.main.executableURL, FileManager.default.isExecutableFile(atPath: executable.path), FileManager.default.isExecutableFile(atPath: servicePath) else { return nil }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700, info.st_uid == getuid() else { return nil }
        let identity = executionID.rawValue.uuidString
        let url = directory.appendingPathComponent("BuildProgress-\(identity).json")
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return nil }
        close(descriptor)
        return (url, ["SWBBUILDSERVICE_PATH": executable.path, proxyKey: "1", fileKey: url.path, executionKey: identity])
    }

    static func read(_ url: URL, executionID: ExecutionID) -> BuildProgressSnapshot? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4097), data.count <= 4096, let value = try? JSONDecoder().decode(BuildProgressSnapshot.self, from: data), value.executionID == executionID.rawValue.uuidString, value.status.utf8.count <= 2048 else { return nil }
        if let fraction = value.fraction, !fraction.isFinite || !(0...1).contains(fraction) { return nil }
        return value
    }
}

// 只解码已实测的 BUILD_PROGRESS_UPDATED；所有其他消息仍原样转发，不依赖完整私有协议。
private struct BuildProgressPayloadReader {
    let bytes: [UInt8]
    var offset = 0
    mutating func byte() -> UInt8? { guard offset < bytes.count else { return nil }; defer { offset += 1 }; return bytes[offset] }
    mutating func number(_ count: Int) -> UInt64? { guard offset + count <= bytes.count else { return nil }; var value: UInt64 = 0; for _ in 0..<count { value = (value << 8) | UInt64(bytes[offset]); offset += 1 }; return value }
    mutating func string() -> String? {
        guard let tag = byte() else { return nil }
        let size: Int
        switch tag { case 0xa0...0xbf: size = Int(tag & 0x1f); case 0xd9: guard let value = number(1) else { return nil }; size = Int(value); case 0xda: guard let value = number(2) else { return nil }; size = Int(value); default: return nil }
        guard size <= 2048, offset + size <= bytes.count else { return nil }
        defer { offset += size }
        return String(bytes: bytes[offset..<(offset + size)], encoding: .utf8)
    }
    mutating func progress(executionID: String) -> BuildProgressSnapshot? {
        guard string() == "BUILD_PROGRESS_UPDATED", byte() == 0x94 else { return nil }
        if offset < bytes.count, bytes[offset] == 0xc0 { offset += 1 } else { guard string() != nil else { return nil } }
        guard let status = string(), byte() == 0xcb, let bits = number(8), let showInLog = byte(), showInLog == 0xc2 || showInLog == 0xc3, offset == bytes.count else { return nil }
        let percent = Double(bitPattern: bits)
        guard percent.isFinite, percent == -1 || (0...100).contains(percent) else { return nil }
        return BuildProgressSnapshot(executionID: executionID, fraction: percent < 0 ? nil : percent / 100, status: status)
    }
}

// 分帧观察仅缓冲 12 字节头和至多 4 KiB 小消息；大型日志/产物消息跳过而不保存在内存。
private struct BuildProgressFrameObserver {
    var header: [UInt8] = []
    var remaining = 0
    var payload: [UInt8] = []
    var collecting = false
    mutating func append(_ data: Data, executionID: String, emit: (BuildProgressSnapshot) -> Void) {
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            if remaining == 0 {
                let count = min(12 - header.count, bytes.count - offset)
                header.append(contentsOf: bytes[offset..<(offset + count)]); offset += count
                guard header.count == 12 else { return }
                remaining = (0..<4).reduce(0) { $0 | (Int(header[8 + $1]) << (8 * $1)) }
                header.removeAll(keepingCapacity: true); payload.removeAll(keepingCapacity: true); collecting = remaining > 0 && remaining <= 4096
                if remaining == 0 { continue }
            }
            let count = min(remaining, bytes.count - offset)
            if collecting { payload.append(contentsOf: bytes[offset..<(offset + count)]) }
            offset += count; remaining -= count
            if remaining == 0, collecting { var reader = BuildProgressPayloadReader(bytes: payload); if let value = reader.progress(executionID: executionID) { emit(value) } }
        }
    }
}

// 信号回调只设置锁保护标记，真正的停止升级均在代理读取循环中校验同一个 Process 对象。
private final class BuildProgressCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var requested: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func request() { lock.lock(); value = true; lock.unlock() }
}

enum BuildProgressProxy {
    // 独立 CLI 入口先于 SwiftUI 初始化，绝不恢复工作区或创建窗口。stdin 直接交给原版服务。
    static func run() -> Int32 {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment[BuildProgressTransport.fileKey], let identity = environment[BuildProgressTransport.executionKey], UUID(uuidString: identity) != nil else { return 64 }
        let url = URL(fileURLWithPath: path)
        var info = stat()
        guard url.lastPathComponent == "BuildProgress-\(identity).json", lstat(url.deletingLastPathComponent().path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700, info.st_uid == getuid() else { return 64 }
        let service = Process()
        service.executableURL = URL(fileURLWithPath: BuildProgressTransport.servicePath)
        service.arguments = Array(CommandLine.arguments.dropFirst())
        var childEnvironment = environment
        for key in ["SWBBUILDSERVICE_PATH", "XCBBUILDSERVICE_PATH", BuildProgressTransport.proxyKey, BuildProgressTransport.fileKey, BuildProgressTransport.executionKey] { childEnvironment.removeValue(forKey: key) }
        service.environment = childEnvironment
        service.standardInput = FileHandle.standardInput
        let output = Pipe()
        service.standardOutput = output; service.standardError = output
        do { try service.run() } catch { return 70 }
        output.fileHandleForWriting.closeFile()
        let parent = getppid()
        let cancellation = BuildProgressCancellation()
        signal(SIGPIPE, SIG_IGN)
        let signals = [SIGINT, SIGTERM].map { code -> DispatchSourceSignal in signal(code, SIG_IGN); let source = DispatchSource.makeSignalSource(signal: code, queue: .global(qos: .utility)); source.setEventHandler { cancellation.request() }; source.resume(); return source }
        defer { signals.forEach { $0.cancel() }; output.fileHandleForReading.closeFile() }
        _ = fcntl(STDOUT_FILENO, F_SETFL, fcntl(STDOUT_FILENO, F_GETFL) | O_NONBLOCK)
        var observer = BuildProgressFrameObserver()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        var stopStarted: Date?
        var sentTerm = false
        var sentKill = false
        var exitedAt: Date?
        var eof = false
        while true {
            if getppid() != parent { cancellation.request() }
            if cancellation.requested, stopStarted == nil { stopStarted = Date(); if service.isRunning { service.interrupt() } }
            if let started = stopStarted, service.isRunning {
                if Date().timeIntervalSince(started) >= 2, !sentTerm { sentTerm = true; service.terminate() }
                if Date().timeIntervalSince(started) >= 4, !sentKill { sentKill = true; if service.isRunning { kill(service.processIdentifier, SIGKILL) } }
            }
            if !service.isRunning, exitedAt == nil { exitedAt = Date() }
            if let exitedAt, eof || Date().timeIntervalSince(exitedAt) > 0.5 { break }
            if eof { usleep(10_000); continue }
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            if ready < 0 { eof = true; cancellation.request(); continue }
            let count = read(descriptor.fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { eof = true; if service.isRunning { cancellation.request() }; continue }
            let data = Data(buffer.prefix(count))
            if !forward(data, parent: parent, cancellation: cancellation) { cancellation.request(); continue }
            observer.append(data, executionID: identity) { snapshot in
                // 原子替换单个小快照，不保存构建日志；磁盘失败只损失进度观察，不改变协议或编译结果。
                if let encoded = try? JSONEncoder().encode(snapshot) { try? encoded.write(to: url, options: .atomic) }
            }
        }
        service.waitUntilExit()
        return service.terminationReason == .uncaughtSignal ? 128 + service.terminationStatus : service.terminationStatus
    }

    // 父命令退出/取消时不能卡在写管道；每次仅向继承的专用构建连接原样写入。
    private static func forward(_ data: Data, parent: Int32, cancellation: BuildProgressCancellation) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                if getppid() != parent || cancellation.requested { return false }
                let count = write(STDOUT_FILENO, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count > 0 { offset += count; continue }
                if count < 0 && errno == EINTR { continue }
                if count < 0 && errno == EAGAIN { var descriptor = pollfd(fd: STDOUT_FILENO, events: Int16(POLLOUT), revents: 0); _ = poll(&descriptor, 1, 100); continue }
                return false
            }
            return true
        }
    }
}
