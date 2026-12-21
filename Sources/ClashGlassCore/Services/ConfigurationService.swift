import Foundation
import NexoraTUNSupport
import Yams

/// Only immutable settings and file locations cross back to the presentation actor.
actor ConfigurationService {
    struct Candidate: Sendable {
        let prepared: PreparedRuntimeConfiguration
        let settings: MihomoConfigurationSettings

        init(_ prepared: PreparedRuntimeConfiguration) throws {
            self.prepared = prepared
            self.settings = try prepared.settings ?? MihomoConfigurationInspector.inspect(url: prepared.configURL)
        }
    }

    private let preparer: RuntimeConfigurationPreparer

    init(_ preparer: RuntimeConfigurationPreparer) {
        self.preparer = preparer
    }

    struct Source: Sendable {
        let settings: MihomoConfigurationSettings
        let targets: [RoutingProxyTarget]

        init(_ url: URL) throws {
            let yaml = try String(contentsOf: url, encoding: .utf8)
            guard let node = try Yams.compose(yaml: yaml), node.mapping != nil else {
                throw MihomoConfigurationInspectionError.invalidMapping
            }
            settings = try MihomoConfigurationInspector.inspect(node: node)
            targets = RoutingProxyTargetCatalog.staticTargets(fromNode: node)
        }
    }

    func source(_ url: URL) throws -> Source {
        try Source(url)
    }

    func hasVPNTarget(_ url: URL) throws -> Bool {
        try RoutingVPNTargetResolver.target(from: String(contentsOf: url, encoding: .utf8)) != nil
    }

    func savedBytes(_ url: URL) throws -> Data { try Data(contentsOf: url) }

    func write(_ data: Data, to url: URL) throws {
        try PrivateFileStorage.writePrivateData(data, to: url)
    }

    func contentsEqual(_ first: URL, _ second: URL) -> Bool {
        FileManager.default.contentsEqual(atPath: first.path, andPath: second.path)
    }

    func legacyQuotas(_ profiles: [ManagedProfile]) -> [UUID: ProfileTrafficUsage] {
        var result = [UUID: ProfileTrafficUsage]()
        for profile in profiles where profile.trafficUsage == nil {
            if let yaml = try? String(contentsOf: profile.managedConfigURL, encoding: .utf8) {
                result[profile.id] = ProfileTrafficMetadata.usage(in: yaml, updatedAt: profile.importedAt)
            }
        }
        return result
    }

    func compatibleYAML(_ source: URL) throws -> String? {
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= ManagedProfileDownloader.maximumPayloadBytes else {
            throw ManagedProfileDownloadError.payloadTooLarge
        }
        return try preparer.validationConfiguration(yaml: String(contentsOf: source, encoding: .utf8))
    }

    func insecureTrojanProfileIDs(_ profiles: [ManagedProfile]) -> Set<UUID> {
        var flagged = Set<UUID>()
        for profile in profiles {
            if let source = try? Source(profile.managedConfigURL),
               source.settings.hasInsecureTrojanSkipCertVerify {
                flagged.insert(profile.id)
            }
        }
        return flagged
    }

    func prepare(sourceURL: URL, runtimeDirectoryURL: URL, routingOverrides: [RoutingOverride],
                 privilegedTUN: Bool, disableTUN: Bool, unifiedDelay: Bool,
                 protocolOptimization: ProtocolOptimizationSettings = .standard,
                 performanceProfile: CorePerformanceProfile = .lightweight,
                 allowInsecureTrojan: Bool = false) throws -> Candidate {
        try Task.checkCancellation()
        return try Candidate(preparer.prepare(
            sourceURL: sourceURL, runtimeDirectoryURL: runtimeDirectoryURL,
            routingOverrides: routingOverrides, privilegedTUN: privilegedTUN,
            disableTUN: disableTUN, unifiedDelay: unifiedDelay,
            protocolOptimization: protocolOptimization,
            performanceProfile: performanceProfile,
            allowInsecureTrojan: allowInsecureTrojan
        ))
    }

    func prepareForHotReload(sourceURL: URL, runtimeDirectoryURL: URL, routingOverrides: [RoutingOverride],
                             mixedPort: Int, controllerPort: Int, dnsListenPort: Int?,
                             controllerSecret: String?, unifiedDelay: Bool,
                             protocolOptimization: ProtocolOptimizationSettings = .standard) throws -> Candidate {
        try Task.checkCancellation()
        return try Candidate(preparer.prepareForHotReload(
            sourceURL: sourceURL, runtimeDirectoryURL: runtimeDirectoryURL, routingOverrides: routingOverrides,
            mixedPort: mixedPort, controllerPort: controllerPort, dnsListenPort: dnsListenPort,
            controllerSecret: controllerSecret, unifiedDelay: unifiedDelay,
            protocolOptimization: protocolOptimization
        ))
    }

    struct RuleMismatch: Error {}

    /// Compare the managed rule prefix, including generated aliases and the
    /// boundary with subscription rules when the last override is removed.
    func verifyRules(_ response: Data, configURL: URL, prefixCount: Int) throws {
        struct Response: Decodable {
            struct Rule: Decodable {
                let type: String?
                let payload: String?
                let proxy: String?
            }
            let rules: [Rule]
        }
        let config = try Yams.compose(yaml: String(contentsOf: configURL, encoding: .utf8))
        let desired = MihomoYAMLValue.value("rules", in: config)?.array() ?? []
        let live = try JSONDecoder().decode(Response.self, from: response).rules
        let mismatch = RuleMismatch()
        for index in 0..<prefixCount {
            guard index < desired.count else {
                if index < live.count { throw mismatch }
                break
            }
            guard index < live.count else { throw mismatch }
            let parts = (desired[index].string ?? "").split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            let actual = live[index]
            let isSuffix = actual.type?.lowercased().replacingOccurrences(of: "-", with: "") == "domainsuffix"
            if parts.first?.uppercased() == "DOMAIN-SUFFIX", parts.count >= 3 {
                guard isSuffix, actual.payload?.lowercased() == parts[1].lowercased(),
                      actual.proxy == parts[2] else { throw mismatch }
            } else if isSuffix {
                throw mismatch
            }
        }
    }

    /// A PATCH changes the running mode without updating config.yaml.
    /// Embed the confirmed value in the rollback document so rollback does not depend on PATCH.
    func restore(_ data: Data, mode: OutboundMode, at url: URL) throws {
        guard var document = try Yams.compose(yaml: String(decoding: data, as: UTF8.self)),
              document.mapping != nil else { throw MihomoConfigurationInspectionError.invalidMapping }
        document["mode"] = Node(mode.rawValue, Tag(.str))
        try PrivateFileStorage.writePrivateString(try Yams.serialize(node: document, allowUnicode: true), to: url)
    }
}
