import Foundation

// MARK: - Destination ownership lease

struct DestinationLeaseKey: Hashable, Sendable {
    let destinationID: String
    let bundleIdentifier: String
}

struct DestinationLeaseOwner: Equatable, Sendable {
    let projectID: ProjectID
    let jobID: JobID
    let generation: Int
}

enum DeviceExecutionRegistryError: LocalizedError {
    case conflict

    var errorDescription: String? {
        "同一个运行目的地上的同一 Bundle ID 已由另一个项目任务占用。"
    }
}

actor DeviceExecutionRegistry {
    private var leases: [DestinationLeaseKey: DestinationLeaseOwner] = [:]

    func acquire(key: DestinationLeaseKey, owner: DestinationLeaseOwner) throws {
        if let current = leases[key], current != owner { throw DeviceExecutionRegistryError.conflict }
        leases[key] = owner
    }

    func owns(key: DestinationLeaseKey, owner: DestinationLeaseOwner) -> Bool {
        leases[key] == owner
    }

    func release(key: DestinationLeaseKey, owner: DestinationLeaseOwner) {
        guard leases[key] == owner else { return }
        leases.removeValue(forKey: key)
    }
}
