import Foundation

public struct ProxySelectionRepository: Sendable {
    public let rootURL: URL

    private var storeURL: URL {
        rootURL.appendingPathComponent("proxy-selections.json")
    }

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    public func selections(profileID: UUID) throws -> [String: String] {
        try load()[profileID.uuidString] ?? [:]
    }

    public func save(selector: String, node: String, profileID: UUID) throws {
        try save([selector: node], profileID: profileID)
    }

    func save(_ selections: [String: String], profileID: UUID) throws {
        var stored = try load()
        stored[profileID.uuidString, default: [:]].merge(selections) { _, new in new }
        try write(stored)
    }

    func removeProfile(_ id: UUID) throws {
        var stored = try load()
        guard stored.removeValue(forKey: id.uuidString) != nil else { return }
        try write(stored)
    }

    func retainProfiles(_ ids: Set<UUID>) throws {
        let stored = try load()
        let retained = stored.filter { key, _ in
            guard let id = UUID(uuidString: key) else { return true }
            return ids.contains(id)
        }
        if stored.count != retained.count { try write(retained) }
    }

    private func write(_ stored: [String: [String: String]]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFileStorage.writePrivateData(
            try encoder.encode(stored),
            to: storeURL
        )
    }

    private func load() throws -> [String: [String: String]] {
        guard FileManager.default.fileExists(atPath: storeURL.path) else {
            return [:]
        }
        return try JSONDecoder().decode(
            [String: [String: String]].self,
            from: Data(contentsOf: storeURL)
        )
    }
}
