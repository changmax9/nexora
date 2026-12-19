import Foundation

public struct ManagedProfile: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public let managedConfigURL: URL
    public let importedAt: Date
    public let subscriptionURL: URL?
    public var trafficUsage: ProfileTrafficUsage?

    public init(
        id: UUID, name: String, managedConfigURL: URL, importedAt: Date,
        subscriptionURL: URL? = nil, trafficUsage: ProfileTrafficUsage? = nil
    ) {
        self.id = id
        self.name = name
        self.managedConfigURL = managedConfigURL
        self.importedAt = importedAt
        self.subscriptionURL = subscriptionURL
        self.trafficUsage = trafficUsage
    }
}

public enum ManagedProfileError: Error, Equatable, LocalizedError {
    case unsupportedFile
    case validationFailed(String)
    case profileNotFound
    case invalidName

    public var errorDescription: String? {
        switch self {
        case .unsupportedFile:
            "Choose a .yaml or .yml Mihomo configuration."
        case let .validationFailed(message):
            message
        case .profileNotFound:
            "The selected managed profile no longer exists."
        case .invalidName:
            "Profile names cannot be empty."
        }
    }
}

public struct ManagedProfileRepository: Sendable {
    public let rootURL: URL

    private var profilesDirectory: URL {
        rootURL.appendingPathComponent("Profiles", isDirectory: true)
    }

    private var registryURL: URL {
        rootURL.appendingPathComponent("profiles.json")
    }

    public var runtimeConfigURL: URL {
        runtimeDirectoryURL.appendingPathComponent("config.yaml")
    }

    public var runtimeDirectoryURL: URL {
        rootURL.appendingPathComponent("Runtime", isDirectory: true)
    }

    public init(rootURL: URL = Self.defaultRootURL()) {
        self.rootURL = rootURL
    }

    public static func defaultRootURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Nexora", isDirectory: true)
    }

    @MainActor
    public func importProfile(
        from sourceURL: URL,
        name: String? = nil,
        subscriptionURL: URL? = nil,
        trafficUsage: ProfileTrafficUsage? = nil,
        validate: (URL) async -> ConfigValidationResult
    ) async throws -> ManagedProfile {
        try Task.checkCancellation()
        let fileExtension = sourceURL.pathExtension.lowercased()
        guard fileExtension == "yaml" || fileExtension == "yml" else {
            throw ManagedProfileError.unsupportedFile
        }

        let id = UUID()
        let stagingDirectory = rootURL
            .appendingPathComponent(".staging", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
        let stagedURL = stagingDirectory.appendingPathComponent("config.yaml")
        let destinationDirectory = profilesDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        let destinationURL = destinationDirectory.appendingPathComponent("config.yaml")

        try PrivateFileStorage.ensurePrivateDirectory(at: stagingDirectory)
        do {
            try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
            PrivateFileStorage.restrictPermissions(ofFileAt: stagedURL)
            switch await validate(stagedURL) {
            case .success:
                break
            case let .failure(message):
                throw ManagedProfileError.validationFailed(message)
            }
            try Task.checkCancellation()

            var registry = try loadRegistry()
            let importedAt = Date()
            let usage = trafficUsage ?? (try? String(contentsOf: stagedURL, encoding: .utf8))
                .flatMap { ProfileTrafficMetadata.usage(in: $0, updatedAt: importedAt) }

            try PrivateFileStorage.ensurePrivateDirectory(at: profilesDirectory)
            try FileManager.default.moveItem(at: stagingDirectory, to: destinationDirectory)
            try? PrivateFileStorage.ensurePrivateDirectory(at: destinationDirectory)
            PrivateFileStorage.restrictPermissions(ofFileAt: destinationURL)

            let profile = ManagedProfile(
                id: id,
                name: name ?? sourceURL.deletingPathExtension().lastPathComponent,
                managedConfigURL: destinationURL,
                importedAt: importedAt,
                subscriptionURL: subscriptionURL,
                trafficUsage: usage
            )
            registry.profiles.append(profile)
            if registry.selectedProfileID == nil {
                registry.selectedProfileID = profile.id
            }
            try saveRegistry(registry)
            return profile
        } catch {
            try? FileManager.default.removeItem(at: stagingDirectory)
            try? FileManager.default.removeItem(at: destinationDirectory)
            throw error
        }
    }

    /// Commit the validated download at the existing Finder URL, preserving the profile identity.
    func saveSubscriptionUpdate(
        _ id: ManagedProfile.ID, data: Data, configurationChanged: Bool, trafficUsage: ProfileTrafficUsage?
    ) throws {
        let original = try loadRegistry()
        guard let index = original.profiles.firstIndex(where: { $0.id == id }) else {
            throw ManagedProfileError.profileNotFound
        }
        let profile = original.profiles[index]
        let newUsage = trafficUsage ?? String(data: data, encoding: .utf8)
            .flatMap { ProfileTrafficMetadata.usage(in: $0, updatedAt: Date()) }
        let metadataChanged = newUsage != nil && newUsage != profile.trafficUsage
        if metadataChanged {
            var registry = original
            registry.profiles[index].trafficUsage = newUsage
            try saveRegistry(registry)
        }
        guard configurationChanged else { return }
        do {
            try PrivateFileStorage.writePrivateData(data, to: profile.managedConfigURL)
        } catch {
            if metadataChanged {
                _ = try? saveRegistry(original)
            }
            throw error
        }
    }

    func registeredProfiles() throws -> [ManagedProfile] {
        try loadRegistry().profiles
    }

    public func loadProfiles() throws -> [ManagedProfile] {
        try loadRegistry().profiles.map { stored in
            var profile = stored
            if profile.trafficUsage == nil,
               let yaml = try? String(contentsOf: profile.managedConfigURL, encoding: .utf8) {
                profile.trafficUsage = ProfileTrafficMetadata.usage(in: yaml, updatedAt: profile.importedAt)
            }
            return profile
        }
    }

    public func selectedProfileID() throws -> ManagedProfile.ID? {
        try loadRegistry().selectedProfileID
    }

    public func select(_ id: ManagedProfile.ID) throws {
        var registry = try loadRegistry()
        guard registry.profiles.contains(where: { $0.id == id }) else {
            throw ManagedProfileError.profileNotFound
        }
        registry.selectedProfileID = id
        try saveRegistry(registry)
    }

    public func updateTrafficUsage(_ usage: ProfileTrafficUsage, for id: ManagedProfile.ID) throws {
        var registry = try loadRegistry()
        guard let index = registry.profiles.firstIndex(where: { $0.id == id }) else {
            throw ManagedProfileError.profileNotFound
        }
        registry.profiles[index].trafficUsage = usage
        try saveRegistry(registry)
    }

    @discardableResult
    public func rename(_ id: ManagedProfile.ID, to name: String) throws -> ManagedProfile {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw ManagedProfileError.invalidName
        }

        var registry = try loadRegistry()
        guard let index = registry.profiles.firstIndex(where: { $0.id == id }) else {
            throw ManagedProfileError.profileNotFound
        }
        registry.profiles[index].name = trimmedName
        let renamedProfile = registry.profiles[index]
        try saveRegistry(registry)
        return renamedProfile
    }

    public func remove(_ id: ManagedProfile.ID) throws {
        var registry = try loadRegistry()
        guard let profile = registry.profiles.first(where: { $0.id == id }) else {
            throw ManagedProfileError.profileNotFound
        }
        registry.profiles.removeAll { $0.id == id }
        if registry.selectedProfileID == id {
            registry.selectedProfileID = registry.profiles.first?.id
        }
        try saveRegistry(registry)
        try? FileManager.default.removeItem(at: profile.managedConfigURL.deletingLastPathComponent())
    }

    @discardableResult
    public func materialize(profile: ManagedProfile) throws -> URL {
        guard FileManager.default.fileExists(atPath: profile.managedConfigURL.path) else {
            throw ManagedProfileError.profileNotFound
        }
        let data = try Data(contentsOf: profile.managedConfigURL)
        try PrivateFileStorage.writePrivateData(data, to: runtimeConfigURL)
        return runtimeConfigURL
    }

    private func loadRegistry() throws -> Registry {
        guard FileManager.default.fileExists(atPath: registryURL.path) else {
            return Registry(profiles: [], selectedProfileID: nil)
        }
        return try JSONDecoder.managedProfiles.decode(Registry.self, from: Data(contentsOf: registryURL))
    }

    private func saveRegistry(_ registry: Registry) throws {
        try PrivateFileStorage.writePrivateData(
            try JSONEncoder.managedProfiles.encode(registry),
            to: registryURL
        )
    }
}

private struct Registry: Codable {
    var profiles: [ManagedProfile]
    var selectedProfileID: ManagedProfile.ID?
}

private extension JSONEncoder {
    static var managedProfiles: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static var managedProfiles: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
