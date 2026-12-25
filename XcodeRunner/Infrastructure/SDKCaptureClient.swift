import Foundation
import Network

// SDK 事件使用独立协议，平台、包名和 PID 必须匹配选定目标。
struct SDKCaptureEnvelope: Decodable, Sendable {
    struct Hello: Decodable, Sendable {
        let protocolVersion: Int
        let source: String
        let platform: String
        let bundleID: String
        let pid: Int32
    }
    struct Event: Decodable, Sendable {
        let id: String
        var url: String?
        var method: String?
        var headers: [String: String]?
        var body: String?
        var bodySize: Int?
        var truncated: Bool?
        var timestamp: Double?
        var status: Int?
        var duration: Double?
        var error: String?
        var note: String?
    }
    let type: String
    var hello: Hello?
    var network_request: Event?
    var network_response: Event?
}

// 一次会话只连接指定设备和进程；停止会取消当前握手或阻塞读取。
@MainActor
final class SDKCaptureClient {
    private var connection: NWConnection?
    private var stopped = false
    private var heartbeat: Task<Void, Never>?
    private let queue = DispatchQueue(label: "runner.sdk.transport")

    func close() {
        stopped = true
        heartbeat?.cancel()
        heartbeat = nil
        connection?.cancel()
        connection = nil
    }

    func run(deviceID: String, platform: String, bundleID: String, pid: Int32, onReady: () -> Void, onEvent: (SDKCaptureEnvelope) throws -> Void) async throws {
        defer { close() }
        let usbID = platform == "ios" ? try await findUSBDevice(deviceID) : nil
        var accepted: NWConnection?
        for port in 49300...49304 {
            try checkActive()
            do {
                let candidate: NWConnection
                if let usbID {
                    candidate = try await openUSBPort(deviceID: usbID, port: UInt16(port))
                } else {
                    candidate = try await open(.hostPort(host: "127.0.0.1", port: 5037))
                    try await adbRequest(candidate, "host:transport:\(deviceID)")
                    try await adbRequest(candidate, "tcp:\(port)")
                }
                let first = try await frame(candidate, timeout: 3, as: SDKCaptureEnvelope.self)
                guard first.type == "hello", let hello = first.hello, hello.protocolVersion == 1, hello.source == "runner-sdk", hello.platform == platform, hello.bundleID == bundleID, hello.pid == pid else {
                    throw failure("SDK 身份不匹配")
                }
                try await sendFrame(candidate, value: ["type": "hello_ack", "hello_ack": ["accepted": true]])
                accepted = candidate
                break
            } catch {
                connection?.cancel()
                connection = nil
                try checkActive()
            }
        }
        guard let accepted else {
            throw failure("未连接到目标 SDK。请确认目标 App 已接入 RunnerCaptureKit / runner-capture、已启动，并使用 USB（Android 也支持 adb 设备）连接。")
        }
        onReady()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(10))
                    guard let self else { return }
                    try await self.sendFrame(accepted, value: ["type": "ping"])
                } catch {
                    accepted.cancel()
                    return
                }
            }
        }
        while !stopped {
            let envelope = try await frame(accepted, timeout: 35, as: SDKCaptureEnvelope.self)
            try checkActive()
            try onEvent(envelope)
        }
    }

    // Tailo 与抓包 SDK 共用 USB 和帧传输，握手及日志消息使用各自协议。
    func receiveTailo(serial: String, port: UInt16, onLog: (TailoConsoleEnvelope.Hello, TailoConsoleEnvelope.Log) -> Void) async throws {
        defer { close() }
        let deviceID = try await findUSBDevice(serial)
        let connection = try await openUSBPort(deviceID: deviceID, port: port)
        let frameLimit = 10 * 1024 * 1024
        let first = try await frame(connection, timeout: 3, limit: frameLimit, as: TailoConsoleEnvelope.self)
        guard first.type == "hello", let hello = first.hello, hello.protocolVersion == 1,
              hello.source.hasPrefix("TailoCaptureKit/") else {
            throw failure("设备端口未提供兼容的 Tailo 控制台协议")
        }
        try await sendFrame(connection, value: ["type": "hello_ack", "hello_ack": ["protocolVersion": 1, "accepted": true]])
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(4))
                    guard let self else {
                        return
                    }
                    let time = ISO8601DateFormatter().string(from: Date())
                    try await self.sendFrame(connection, value: ["type": "ping", "ping": time])
                } catch {
                    connection.cancel()
                    return
                }
            }
        }
        while !stopped {
            let envelope = try await frame(connection, timeout: 10, limit: frameLimit, as: TailoConsoleEnvelope.self)
            try checkActive()
            if let log = envelope.log, envelope.type == "log" {
                onLog(hello, log)
            }
        }
    }

    private func checkActive() throws {
        try Task.checkCancellation()
        if stopped {
            throw CancellationError()
        }
    }

    private func failure(_ message: String) -> NetworkCaptureError {
        .message(message)
    }

    private func open(_ endpoint: NWEndpoint) async throws -> NWConnection {
        try checkActive()
        let candidate = NWConnection(to: endpoint, using: .tcp)
        connection = candidate
        candidate.start(queue: queue)
        for _ in 0..<80 {
            try checkActive()
            switch candidate.state {
            case .ready:
                return candidate
            case .failed(let error):
                throw error
            case .cancelled:
                throw CancellationError()
            default:
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        candidate.cancel()
        throw failure("连接设备服务超时")
    }

    private func openUSBPort(deviceID: Int, port: UInt16) async throws -> NWConnection {
        let candidate = try await open(.unix(path: "/var/run/usbmuxd"))
        let result = try await usbRequest(candidate, values: ["MessageType": "Connect", "DeviceID": deviceID, "PortNumber": Int(port.bigEndian)])
        guard result["Number"] as? Int == 0 else {
            throw failure("设备 SDK 端口未监听")
        }
        return candidate
    }

    private func send(_ connection: NWConnection, data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    // 逐段读取固定长度，既处理粘包/拆包，也限制握手与正文大小。
    private func read(_ connection: NWConnection, count: Int) async throws -> Data {
        var result = Data()
        while result.count < count {
            try checkActive()
            let remaining = count - result.count
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, complete, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(throwing: error.map { $0 as Error } ?? NetworkCaptureError.message(complete ? "SDK 连接已断开" : "SDK 未返回数据"))
                    }
                }
            }
            result.append(chunk)
        }
        return result
    }

    private func frame<Envelope: Decodable>(_ connection: NWConnection, timeout: Int, limit: Int = 2 * 1024 * 1024, as type: Envelope.Type) async throws -> Envelope {
        let timer = Task {
            try await Task.sleep(for: .seconds(timeout))
            connection.cancel()
        }
        defer { timer.cancel() }
        let header = try await read(connection, count: 4)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0, length <= limit else {
            throw failure("SDK 数据帧长度无效")
        }
        return try JSONDecoder().decode(type, from: await read(connection, count: length))
    }

    private func sendFrame(_ connection: NWConnection, value: [String: Any]) async throws {
        let payload = try JSONSerialization.data(withJSONObject: value)
        var length = UInt32(payload.count).bigEndian
        var data = Data(bytes: &length, count: 4)
        data.append(payload)
        try await send(connection, data: data)
    }

    private func adbRequest(_ connection: NWConnection, _ command: String) async throws {
        let timer = Task {
            try await Task.sleep(for: .seconds(3))
            connection.cancel()
        }
        defer { timer.cancel() }
        let data = Data(command.utf8)
        try await send(connection, data: Data(String(format: "%04x", data.count).utf8) + data)
        let status = try await read(connection, count: 4)
        guard status == Data("OKAY".utf8) else { throw failure("ADB 无法连接目标设备或 SDK 端口") }
    }

    private func findUSBDevice(_ identifier: String) async throws -> Int {
        let discovery = try await open(.unix(path: "/var/run/usbmuxd"))
        defer { discovery.cancel() }
        let reply = try await usbRequest(discovery, values: ["MessageType": "ListDevices"])
        let devices = reply["DeviceList"] as? [[String: Any]] ?? []
        for device in devices {
            guard let properties = device["Properties"] as? [String: Any], properties["ConnectionType"] as? String == "USB", let serial = properties["SerialNumber"] as? String else { continue }
            if serial.replacingOccurrences(of: "-", with: "").lowercased() == identifier.replacingOccurrences(of: "-", with: "").lowercased(), let id = device["DeviceID"] as? Int ?? properties["DeviceID"] as? Int {
                return id
            }
        }
        throw failure("未找到所选 iOS USB 设备，请连接数据线并信任此电脑。")
    }

    private func usbRequest(_ connection: NWConnection, values: [String: Any]) async throws -> [String: Any] {
        let timer = Task {
            try await Task.sleep(for: .seconds(3))
            connection.cancel()
        }
        defer { timer.cancel() }
        var fields = values
        fields["ClientVersionString"] = "XcodeRunner"
        fields["ProgName"] = "XcodeRunner"
        fields["kLibUSBMuxVersion"] = 3
        let payload = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
        var packet = Data()
        for number in [UInt32(payload.count + 16), 1, 8, 1] {
            var encoded = number.littleEndian
            packet.append(Data(bytes: &encoded, count: 4))
        }
        packet.append(payload)
        try await send(connection, data: packet)
        let header = try await read(connection, count: 16)
        let length = header.prefix(4).reversed().reduce(0) { ($0 << 8) | Int($1) }
        guard length >= 16, length <= 4 * 1024 * 1024 else { throw failure("usbmuxd 返回无效长度") }
        let body = try await read(connection, count: length - 16)
        guard let reply = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any] else { throw failure("无法解析 usbmuxd 回复") }
        return reply
    }
}

// 转成现有 HAR/详情模型；未完成状态、错误和截断说明保留为 HAR 扩展字段。
struct SDKCaptureRecord {
    let id: Int
    var request: SDKCaptureEnvelope.Event
    let platform: String
    var response: SDKCaptureEnvelope.Event?
    var interrupted = false

    func entry() throws -> CapturedHTTPRequest {
        let requestObject = message(request, response: false)
        let responseObject = message(response, response: true)
        let pending = response == nil
        let status = pending ? (interrupted ? "已中断" : "请求中") : (response?.error == nil ? String(response?.status ?? 0) : "失败")
        let notes = [request.note, response?.note, response?.error, request.truncated == true ? "请求正文仅保留前 512 KiB" : nil, response?.truncated == true ? "响应正文仅保留前 512 KiB" : nil, pending ? (interrupted ? "采集已结束，未收到完整响应。" : "请求进行中，等待响应完成。") : nil].compactMap { $0 }.joined(separator: "\n")
        let duration = response?.duration ?? 0
        let value: [String: Any] = ["startedDateTime": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: request.timestamp ?? 0)), "time": duration, "request": requestObject, "response": responseObject, "cache": [:], "timings": ["send": -1, "wait": pending ? -1 : duration, "receive": -1], "_capture": ["source": "SDK \(platform)", "state": status, "note": notes]]
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return CapturedHTTPRequest(id: id, method: request.method ?? "—", url: request.url ?? "", status: status, duration: pending ? "—" : String(format: "%.1f ms", duration), requestDetails: NetworkTraceReader.details(requestObject, isResponse: false), responseDetails: NetworkTraceReader.details(responseObject, isResponse: true), json: data, source: "SDK · \(platform == "ios" ? "iOS" : "Android")", captureNote: notes)
    }

    private func message(_ event: SDKCaptureEnvelope.Event?, response: Bool) -> [String: Any] {
        let headers = event?.headers ?? [:]
        let mime = headers.first { $0.key.lowercased() == "content-type" }?.value ?? ""
        var content: [String: Any] = ["mimeType": mime]
        if let body = event?.body {
            // HAR 响应采用标准 Base64 编码；请求使用已有阅读器支持的扩展字段保留二进制。
            if response {
                content["text"] = body
                content["encoding"] = "base64"
            } else {
                content["_textBase64"] = body
                if let bytes = Data(base64Encoded: body), let text = String(data: bytes, encoding: .utf8) {
                    content["text"] = text
                }
            }
        }
        var value: [String: Any] = ["headers": headers.sorted { $0.key < $1.key }.map { ["name": $0.key, "value": $0.value] }, "httpVersion": "", "cookies": [], "headersSize": -1, "bodySize": event?.bodySize ?? -1]
        if response {
            content["size"] = event?.bodySize ?? 0
            value["status"] = event?.status ?? 0
            value["statusText"] = ""
            value["redirectURL"] = ""
            value["content"] = content
        } else {
            value["method"] = event?.method ?? "GET"
            value["url"] = event?.url ?? ""
            value["queryString"] = (URLComponents(string: event?.url ?? "")?.queryItems ?? []).map { ["name": $0.name, "value": $0.value ?? ""] }
            value["postData"] = content
        }
        return value
    }
}
