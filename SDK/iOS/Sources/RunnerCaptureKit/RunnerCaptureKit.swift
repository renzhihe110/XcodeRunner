import Foundation
import Network

// 仅由开发 App 显式启动；所有网络请求继续交给原 URLSession 实现。
@objc public final class RunnerCaptureKit: NSObject {
    private static let lock = NSLock()
    private static var started = false
    private static let server = RunnerCaptureServer()

    @objc public static func start() {
        #if DEBUG
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        RunnerNetworkCapture.setSink(server)
        RunnerURLSessionInjector.setup()
        server.start()
        #endif
    }
}

// 只向完成身份握手的本地连接发送；断连丢弃数据，不在宿主内积压正文。
private final class RunnerCaptureServer: RunnerCaptureSink {
    private let queue = DispatchQueue(label: "com.xcoderunner.capture")
    private var listener: NWListener?
    private var clients: [UUID: NWConnection] = [:]
    private var ready: Set<UUID> = []
    private var queuedBytes: [UUID: Int] = [:]

    func start() {
        queue.async { self.listen(port: 49300) }
    }

    private func listen(port: UInt16) {
        guard port <= 49304 else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
            let candidate = try NWListener(using: parameters)
            listener = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, self.listener === candidate else { return }
                if case .failed = state {
                    candidate?.cancel()
                    self.listen(port: port + 1)
                }
            }
            candidate.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            candidate.start(queue: queue)
        } catch {
            listen(port: port + 1)
        }
    }

    private func accept(_ connection: NWConnection) {
        guard clients.count < 4 else {
            connection.cancel()
            return
        }
        let id = UUID()
        clients[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.send(["type": "hello", "hello": ["protocolVersion": 1, "source": "runner-sdk", "platform": "ios", "bundleID": Bundle.main.bundleIdentifier ?? "", "pid": ProcessInfo.processInfo.processIdentifier]], to: id)
                self.readFrame(id)
            case .failed, .cancelled:
                self.remove(id)
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, !self.ready.contains(id) else { return }
            self.remove(id)
        }
    }

    private func remove(_ id: UUID) {
        let connection = clients.removeValue(forKey: id)
        ready.remove(id)
        queuedBytes.removeValue(forKey: id)
        connection?.cancel()
    }

    private func readFrame(_ id: UUID) {
        guard let connection = clients[id] else { return }
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
            guard let self, error == nil, let data, data.count == 4 else {
                self?.remove(id)
                return
            }
            let length = data.reduce(0) { ($0 << 8) | Int($1) }
            guard length > 0, length <= 4096 else {
                self.remove(id)
                return
            }
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, _, error in
                guard let self, error == nil, let data, data.count == length, let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    self?.remove(id)
                    return
                }
                if value["type"] as? String == "hello_ack", let ack = value["hello_ack"] as? [String: Any], ack["accepted"] as? Bool == true {
                    self.ready.insert(id)
                } else if value["type"] as? String == "ping" {
                    self.send(["type": "pong"], to: id)
                }
                self.readFrame(id)
            }
        }
    }

    private func send(_ envelope: [String: Any], to id: UUID) {
        guard let connection = clients[id], let payload = try? JSONSerialization.data(withJSONObject: envelope), payload.count <= 2 * 1024 * 1024 else { return }
        let pending = queuedBytes[id, default: 0] + payload.count + 4
        guard pending <= 8 * 1024 * 1024 else {
            remove(id)
            return
        }
        queuedBytes[id] = pending
        var length = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(payload)
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self, self.clients[id] != nil else { return }
            self.queuedBytes[id, default: 0] -= frame.count
            if error != nil {
                self.remove(id)
            }
        })
    }

    private func publish(_ type: String, _ payload: [String: Any]) {
        queue.async {
            for id in self.ready {
                self.send(["type": type, type: payload], to: id)
            }
        }
    }

    func began(_ request: RunnerCapturedRequest) {
        var payload: [String: Any] = ["id": request.id, "url": request.url, "method": request.method, "headers": request.headers, "timestamp": Double(request.timestamp) / 1000, "bodySize": request.bodySize, "truncated": request.bodyTruncated]
        payload["body"] = request.bodyData?.base64EncodedString()
        payload["note"] = request.bodyUnavailableReason
        publish("network_request", payload)
    }

    func send(_ event: RunnerCapturedEvent) {
        // 再发送请求用于补齐上传正文；Mac 根据 ID 更新而不新增重复行。
        began(event.request)
        var payload: [String: Any] = ["id": event.request.id, "status": event.response?.statusCode ?? 0, "headers": event.response?.headers ?? [:], "duration": event.durationMs ?? 0, "bodySize": event.response?.bodySize ?? 0, "truncated": event.response?.bodyTruncated ?? false]
        payload["body"] = event.response?.bodyData?.base64EncodedString()
        payload["error"] = event.error?.message
        publish("network_response", payload)
    }
}
