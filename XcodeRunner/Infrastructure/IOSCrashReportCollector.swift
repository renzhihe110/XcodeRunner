import Foundation

struct IOSCrashLaunch: Sendable {
    let destination: RunDestination
    let bundleIdentifier: String
    let executableName: String
    let startedAt: Date
    var installedExecutablePath: String? = nil
}

struct IOSCrashReport: Sendable {
    let data: Data
    let capturedAt: Date
    let processIdentifier: Int32
    let reason: String
    let backtrace: String
}

// 仅在退出后查询。报告晚于进程退出落盘时，重试独立于新一轮 Run。
actor IOSCrashReportCollector {
    private let physicalDevice: PhysicalDeviceAdapter
    private let temporaryDirectories: TemporaryDirectoryManager
    private let maximumReportSize = 8 * 1_024 * 1_024
    private let reportDate = DateFormatter()
    private let deviceFileDate = ISO8601DateFormatter()

    init(physicalDevice: PhysicalDeviceAdapter, temporaryDirectories: TemporaryDirectoryManager) {
        self.physicalDevice = physicalDevice
        self.temporaryDirectories = temporaryDirectories
        reportDate.locale = Locale(identifier: "en_US_POSIX")
        reportDate.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSS Z"
        deviceFileDate.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    func collect(launch: IOSCrashLaunch, processIdentifier: Int32?, exitedAt: Date, waitForDelayedReport: Bool = false) async -> IOSCrashReport? {
        if launch.destination.physical != nil {
            let temporaryID = JobID()
            guard !Task.isCancelled, let directory = try? await temporaryDirectories.create(for: temporaryID) else {
                return nil
            }
            let report = try? await findReport(launch: launch, processIdentifier: processIdentifier, exitedAt: exitedAt, stagingDirectory: directory, waitForDelayedReport: waitForDelayedReport)
            try? await temporaryDirectories.cleanup(directory, for: temporaryID)
            return report
        }
        return try? await findReport(launch: launch, processIdentifier: processIdentifier, exitedAt: exitedAt, stagingDirectory: nil, waitForDelayedReport: waitForDelayedReport)
    }

    private func findReport(launch: IOSCrashLaunch, processIdentifier: Int32?, exitedAt: Date, stagingDirectory: URL?, waitForDelayedReport: Bool) async throws -> IOSCrashReport? {
        // 仅对已确认 PID 的真机允许运行机与设备时钟有轻微偏差。
        let earliestLaunch = launch.startedAt.addingTimeInterval(processIdentifier != nil && launch.destination.physical != nil ? -5 : 0)
        let latestExit = exitedAt.addingTimeInterval(5)
        var delays = stagingDirectory == nil ? [0, 1, 2, 4, 8, 12, 15] : [0, 1, 2, 4, 6]
        if waitForDelayedReport {
            // 已抓到现场栈时继续低频查询。高负载时实测系统报告在崩溃约四分钟后落盘。
            delays += [60 - delays.reduce(0, +), 30, 30, 60, 60, 60]
        }
        for delay in delays {
            try await Task.sleep(for: .seconds(delay))
            var match: IOSCrashReport?
            guard let candidates = try? await candidates(launch: launch, since: earliestLaunch, stagingDirectory: stagingDirectory) else {
                continue
            }
            for file in candidates {
                try Task.checkCancellation()
                if let destination = launch.destination.physical {
                    // 暂存路径由 Runner 生成，每次下载使用新的目标文件。
                    do {
                        try await physicalDevice.copyCrashFile(named: file.name, from: destination, to: file.url)
                    } catch {
                        continue
                    }
                }
                guard let data = readReport(file.url), let report = parse(data, launch: launch, processIdentifier: processIdentifier, earliestLaunch: earliestLaunch, latestExit: latestExit) else {
                    continue
                }
                if processIdentifier != nil {
                    return report
                }
                // 启动即崩溃可能尚未拿到 PID，只接受本次启动窗口里的唯一报告。
                guard match == nil else {
                    return nil
                }
                match = report
            }
            if let match {
                return match
            }
        }
        return nil
    }

    private struct Candidate {
        let name: String
        let url: URL
    }

    private func candidates(launch: IOSCrashLaunch, since: Date, stagingDirectory: URL?) async throws -> [Candidate] {
        if let destination = launch.destination.physical, let stagingDirectory {
            let files = try await physicalDevice.crashFiles(executableName: launch.executableName, destination: destination)
            return files.compactMap { file in
                guard file.name == file.relativePath, !file.name.contains("/"), file.name.hasSuffix(".ips"), file.resources.isDirectory != true, file.resources.isSymbolicLink != true, (file.metadata.size ?? 0) <= maximumReportSize else {
                    return nil
                }
                // 真机列表的文件时间可能只精确到秒，报告内的启动时间用于最终判定。
                if let value = file.metadata.lastModDate, let modifiedAt = deviceFileDate.date(from: value), modifiedAt < since.addingTimeInterval(-1) {
                    return nil
                }
                return Candidate(name: file.name, url: stagingDirectory.appendingPathComponent("\(UUID().uuidString).ips"))
            }
        }

        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)) ?? []
        return files.compactMap { url in
            guard url.pathExtension == "ips", url.lastPathComponent.localizedCaseInsensitiveContains(launch.executableName),
                  let modifiedAt = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modifiedAt >= since else {
                return nil
            }
            return Candidate(name: url.lastPathComponent, url: url)
        }
    }

    private func readReport(_ url: URL) -> Data? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]), values.isRegularFile == true,
              values.isSymbolicLink != true, let size = values.fileSize, size <= maximumReportSize else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    private func parse(_ data: Data, launch: IOSCrashLaunch, processIdentifier: Int32?, earliestLaunch: Date, latestExit: Date) -> IOSCrashReport? {
        let decoder = JSONDecoder()
        // IPS 的第一行是报告元数据，随后是独立的 JSON 文档。
        guard let boundary = data.firstIndex(of: 0x0A),
              let metadata = try? decoder.decode(IPSMeta.self, from: data[..<boundary]), metadata.bug_type == "309",
              let body = try? decoder.decode(IPSBody.self, from: data[data.index(after: boundary)...]),
              (body.bundleInfo?.CFBundleIdentifier ?? metadata.bundleID) == launch.bundleIdentifier,
              body.pid > 0, processIdentifier == nil || body.pid == processIdentifier,
              let launchedAt = reportDate.date(from: body.procLaunch), launchedAt >= earliestLaunch,
              let capturedAt = reportDate.date(from: body.captureTime), capturedAt >= launchedAt, capturedAt <= latestExit else {
            return nil
        }
        if let path = launch.installedExecutablePath {
            guard Self.normalizedDevicePath(body.procPath) == Self.normalizedDevicePath(path) else {
                return nil
            }
        } else {
            let executable = URL(fileURLWithPath: body.procPath)
            guard let id = launch.destination.simulator?.id, executable.lastPathComponent == launch.executableName else {
                return nil
            }
            if body.procPath.localizedCaseInsensitiveContains("/data/Containers/Bundle/Application/") {
                guard body.procPath.localizedCaseInsensitiveContains("/\(id)/data/Containers/Bundle/Application/") else {
                    return nil
                }
            } else {
                // macOS 会将自定义模拟器目录写成 *。此时只接受已知的宿主 PID，并保留上面的 Bundle 和时间核验。
                guard processIdentifier != nil, executable.pathComponents.contains("*") else {
                    return nil
                }
            }
        }
        return IOSCrashReport(data: data, capturedAt: capturedAt, processIdentifier: body.pid, reason: body.reason, backtrace: body.backtrace)
    }

    private static func normalizedDevicePath(_ path: String) -> String {
        path.hasPrefix("/var/") ? "/private\(path)" : path
    }
}

private struct IPSMeta: Decodable {
    let bug_type: String
    let bundleID: String?
}

private struct IPSBody: Decodable {
    struct BundleInfo: Decodable {
        let CFBundleIdentifier: String?
    }

    struct Exception: Decodable {
        let type: String?
        let signal: String?
    }

    struct Termination: Decodable {
        let namespace: String?
        let indicator: String?
    }

    struct Thread: Decodable {
        let triggered: Bool?
        let queue: String?
        let frames: [Frame]?
    }

    struct Frame: Decodable {
        let imageIndex: Int?
        let imageOffset: UInt64?
        let symbol: String?
        let symbolLocation: UInt64?
    }

    struct Image: Decodable {
        let name: String?
        let base: UInt64?
    }

    let pid: Int32
    let procLaunch: String
    let captureTime: String
    let procPath: String
    let bundleInfo: BundleInfo?
    let exception: Exception?
    let termination: Termination?
    let faultingThread: Int?
    let lastExceptionBacktrace: [Frame]?
    let threads: [Thread]?
    let usedImages: [Image]?

    var reason: String {
        let details = [exception?.type, exception?.signal].compactMap { $0 }
        return details.isEmpty ? (termination?.namespace ?? "系统崩溃报告") : details.joined(separator: " · ")
    }

    var backtrace: String {
        var sections: [String] = []
        if let reason = termination?.indicator, !reason.isEmpty {
            sections.append(reason)
        }
        if let frames = lastExceptionBacktrace, !frames.isEmpty {
            sections.append("异常抛出堆栈\n\(format(frames))")
        }
        if let threads {
            let crashedIndex = faultingThread.flatMap { threads.indices.contains($0) ? $0 : nil } ?? threads.firstIndex { $0.triggered == true }
            if let index = crashedIndex ?? threads.firstIndex(where: { $0.queue == "com.apple.main-thread" }) ?? threads.indices.first,
               let frames = threads[index].frames, !frames.isEmpty {
                let label = crashedIndex == nil ? "线程 \(index)（报告未指定崩溃线程）" : "崩溃线程 \(index)"
                sections.append("\(label)\n\(format(frames))")
            }
        }
        return sections.joined(separator: "\n\n")
    }

    private func format(_ frames: [Frame]) -> String {
        frames.enumerated().map { index, frame in
            let image = frame.imageIndex.flatMap { index in
                usedImages.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            }
            let name = image?.name ?? "未知映像"
            if let symbol = frame.symbol {
                let offset = frame.symbolLocation.map { " + \($0)" } ?? ""
                return "\(index)  \(name)  \(symbol)\(offset)"
            }
            if let offset = frame.imageOffset {
                let location = image?.base.map { "0x\(String($0 &+ offset, radix: 16))" }
                return "\(index)  \(name)  \(location ?? "+0x\(String(offset, radix: 16))")"
            }
            return "\(index)  \(name)"
        }.joined(separator: "\n")
    }
}
