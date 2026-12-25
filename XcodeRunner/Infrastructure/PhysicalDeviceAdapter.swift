import Foundation

// MARK: - Physical-device failures

enum PhysicalDeviceAdapterError: LocalizedError {
    case commandFailed(operation: String, exitCode: Int32)
    case invalidInventory
    case ambiguousDevices
    case deviceUnavailable
    case capabilityUnavailable
    case appNotInstalled
    case appAmbiguous
    case processIdentityUnavailable
    case processIdentityAmbiguous
    case ownershipLost
    case processDidNotStop
    // 启动失败与尚未取得停止身份分别报告，避免复用身份变化错误。
    case deviceLocked
    case launchFailed(exitCode: Int32, details: String)
    case stopIdentityUnavailable

    var errorDescription: String? {
        switch self {
        case let .commandFailed(operation, exitCode): return "\(operation) 失败（exit \(exitCode)）。"
        case .invalidInventory: return "无法解析 devicectl 返回的设备列表，请检查 Xcode 版本和 JSON 格式。"
        case .ambiguousDevices: return "检测到多台有线 iOS 真机，已拒绝自动选择。"
        case .deviceUnavailable: return "所选有线 iOS 真机当前不可用。"
        case .capabilityUnavailable: return "真机未开放 Launch Application 或 Process Control 能力。"
        case .appNotInstalled: return "真机上没有安装当前 Scheme 对应的 App。"
        case .appAmbiguous: return "真机 App 查询结果不唯一，已拒绝启动。"
        case .processIdentityUnavailable: return "真机 App 已发起启动，但暂时无法取得唯一进程身份。"
        case .processIdentityAmbiguous: return "真机目标安装目录下存在多个进程，已拒绝继续。"
        case .ownershipLost: return "真机进程身份已变化，已跳过 Stop。"
        case .processDidNotStop: return "真机进程在安全停止时限后仍然存在。"
        // 锁屏给出可执行提示，其他启动失败保留 devicectl 的原始原因。
        case .deviceLocked: return "真机已锁定，系统拒绝启动 App。请解锁 iPhone 并保持解锁，然后重新点击 Run。"
        case let .launchFailed(exitCode, details): return details.isEmpty ? "启动真机 App 失败（exit \(exitCode)）。" : "启动真机 App 失败（exit \(exitCode)）：\n\(details)"
        case .stopIdentityUnavailable: return "尚未取得真机进程身份，无法安全停止 App，已跳过 Stop。"
        }
    }

    // 仅在启动命令失败后识别系统的 Locked 原因，完整输出仍留在 Runtime。
    static func launchFailure(from result: CommandResult) -> PhysicalDeviceAdapterError { let output = result.stderrText + "\n" + result.stdoutText; if output.contains("BSErrorCodeDescription = Locked") || output.contains("because the device was not, or could not be, unlocked") { return .deviceLocked }; return .launchFailed(exitCode: result.exitCode, details: String(output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(4_000))) }
}

// MARK: - devicectl inventory DTOs

private struct PhysicalDeviceListEnvelopeDTO: Decodable { let result: PhysicalDeviceListResultDTO }
private struct PhysicalDeviceListResultDTO: Decodable { let devices: [PhysicalDeviceEntry] }

// 每个元素独立解码，单条记录格式变化时仍保留其他设备。
private enum PhysicalDeviceEntry: Decodable {
    case device(PhysicalDeviceDTO)
    case invalid(String)

    init(from decoder: Decoder) throws {
        do {
            self = .device(try PhysicalDeviceDTO(from: decoder))
        } catch let DecodingError.typeMismatch(_, context) {
            let field = context.codingPath.last?.stringValue ?? "设备"
            self = .invalid("\(field) 类型不匹配")
        } catch {
            self = .invalid("设备记录格式异常")
        }
    }
}

// details 会按需连接设备并返回实时状态与能力，列表中的 disconnected 可能只是空闲隧道。
private struct PhysicalDeviceDetailsEnvelopeDTO: Decodable { let result: PhysicalDeviceDTO }
private struct PhysicalDeviceDTO: Decodable {
    let identifier: String?
    let name: String?
    let visibilityClass: String?
    let capabilities: [PhysicalCapabilityDTO]?
    let properties: PhysicalDevicePropertiesDTO?

    var isWiredIOSDevice: Bool {
        visibilityClass?.lowercased() == "default" &&
        properties?.hardware?.platform?.lowercased() == "ios" &&
        properties?.hardware?.reality?.lowercased() == "physical" &&
        properties?.connection?.transportType?.lowercased().contains("wired") == true
    }

    // 离线记录通常没有传输方式，不把它当成字段兼容性问题。
    var missingDiscoveryField: String? {
        if properties?.connection?.state?.lowercased() == "unavailable" || visibilityClass?.lowercased() == "simulators" {
            return nil
        }
        if visibilityClass == nil {
            return "可见性（visibilityClass）"
        }
        if properties?.hardware?.platform == nil {
            return "系统平台（osPlatform / platform）"
        }
        if properties?.hardware?.reality == nil {
            return "设备类型（fidelity / reality）"
        }
        if properties?.connection?.state?.lowercased() == "connected" && properties?.connection?.transportType == nil {
            return "连接方式（transportType）"
        }
        if isWiredIOSDevice && identifier?.isEmpty != false {
            return "设备标识（identifier）"
        }
        return nil
    }
}
private struct PhysicalCapabilityDTO: Decodable { let featureIdentifier: String?; let name: String? }
private struct PhysicalDevicePropertiesDTO: Decodable {
    let hardware: PhysicalHardwareDTO?
    let software: PhysicalSoftwareDTO?
    let connection: PhysicalConnectionDTO?
    let state: PhysicalStateDTO?
    let device: PhysicalDeviceNameDTO?
}
// Xcode 26.5 将设备型号放在 properties.hardware.marketingName。
private struct PhysicalHardwareDTO: Decodable {
    let marketingName: String?
    let udid: String?

    // Xcode 27.3 省略废弃字段时只返回新名称，旧版 Xcode 仍使用 platform 和 reality。
    private let osPlatform: String?
    private let fidelity: String?
    private let legacyPlatform: String?
    private let legacyReality: String?

    var platform: String? { osPlatform ?? legacyPlatform }
    var reality: String? { fidelity ?? legacyReality }

    private enum CodingKeys: String, CodingKey {
        case marketingName, udid, osPlatform, fidelity
        case legacyPlatform = "platform"
        case legacyReality = "reality"
    }
}
// 系统版本使用 devicectl 返回的原始字符串，保留补丁版本号。
private struct PhysicalSoftwareDTO: Decodable { let osVersionNumber: PhysicalOSVersionDTO? }
private struct PhysicalOSVersionDTO: Decodable { let stringValue: String? }
private struct PhysicalConnectionDTO: Decodable { let state: String?; let transportType: String? }
private struct PhysicalDeviceNameDTO: Decodable { let name: String? }
// Xcode 26.5 将用户可见的真机名称放在 properties.state.name。
private struct PhysicalStateDTO: Decodable { let name: String?; let developerModeStatus: PhysicalDeveloperModeDTO? }
private struct PhysicalDeveloperModeDTO: Decodable {
    let enabled: Bool

    init(from decoder: Decoder) throws {
        if let value = try? decoder.singleValueContainer().decode(String.self) {
            enabled = value.localizedCaseInsensitiveCompare("enabled") == .orderedSame
            return
        }
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        enabled = container.contains(DynamicCodingKey("enabled"))
    }
}
private struct DynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init(_ stringValue: String) { self.stringValue = stringValue }
    init?(stringValue: String) { self.init(stringValue) }
    init?(intValue: Int) { return nil }
}

private struct PhysicalAppEnvelopeDTO: Decodable { let result: PhysicalAppResultDTO }
private struct PhysicalAppResultDTO: Decodable { let apps: [PhysicalAppDTO] }
private struct PhysicalAppDTO: Decodable { let bundleIdentifier: String?; let name: String?; let builtByDeveloper: Bool?; let bundleVersion: String?; let version: String?; let url: String? }
private struct PhysicalProcessEnvelopeDTO: Decodable { let result: PhysicalProcessResultDTO }
private struct PhysicalProcessResultDTO: Decodable { let runningProcesses: [PhysicalProcessDTO] }
private struct PhysicalProcessDTO: Decodable { let executable: String?; let processIdentifier: Int32? }
private struct PhysicalTerminateEnvelopeDTO: Decodable { let result: PhysicalTerminateResultDTO? }
private struct PhysicalTerminateResultDTO: Decodable {}
private struct PhysicalInstallEnvelopeDTO: Decodable { let result: PhysicalInstallResultDTO? }
private struct PhysicalInstallResultDTO: Decodable {}

private struct PhysicalCrashFilesEnvelope: Decodable {
    struct Result: Decodable {
        let deviceIdentifier: String
        let files: [PhysicalCrashFile]
    }

    let result: Result
}

struct PhysicalCrashFile: Decodable, Sendable {
    struct Metadata: Decodable, Sendable {
        let lastModDate: String?
        let size: Int?
    }

    struct Resources: Decodable, Sendable {
        let isDirectory: Bool?
        let isSymbolicLink: Bool?
    }

    let name: String
    let relativePath: String
    let metadata: Metadata
    let resources: Resources
}

// MARK: - Physical process ownership state

enum PhysicalOwnershipState: Equatable, Sendable {
    case owned
    case absent
    case lost
}

// MARK: - Xcode 26.5 physical-device adapter

actor PhysicalDeviceAdapter {
    private let supervisor: CommandSupervisor

    init(supervisor: CommandSupervisor) { self.supervisor = supervisor }

    func destinations() async throws -> (devices: [PhysicalDeviceDestination], notices: [String]) {
        // 列表与详情均保留 devicectl 提供的旧字段，兼容不同版本的 Xcode。
        let result = try await supervisor.run(spec(label: "Physical device inventory", arguments: ["devicectl", "list", "devices", "--timeout", "5", "--json-output", "-"]))
        guard result.exitCode == 0 else {
            throw commandError(operation: "读取真机", result: result)
        }
        guard let payload = try? JSONDecoder().decode(PhysicalDeviceListEnvelopeDTO.self, from: result.stdout) else {
            throw PhysicalDeviceAdapterError.invalidInventory
        }

        var destinations: [PhysicalDeviceDestination] = []
        var notices: [String] = []
        for (index, entry) in payload.result.devices.enumerated() {
            let label = "设备 #\(index + 1)"
            switch entry {
            case .invalid(let reason):
                notices.append("\(label) 已跳过，\(reason)")
            case .device(let device):
                let name = device.properties?.hardware?.marketingName ?? device.properties?.state?.name ?? label
                if let missing = device.missingDiscoveryField {
                    notices.append("\(name) 缺少\(missing)")
                    continue
                }
                if let destination = Self.makeDestination(device) {
                    destinations.append(destination)
                    continue
                }

                // 空闲隧道可按需连接，详情必须与原设备一致并通过同一套有线真机检查。
                guard device.isWiredIOSDevice, let identifier = device.identifier, !identifier.isEmpty else {
                    continue
                }
                guard device.capabilities?.contains(where: { $0.featureIdentifier == "com.apple.coredevice.feature.connectdevice" }) == true else {
                    let state = device.properties?.connection?.state ?? "缺少 state 字段"
                    notices.append("\(name) 未建立有线连接（\(state)）")
                    continue
                }
                do {
                    let details = try await supervisor.run(spec(label: "Physical device connection", arguments: ["devicectl", "device", "info", "details", "--device", identifier, "--timeout", "5", "--json-output", "-"]))
                    guard details.exitCode == 0 else {
                        notices.append("\(name) 查询详情失败（exit \(details.exitCode)）")
                        continue
                    }
                    let current = try JSONDecoder().decode(PhysicalDeviceDetailsEnvelopeDTO.self, from: details.stdout).result
                    guard current.identifier == identifier, let destination = Self.makeDestination(current) else {
                        notices.append("\(name) 详情与原设备不符或未建立有线连接")
                        continue
                    }
                    destinations.append(destination)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    notices.append("\(name) 无法读取设备详情，\(error.localizedDescription)")
                }
            }
        }
        return (destinations, notices)
    }

    func validateSelectedDestination(_ destination: PhysicalDeviceDestination) async throws {
        let available = try await destinations().devices
        guard available.count <= 1 else { throw PhysicalDeviceAdapterError.ambiguousDevices }
        guard let current = available.first, current.id == destination.id else { throw PhysicalDeviceAdapterError.deviceUnavailable }
        guard current.developerModeEnabled, current.supportsLaunch, current.supportsProcessControl else { throw PhysicalDeviceAdapterError.capabilityUnavailable }
    }

    // CoreDevice 标识与 Instruments 的硬件 UDID 不同，录制前从同一设备详情精确转换。
    func instrumentsDeviceIdentifier(_ destination: PhysicalDeviceDestination) async throws -> String {
        let result = try await supervisor.run(spec(label: "Instruments device identity", arguments: ["devicectl", "device", "info", "details", "--device", destination.id, "--timeout", "5", "--json-output", "-", "--omit-deprecated-fields-in-json"]))
        guard result.exitCode == 0 else { throw commandError(operation: "核对抓包设备", result: result) }
        let envelope = try JSONDecoder().decode(PhysicalDeviceDetailsEnvelopeDTO.self, from: result.stdout)
        guard envelope.result.identifier == destination.id, let udid = envelope.result.properties?.hardware?.udid, !udid.isEmpty else { throw PhysicalDeviceAdapterError.deviceUnavailable }
        return udid
    }

    // 已安装开发包入口只依赖设备元数据，不假定 App 显示名等于可执行文件名。
    func captureApplications(destination: PhysicalDeviceDestination) async throws -> [(bundleID: String, name: String)] {
        let result = try await supervisor.run(spec(label: "Capture app list", arguments: ["devicectl", "device", "info", "apps", "--device", destination.id, "--timeout", "10", "--json-output", "-", "--omit-deprecated-fields-in-json"]))
        guard result.exitCode == 0 else { throw commandError(operation: "查询已安装 App", result: result) }
        let payload = try JSONDecoder().decode(PhysicalAppEnvelopeDTO.self, from: result.stdout)
        return payload.result.apps.compactMap { app in
            guard app.builtByDeveloper == true, let bundleID = app.bundleIdentifier else { return nil }
            return (bundleID: bundleID, name: app.name ?? bundleID)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // 重新查询安装目录，再用主可执行文件所在目录核对进程，排除扩展和相似名称。
    func captureProcess(bundleIdentifier: String, destination: PhysicalDeviceDestination) async throws -> PhysicalProcessIdentity {
        let result = try await supervisor.run(spec(label: "Capture app identity", arguments: ["devicectl", "device", "info", "apps", "--device", destination.id, "--bundle-id", bundleIdentifier, "--timeout", "5", "--json-output", "-", "--omit-deprecated-fields-in-json"]))
        guard result.exitCode == 0 else { throw commandError(operation: "查询抓包 App", result: result) }
        let apps = try JSONDecoder().decode(PhysicalAppEnvelopeDTO.self, from: result.stdout).result.apps.filter { $0.bundleIdentifier == bundleIdentifier }
        guard apps.count == 1, let app = apps.first, let url = app.url, let prefix = Self.normalizedFileURLPath(url) else { throw PhysicalDeviceAdapterError.appNotInstalled }
        guard app.builtByDeveloper == true else { throw NetworkCaptureError.message("该 App 未被设备标记为开发包，本入口仅支持开发签名 App。") }
        let candidates = try await runningProcesses(destination: destination).filter { URL(fileURLWithPath: $0.normalizedExecutablePath).deletingLastPathComponent().path == prefix }
        guard candidates.count <= 1 else { throw PhysicalDeviceAdapterError.processIdentityAmbiguous }
        guard let process = candidates.first else { throw PhysicalDeviceAdapterError.processIdentityUnavailable }
        return process
    }

    func installedApplication(bundleIdentifier: String, executableName: String, destination: PhysicalDeviceDestination) async throws -> PhysicalInstalledApplication {
        let result = try await supervisor.run(spec(label: "Physical app query", arguments: ["devicectl", "device", "info", "apps", "--device", destination.id, "--bundle-id", bundleIdentifier, "--timeout", "5", "--json-output", "-", "--omit-deprecated-fields-in-json"]))
        guard result.exitCode == 0 else { throw commandError(operation: "查询真机 App", result: result) }
        guard let payload = try? JSONDecoder().decode(PhysicalAppEnvelopeDTO.self, from: result.stdout) else { throw PhysicalDeviceAdapterError.commandFailed(operation: "解析真机 App JSON", exitCode: result.exitCode) }
        let matches = payload.result.apps.filter { $0.bundleIdentifier == bundleIdentifier }
        guard !matches.isEmpty else { throw PhysicalDeviceAdapterError.appNotInstalled }
        guard matches.count == 1, let app = matches.first, let url = app.url, let prefix = Self.normalizedFileURLPath(url), let executablePath = Self.installedExecutablePath(prefix: prefix, executableName: executableName) else { throw PhysicalDeviceAdapterError.appAmbiguous }
        return PhysicalInstalledApplication(bundleIdentifier: bundleIdentifier, version: app.version ?? "", buildVersion: app.bundleVersion ?? "", installedURLPrefix: prefix, installedExecutablePath: executablePath)
    }

    // 用户发起新的 Run 时，安全停止唯一且路径精确匹配的旧 App 进程。
    func stopExistingApplicationIfRunning(application: PhysicalInstalledApplication, destination: PhysicalDeviceDestination, launchGeneration: Int, terminateJSONURL: URL) async throws {
        let process: PhysicalProcessIdentity
        do {
            process = try await processIdentity(application: application, destination: destination)
        } catch PhysicalDeviceAdapterError.processIdentityUnavailable {
            return
        }
        let ownership = PhysicalAppOwnership(deviceID: destination.id, bundleIdentifier: application.bundleIdentifier, installedAppURLPrefix: application.installedURLPrefix, installedExecutablePath: application.installedExecutablePath, process: process, launchGeneration: launchGeneration)
        try await stop(ownership: ownership, terminateJSONURL: terminateJSONURL)
    }

    func processIdentity(application: PhysicalInstalledApplication, destination: PhysicalDeviceDestination) async throws -> PhysicalProcessIdentity {
        let processes = try await runningProcesses(destination: destination)
        let candidates = processes.filter { $0.normalizedExecutablePath == application.installedExecutablePath }
        guard candidates.count <= 1 else { throw PhysicalDeviceAdapterError.processIdentityAmbiguous }
        guard let process = candidates.first else { throw PhysicalDeviceAdapterError.processIdentityUnavailable }
        return process
    }

    func ownershipState(_ ownership: PhysicalAppOwnership) async throws -> PhysicalOwnershipState {
        let destination = PhysicalDeviceDestination(id: ownership.deviceID, name: "Physical iOS Device", modelName: nil, systemVersion: nil, supportsLaunch: true, supportsProcessControl: true, developerModeEnabled: true)
        let processes = try await runningProcesses(destination: destination)
        let executableCandidates = processes.filter { $0.normalizedExecutablePath == ownership.installedExecutablePath }
        if executableCandidates.count > 1 { throw PhysicalDeviceAdapterError.processIdentityAmbiguous }
        if let candidate = executableCandidates.first {
            return candidate == ownership.process ? .owned : .lost
        }
        if processes.contains(where: { $0.processIdentifier == ownership.process.processIdentifier }) { return .lost }
        return .absent
    }

    func launchConsoleSpec(bundleIdentifier: String, destination: PhysicalDeviceDestination, jsonURL: URL, executionID: ExecutionID, waitForDebugger: Bool = false) -> CommandSpec {
        // --quiet 仅抑制 devicectl 自身的状态文本，App 的 stdout 与 stderr 仍由独立管道完整桥接。
        var arguments = ["devicectl", "--quiet", "device", "process", "launch", "--device", destination.id, "--console", "--json-output", jsonURL.path, "--omit-deprecated-fields-in-json"]
        if waitForDebugger {
            arguments.append("--start-stopped")
        }
        arguments.append(bundleIdentifier)
        return spec(id: executionID, label: "Physical console", arguments: arguments)
    }

    func crashFiles(executableName: String, destination: PhysicalDeviceDestination) async throws -> [PhysicalCrashFile] {
        let arguments = ["devicectl", "device", "info", "files", "--device", destination.id, "--domain-type", "systemCrashLogs", "--no-recurse", "--search=\(executableName)", "--timeout", "5", "--json-output", "-", "--omit-deprecated-fields-in-json"]
        let result = try await supervisor.run(spec(label: "Device crash reports", arguments: arguments))
        guard result.exitCode == 0 else {
            throw commandError(operation: "查询真机崩溃报告", result: result)
        }
        let payload = try JSONDecoder().decode(PhysicalCrashFilesEnvelope.self, from: result.stdout).result
        guard payload.deviceIdentifier.caseInsensitiveCompare(destination.id) == .orderedSame else {
            throw PhysicalDeviceAdapterError.deviceUnavailable
        }
        return payload.files
    }

    func copyCrashFile(named name: String, from destination: PhysicalDeviceDestination, to url: URL) async throws {
        let arguments = ["devicectl", "device", "copy", "from", "--device", destination.id, "--domain-type", "systemCrashLogs", "--source=\(name)", "--destination", url.path, "--timeout", "5", "--quiet"]
        let result = try await supervisor.run(spec(label: "Download crash report", arguments: arguments))
        guard result.exitCode == 0 else {
            throw commandError(operation: "下载真机崩溃报告", result: result)
        }
    }

    // 使用 Xcode 26.5 devicectl 将已签名的 iphoneos App 安装到当前唯一真机。
    func install(application: BuiltApplication, destination: PhysicalDeviceDestination, jsonURL: URL, executionID: ExecutionID, onChunk: @escaping @Sendable (CommandChunk) -> Void) async throws {
        let arguments = ["devicectl", "device", "install", "app", "--device", destination.id, "--timeout", "300", "--json-output", jsonURL.path, "--omit-deprecated-fields-in-json", application.url.path]
        let result = try await supervisor.run(spec(id: executionID, label: "Physical install", arguments: arguments), onChunk: onChunk)
        guard result.exitCode == 0 else { throw commandError(operation: "安装真机 App", result: result) }
        guard let data = try? Data(contentsOf: jsonURL), let envelope = try? JSONDecoder().decode(PhysicalInstallEnvelopeDTO.self, from: data), envelope.result != nil else { throw PhysicalDeviceAdapterError.commandFailed(operation: "解析真机安装 JSON", exitCode: result.exitCode) }
    }

    func stop(ownership: PhysicalAppOwnership, terminateJSONURL: URL) async throws {
        switch try await ownershipState(ownership) {
        case .absent: return
        case .lost: throw PhysicalDeviceAdapterError.ownershipLost
        case .owned: break
        }
        try await terminate(ownership: ownership, jsonURL: terminateJSONURL, kill: false)
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(250))
            switch try await ownershipState(ownership) {
            case .absent: return
            case .lost: throw PhysicalDeviceAdapterError.ownershipLost
            case .owned: continue
            }
        }
        guard try await ownershipState(ownership) == .owned else { return }
        try await terminate(ownership: ownership, jsonURL: terminateJSONURL.deletingLastPathComponent().appendingPathComponent("Terminate-Kill.json"), kill: true)
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(250))
            switch try await ownershipState(ownership) {
            case .absent: return
            case .lost: throw PhysicalDeviceAdapterError.ownershipLost
            case .owned: continue
            }
        }
        throw PhysicalDeviceAdapterError.processDidNotStop
    }

    private func terminate(ownership: PhysicalAppOwnership, jsonURL: URL, kill: Bool) async throws {
        var arguments = ["devicectl", "device", "process", "terminate", "--device", ownership.deviceID, "--pid", String(ownership.process.processIdentifier), "--timeout", "5", "--json-output", jsonURL.path, "--omit-deprecated-fields-in-json"]
        if kill { arguments.append("--kill") }
        let result = try await supervisor.run(spec(label: kill ? "Physical kill" : "Physical terminate", arguments: arguments))
        guard result.exitCode == 0 else { throw commandError(operation: kill ? "强制停止真机 App" : "停止真机 App", result: result) }
        guard let data = try? Data(contentsOf: jsonURL), let envelope = try? JSONDecoder().decode(PhysicalTerminateEnvelopeDTO.self, from: data), envelope.result != nil else { throw PhysicalDeviceAdapterError.commandFailed(operation: "解析真机停止 JSON", exitCode: result.exitCode) }
    }

    private func runningProcesses(destination: PhysicalDeviceDestination) async throws -> [PhysicalProcessIdentity] {
        let result = try await supervisor.run(spec(label: "Physical process query", arguments: ["devicectl", "device", "info", "processes", "--device", destination.id, "--timeout", "5", "--json-output", "-", "--omit-deprecated-fields-in-json"]))
        guard result.exitCode == 0 else { throw commandError(operation: "查询真机进程", result: result) }
        guard let payload = try? JSONDecoder().decode(PhysicalProcessEnvelopeDTO.self, from: result.stdout) else { throw PhysicalDeviceAdapterError.commandFailed(operation: "解析真机进程 JSON", exitCode: result.exitCode) }
        return payload.result.runningProcesses.compactMap { process in
            guard let processIdentifier = process.processIdentifier, processIdentifier > 0, let executable = process.executable, let normalized = Self.normalizedFileURLPath(executable) else { return nil }
            return PhysicalProcessIdentity(processIdentifier: processIdentifier, executable: executable, normalizedExecutablePath: normalized)
        }
    }

    private func spec(id: ExecutionID = ExecutionID(), label: String, arguments: [String]) -> CommandSpec {
        CommandSpec(id: id, label: label, executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments, environment: CommandEnvironment.make(), currentDirectoryURL: nil)
    }

    private func commandError(operation: String, result: CommandResult) -> PhysicalDeviceAdapterError {
        PhysicalDeviceAdapterError.commandFailed(operation: operation, exitCode: result.exitCode)
    }

    private static func makeDestination(_ device: PhysicalDeviceDTO) -> PhysicalDeviceDestination? {
        guard device.isWiredIOSDevice, let identifier = device.identifier, !identifier.isEmpty,
              let properties = device.properties, properties.connection?.state?.lowercased() == "connected" else {
            return nil
        }
        let capabilities = (device.capabilities ?? []).compactMap { capability -> String? in
            let value = [capability.featureIdentifier, capability.name].compactMap { $0 }.joined(separator: " ").lowercased()
            return value.isEmpty ? nil : value
        }
        let supportsLaunch = capabilities.contains { $0.contains("launch") && $0.contains("application") }
        let supportsProcessControl = capabilities.contains { $0.contains("process") && $0.contains("control") }
        // 优先与 Xcode 一致地显示用户设备名，字段缺失时再退回型号和旧 schema。
        let name = properties.state?.name ?? properties.hardware?.marketingName ?? properties.device?.name ?? device.name ?? "Physical iOS Device"
        // 型号与系统版本来自同一设备快照，不用工具链版本代替手机系统版本。
        return PhysicalDeviceDestination(id: identifier, name: name, modelName: properties.hardware?.marketingName, systemVersion: properties.software?.osVersionNumber?.stringValue, supportsLaunch: supportsLaunch, supportsProcessControl: supportsProcessControl, developerModeEnabled: properties.state?.developerModeStatus?.enabled == true)
    }

    private static func normalizedFileURLPath(_ value: String) -> String? {
        guard let url = URL(string: value), url.isFileURL else { return nil }
        let path = url.path
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private static func installedExecutablePath(prefix: String, executableName: String) -> String? {
        guard !executableName.isEmpty, executableName != ".", executableName != "..", !executableName.contains("/") else { return nil }
        return prefix + "/" + executableName
    }
}
