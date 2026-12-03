import Foundation
import Darwin

// MARK: - Project inspection errors

enum ProjectInspectionError: LocalizedError {
    case metadataFailed(String)
    case malformedMetadata
    case noRunnableApplication
    case ambiguousRunnableApplication
    case invalidArtifact(String)

    var errorDescription: String? {
        switch self {
        case let .metadataFailed(message):
            return message
        case .malformedMetadata:
            return "Xcode 返回了无法识别的工程元数据。"
        case .noRunnableApplication:
            return "当前 Scheme 没有唯一可运行的 iOS App。"
        case .ambiguousRunnableApplication:
            return "当前 Scheme 对应多个 App 产物，已拒绝猜测。"
        case let .invalidArtifact(message):
            return message
        }
    }
}

// MARK: - Xcode metadata DTOs

private struct ContainerMetadataDTO: Decodable {
    let name: String
    let targets: [String]?
    let configurations: [String]?
    let schemes: [String]
}

private struct MetadataEnvelopeDTO: Decodable {
    let project: ContainerMetadataDTO?
    let workspace: ContainerMetadataDTO?
}

private struct BuildSettingsRowDTO: Decodable {
    let target: String
    let buildSettings: [String: String]
}

// MARK: - Xcode project inspector

actor ProjectInspector {
    private let supervisor: CommandSupervisor

    init(supervisor: CommandSupervisor) {
        self.supervisor = supervisor
    }

    func loadMetadata(for container: ProjectContainer) async throws -> ProjectMetadata {
        let envelope = try await loadMetadataEnvelope(xcodebuildArguments: container.xcodebuildArguments, currentDirectoryURL: container.url.deletingLastPathComponent())
        if let project = envelope.project, let configurations = project.configurations, let targets = project.targets {
            return ProjectMetadata(name: project.name, schemes: XcodeSchemeMenu.visibleSchemes(project.schemes, in: container.url), configurations: configurations.sorted(), targets: targets.sorted())
        }
        guard container.kind == .workspace, let workspace = envelope.workspace else { throw ProjectInspectionError.malformedMetadata }

        // Xcode 26.5 的 workspace JSON 不包含 Configuration 与 Target；从同名业务 project 补齐，拒绝猜测 Pods 或其他工程。
        let projectURL = container.url.deletingLastPathComponent().appendingPathComponent("\(workspace.name).xcodeproj", isDirectory: true)
        guard FileManager.default.fileExists(atPath: projectURL.path) else { throw ProjectInspectionError.metadataFailed("Workspace 缺少可唯一关联的同名 Xcode Project。") }
        let projectEnvelope = try await loadMetadataEnvelope(xcodebuildArguments: ["-project", projectURL.path], currentDirectoryURL: projectURL.deletingLastPathComponent())
        guard let project = projectEnvelope.project, let configurations = project.configurations, let targets = project.targets else { throw ProjectInspectionError.malformedMetadata }
        return ProjectMetadata(name: workspace.name, schemes: XcodeSchemeMenu.visibleSchemes(workspace.schemes, in: container.url), configurations: configurations.sorted(), targets: targets.sorted())
    }

    // 统一执行元数据命令，并保留 Xcode stderr 的真实失败信息。
    private func loadMetadataEnvelope(xcodebuildArguments: [String], currentDirectoryURL: URL) async throws -> MetadataEnvelopeDTO {
        let arguments = ["xcodebuild"] + xcodebuildArguments + ["-list", "-json"]
        let spec = CommandSpec(id: ExecutionID(), label: "Project metadata", executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments, environment: CommandEnvironment.make(), currentDirectoryURL: currentDirectoryURL)
        let result = try await supervisor.run(spec)
        guard result.exitCode == 0 else { throw ProjectInspectionError.metadataFailed(Self.failureMessage(stderr: result.stderrText, fallback: "工程元数据读取失败（exit \(result.exitCode)）。")) }
        guard let envelope = try? JSONDecoder().decode(MetadataEnvelopeDTO.self, from: result.stdout) else { throw ProjectInspectionError.malformedMetadata }
        return envelope
    }

    func loadBuildSettings(for container: ProjectContainer, scheme: String, configuration: String, destination: SimulatorDestination) async throws -> BuildSettings {
        let destinationValue = "platform=iOS Simulator,id=\(destination.id)"
        return try await loadBuildSettings(for: container, scheme: scheme, configuration: configuration, destinationValue: destinationValue, expectedPlatformName: "iphonesimulator")
    }

    // 真机 Build Settings 必须绑定当前选中设备，确保 Xcode 使用 iphoneos 与工程现有签名配置。
    func loadBuildSettings(for container: ProjectContainer, scheme: String, configuration: String, destination: PhysicalDeviceDestination) async throws -> BuildSettings {
        let destinationValue = "platform=iOS,id=\(destination.id)"
        return try await loadBuildSettings(for: container, scheme: scheme, configuration: configuration, destinationValue: destinationValue, expectedPlatformName: "iphoneos")
    }

    // 从实际 Build Settings 定位工程缓存，拒绝按名称猜测 DerivedData 目录。
    func derivedDataDirectory(for container: ProjectContainer, scheme: String, configuration: String, platform: String) async throws -> URL {
        let arguments = ["xcodebuild"] + container.xcodebuildArguments + ["-scheme", scheme, "-configuration", configuration, "-destination", "generic/platform=\(platform)", "-showBuildSettings", "-json", "CODE_SIGNING_ALLOWED=NO"]
        let spec = CommandSpec(id: ExecutionID(), label: "定位 DerivedData", executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments, environment: CommandEnvironment.make(), currentDirectoryURL: container.url.deletingLastPathComponent())
        let result = try await supervisor.run(spec)
        try Task.checkCancellation()
        guard result.exitCode == 0 else {
            throw ProjectInspectionError.metadataFailed(Self.failureMessage(stderr: result.stderrText, fallback: "无法读取工程的构建缓存位置。"))
        }
        let rows = try JSONDecoder().decode([BuildSettingsRowDTO].self, from: result.stdout)
        var candidates = Set<URL>()
        for row in rows {
            for key in ["BUILD_DIR", "OBJROOT"] {
                guard let path = row.buildSettings[key], path.hasPrefix("/") else {
                    continue
                }
                let build = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.deletingLastPathComponent()
                if build.lastPathComponent == "Build" {
                    candidates.insert(build.deletingLastPathComponent().resolvingSymlinksInPath())
                }
            }
        }
        let matches = candidates.filter { (try? validateDerivedData($0, for: container)) != nil }
        guard matches.count == 1, let directory = matches.first else {
            throw ProjectInspectionError.metadataFailed("无法安全确认当前工程唯一的 DerivedData；未删除缓存。自定义构建目录可先使用标准 Clean。")
        }
        return directory
    }

    // 删除前复验目录类型、用户和 workspace 归属，不清除共享全局缓存或源码父目录。
    func clearDerivedData(_ directory: URL, for container: ProjectContainer) throws {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return
        }
        try validateDerivedData(directory, for: container)
        do {
            // 整体移走缓存，避免逐项删除活动索引；保留废纸篓恢复入口。
            try FileManager.default.trashItem(at: directory, resultingItemURL: nil)
        } catch {
            // 保留具体失败路径与底层文件错误，避免笼统的权限提示掩盖原因。
            let failure = error as NSError
            let path = failure.userInfo[NSFilePathErrorKey] as? String ?? directory.path
            let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError
            throw ProjectInspectionError.metadataFailed("DerivedData 清理失败：\(path)\n\(failure.domain) \(failure.code)：\(failure.localizedDescription)\n\(underlying.map { "\($0.domain) \($0.code)：\($0.localizedDescription)" } ?? "")")
        }
    }

    private func validateDerivedData(_ directory: URL, for container: ProjectContainer) throws {
        let path = directory.standardizedFileURL
        let source = container.url.deletingLastPathComponent().resolvingSymlinksInPath()
        let defaultRoot = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true).resolvingSymlinksInPath()
        let pattern = "^" + NSRegularExpression.escapedPattern(for: container.displayName) + "-[a-z]{28}$"
        let isDefaultCache = path.deletingLastPathComponent() == defaultRoot && path.lastPathComponent.range(of: pattern, options: .regularExpression) != nil
        // 从当前 Build Settings 得到的标准缓存路径尚不存在时，无需删除任何内容。
        if !FileManager.default.fileExists(atPath: path.path) {
            guard isDefaultCache else {
                throw ProjectInspectionError.metadataFailed("无法核对自定义缓存位置，请先使用标准 Clean。")
            }
            return
        }
        let values = try path.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        guard values.isDirectory == true, values.isSymbolicLink != true, path.resolvingSymlinksInPath() == path, path.path != "/", path != source, !source.path.hasPrefix(path.path + "/"), (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
            throw ProjectInspectionError.metadataFailed("拒绝清除未通过路径或归属校验的 DerivedData：\(path.path)")
        }
        let infoURL = path.appendingPathComponent("info.plist")
        // Xcode 查询在空缓存下只创建 Build/Logs；限定标准根目录、当前工程名和缓存哈希。
        if !FileManager.default.fileExists(atPath: infoURL.path) {
            guard isDefaultCache else {
                throw ProjectInspectionError.metadataFailed("DerivedData 缺少工程归属记录，未清理自定义缓存。")
            }
            return
        }
        let data = try Data(contentsOf: infoURL)
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard let workspace = info?["WorkspacePath"] as? String else {
            throw ProjectInspectionError.metadataFailed("DerivedData 缺少工程归属记录，未删除缓存。")
        }
        let owner = URL(fileURLWithPath: workspace).resolvingSymlinksInPath()
        let project = container.url.resolvingSymlinksInPath()
        guard owner == project || (container.kind == .project && owner == project.appendingPathComponent("project.xcworkspace")) else {
            throw ProjectInspectionError.metadataFailed("DerivedData 不属于当前工程，未删除缓存。")
        }
    }

    private func loadBuildSettings(for container: ProjectContainer, scheme: String, configuration: String, destinationValue: String, expectedPlatformName: String) async throws -> BuildSettings {
        let arguments = ["xcodebuild"] + container.xcodebuildArguments + ["-scheme", scheme, "-configuration", configuration, "-destination", destinationValue, "-showBuildSettings", "-json"]
        let spec = CommandSpec(id: ExecutionID(), label: "Build settings", executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments, environment: CommandEnvironment.make(), currentDirectoryURL: container.url.deletingLastPathComponent())
        let result = try await supervisor.run(spec)
        guard result.exitCode == 0 else { throw ProjectInspectionError.metadataFailed(Self.failureMessage(stderr: result.stderrText, fallback: "Build Settings 读取失败（exit \(result.exitCode)）。")) }
        guard let rows = try? JSONDecoder().decode([BuildSettingsRowDTO].self, from: result.stdout) else { throw ProjectInspectionError.malformedMetadata }

        let row = try Self.selectApplicationRow(from: rows, scheme: scheme, expectedPlatformName: expectedPlatformName)

        // EXECUTABLE_NAME 与 Bundle ID 一起用于核对设备上已安装的主进程。
        let values = row.buildSettings
        guard let executableName = values["EXECUTABLE_NAME"], !executableName.isEmpty, let productName = values["PRODUCT_NAME"], let wrapperName = values["WRAPPER_NAME"], let wrapperExtension = values["WRAPPER_EXTENSION"], let platformName = values["PLATFORM_NAME"], let supportedPlatforms = values["SUPPORTED_PLATFORMS"], let targetBuildDirectory = values["TARGET_BUILD_DIR"], let bundleIdentifier = values["PRODUCT_BUNDLE_IDENTIFIER"] else { throw ProjectInspectionError.malformedMetadata }
        return BuildSettings(executableName: executableName, targetName: row.target, productName: productName, wrapperName: wrapperName, wrapperExtension: wrapperExtension, platformName: platformName, supportedPlatforms: supportedPlatforms, targetBuildDirectory: URL(fileURLWithPath: targetBuildDirectory, isDirectory: true), bundleIdentifier: bundleIdentifier)
    }

    func verifyArtifact(from settings: BuildSettings) throws -> BuiltApplication {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: settings.appURL.path, isDirectory: &isDirectory), isDirectory.boolValue else { throw ProjectInspectionError.invalidArtifact("构建成功，但预期 App 产物不存在。") }
        let infoURL = settings.appURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoURL), let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil), let info = object as? [String: Any] else { throw ProjectInspectionError.invalidArtifact("无法读取构建产物 Info.plist。") }
        guard let bundleIdentifier = info["CFBundleIdentifier"] as? String, bundleIdentifier == settings.bundleIdentifier else { throw ProjectInspectionError.invalidArtifact("构建产物 Bundle ID 与 Build Settings 不一致。") }
        guard let executable = info["CFBundleExecutable"] as? String, fileManager.isExecutableFile(atPath: settings.appURL.appendingPathComponent(executable).path) else { throw ProjectInspectionError.invalidArtifact("构建产物缺少可执行文件。") }
        let supportedPlatforms = info["CFBundleSupportedPlatforms"] as? [String] ?? []
        let requiredPlatform = settings.platformName == "iphoneos" ? "iPhoneOS" : "iPhoneSimulator"
        guard supportedPlatforms.contains(requiredPlatform) else { throw ProjectInspectionError.invalidArtifact("构建产物平台与所选运行目标不一致。") }
        return BuiltApplication(url: settings.appURL, bundleIdentifier: bundleIdentifier, executableName: executable, version: info["CFBundleShortVersionString"] as? String ?? "", buildVersion: info["CFBundleVersion"] as? String ?? "")
    }

    private static func failureMessage(stderr: String, fallback: String) -> String {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        return String(trimmed.prefix(1_500))
    }

    private static func selectApplicationRow(from rows: [BuildSettingsRowDTO], scheme: String, expectedPlatformName: String) throws -> BuildSettingsRowDTO {
        let applicationRows = rows.filter { row in row.buildSettings["WRAPPER_EXTENSION"] == "app" && row.buildSettings["PLATFORM_NAME"] == expectedPlatformName && (row.buildSettings["SUPPORTED_PLATFORMS"] ?? "").contains(expectedPlatformName) }
        let selectedRows = applicationRows.count == 1 ? applicationRows : applicationRows.filter { $0.target == scheme || $0.buildSettings["TARGET_NAME"] == scheme }
        guard !selectedRows.isEmpty else { throw ProjectInspectionError.noRunnableApplication }
        guard selectedRows.count == 1, let row = selectedRows.first else { throw ProjectInspectionError.ambiguousRunnableApplication }
        return row
    }
}

// MARK: - Xcode 菜单展示；CLI 仍决定 Scheme 是否存在，只读当前用户的隐藏与排序设置。
enum XcodeSchemeMenu {
    private struct State { let shown: Bool; let order: Int? }

    static func visibleSchemes(_ schemes: [String], in container: URL) -> [String] {
        var states: [String: [State]] = [:]
        var visited: Set<URL> = []
        func collect(_ url: URL) {
            let url = url.standardizedFileURL.resolvingSymlinksInPath()
            guard visited.insert(url).inserted else { return }
            let management = url.appendingPathComponent("xcuserdata/\(NSUserName()).xcuserdatad/xcschemes/xcschememanagement.plist")
            if let entries = dictionary(at: management)?["SchemeUserState"] as? [String: [String: Any]] {
                for (key, value) in entries {
                    let suffix = key.hasSuffix(".xcscheme_^#shared#^_") ? ".xcscheme_^#shared#^_" : ".xcscheme"
                    guard key.hasSuffix(suffix) else { continue }
                    let name = String(key.dropLast(suffix.count))
                    states[name, default: []].append(State(shown: value["isShown"] as? Bool ?? true, order: value["orderHint"] as? Int))
                }
            }
            let references = url.pathExtension == "xcworkspace" ? workspaceReferences(at: url) : projectReferences(at: url)
            for reference in references { collect(reference) }
        }
        collect(container)
        // 未设置可见性时保留 CLI 项；重名容器中有可见项时不误隐藏，未知顺序置后并按名称排序。
        return schemes.filter { states[$0]?.contains(where: \.shown) ?? true }.sorted { lhs, rhs in
            let left = states[lhs]?.filter(\.shown).compactMap(\.order).min() ?? Int.max
            let right = states[rhs]?.filter(\.shown).compactMap(\.order).min() ?? Int.max
            return left == right ? lhs.localizedStandardCompare(rhs) == .orderedAscending : left < right
        }
    }

    // 只解析工程引用，不扫描整个磁盘或其他用户的 xcuserdata；无效配置保留 CLI 回退。
    private static func dictionary(at url: URL) -> [String: Any]? { guard let data = try? Data(contentsOf: url), let value = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else { return nil }; return value as? [String: Any] }
    private static func pathURL(_ path: String, relativeTo base: URL) -> URL? { guard !path.contains("$("), !path.contains("${") else { return nil }; return (path.hasPrefix("/") ? URL(fileURLWithPath: path) : base.appendingPathComponent(path)).standardizedFileURL }

    // Workspace 的 Group 会改变 group: 引用基准；container: 始终相对于当前 workspace 所在目录。
    static func workspaceReferences(at url: URL) -> [URL] {
        guard let document = try? XMLDocument(contentsOf: url.appendingPathComponent("contents.xcworkspacedata"), options: [.nodeLoadExternalEntitiesNever]), let root = document.rootElement() else { return [] }
        let containerDirectory = url.deletingLastPathComponent()
        var references: [URL] = []
        func resolve(_ location: String, base: URL) -> URL? {
            guard let colon = location.firstIndex(of: ":") else { return nil }
            let path = String(location[location.index(after: colon)...])
            switch location[..<colon] { case "group": return pathURL(path, relativeTo: base); case "container": return pathURL(path, relativeTo: containerDirectory); case "absolute": return path.hasPrefix("/") ? URL(fileURLWithPath: path) : nil; default: return nil }
        }
        func visit(_ element: XMLElement, base: URL) {
            let location = element.attribute(forName: "location")?.stringValue
            let resolved = location.flatMap { resolve($0, base: base) }
            if element.name == "FileRef", let reference = resolved, ["xcodeproj", "xcworkspace"].contains(reference.pathExtension) { references.append(reference) }
            if element.name == "Group", location != nil, resolved == nil { return }
            let childBase = element.name == "Group" ? resolved ?? base : base
            for child in element.children ?? [] { if let child = child as? XMLElement { visit(child, base: childBase) } }
        }
        visit(root, base: containerDirectory)
        return references
    }

    // Pods 聚合 project 的 projectReferences 指向独立依赖工程，必须解析 group 路径才能读取其隐藏设置。
    static func projectReferences(at url: URL) -> [URL] {
        guard url.pathExtension == "xcodeproj", let plist = dictionary(at: url.appendingPathComponent("project.pbxproj")), let objects = plist["objects"] as? [String: [String: Any]], let rootID = plist["rootObject"] as? String, let project = objects[rootID], let mainGroup = project["mainGroup"] as? String else { return [] }
        let projectRoot = pathURL(project["projectDirPath"] as? String ?? "", relativeTo: url.deletingLastPathComponent()) ?? url.deletingLastPathComponent()
        let projectIDs = Set((project["projectReferences"] as? [[String: Any]] ?? []).compactMap { $0["ProjectRef"] as? String })
        var visited: Set<String> = []
        var references: [URL] = []
        func visit(_ id: String, base: URL) {
            guard visited.insert(id).inserted, let object = objects[id] else { return }
            let path = object["path"] as? String ?? ""
            let resolved: URL?
            switch object["sourceTree"] as? String ?? "<group>" { case "<group>": resolved = pathURL(path, relativeTo: base); case "SOURCE_ROOT": resolved = pathURL(path, relativeTo: projectRoot); case "<absolute>": resolved = path.hasPrefix("/") ? URL(fileURLWithPath: path) : nil; default: resolved = nil }
            guard let resolved else { return }
            if projectIDs.contains(id), resolved.pathExtension == "xcodeproj" { references.append(resolved) }
            for child in object["children"] as? [String] ?? [] { visit(child, base: resolved) }
        }
        visit(mainGroup, base: projectRoot)
        return references
    }
}
