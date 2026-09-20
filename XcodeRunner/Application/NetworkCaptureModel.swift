import AppKit
import Foundation

// 只从带进程归属的 Instruments 原始记录建立请求，普通 HAR 不作为归属证据。
struct CapturedHTTPRequest: Identifiable, Sendable {
    let id: Int
    let method: String
    let url: String
    let status: String
    let duration: String
    let requestDetails: HTTPMessageDetails
    let responseDetails: HTTPMessageDetails
    let json: Data
}

// 正文与请求头分离保存；格式化只生成阅读副本，不改写原始 HAR 条目。
struct HTTPMessageDetails: Sendable {
    let headers: String
    let body: String
    let mimeType: String
    let isJSON: Bool
    let bodyMissing: Bool
    let formattedBody: String
    let expandedBody: String
}

// 解析字符串中嵌套的 JSON 时限制深度，普通字符串和原始请求语义保持不变。
enum HTTPBodyFormatter {
    static func pretty(_ object: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func expand(_ object: Any, depth: Int = 0) -> Any {
        guard depth < 16 else { return object }
        if let text = object as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")), let parsed = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) {
                return expand(parsed, depth: depth + 1)
            }
            return object
        }
        if let array = object as? [Any] {
            return array.map { expand($0, depth: depth + 1) }
        }
        if let dictionary = object as? [String: Any] {
            return dictionary.mapValues { expand($0, depth: depth + 1) }
        }
        return object
    }

    static func bounded(_ text: String) -> String {
        String(text.prefix(131_072)) + (text.count > 131_072 ? "\n（展示已裁剪，HAR 保留原始记录）" : "")
    }
}

struct NetworkCaptureResult: Sendable {
    let entries: [CapturedHTTPRequest]
    let omitted: Int
    let invalidEntries: Int
}

enum NetworkCaptureError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let message):
            return message
        }
    }
}

// 解析 xctrace 的 id/ref 引用；只接受明确匹配目标 PID 的行，未知归属不展示。
enum NetworkTraceReader {
    static func read(_ url: URL, processID: Int32) throws -> NetworkCaptureResult {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= 64 * 1024 * 1024 else { throw NetworkCaptureError.message("采集结果超过 64 MiB，请缩短录制时间。") }
        // XML 文件错误与单条请求格式错误分开报告，便于定位采集或解析阶段。
        let document: XMLDocument
        do {
            document = try XMLDocument(contentsOf: url, options: [.nodeLoadExternalEntitiesNever])
        } catch {
            let failure = error as NSError
            throw NetworkCaptureError.message("请求 XML 无法读取（\(failure.domain) \(failure.code)）：\(failure.localizedDescription)")
        }
        let definitions = try document.nodes(forXPath: "//*[@id]").compactMap { $0 as? XMLElement }
        var references: [String: XMLElement] = [:]
        for element in definitions {
            if let id = element.attribute(forName: "id")?.stringValue {
                references[id] = element
            }
        }
        func resolve(_ element: XMLElement) -> XMLElement {
            if let ref = element.attribute(forName: "ref")?.stringValue, let value = references[ref] {
                return value
            }
            return element
        }
        let rows = try document.nodes(forXPath: "//row").compactMap { $0 as? XMLElement }
        var entries: [CapturedHTTPRequest] = []
        var omitted = 0
        var invalidEntries = 0
        for row in rows {
            let columns = row.children?.compactMap { $0 as? XMLElement } ?? []
            guard columns.count == 3 else { omitted += 1; continue }
            let process = resolve(columns[1])
            guard let pidElement = process.elements(forName: "pid").first, Int32(resolve(pidElement).stringValue ?? "") == processID else { omitted += 1; continue }
            guard entries.count < 10_000 else { omitted += 1; continue }
            let raw = Data((resolve(columns[2]).stringValue ?? "").utf8)
            // 单条 HAR JSON 不完整或格式异常时继续处理其余请求，避免一条坏记录丢掉整批结果。
            let object: Any
            do {
                object = try JSONSerialization.jsonObject(with: raw)
            } catch {
                invalidEntries += 1
                continue
            }
            guard let entry = object as? [String: Any], let request = entry["request"] as? [String: Any], let response = entry["response"] as? [String: Any], let url = request["url"] as? String else { invalidEntries += 1; continue }
            let duration = (entry["time"] as? NSNumber).map { String(format: "%.1f ms", $0.doubleValue) } ?? "—"
            entries.append(CapturedHTTPRequest(id: entries.count, method: request["method"] as? String ?? "—", url: url, status: (response["status"] as? NSNumber)?.stringValue ?? "—", duration: duration, requestDetails: details(request, isResponse: false), responseDetails: details(response, isResponse: true), json: raw))
        }
        return NetworkCaptureResult(entries: entries, omitted: omitted, invalidEntries: invalidEntries)
    }

    // 正文缺失、二进制和展示裁剪均明确标注，不把缺失正文显示成空响应。
    private static func details(_ value: [String: Any], isResponse: Bool) -> HTTPMessageDetails {
        let headers = (value["headers"] as? [[String: Any]] ?? []).map { "\($0["name"] as? String ?? ""): \($0["value"] as? String ?? "")" }.joined(separator: "\n")
        let content = value[isResponse ? "content" : "postData"] as? [String: Any]
        // Apple 原生 HAR 使用 _textBase64 存放部分正文，优先保留标准 text 的原有语义。
        let encodedBody = content?["_textBase64"] as? String
        let textBody = content?["text"] as? String
        let headerValues = value["headers"] as? [[String: Any]] ?? []
        let contentLength = headerValues.first { ($0["name"] as? String)?.lowercased() == "content-length" }.flatMap { $0["value"] as? String }.flatMap(Int.init) ?? 0
        let bodySize = max((value["bodySize"] as? NSNumber)?.intValue ?? 0, contentLength)
        let bodyMissing = bodySize > 0 && textBody == nil && encodedBody == nil && content?["params"] == nil
        var body = bodyMissing ? "（采集记录缺少正文）\n记录显示正文大小为 \(bodySize) 字节，但未包含正文内容；不代表 App 未发送正文。" : "（未记录正文）"
        if let text = textBody ?? encodedBody {
            if (textBody == nil && encodedBody != nil) || content?["encoding"] as? String == "base64" {
                if let bytes = Data(base64Encoded: text), let decoded = String(data: bytes, encoding: .utf8) {
                    body = decoded
                } else {
                    body = "（二进制正文，Base64）\n" + text
                }
            } else {
                body = text
            }
        } else if let params = content?["params"], let data = try? JSONSerialization.data(withJSONObject: params, options: [.prettyPrinted]), let text = String(data: data, encoding: .utf8) {
            body = text
        }
        let parsed = try? JSONSerialization.jsonObject(with: Data(body.utf8), options: [.fragmentsAllowed])
        let formatted = parsed.flatMap { HTTPBodyFormatter.pretty($0) } ?? body
        let expanded = parsed.flatMap { HTTPBodyFormatter.pretty(HTTPBodyFormatter.expand($0)) } ?? body
        return HTTPMessageDetails(headers: HTTPBodyFormatter.bounded(headers), body: HTTPBodyFormatter.bounded(body), mimeType: content?["mimeType"] as? String ?? "", isJSON: parsed != nil, bodyMissing: bodyMissing, formattedBody: HTTPBodyFormatter.bounded(formatted), expandedBody: HTTPBodyFormatter.bounded(expanded))
    }
}

// 全工作区共用一个采集会话，避免多项目同时打开设备级 HTTP 记录。
@MainActor
final class NetworkCaptureModel: ObservableObject {
    @Published private(set) var isBusy = false
    @Published private(set) var isRecording = false
    @Published private(set) var isStopping = false
    @Published private(set) var message = "选择真机工程，先启动目标 App，再开始抓包。停止后展示请求。"
    @Published private(set) var targetDescription = "尚未选择目标"
    @Published private(set) var entries: [CapturedHTTPRequest] = []
    @Published private(set) var diagnosticDirectory: URL?
    @Published var search = ""
    @Published var selectedID: Int?
    private let supervisor = CommandSupervisor()
    private var task: Task<Void, Never>?
    private var executionID: ExecutionID?
    private var stopRequested = false

    var filteredEntries: [CapturedHTTPRequest] {
        entries.filter { search.isEmpty || $0.url.localizedCaseInsensitiveContains(search) || $0.method.localizedCaseInsensitiveContains(search) || $0.status.contains(search) }
    }

    // 解析工程和安装路径后才附加，开始录制不会构建、安装或重启目标 App。
    func start(container: ProjectContainer, scheme: String, configuration: String, destination: PhysicalDeviceDestination, installedBundleID: String? = nil) {
        guard !isBusy else { return }
        isBusy = true
        isStopping = false
        stopRequested = false
        entries = []
        diagnosticDirectory = nil
        selectedID = nil
        targetDescription = "\(scheme) · \(destination.name)"
        message = "正在核对工具链、安装路径和目标进程…"
        task = Task {
            var directory: URL?
            defer {
                if let directory {
                    try? FileManager.default.removeItem(at: directory)
                }
                executionID = nil
                isRecording = false
                isStopping = false
                isBusy = false
                task = nil
            }
            do {
                let report = await ToolchainGate(supervisor: supervisor).validate()
                guard report.isReady else { throw NetworkCaptureError.message(report.message) }
                let adapter = PhysicalDeviceAdapter(supervisor: supervisor)
                try await adapter.validateSelectedDestination(destination)
                let instrumentsDeviceID = try await adapter.instrumentsDeviceIdentifier(destination)
                try await prepareCaptureDevice(instrumentsDeviceID)
                // 显式 Bundle ID 模式跳过工程解析，复用后续采集与进程过滤流程。
                let bundleID: String
                let identity: PhysicalProcessIdentity
                if let installedBundleID {
                    bundleID = installedBundleID
                    identity = try await adapter.captureProcess(bundleIdentifier: bundleID, destination: destination)
                } else {
                    let settings = try await ProjectInspector(supervisor: supervisor).loadBuildSettings(for: container, scheme: scheme, configuration: configuration, destination: destination)
                    bundleID = settings.bundleIdentifier
                    let app = try await adapter.installedApplication(bundleIdentifier: bundleID, executableName: settings.executableName, destination: destination)
                    identity = try await adapter.processIdentity(application: app, destination: destination)
                }
                guard !stopRequested else { message = "已取消抓包。"; return }
                targetDescription = "\(bundleID) · PID \(identity.processIdentifier) · \(destination.name)"
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("XcodeRunner-Network-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                directory = folder
                // 锁释放可能稍有延迟，仅对明确的资源锁冲突重试一次，每次使用独立产物。
                var trace = folder.appendingPathComponent("Capture.trace")
                for attempt in 0..<2 {
                    guard !stopRequested else {
                        message = "已取消抓包。"
                        return
                    }
                    trace = folder.appendingPathComponent("Capture-\(attempt).trace")
                    let id = ExecutionID()
                    executionID = id
                    message = "正在连接采集；最长录制 300 秒，停止后解析请求。"
                    let record = try await supervisor.run(spec(id: id, arguments: ["xctrace", "record", "--template", "Network", "--device", instrumentsDeviceID, "--attach", String(identity.processIdentifier), "--time-limit", "300s", "--no-prompt", "--output", trace.path])) { [weak self] chunk in
                        let text = String(decoding: chunk.data, as: UTF8.self)
                        if text.contains("Ctrl-C to stop the recording") {
                            Task { @MainActor [weak self] in
                                guard let self, self.executionID == id else { return }
                                self.isRecording = true
                                if !self.isStopping {
                                    self.message = "正在录制，请在目标 App 中触发联网操作；停止后显示请求。"
                                }
                            }
                        }
                    }
                    executionID = nil
                    isRecording = false
                    if record.exitCode == 0 {
                        break
                    }
                    let diagnostic = record.stderrText + "\n" + record.stdoutText
                    if diagnostic.contains("could not lock kperf") {
                        if attempt == 0 && !stopRequested {
                            message = "采集资源暂未释放，正在等待并重试…"
                            try await Task.sleep(for: .seconds(2))
                            try await prepareCaptureDevice(instrumentsDeviceID)
                            continue
                        }
                        throw NetworkCaptureError.message("设备采集资源被占用。请停止其他抓包或 Instruments 录制，再点击“开始抓包”重试。")
                    }
                    throw NetworkCaptureError.message("录制失败：\(diagnostic)")
                }
                message = "正在解析请求并核对进程归属…"
                let xml = folder.appendingPathComponent("Requests.xml")
                let query = "/trace-toc/run[@number=\"1\"]/data/table[@schema=\"com-apple-cfnetwork-harlogging-schema\"]"
                let exported = try await supervisor.run(spec(arguments: ["xctrace", "export", "--input", trace.path, "--xpath", query, "--output", xml.path]))
                guard exported.exitCode == 0 else { throw NetworkCaptureError.message("导出失败：\(exported.stderrText)") }
                let captured = try await Task.detached(priority: .utility) { try NetworkTraceReader.read(xml, processID: identity.processIdentifier) }.value
                entries = captured.entries
                selectedID = entries.first?.id
                message = entries.isEmpty ? "未记录到目标 App 的 HTTP 请求。请确认触发了联网操作且请求使用 URLSession／CFNetwork；可尝试先启动采集再触发新的请求。" : "已捕获 \(entries.count) 条目标 App 请求。"
                // 明确展示数据损失；全部异常时不能误报成“没有联网请求”。
                if captured.invalidEntries > 0 {
                    if entries.isEmpty {
                        message = "发现 \(captured.invalidEntries) 条目标 App 记录，但请求 JSON 格式异常，暂无可显示的请求。"
                    } else {
                        message += " 另有 \(captured.invalidEntries) 条请求 JSON 格式异常，已跳过，其他请求不受影响。"
                    }
                }
                // 空结果或缺少正文均保留原始证据，避免无 HTTP 事件时丢失排查线索。
                let missingCount = entries.filter { $0.requestDetails.bodyMissing || $0.responseDetails.bodyMissing }.count
                if entries.isEmpty || missingCount > 0 {
                    let reason = entries.isEmpty ? "本次未取得目标 HTTP 记录" : "\(missingCount) 条记录缺少正文"
                    directory = nil
                    diagnosticDirectory = folder
                    do {
                        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("XcodeRunner/NetworkDiagnostics", isDirectory: true)
                        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                        let saved = root.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
                        try FileManager.default.moveItem(at: folder, to: saved)
                        diagnosticDirectory = saved
                        message += " \(reason)，已保留原始 trace，可点击“诊断文件”查看。"
                    } catch {
                        message += " \(reason)；归档失败，原始 trace 暂留临时目录，可点击“诊断文件”查看。"
                    }
                }
                if captured.omitted > 0 {
                    message += " 已排除 \(captured.omitted) 条非目标、归属不明或超出上限的记录。"
                }
            } catch PhysicalDeviceAdapterError.processIdentityUnavailable {
                // 附加模式没有发起启动，缺少进程时提供与当前操作一致的提示。
                message = "目标 App 未运行。请先在手机上打开 App，再开始抓包；已安装 App 模式不会自动启动或重启目标。"
            } catch {
                message = "抓包未完成：\(error.localizedDescription)"
            }
        }
    }

    // SIGINT 让 xctrace 完整保存 trace；不复用普通命令两秒后强杀的取消流程。
    func stop() async {
        guard isBusy else { return }
        stopRequested = true
        guard !isStopping else { return }
        isStopping = true
        message = "正在停止并保存录制，请稍候…"
        while let id = executionID {
            if await supervisor.interrupt(id) {
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    func stopAndWait() async {
        await stop()
        await task?.value
    }

    // 导出只包含经 PID 校验的条目，原始设备级 trace 在本轮解析结束后删除。
    func exportHAR() {
        guard !entries.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Network.har"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let objects = try entries.map { try JSONSerialization.jsonObject(with: $0.json) }
            let log: [String: Any] = ["version": "1.2", "creator": ["name": "Xcode Runner", "version": "0.1"], "entries": objects]
            let data = try JSONSerialization.data(withJSONObject: ["log": log], options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
        } catch {
            message = "导出 HAR 失败：\(error.localizedDescription)"
        }
    }

    // 仅回收同一设备、Runner 临时目录下且父进程已退出的遗留录制，不终止其他工具。
    private func prepareCaptureDevice(_ deviceID: String) async throws {
        for attempt in 0..<40 {
            guard !stopRequested else { return }
            let result = try await supervisor.run(CommandSpec(id: ExecutionID(), label: "Check network capture", executableURL: URL(fileURLWithPath: "/bin/ps"), arguments: ["-axo", "pid=,ppid=,command="], environment: CommandEnvironment.make(), currentDirectoryURL: nil))
            guard result.exitCode == 0 else {
                throw NetworkCaptureError.message("无法检查采集占用，请稍后重试。")
            }
            var waitingForOrphan = false
            for line in result.stdoutText.split(separator: "\n") {
                let fields = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                guard fields.count > 4, let pid = Int32(fields[0]), fields[2].hasSuffix("/xctrace"), fields[3] == "record", let deviceIndex = fields.firstIndex(of: "--device"), deviceIndex + 1 < fields.count, fields[deviceIndex + 1] == deviceID else { continue }
                let outputIndex = fields.firstIndex(of: "--output")
                let output = outputIndex.flatMap { $0 + 1 < fields.count ? fields[$0 + 1] : nil } ?? ""
                let ownedOutput = output.hasPrefix(FileManager.default.temporaryDirectory.appendingPathComponent("XcodeRunner-Network-").path)
                guard fields[1] == "1" && ownedOutput else {
                    throw NetworkCaptureError.message("此设备已有录制（PID \(pid)）。请停止已有抓包或 Instruments 录制，再点击“开始抓包”重试。")
                }
                waitingForOrphan = true
                if attempt == 0 {
                    message = "正在结束上次遗留采集并等待保存，随后启动本次抓包…"
                    kill(pid, SIGINT)
                }
            }
            if !waitingForOrphan { return }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw NetworkCaptureError.message("上次采集仍在保存，请稍后点击“开始抓包”重试。")
    }

    private func spec(id: ExecutionID = ExecutionID(), arguments: [String]) -> CommandSpec {
        CommandSpec(id: id, label: "Network capture", executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments, environment: CommandEnvironment.make(), currentDirectoryURL: nil)
    }
}
