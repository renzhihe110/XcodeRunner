import Foundation

// MARK: - Workspace preferences

enum WorkspacePersistence {
    private static let storageKey = "workspace-state-v1"

    static func load() -> PersistedWorkspace {
        guard let data = UserDefaults.standard.data(forKey: storageKey), let value = try? JSONDecoder().decode(PersistedWorkspace.self, from: data) else { return PersistedWorkspace(tabs: [], selectedProjectPath: nil) }
        return value
    }

    static func save(_ value: PersistedWorkspace) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }
}
