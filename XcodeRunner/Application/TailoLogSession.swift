import Foundation

enum DeviceLogSource: Equatable {
    case tailo
    case android(packageName: String)

    var title: String {
        switch self {
        case .tailo: "Tailo 设备日志"
        case .android: "Android 设备日志"
        }
    }

    var fileName: String {
        switch self {
        case .tailo: "Tailo"
        case let .android(packageName): packageName
        }
    }
}

@MainActor
struct DeviceLogSession: Identifiable {
    let id: UUID
    let device: RunDestination
    let startedAt: Date
    let logTab: ProjectTabModel
}

struct TailoConsoleEnvelope: Decodable {
    struct Hello: Decodable {
        let protocolVersion: Int
        let source: String
        let appName: String?
        let appVersion: String?
        let bundleID: String?
        let bundleIdentifier: String?
        let pid: Int32?

        // 旧版握手只有展示字段，不能用这些字段推断工程归属。
        var bundle: String? { bundleIdentifier ?? bundleID }
    }

    struct Log: Decodable {
        struct Line: Decodable {
            let seq: UInt64
            let text: String
        }

        let session: UUID
        let lines: [Line]
    }

    let type: String
    let hello: Hello?
    let log: Log?
}

struct TailoLogSessionID: Hashable {
    let deviceID: String
    let session: UUID
}

struct PhysicalLogLine {
    let receivedAt: Date
    let text: String
}

// 选源和重连期间只暂存最近输出，防止等待时大量控制台日志占满内存。
struct PhysicalLogBuffer {
    private(set) var lines: [PhysicalLogLine] = []
    private var bytes = 0

    mutating func append(_ batch: [PhysicalLogLine]) {
        lines.append(contentsOf: batch)
        bytes += batch.reduce(0) { $0 + $1.text.utf8.count }
        var discarded = 0
        while lines.count - discarded > 4_096 || bytes > 2 * 1_024 * 1_024 {
            bytes -= lines[discarded].text.utf8.count
            discarded += 1
        }
        if discarded > 0 {
            lines.removeFirst(discarded)
        }
    }

    mutating func take() -> [PhysicalLogLine] {
        let result = lines
        self = PhysicalLogBuffer()
        return result
    }
}

@MainActor
final class TailoLogSession {
    let id: TailoLogSessionID
    let device: PhysicalDeviceDestination
    let hello: TailoConsoleEnvelope.Hello
    let startedAt = Date()
    let archiveID = UUID()
    var connected = true
    var lastSequence: UInt64 = 0
    var pending = PhysicalLogBuffer()
    var logTab: ProjectTabModel?

    init(id: TailoLogSessionID, device: PhysicalDeviceDestination, hello: TailoConsoleEnvelope.Hello) {
        self.id = id
        self.device = device
        self.hello = hello
    }

    var title: String {
        let app = [hello.appName, hello.appVersion].compactMap { value in
            value.map { String($0.prefix(80)) }
        }.filter { !$0.isEmpty }.joined(separator: " ")
        return app.isEmpty ? "Tailo · \(device.name)" : "Tailo · \(app)"
    }
}

@MainActor
final class PhysicalRunLogRoute {
    enum Source: Equatable {
        case waiting
        case tailo(TailoLogSessionID)
        case console
    }

    let bundleID: String
    var source: Source = .waiting
    var standby = PhysicalLogBuffer()
    var consoleAvailable = true
    var tailoDisconnectedAt: Date?
    var consoleFrom: Date?
    var clearedAt: Date?
    var deadline: Task<Void, Never>?

    init(bundleID: String) {
        self.bundleID = bundleID
    }
}
