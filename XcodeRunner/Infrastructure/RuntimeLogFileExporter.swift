import Foundation

// 日志保存采集时的设备和应用，导出不读取之后切换的运行配置。
struct RuntimeLogFileOrigin: Codable, Hashable, Sendable {
    enum Platform: String, Codable, Sendable {
        case android
        case physical
    }

    let platform: Platform
    let deviceID: String
    let bundleIdentifier: String

    init?(destination: RunDestination, bundleIdentifier: String) {
        self.bundleIdentifier = bundleIdentifier
        switch destination {
        case let .android(device):
            platform = .android
            deviceID = device.serial
        case .simulator:
            return nil
        case let .physical(device):
            platform = .physical
            deviceID = device.id
        }
    }
}

// 只在右键或点击时解析当前行；UTF-16 范围与 TextKit 的字符命中一致。
struct RuntimeLogFileReference {
    let range: NSRange
    let path: String

    private static let pattern = try! NSRegularExpression(pattern: #""((?:file://|/)[^"\r\n]+)"|'((?:file://|/)[^'\r\n]+)'|https?://[^\s<>"']+|((?:file://|(?<![A-Za-z0-9_/])/)[^\s<>"']+)"#)

    static func references(in text: String) -> [RuntimeLogFileReference] {
        let source = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { match in
            guard let group = (1...3).first(where: { match.range(at: $0).location != NSNotFound }) else {
                return nil
            }
            var range = match.range(at: group)
            if group == 3 {
                let punctuation = CharacterSet(charactersIn: ".,;:)]}，。；）】")
                while range.length > 0, let scalar = UnicodeScalar(source.character(at: NSMaxRange(range) - 1)), punctuation.contains(scalar) {
                    range.length -= 1
                }
            }
            let value = source.substring(with: range)
            let path: String
            if value.hasPrefix("file://") {
                guard let url = URL(string: value), url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else {
                    return nil
                }
                path = url.path
            } else {
                path = value
            }
            guard path.hasPrefix("/"), path != "/", !path.contains("\0") else {
                return nil
            }
            return RuntimeLogFileReference(range: range, path: path)
        }
    }
}

struct RuntimeLogFileExportError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// 文件或目录先写入独立暂存目录，完整成功后再无覆盖地移动到下载目录。
actor RuntimeLogFileExporter {
    private let supervisor = CommandSupervisor()

    func export(path: String, origin: RuntimeLogFileOrigin) async throws -> URL {
        // 目录路径允许尾随分隔符；去除后仍拒绝根目录和向上跳转。
        var path = path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        guard path.hasPrefix("/"), !path.split(separator: "/").contains(".."), path.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw RuntimeLogFileExportError(message: "请导出有效的绝对文件或目录路径。")
        }
        let manager = FileManager.default
        let downloads = try manager.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let staging = downloads.appendingPathComponent(".xcode-runner-export-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        let filename = URL(fileURLWithPath: path).lastPathComponent
        let received = staging.appendingPathComponent(filename)
        switch origin.platform {
        case .android:
            try await receiveAndroid(path: path, origin: origin, destination: received)
        case .physical:
            try await receivePhysical(path: path, origin: origin, destination: received, staging: staging)
        }
        try Task.checkCancellation()
        try Self.requireExportableItem(received, allowDirectory: origin.platform == .android)
        return try Self.moveToDownloads(received, downloads: downloads, filename: filename)
    }

    // Android 优先直接 pull 文件或目录；私有路径由 debuggable 应用的 run-as 读取。
    private func receiveAndroid(path: String, origin: RuntimeLogFileOrigin, destination: URL) async throws {
        let adb = AndroidAdapter.sdkURL.appendingPathComponent("platform-tools/adb")
        let check = "test -r \(Self.quote(path)) && { test -f \(Self.quote(path)) || test -d \(Self.quote(path)); }"
        let probe = try await run(executable: adb, arguments: ["-s", origin.deviceID, "shell", check], allowFailure: true)
        if probe.exitCode == 0 {
            let pull = try await run(executable: adb, arguments: ["-s", origin.deviceID, "pull", path, destination.path], allowFailure: true)
            if pull.exitCode == 0 {
                return
            }
            try? FileManager.default.removeItem(at: destination)
        }
        // 私有目录按目录内容打包，避免 cat 读取目录；归档保留在本次暂存目录内。
        let directoryCheck = "test -d \(Self.quote(path)) && test -r \(Self.quote(path)) && test -x \(Self.quote(path))"
        let directoryProbeCommand = "run-as \(Self.quote(origin.bundleIdentifier)) sh -c \(Self.quote(directoryCheck))"
        let directoryProbe = try await run(executable: adb, arguments: ["-s", origin.deviceID, "shell", directoryProbeCommand], allowFailure: true)
        let isDirectory = directoryProbe.exitCode == 0
        let output = isDirectory ? destination.appendingPathExtension("tar") : destination
        let read = isDirectory ? "exec tar -C \(Self.quote(path)) -cf - ." : "exec cat \(Self.quote(path))"
        let command = "run-as \(Self.quote(origin.bundleIdentifier)) sh -c \(Self.quote(check + " && " + read))"
        // shell -T 保持二进制原样并传播远端退出码；exec-out 会把文件不存在误报为成功。
        // 本地重定向模板固定，所有动态内容经位置参数传递，二进制不进入日志缓冲或文本解码。
        _ = try await run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exec \"$1\" -s \"$2\" shell -T \"$3\" > \"$4\"", "log-file-export", adb.path, origin.deviceID, command, output.path])
        if isDirectory {
            // 完整收到归档后再展开，失败时由导出入口统一清理暂存内容。
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            _ = try await run(executable: URL(fileURLWithPath: "/usr/bin/tar"), arguments: ["-xf", output.path, "-C", destination.path])
        }
    }

    // 真机仅访问对应 Bundle ID 的数据容器，先检查元数据以拒绝目录和符号链接。
    private func receivePhysical(path: String, origin: RuntimeLogFileOrigin, destination: URL, staging: URL) async throws {
        let relative = try Self.sandboxRelativePath(path)
        let parent = (relative as NSString).deletingLastPathComponent
        let metadata = staging.appendingPathComponent("metadata.json")
        let domain = ["--device", origin.deviceID, "--domain-type", "appDataContainer", "--domain-identifier", origin.bundleIdentifier]
        _ = try await run(arguments: ["devicectl", "device", "info", "files"] + domain + ["--subdirectory", parent.isEmpty ? "." : parent, "--no-recurse", "--json-output", metadata.path, "--quiet", "--timeout", "30"])
        let listing = try JSONDecoder().decode(PhysicalFileListing.self, from: Data(contentsOf: metadata))
        try FileManager.default.removeItem(at: metadata)
        guard let file = listing.result.files.first(where: { $0.name == (relative as NSString).lastPathComponent }), !file.resources.isDirectory, !file.resources.isSymbolicLink, file.resources.isReadable else {
            throw RuntimeLogFileExportError(message: "文件不存在、不是普通文件或设备不允许读取：\(path)")
        }
        _ = try await run(arguments: ["devicectl", "device", "copy", "from"] + domain + ["--source", relative, "--destination", destination.path, "--quiet", "--timeout", "120"])
    }

    // iOS 日志中的完整沙盒路径转换为容器内路径，不接受系统目录或向上跳转。
    private static func sandboxRelativePath(_ path: String) throws -> String {
        let normalized = path.hasPrefix("/private/") ? String(path.dropFirst(8)) : path
        let prefix = "/var/mobile/Containers/Data/Application/"
        guard normalized.hasPrefix(prefix) else {
            throw RuntimeLogFileExportError(message: "仅支持应用数据沙盒中的文件路径。")
        }
        let parts = normalized.dropFirst(prefix.count).split(separator: "/", maxSplits: 1)
        guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil else {
            throw RuntimeLogFileExportError(message: "无法识别应用沙盒路径：\(path)")
        }
        return String(parts[1])
    }

    // Android 允许递归导出的目录，iOS 继续只接受普通文件，并拒绝符号链接。
    private static func requireExportableItem(_ url: URL, allowDirectory: Bool) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true || (allowDirectory && values.isDirectory == true) else {
            throw RuntimeLogFileExportError(message: "导出结果不是受支持的文件或目录，或为符号链接：\(url.lastPathComponent)")
        }
    }

    // moveItem 不覆盖已存在文件；并发导出与外部创建的同名文件也按序号避让。
    private static func moveToDownloads(_ source: URL, downloads: URL, filename: String) throws -> URL {
        let original = URL(fileURLWithPath: filename)
        let suffix = original.pathExtension
        let stem = suffix.isEmpty ? filename : original.deletingPathExtension().lastPathComponent
        var number = 0
        while true {
            let name = number == 0 ? filename : stem + " (\(number))" + (suffix.isEmpty ? "" : "." + suffix)
            let target = downloads.appendingPathComponent(name)
            do {
                try FileManager.default.moveItem(at: source, to: target)
                return target
            } catch {
                guard (error as? CocoaError)?.code == .fileWriteFileExists || FileManager.default.fileExists(atPath: target.path) else {
                    throw error
                }
                number += 1
            }
        }
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // 独立的命令句柄与超时不停止应用、不影响构建或日志采集。
    private func run(executable: URL = URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: [String], allowFailure: Bool = false) async throws -> CommandResult {
        let spec = CommandSpec(id: ExecutionID(), label: "导出日志中的文件", executableURL: executable, arguments: arguments, environment: CommandEnvironment.make(), currentDirectoryURL: nil)
        let result = try await withThrowingTaskGroup(of: CommandResult.self) { group in
            group.addTask { try await self.supervisor.run(spec) }
            group.addTask {
                try await Task.sleep(for: .seconds(125))
                throw RuntimeLogFileExportError(message: "文件导出超时，请检查来源设备连接。")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        try Task.checkCancellation()
        guard allowFailure || result.exitCode == 0 else {
            let details = String((result.stderrText + result.stdoutText).suffix(2_000)).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RuntimeLogFileExportError(message: "文件导出失败，请检查设备连接、文件是否存在及读取权限。\n\(details)")
        }
        return result
    }

    private struct PhysicalFileListing: Decodable {
        let result: Result
        struct Result: Decodable {
            let files: [File]
        }
        struct File: Decodable {
            let name: String
            let resources: Resources
        }
        struct Resources: Decodable {
            let isDirectory: Bool
            let isSymbolicLink: Bool
            let isReadable: Bool
        }
    }
}
