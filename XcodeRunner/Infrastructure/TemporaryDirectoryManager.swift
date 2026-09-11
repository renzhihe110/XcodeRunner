import Foundation
import Darwin

// MARK: - Job temporary directory manifest

private struct JobManifest: Codable {
    let jobID: UUID
    let createdAt: Date
}

enum TemporaryDirectoryError: LocalizedError {
    case unsafePath
    case invalidManifest

    var errorDescription: String? {
        switch self {
        case .unsafePath:
            return "拒绝操作未通过安全校验的临时目录。"
        case .invalidManifest:
            return "临时目录 manifest 无效。"
        }
    }
}

// MARK: - Owned temporary directory lifecycle

actor TemporaryDirectoryManager {
    private let fileManager = FileManager.default
    private let rootURL: URL

    init() {
        let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        rootURL = cacheRoot.appendingPathComponent("XcodeRunner/Jobs", isDirectory: true)
    }

    func create(for jobID: JobID) throws -> URL {
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let directory = rootURL.appendingPathComponent(jobID.rawValue.uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let manifest = JobManifest(jobID: jobID.rawValue, createdAt: Date())
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
        return directory
    }

    func cleanup(_ directory: URL, for jobID: JobID) throws {
        guard fileManager.fileExists(atPath: directory.path) else { return }
        let standardizedRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        let standardizedDirectory = directory.standardizedFileURL
        guard standardizedDirectory.path.hasPrefix(standardizedRoot.path + "/"), standardizedDirectory.lastPathComponent == jobID.rawValue.uuidString else { throw TemporaryDirectoryError.unsafePath }
        var fileStatus = stat()
        let statusResult = standardizedDirectory.path.withCString { lstat($0, &fileStatus) }
        guard statusResult == 0, fileStatus.st_mode & S_IFMT == S_IFDIR, fileStatus.st_mode & 0o777 == 0o700, fileStatus.st_uid == getuid() else { throw TemporaryDirectoryError.unsafePath }
        let manifestURL = standardizedDirectory.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL), let manifest = try? JSONDecoder().decode(JobManifest.self, from: data), manifest.jobID == jobID.rawValue else { throw TemporaryDirectoryError.invalidManifest }
        try fileManager.removeItem(at: standardizedDirectory)
    }
}
