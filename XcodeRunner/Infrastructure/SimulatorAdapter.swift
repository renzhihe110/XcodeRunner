import Foundation

// MARK: - Simulator command failures

enum SimulatorAdapterError: LocalizedError {
    case commandFailed(operation: String, exitCode: Int32, details: String)
    case processIdentityUnavailable
    case processIdentityAmbiguous
    case appNotInstalled

    var errorDescription: String? {
        switch self {
        case let .commandFailed(operation, exitCode, details):
            return details.isEmpty ? "\(operation) 失败（exit \(exitCode)）。" : "\(operation) 失败：\(details)"
        case .processIdentityUnavailable:
            return "App 已发起启动，但暂时无法取得唯一进程身份。"
        case .processIdentityAmbiguous:
            return "发现多个同 Bundle 进程，已拒绝继续。"
        case .appNotInstalled:
            return "Simulator 中没有找到最近成功安装的 App。"
        }
    }
}

// MARK: - Simulator inventory DTOs

private struct SimulatorListDTO: Decodable {
    let devices: [String: [SimulatorDeviceDTO]]
    let runtimes: [SimulatorRuntimeDTO]
}

// Runtime 元数据提供准确的系统版本与可用状态，避免固定到单一 iOS 版本。
private struct SimulatorRuntimeDTO: Decodable {
    let identifier: String
    let version: String
    let isAvailable: Bool
}

private struct SimulatorDeviceDTO: Decodable {
    let udid: String
    let name: String
    let state: String
    let isAvailable: Bool?
}

// MARK: - Simulator adapter

actor SimulatorAdapter {
    private let supervisor: CommandSupervisor

    init(supervisor: CommandSupervisor) {
        self.supervisor = supervisor
    }

    func destinations() async throws -> [SimulatorDestination] {
        // 一次读取设备与 Runtime，再仅保留当前可用的 iOS 模拟器。
        let result = try await supervisor.run(spec(label: "Simulator inventory", arguments: ["simctl", "list", "--json"]))
        guard result.exitCode == 0 else { throw commandError(operation: "读取 Simulator", result: result) }
        guard let payload = try? JSONDecoder().decode(SimulatorListDTO.self, from: result.stdout) else { throw SimulatorAdapterError.commandFailed(operation: "读取 Simulator", exitCode: result.exitCode, details: "JSON schema 无法解析。") }

        return payload.devices.flatMap { runtimeIdentifier, devices in
            guard runtimeIdentifier.hasPrefix("com.apple.CoreSimulator.SimRuntime.iOS-"), let runtime = payload.runtimes.first(where: { $0.identifier == runtimeIdentifier && $0.isAvailable }) else {
                return [SimulatorDestination]()
            }
            return devices.compactMap { device in
                guard device.isAvailable == true else {
                    return nil
                }
                return SimulatorDestination(id: device.udid, name: device.name, runtimeIdentifier: runtimeIdentifier, runtimeVersion: runtime.version, state: device.state)
            }
        }.sorted { lhs, rhs in
            if lhs.state == rhs.state { return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
            return lhs.state == "Booted"
        }
    }

    func boot(_ destination: SimulatorDestination, executionID: ExecutionID, onChunk: @escaping @Sendable (CommandChunk) -> Void) async throws {
        let result = try await supervisor.run(spec(id: executionID, label: "Simulator boot", arguments: ["simctl", "bootstatus", destination.id, "-b"]), onChunk: onChunk)
        guard result.exitCode == 0 else { throw commandError(operation: "启动 Simulator", result: result) }
    }

    func install(application: BuiltApplication, destination: SimulatorDestination, executionID: ExecutionID, onChunk: @escaping @Sendable (CommandChunk) -> Void) async throws {
        let result = try await supervisor.run(spec(id: executionID, label: "Simulator install", arguments: ["simctl", "install", destination.id, application.url.path]), onChunk: onChunk)
        guard result.exitCode == 0 else { throw commandError(operation: "安装 App", result: result) }
    }

    func isInstalled(bundleIdentifier: String, destination: SimulatorDestination) async throws -> Bool {
        let result = try await supervisor.run(spec(label: "Simulator app query", arguments: ["simctl", "get_app_container", destination.id, bundleIdentifier, "app"]))
        if result.exitCode == 0 { return true }
        if result.exitCode == 2 || result.exitCode == 4 { return false }
        throw commandError(operation: "查询已安装 App", result: result)
    }

    func terminate(bundleIdentifier: String, destination: SimulatorDestination) async throws {
        let result = try await supervisor.run(spec(label: "Simulator terminate", arguments: ["simctl", "terminate", destination.id, bundleIdentifier]))
        if result.exitCode == 0 { return }
        let details = result.stderrText.lowercased()
        if result.exitCode == 3 && details.contains("nothing to terminate") { return }
        throw commandError(operation: "停止 App", result: result)
    }

    func processIdentifier(bundleIdentifier: String, destination: SimulatorDestination) async throws -> Int32 {
        let result = try await supervisor.run(spec(label: "Simulator process query", arguments: ["simctl", "spawn", destination.id, "launchctl", "print", "user/501"]))
        guard result.exitCode == 0 else { throw commandError(operation: "查询 App 进程", result: result) }
        let matchingLines = result.stdoutText.split(whereSeparator: \.isNewline).filter { $0.contains("UIKitApplication:\(bundleIdentifier)[") }
        let identifiers = matchingLines.compactMap(Self.leadingProcessIdentifier)
        guard identifiers.count <= 1 else { throw SimulatorAdapterError.processIdentityAmbiguous }
        guard let identifier = identifiers.first, identifier > 0 else { throw SimulatorAdapterError.processIdentityUnavailable }
        return identifier
    }

    func launchConsoleSpec(bundleIdentifier: String, destination: SimulatorDestination, executionID: ExecutionID, waitForDebugger: Bool = false) -> CommandSpec {
        var arguments = ["simctl", "launch", "--console", "--terminate-running-process"]
        if waitForDebugger {
            arguments.append("--wait-for-debugger")
        }
        arguments += [destination.id, bundleIdentifier]
        return spec(id: executionID, label: "Simulator console", arguments: arguments)
    }

    func unifiedLogSpec(processIdentifier: Int32, destination: SimulatorDestination, executionID: ExecutionID) -> CommandSpec {
        spec(id: executionID, label: "Simulator unified log", arguments: ["simctl", "spawn", destination.id, "log", "stream", "--style", "ndjson", "--level", "debug", "--predicate", "processIdentifier == \(processIdentifier)"])
    }

    private func spec(id: ExecutionID = ExecutionID(), label: String, arguments: [String]) -> CommandSpec {
        CommandSpec(id: id, label: label, executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments, environment: CommandEnvironment.make(), currentDirectoryURL: nil)
    }

    private func commandError(operation: String, result: CommandResult) -> SimulatorAdapterError {
        SimulatorAdapterError.commandFailed(operation: operation, exitCode: result.exitCode, details: String(result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_500)))
    }

    private static func leadingProcessIdentifier(_ line: Substring) -> Int32? {
        let firstField = line.drop(while: { $0.isWhitespace }).prefix(while: { $0.isNumber })
        return Int32(firstField)
    }
}

// MARK: - Incremental line framing

actor UTF8LineFramer {
    private var buffer = Data()
    private let maximumBufferedBytes = 1 * 1024 * 1024

    func append(_ data: Data) -> [String] {
        buffer.append(data)
        if buffer.count > maximumBufferedBytes { buffer = Data(buffer.suffix(maximumBufferedBytes)) }
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[..<newline]
            buffer.removeSubrange(...newline)
            lines.append(String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .newlines))
        }
        return lines
    }

    func finish() -> String? {
        guard !buffer.isEmpty else { return nil }
        defer { buffer.removeAll(keepingCapacity: false) }
        return String(decoding: buffer, as: UTF8.self)
    }
}

// MARK: - Unified log decoding

enum UnifiedLogDecoder {
    static func decode(line: String, sequence: UInt64, receivedAt: Date) -> RuntimeLogEntry? {
        guard let data = line.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data), let dictionary = object as? [String: Any] else { return nil }
        if dictionary["finished"] != nil || dictionary["count"] != nil && dictionary["eventMessage"] == nil { return nil }
        let message = stringValue(dictionary["eventMessage"]) ?? stringValue(dictionary["formatString"]) ?? ""
        guard !message.isEmpty else { return nil }
        let processPath = stringValue(dictionary["processImagePath"]) ?? ""
        return RuntimeLogEntry(id: sequence, timestamp: receivedAt, level: level(from: stringValue(dictionary["messageType"])), source: .unified, subsystem: stringValue(dictionary["subsystem"]) ?? "", category: stringValue(dictionary["category"]) ?? "", process: URL(fileURLWithPath: processPath).lastPathComponent, thread: stringValue(dictionary["threadID"]) ?? "", message: message)
    }

    private static func level(from value: String?) -> RuntimeLogLevel {
        switch value?.lowercased() {
        case "debug":
            return .debug
        case "info":
            return .info
        case "notice", "default":
            return .notice
        case "error":
            return .error
        case "fault":
            return .fault
        default:
            return .unknown
        }
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
}
