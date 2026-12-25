import Foundation
import SwiftUI
import CryptoKit

// 签名编辑使用工程内容快照；只替换指定配置的字段，避免重写整个 pbxproj。
struct SigningConfiguration: Identifiable, Sendable {
    let id: String
    let target: String
    let targetID: String
    let isAppOrExtension: Bool
    let name: String
    let bundle: String
    let settings: [String: String]
    var label: String { "\(target) · \(name)" }
}

struct SigningProject: Sendable {
    let url: URL
    let data: Data
    let configurations: [SigningConfiguration]
}

struct SigningIdentity: Identifiable, Sendable {
    let id: String
    let name: String
}

struct SigningProfile: Identifiable, Sendable {
    let id: String
    let name: String
    let team: String
    let teamName: String
    let application: String
    let expires: Date
    let certificates: [String]
    let isIOSDevelopment: Bool
    let devices: Set<String>

    // 只为 Run 匹配可调试的 iOS 描述文件，Archive 沿用原有检查。
    func runWarning(udid: String?) -> String? {
        if !isIOSDevelopment {
            return "不是 iOS 开发描述文件"
        }
        if let udid, !devices.contains(udid.uppercased()) {
            return "描述文件未包含当前 iPhone 的 UDID"
        }
        return nil
    }

    func unavailable(bundle: String, identities: [SigningIdentity]) -> String? {
        if expires < Date() {
            return "已过期"
        }
        if !certificates.contains(where: { hash in identities.contains(where: { $0.id == hash }) }) {
            return "本机缺少对应签名身份（证书及私钥）"
        }
        if !bundle.isEmpty && !bundle.contains("$(") && !bundle.contains("${") {
            let pattern = application.split(separator: ".", maxSplits: 1).dropFirst().joined(separator: ".")
            let matches = pattern.hasSuffix("*") ? bundle.hasPrefix(String(pattern.dropLast())) : bundle == pattern
            if !matches {
                return "Bundle ID 不匹配"
            }
        }
        return nil
    }
}

struct SigningEditError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

actor SigningEditor {
    private let supervisor = CommandSupervisor()

    // 复用 Workspace 的引用解析，只列出被引用的工程，不猜测业务 Target。
    func projects(container: ProjectContainer) throws -> [URL] {
        if container.kind == .project {
            return [container.url]
        }
        var visited: Set<URL> = []
        var projects: Set<URL> = []
        func visit(_ url: URL) {
            let url = url.standardizedFileURL
            guard visited.insert(url).inserted else { return }
            if url.pathExtension == "xcodeproj" {
                projects.insert(url)
            } else {
                for reference in XcodeSchemeMenu.workspaceReferences(at: url) {
                    visit(reference)
                }
            }
        }
        visit(container.url)
        return projects.sorted { $0.path < $1.path }
    }

    func load(_ url: URL) throws -> SigningProject {
        let data = try Data(contentsOf: url.appendingPathComponent("project.pbxproj"))
        guard let root = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], let objects = root["objects"] as? [String: [String: Any]] else {
            throw SigningEditError(message: "无法读取工程配置。")
        }
        var configurations: [SigningConfiguration] = []
        let project = objects[root["rootObject"] as? String ?? ""] ?? [:]
        let projectList = objects[project["buildConfigurationList"] as? String ?? ""]?["buildConfigurations"] as? [String] ?? []
        for (targetID, target) in objects where target["isa"] as? String == "PBXNativeTarget" {
            // 根据产物类型识别 App 和扩展，避免给静态库、框架和测试包写入描述文件。
            let product = target["productType"] as? String ?? ""
            let isAppOrExtension = product == "com.apple.product-type.application" ||
                product.hasPrefix("com.apple.product-type.application.") ||
                product.hasSuffix("-extension") || product.hasPrefix("com.apple.product-type.app-extension.")
            let list = objects[target["buildConfigurationList"] as? String ?? ""]?["buildConfigurations"] as? [String] ?? []
            for id in list {
                guard let config = objects[id], let name = config["name"] as? String else { continue }
                let parent = projectList.compactMap { objects[$0] }.first { $0["name"] as? String == name }
                var settings = (parent?["buildSettings"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
                settings.merge((config["buildSettings"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }) { _, local in local }
                configurations.append(SigningConfiguration(id: id, target: target["name"] as? String ?? "Target", targetID: targetID, isAppOrExtension: isAppOrExtension, name: name, bundle: settings["PRODUCT_BUNDLE_IDENTIFIER[sdk=iphoneos*]"] ?? settings["PRODUCT_BUNDLE_IDENTIFIER"] ?? "", settings: settings))
            }
        }
        return SigningProject(url: url, data: data, configurations: configurations.sorted { $0.label < $1.label })
    }

    // 按 Scheme 的实际引用定位工程和 Target；重名、多产物或缺失配置时拒绝猜测。
    func resolve(container: ProjectContainer, scheme: String, archive: Bool, runConfiguration: String?) throws -> (SigningProject, String) {
        var visited: Set<URL> = []
        var files: Set<URL> = []
        func visit(_ url: URL) {
            let url = url.standardizedFileURL.resolvingSymlinksInPath()
            guard visited.insert(url).inserted else { return }
            for directory in ["xcshareddata/xcschemes", "xcuserdata/\(NSUserName()).xcuserdatad/xcschemes"] {
                let folder = url.appendingPathComponent(directory)
                let candidates = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
                for file in candidates where file.pathExtension == "xcscheme" && file.deletingPathExtension().lastPathComponent == scheme {
                    files.insert(file)
                }
            }
            let references = url.pathExtension == "xcworkspace" ? XcodeSchemeMenu.workspaceReferences(at: url) : XcodeSchemeMenu.projectReferences(at: url)
            for reference in references {
                visit(reference)
            }
        }
        visit(container.url)
        guard files.count == 1, let file = files.first else {
            throw SigningEditError(message: files.isEmpty ? "找不到 \(scheme) 的 Scheme 文件，请先在 Xcode 中保存或共享该 Scheme。" : "存在多个同名 Scheme：\(scheme)，无法唯一确定签名目标。")
        }
        let document = try XMLDocument(contentsOf: file, options: [.nodeLoadExternalEntitiesNever])
        let action = archive ? "ArchiveAction" : "LaunchAction"
        guard let element = try document.nodes(forXPath: "/Scheme/\(action)").first as? XMLElement, let schemeConfiguration = element.attribute(forName: "buildConfiguration")?.stringValue else {
            throw SigningEditError(message: "Scheme 未声明 \(action) 的构建配置。")
        }
        // 当前 Scheme 的 Run 使用工具栏实际构建配置，其他 Scheme 和 Archive 使用各自的声明。
        let configuration = runConfiguration ?? schemeConfiguration
        // 外部路径启动的产物不一定来自宏展开 Target，不能用它推断签名配置。
        if !archive {
            let paths = try document.nodes(forXPath: "/Scheme/LaunchAction/PathRunnable")
            if !paths.isEmpty {
                throw SigningEditError(message: "该 Scheme 按外部路径启动产物，无法从 Scheme 唯一确定其签名配置，请选择直接构建 App 的 Scheme。")
            }
        }
        let runnable = try document.nodes(forXPath: "/Scheme/LaunchAction/BuildableProductRunnable/BuildableReference").compactMap { $0 as? XMLElement }
        let buildFlag = archive ? "buildForArchiving" : "buildForRunning"
        let buildReferences = try document.nodes(forXPath: "/Scheme/BuildAction/BuildActionEntries/BuildActionEntry[@\(buildFlag)='YES']/BuildableReference").compactMap { $0 as? XMLElement }
        // 运行优先使用明确的 Runnable；归档要求该目标也在归档构建列表中。
        let references: [XMLElement]
        if !archive && !runnable.isEmpty {
            references = runnable
        } else {
            let matching = buildReferences.filter { build in
                runnable.contains { run in
                    run.attribute(forName: "BlueprintIdentifier")?.stringValue == build.attribute(forName: "BlueprintIdentifier")?.stringValue && run.attribute(forName: "ReferencedContainer")?.stringValue == build.attribute(forName: "ReferencedContainer")?.stringValue
                }
            }
            let applications = buildReferences.filter { $0.attribute(forName: "BuildableName")?.stringValue?.hasSuffix(".app") == true }
            references = !matching.isEmpty ? matching : (!applications.isEmpty ? applications : buildReferences)
        }
        guard references.count == 1, let reference = references.first, let targetID = reference.attribute(forName: "BlueprintIdentifier")?.stringValue, let location = reference.attribute(forName: "ReferencedContainer")?.stringValue, location.hasPrefix("container:") else {
            throw SigningEditError(message: "Scheme 没有唯一可确定的签名 Target，请在 Xcode 中检查运行目标和构建列表。")
        }
        // Scheme 所属的 xcodeproj / xcworkspace 决定 container: 的相对路径基准。
        var owner = file.deletingLastPathComponent()
        while !["xcodeproj", "xcworkspace"].contains(owner.pathExtension) && owner.path != "/" {
            owner.deleteLastPathComponent()
        }
        let path = String(location.dropFirst("container:".count))
        guard !path.isEmpty, !path.contains("$("), !path.contains("${") else {
            throw SigningEditError(message: "Scheme 引用的工程路径无法直接解析。")
        }
        let url = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : owner.deletingLastPathComponent().appendingPathComponent(path)).standardizedFileURL
        let project = try load(url)
        guard let selected = project.configurations.first(where: { $0.targetID == targetID && $0.name == configuration }) else {
            throw SigningEditError(message: "Scheme 引用的 Target 或配置 \(configuration) 不存在于工程中。")
        }
        return (project, selected.id)
    }

    private func command(_ arguments: [String]) async throws -> Data {
        let result = try await supervisor.run(CommandSpec(id: ExecutionID(), label: "读取签名资源", executableURL: URL(fileURLWithPath: "/usr/bin/security"), arguments: arguments, environment: CommandEnvironment.make(), currentDirectoryURL: nil))
        guard result.exitCode == 0 else {
            throw SigningEditError(message: "读取签名资源失败：\(result.stderrText)")
        }
        return result.stdout
    }

    func identities() async throws -> [SigningIdentity] {
        let data = try await command(["find-identity", "-v", "-p", "codesigning"])
        let text = String(decoding: data, as: UTF8.self) as NSString
        // security -v 的输出仍可能包含尾随 CSSMERR_TP_CERT_REVOKED 的记录。
        let regex = try NSRegularExpression(pattern: #"(?m)([A-Fa-f0-9]{40}) "([^"]+)"[ \t]*$"#)
        return regex.matches(in: text as String, range: NSRange(location: 0, length: text.length)).map { SigningIdentity(id: text.substring(with: $0.range(at: 1)).uppercased(), name: text.substring(with: $0.range(at: 2))) }
    }

    func profiles() async throws -> [SigningProfile] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let paths = ["Library/MobileDevice/Provisioning Profiles", "Library/Developer/Xcode/UserData/Provisioning Profiles"]
        var profiles: [String: SigningProfile] = [:]
        for path in paths {
            let files = (try? FileManager.default.contentsOfDirectory(at: home.appendingPathComponent(path), includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "mobileprovision" {
                guard let data = try? await command(["cms", "-D", "-i", file.path]), let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], let id = plist["UUID"] as? String, let name = plist["Name"] as? String, let team = (plist["TeamIdentifier"] as? [String])?.first, let expires = plist["ExpirationDate"] as? Date else { continue }
                let entitlements = plist["Entitlements"] as? [String: Any] ?? [:]
                let certificates = (plist["DeveloperCertificates"] as? [Data] ?? []).map { Insecure.SHA1.hash(data: $0).map { String(format: "%02X", $0) }.joined() }
                let devices = Set((plist["ProvisionedDevices"] as? [String] ?? []).map { $0.uppercased() })
                let development = (plist["Platform"] as? [String])?.contains("iOS") == true && entitlements["get-task-allow"] as? Bool == true
                profiles[id] = SigningProfile(id: id, name: name, team: team, teamName: plist["TeamName"] as? String ?? team, application: entitlements["application-identifier"] as? String ?? "", expires: expires, certificates: certificates, isIOSDevelopment: development, devices: devices)
            }
        }
        return profiles.values.sorted { $0.name < $1.name }
    }

    // 词法定位会跳过注释和字符串内的括号，拒绝无法明确定位的配置。
    private struct Token {
        let value: String
        let range: NSRange
    }

    private func tokens(_ source: String) throws -> [Token] {
        let regex = try NSRegularExpression(pattern: #"/\*[\s\S]*?\*/|//[^\n]*|"(?:\\.|[^"\\])*"|[{}=;(),]|[^\s{}=;(),]+"#)
        let text = source as NSString
        return regex.matches(in: source, range: NSRange(location: 0, length: text.length)).compactMap { match in
            let raw = text.substring(with: match.range)
            if raw.hasPrefix("/*") || raw.hasPrefix("//") {
                return nil
            }
            let value = raw.hasPrefix("\"") ? String(raw.dropFirst().dropLast()) : raw
            return Token(value: value, range: match.range)
        }
    }

    // 先在内存中生成所有配置的结果，全部成功后才原子写盘，失败不留下部分修改。
    func save(project: SigningProject, configurations: [SigningConfiguration], automatic: Bool, team: String, identity: String, profile: String) throws {
        let url = project.url.appendingPathComponent("project.pbxproj")
        guard !configurations.isEmpty, configurations.allSatisfy({ config in project.configurations.contains(where: { $0.id == config.id }) }) else {
            throw SigningEditError(message: "没有可应用的构建配置。")
        }
        guard try Data(contentsOf: url) == project.data else {
            throw SigningEditError(message: "工程已被外部修改，请关闭并重新打开签名设置。")
        }
        var data = project.data
        var visited: Set<String> = []
        for configuration in configurations where visited.insert(configuration.id).inserted {
            do {
                let snapshot = SigningProject(url: project.url, data: data, configurations: project.configurations)
                data = try updated(project: snapshot, configuration: configuration, automatic: automatic, team: team, identity: identity, profile: profile)
            } catch {
                throw SigningEditError(message: "\(configuration.label)：\(error.localizedDescription)；所有配置均未写入。")
            }
        }
        guard try Data(contentsOf: url) == project.data else {
            throw SigningEditError(message: "工程刚刚发生变化，请重新加载。")
        }
        try data.write(to: url, options: .atomic)
    }

    private func updated(project: SigningProject, configuration: SigningConfiguration, automatic: Bool, team: String, identity: String, profile: String) throws -> Data {
        guard !team.isEmpty, team.range(of: #"^[A-Za-z0-9]+$"#, options: .regularExpression) != nil else {
            throw SigningEditError(message: "请填写有效的 Team ID。")
        }
        guard let source = String(data: project.data, encoding: .utf8) else {
            throw SigningEditError(message: "工程已被外部修改，请关闭并重新打开签名设置。")
        }
        let tokens = try tokens(source)
        guard let object = tokens.indices.first(where: { tokens[$0].value == configuration.id && $0 + 2 < tokens.count && tokens[$0 + 1].value == "=" && tokens[$0 + 2].value == "{" }) else {
            throw SigningEditError(message: "无法定位选中的构建配置。")
        }
        var depth = 0
        var settingsStart: Int?
        var settingsEnd: Int?
        for index in (object + 2)..<tokens.count {
            let value = tokens[index].value
            if value == "{" {
                depth += 1
            } else if value == "}" {
                depth -= 1
                if settingsStart != nil && depth == 1 {
                    settingsEnd = index
                    break
                }
                if depth == 0 {
                    break
                }
            } else if depth == 1 && value == "buildSettings" && index + 2 < tokens.count && tokens[index + 2].value == "{" {
                settingsStart = index + 2
            }
        }
        guard let start = settingsStart, let end = settingsEnd else {
            throw SigningEditError(message: "当前配置没有可编辑的 buildSettings。")
        }
        let fields = ["CODE_SIGN_STYLE", "DEVELOPMENT_TEAM", "CODE_SIGN_IDENTITY", "PROVISIONING_PROFILE", "PROVISIONING_PROFILE_SPECIFIER"]
        var removals: [NSRange] = []
        var index = start + 1
        while index < end {
            let key = tokens[index].value
            guard index + 1 < end, tokens[index + 1].value == "=" else {
                throw SigningEditError(message: "无法安全解析构建设置。")
            }
            var finish = index + 2
            var nesting = 0
            while finish < end {
                let value = tokens[finish].value
                if value == "(" || value == "{" {
                    nesting += 1
                } else if value == ")" || value == "}" {
                    nesting -= 1
                } else if value == ";" && nesting == 0 {
                    break
                }
                finish += 1
            }
            guard finish < end else { throw SigningEditError(message: "构建设置缺少结束符。") }
            if fields.contains(where: { key == $0 || key.hasPrefix($0 + "[") }) {
                // 模拟器条件保留，其他复杂条件拒绝静默覆盖。
                if key.contains("[") && !key.hasSuffix("[sdk=iphoneos*]") && !key.hasSuffix("[sdk=iphonesimulator*]") {
                    throw SigningEditError(message: "存在复杂签名条件 \(key)，请在 Xcode 中编辑。")
                }
                if !key.hasSuffix("[sdk=iphonesimulator*]") {
                    removals.append(NSRange(location: tokens[index].range.location, length: NSMaxRange(tokens[finish].range) - tokens[index].range.location))
                }
            }
            index = finish + 1
        }
        let values = ["CODE_SIGN_STYLE": automatic ? "Automatic" : "Manual", "DEVELOPMENT_TEAM": team, "CODE_SIGN_IDENTITY": automatic ? "Apple Development" : identity, "PROVISIONING_PROFILE": "", "PROVISIONING_PROFILE_SPECIFIER": automatic ? "" : profile]
        func quoted(_ value: String) -> String {
            "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n") + "\""
        }
        // 同时覆盖 iphoneos 条件，防止 project/xcconfig 的旧描述文件继续优先命中。
        let inserted = values.keys.sorted().map { key in
            let value = quoted(values[key]!)
            return "\n\t\t\t\t\(key) = \(value);\n\t\t\t\t\(quoted(key + "[sdk=iphoneos*]")) = \(value);"
        }.joined() + "\n\t\t\t"
        let output = NSMutableString(string: source)
        output.insert(inserted, at: tokens[end].range.location)
        for range in removals.reversed() {
            output.deleteCharacters(in: range)
        }
        let data = Data((output as String).utf8)
        // 校验语义差异只落在所选配置的签名字段，其他对象必须完全一致。
        guard var expected = try PropertyListSerialization.propertyList(from: project.data, format: nil) as? [String: Any], var objects = expected["objects"] as? [String: [String: Any]], var config = objects[configuration.id], var settings = config["buildSettings"] as? [String: Any], let actual = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw SigningEditError(message: "工程写入校验失败。")
        }
        for key in Array(settings.keys) where fields.contains(where: { key == $0 || key.hasPrefix($0 + "[") }) && !key.hasSuffix("[sdk=iphonesimulator*]") {
            settings.removeValue(forKey: key)
        }
        for (key, value) in values {
            settings[key] = value
            settings[key + "[sdk=iphoneos*]"] = value
        }
        config["buildSettings"] = settings
        objects[configuration.id] = config
        expected["objects"] = objects
        guard NSDictionary(dictionary: expected).isEqual(to: actual) else {
            throw SigningEditError(message: "修改包含预期之外的工程差异，已拒绝写入。")
        }
        return data
    }
}

// 面板只在点击保存时写工程；取消、浏览证书和切换 Scheme 均不修改文件。
struct SigningSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    let container: ProjectContainer
    let initialScheme: String
    let runConfiguration: String
    let device: PhysicalDeviceDestination?
    @State private var deviceUDID: String?
    @State private var suggestion: String?
    let schemes: [String]
    let onSave: () -> Void
    @State private var editor = SigningEditor()
    // Scheme 和用途共同决定签名配置；切换时使旧映射立即失效。
    @State private var selectedScheme = ""
    @State private var archive = false
    @State private var resolvedSelection = ""
    private var selectionKey: String { "\(selectedScheme)|\(archive)" }
    @State private var project: SigningProject?
    @State private var selectedConfiguration = ""
    @State private var identities: [SigningIdentity] = []
    @State private var profiles: [SigningProfile] = []
    // 默认统一工程内 App 与扩展的全部配置，仍可手动缩小范围。
    private enum ApplyScope: String, CaseIterable {
        case apps = "当前工程的 App 和扩展（全部配置）"
        case configuration = "当前配置"
        case target = "当前 Target 的所有配置"
        case project = "当前工程的所有 Target 和配置"
    }
    @State private var applyScope = ApplyScope.apps
    @State private var automatic = true
    @State private var team = ""
    @State private var identity = "Apple Development"
    @State private var profileID = ""
    @State private var currentProfile = ""
    @State private var busy = true
    @State private var error: String?

    private var configuration: SigningConfiguration? {
        project?.configurations.first { $0.id == selectedConfiguration }
    }

    private var selectedProfile: SigningProfile? {
        profiles.first { $0.id == profileID }
    }

    private var affectedConfigurations: [SigningConfiguration] {
        guard let project, let configuration else { return [] }
        switch applyScope {
        case .apps:
            return project.configurations.filter(\.isAppOrExtension)
        case .configuration:
            return [configuration]
        case .target:
            return project.configurations.filter { $0.targetID == configuration.targetID }
        case .project:
            return project.configurations
        }
    }

    // 手动选择、分组和保存共用相同的匹配条件。
    private func profileWarning(_ profile: SigningProfile) -> String? {
        if !team.isEmpty && profile.team != team {
            return "描述文件所属 Team（\(profile.team)）与当前 Team（\(team)）不一致"
        }
        if !archive, let reason = profile.runWarning(udid: deviceUDID) {
            return reason
        }
        for config in affectedConfigurations {
            if applyScope == .apps && (config.bundle.isEmpty || config.bundle.contains("$")) {
                return "\(config.label) 的 Bundle ID 无法确定，请缩小应用范围。"
            }
            if let reason = profile.unavailable(bundle: config.bundle, identities: identities) {
                return "\(config.label)：\(reason)"
            }
        }
        return nil
    }

    private var selectionWarning: String? {
        guard !automatic else { return nil }
        guard let profile = selectedProfile else {
            return currentProfile.isEmpty ? nil : "当前工程指定的描述文件未在本机找到或无法唯一匹配，请重新选择。"
        }
        if let reason = profileWarning(profile) {
            return reason
        }
        if !profile.certificates.contains(identity) || !identities.contains(where: { $0.id == identity }) {
            return "请选择该描述文件对应的本机签名证书。"
        }
        return nil
    }

    private var canSave: Bool {
        guard !busy, resolvedSelection == selectionKey, !affectedConfigurations.isEmpty, !team.isEmpty else { return false }
        if automatic {
            return true
        }
        return selectedProfile != nil && selectionWarning == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Xcode 工程签名").font(.title2)
            if busy {
                ProgressView("正在读取或保存签名配置…")
            }
            Form {
                Picker("Scheme", selection: $selectedScheme) {
                    ForEach(schemes, id: \.self) { scheme in
                        Text(scheme).tag(scheme)
                    }
                }
                Picker("用途", selection: $archive) {
                    Text("运行 Run").tag(false)
                    Text("归档 Archive").tag(true)
                }
                LabeledContent("工程", value: project?.url.deletingPathExtension().lastPathComponent ?? "—")
                LabeledContent("Target · 配置", value: configuration?.label ?? "—")
                Text("当前 Scheme 的 Run 使用主窗口配置，其他用途按 Scheme 解析。共用同一 Target 和配置的 Scheme 会同时生效。").font(.caption).foregroundStyle(.secondary)
                Picker("应用范围", selection: $applyScope) {
                    ForEach(ApplyScope.allCases, id: \.self) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }
                let configurationNames = Set(affectedConfigurations.map(\.name)).sorted().joined(separator: "、")
                Text("将修改 \(Set(affectedConfigurations.map(\.targetID)).count) 个 Target、\(affectedConfigurations.count) 个配置（\(configurationNames)）")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                LabeledContent("Bundle Identifier", value: configuration?.bundle.isEmpty == false ? configuration!.bundle : "继承自 xcconfig / 其他构建设置")
                if let suggestion {
                    Text(suggestion).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Toggle("自动管理签名", isOn: $automatic)
                HStack {
                    TextField("Team ID", text: $team)
                    Menu("本机 Team") {
                        ForEach(Array(Set(profiles.map(\.team))).sorted(), id: \.self) { value in
                            Button("\(profiles.first { $0.team == value }?.teamName ?? value) · \(value)") { team = value }
                        }
                    }
                }
                if !automatic {
                    Picker("Provisioning Profile", selection: $profileID) {
                        Text(currentProfile.isEmpty ? "请选择描述文件" : "当前：\(currentProfile)（请重新选择确认）").tag("")
                        Section("可用（Eligible）") {
                            ForEach(profiles.filter { profileWarning($0) == nil }) { profile in
                                Text("\(profile.name) · \(profile.teamName)").tag(profile.id)
                            }
                        }
                        Section("不可用（Ineligible）") {
                            ForEach(profiles.filter { profileWarning($0) != nil }) { profile in
                                Text("\(profile.name) · \(profile.teamName)").tag(profile.id)
                            }
                        }
                    }
                    if let warning = selectionWarning {
                        Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true).accessibilityLabel("签名不可用：\(warning)")
                    }
                    Picker("Signing Certificate", selection: $identity) {
                        Text("请选择匹配证书").tag("")
                        ForEach(identities.filter { selectedProfile?.certificates.contains($0.id) ?? false }) { value in
                            Text(value.name).tag(value.id)
                        }
                    }
                    if let profile = selectedProfile {
                        Text("描述文件有效期：\(profile.expires.formatted(date: .abbreviated, time: .omitted)) · Team：\(profile.team)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.disabled(busy)
            Text("自动匹配只预选本机已有资源，点「保存到工程」才写入。不会下载证书或描述文件。Capabilities 和最终签名结果以 Xcode 构建为准。").font(.caption).foregroundStyle(.secondary)
            if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Spacer()
                Button("保存到工程") { save() }.keyboardShortcut(.defaultAction).disabled(!canSave)
            }
        }.padding(24).frame(width: 740).task {
            do {
                // 描述文件使用硬件 UDID，不能直接拿 CoreDevice 的 identifier 比较。
                if let device {
                    let adapter = PhysicalDeviceAdapter(supervisor: CommandSupervisor())
                    deviceUDID = try? await adapter.instrumentsDeviceIdentifier(device)
                }
                identities = try await editor.identities()
                profiles = try await editor.profiles()
                guard !Task.isCancelled else { return }
                selectedScheme = schemes.contains(initialScheme) ? initialScheme : (schemes.first ?? "")
                if selectedScheme.isEmpty {
                    throw SigningEditError(message: "没有可选择的 Scheme，请先刷新主窗口的 Scheme 列表。")
                }
            } catch {
                self.error = error.localizedDescription
                busy = false
            }
        }.task(id: selectionKey) {
            guard !selectedScheme.isEmpty else { return }
            let key = selectionKey
            busy = true
            error = nil
            project = nil
            selectedConfiguration = ""
            resolvedSelection = ""
            suggestion = nil
            applyScope = .apps
            do {
                let override = !archive && selectedScheme == initialScheme && !runConfiguration.isEmpty ? runConfiguration : nil
                let (loaded, configurationID) = try await editor.resolve(container: container, scheme: selectedScheme, archive: archive, runConfiguration: override)
                guard !Task.isCancelled, key == selectionKey else { return }
                project = loaded
                selectedConfiguration = configurationID
                resolvedSelection = key
                populate()
            } catch {
                guard !Task.isCancelled, key == selectionKey else { return }
                self.error = error.localizedDescription
            }
            busy = false
        }.onChange(of: profileID) { _, value in
            if let profile = profiles.first(where: { $0.id == value }) {
                if !profile.certificates.contains(identity) {
                    identity = identities.first { profile.certificates.contains($0.id) }?.id ?? ""
                }
            }
        }
    }

    // 展示现有 iphoneos 条件优先值；继承配置在保存时转为明确的 Target 覆盖值。
    private func populate() {
        guard let configuration else { return }
        func value(_ key: String) -> String {
            configuration.settings[key + "[sdk=iphoneos*]"] ?? configuration.settings[key] ?? ""
        }
        automatic = value("CODE_SIGN_STYLE") != "Manual"
        team = value("DEVELOPMENT_TEAM")
        currentProfile = value("PROVISIONING_PROFILE_SPECIFIER")
        // 还原工程已有选择，让缺失、过期或不匹配的配置在打开时即可提示。
        let matches = profiles.filter { $0.id == currentProfile || $0.name == currentProfile }
        let matchingTeam = matches.filter { $0.team == team }
        let current = matchingTeam.count == 1 ? matchingTeam.first : (matches.count == 1 ? matches.first : nil)
        profileID = current?.id ?? ""
        let configuredIdentity = value("CODE_SIGN_IDENTITY")
        identity = identities.first { $0.id == configuredIdentity || $0.name == configuredIdentity }?.id ?? identities.first { current?.certificates.contains($0.id) == true }?.id ?? ""
        error = nil
        if !archive {
            suggestDevelopmentSigning(for: configuration)
        }
    }

    // 仅在载入 Run 配置时预选，后续编辑和取消都不触发写盘。
    private func suggestDevelopmentSigning(for configuration: SigningConfiguration) {
        guard let deviceUDID else {
            suggestion = device == nil ? "请先在主窗口选择真机，再打开签名自动匹配。" : "未能读取真机 UDID，请刷新设备后重试。"
            return
        }
        let bundle = configuration.bundle
        guard !bundle.isEmpty, !bundle.contains("$") else {
            suggestion = "无法确定实际 Bundle ID，已保留原配置。"
            return
        }
        // 推荐的描述文件必须覆盖本次保存范围，避免只匹配当前 Debug 配置。
        let bundles = Set(affectedConfigurations.map(\.bundle))
        guard !bundles.isEmpty, bundles.allSatisfy({ !$0.isEmpty && !$0.contains("$") }) else {
            suggestion = "无法确定所有 App 和扩展的 Bundle ID，请缩小应用范围后选择签名。"
            return
        }
        let candidates = profiles.filter { profile in
            profile.runWarning(udid: deviceUDID) == nil && bundles.allSatisfy {
                profile.unavailable(bundle: $0, identities: identities) == nil
            }
        }
        // 优先原 Team，其次精确或更长的通配前缀，再按有效期、UUID 稳定排序。
        let best = candidates.sorted { lhs, rhs in
            if (lhs.team == team) != (rhs.team == team) {
                return lhs.team == team
            }
            let left = lhs.application.split(separator: ".", maxSplits: 1).last ?? ""
            let right = rhs.application.split(separator: ".", maxSplits: 1).last ?? ""
            if (left == bundle) != (right == bundle) {
                return left == bundle
            }
            if left.count != right.count {
                return left.count > right.count
            }
            if lhs.expires != rhs.expires {
                return lhs.expires > rhs.expires
            }
            return lhs.id < rhs.id
        }.first
        guard let best, let certificate = identities.first(where: { best.certificates.contains($0.id) }) else {
            suggestion = "未找到同时匹配当前真机、所选范围和本机证书的 iOS 开发描述文件，可缩小应用范围后手动选择。"
            return
        }
        let change = team.isEmpty || team == best.team ? best.team : "\(team) → \(best.team)"
        automatic = false
        team = best.team
        profileID = best.id
        identity = certificate.id
        suggestion = "当前真机推荐 \(best.name) · Team \(change)（仅预选）"
    }

    private func save() {
        guard let project, canSave else { return }
        let configurations = affectedConfigurations
        busy = true
        error = nil
        Task {
            do {
                try await editor.save(project: project, configurations: configurations, automatic: automatic, team: team, identity: identity, profile: selectedProfile?.id ?? "")
                onSave()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}
