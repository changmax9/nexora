import Foundation
import Security
import Yams

public enum TUNServiceIdentity {
    public static let name = "com.maxchang.Nexora.TUNHelper"
    public static let plistName = name + ".plist"

    public static func teamIdentifier() throws -> String {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let team = (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]+$", options: .regularExpression) != nil else {
            throw TUNServiceError("TUN requires Nexora and its helper to be signed with an Apple development or distribution certificate.")
        }
        return team
    }

    public static func requirement(identifier: String, teamIdentifier: String) throws -> String {
        guard teamIdentifier.range(of: "^[A-Z0-9]+$", options: .regularExpression) != nil else {
            throw TUNServiceError("TUN requires Nexora and its helper to be signed with an Apple development or distribution certificate.")
        }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
    }

    public static func requirement(identifier: String) throws -> String {
        try requirement(identifier: identifier, teamIdentifier: teamIdentifier())
    }
}

public struct TUNExecutableSnapshot: Equatable, Sendable {
    public let path: String
    public let device: UInt64
    public let inode: UInt64

    public init(path: String, device: UInt64, inode: UInt64) {
        self.path = path
        self.device = device
        self.inode = inode
    }

    public static func capture(path: String) -> TUNExecutableSnapshot? {
        let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolvedPath),
              let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value else {
            return nil
        }
        return TUNExecutableSnapshot(
            path: path,
            device: device,
            inode: inode
        )
    }

    public func matchesCurrentOnDisk() -> Bool {
        Self.capture(path: path) == self
    }
}

public enum TUNHelperLifecyclePolicy {
    // Keep normal idle exit past launchd's 10s minimum-runtime throttle window.
    public static let minimumRuntimeSeconds: TimeInterval = 12
    public static let defaultIdleGraceSeconds: TimeInterval = 15

    public static func shouldRejectAndExitOnIncomingConnection(
        binaryMatchesOnDisk: Bool,
        hasActiveProcess: Bool
    ) -> Bool {
        !binaryMatchesOnDisk && !hasActiveProcess
    }

    public static func idleExitDelay(
        binaryMatchesOnDisk: Bool,
        uptimeSeconds: TimeInterval,
        minimumRuntimeSeconds: TimeInterval = minimumRuntimeSeconds,
        idleGraceSeconds: TimeInterval = defaultIdleGraceSeconds
    ) -> TimeInterval {
        guard binaryMatchesOnDisk else { return 0 }
        return max(idleGraceSeconds, max(0, minimumRuntimeSeconds - uptimeSeconds))
    }
}

public struct TUNServiceError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

@objc public protocol TUNHelperProtocol {
    func start(configuration: Data, reply: @escaping @Sendable (String?) -> Void)
    func stop(reply: @escaping @Sendable () -> Void)
    func status(reply: @escaping @Sendable (Bool, String) -> Void)
}

public enum TUNConfiguration {
    public static let maximumSize = 8 * 1024 * 1024

    /// Converts the selected profile to a private helper configuration. The helper
    /// repeats this normalization at the privilege boundary, never accepting paths
    /// or executable names supplied by the caller.
    public static func normalized(yaml: String, secret: String) throws -> String {
        var config = try profileNode(yaml)
        return try normalized(config: &config, secret: secret)
    }

    private static func normalized(config: inout Node.Mapping, secret: String) throws -> String {
        guard secret.count >= 32 else { throw TUNServiceError("Missing authenticated TUN configuration.") }
        guard let controller = config["external-controller"]?.string,
              controller.hasPrefix("127.0.0.1:"),
              let port = Int(controller.dropFirst("127.0.0.1:".count)), (1024...65535).contains(port) else {
            throw TUNServiceError("TUN requires a private loopback controller on an unprivileged port.")
        }
        config["secret"] = Node(secret, Tag(.str), .singleQuoted)
        config["allow-lan"] = Node("false", Tag(.bool))
        config["bind-address"] = Node("127.0.0.1")
        for key in ["external-controller-unix", "external-controller-pipe", "external-controller-tls", "external-ui", "external-ui-url", "external-ui-name", "tls", "listeners"] {
            config[key] = nil
        }
        for group in ["proxy-providers", "rule-providers"] {
            guard var providers = config[group]?.mapping else { continue }
            for index in providers.indices {
                var provider = providers[index].value
                let name = providers[index].key.string ?? group
                guard provider.mapping != nil else { throw TUNServiceError("Invalid TUN provider.") }
                if let path = provider["path"]?.string {
                    guard !path.hasPrefix("/"), !path.hasPrefix("~"),
                          !path.split(separator: "/").contains(".."), !path.contains("\\") else {
                        throw TUNServiceError("TUN provider '\(name)' uses an external file path. Import a profile with relative provider paths.")
                    }
                }
                if provider["type"]?.string == "file" {
                    throw TUNServiceError("TUN cannot copy external file provider '\(name)'. Use an inline or HTTP provider.")
                }
                provider["path"] = Node("providers/\(UUID().uuidString).yaml")
                providers[index].value = provider
            }
            config[group] = .mapping(providers)
        }
        // Only carry tuning options understood by the privileged helper.
        let requested = config["tun"]
        let enabled = Node("true", Tag(.bool))
        var tun: Node = ["enable": enabled, "stack": "gvisor", "auto-route": enabled,
                         "auto-detect-interface": enabled, "dns-hijack": ["any:53", "tcp://any:53"]]
        for key in ["mtu", "route-exclude-address", "inet4-route-exclude-address", "inet6-route-exclude-address"] {
            tun[key] = requested?[key]
        }
        config["tun"] = tun
        var dns: Node = config["dns"]?.mapping.map(Node.mapping) ?? [:]
        dns["enable"] = Node("true", Tag(.bool))
        if dns["nameserver"] == nil { dns["nameserver"] = ["https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query"] }
        config["dns"] = dns
        let yaml = try Yams.serialize(node: .mapping(config), allowUnicode: true)
        guard yaml.utf8.count <= maximumSize else { throw TUNServiceError("The normalized TUN profile is too large.") }
        return yaml
    }

    public static func validateAtBoundary(_ data: Data) throws -> Data {
        guard data.count <= maximumSize, let yaml = String(data: data, encoding: .utf8) else {
            throw TUNServiceError("The TUN profile is invalid or too large.")
        }
        var config = try profileNode(yaml)
        guard let secret = config["secret"]?.string else { throw TUNServiceError("Missing authenticated TUN configuration.") }
        return Data(try normalized(config: &config, secret: secret).utf8)
    }

    private static func profileNode(_ yaml: String) throws -> Node.Mapping {
        guard yaml.utf8.count <= maximumSize, let node = try Yams.compose(yaml: yaml), node.mapping != nil else {
            throw TUNServiceError("The TUN profile is invalid or too large.")
        }
        var budget = maximumSize
        guard let mapping = try expanded(node, depth: 0, budget: &budget).mapping else {
            throw TUNServiceError("The TUN profile must be a YAML mapping.")
        }
        return mapping
    }

    /// Resolve merges before enforcing helper policy. Keep the scalar's original spelling
    /// and quoting, even when a password or short-id looks like a YAML number.
    private static func expanded(_ node: Node, depth: Int, budget: inout Int) throws -> Node {
        budget -= 1
        guard depth < 64, budget >= 0 else { throw TUNServiceError("The expanded TUN profile is too large or deeply nested.") }
        switch node {
        case .scalar(var scalar):
            budget -= scalar.string.utf8.count
            guard budget >= 0 else { throw TUNServiceError("The expanded TUN profile is too large.") }
            scalar.anchor = nil
            return .scalar(scalar)
        case .sequence(let sequence):
            return Node(try sequence.map { try expanded($0, depth: depth + 1, budget: &budget) }, sequence.tag, sequence.style)
        case .mapping(let mapping):
            var inherited: [(Node, Node)] = []
            var explicit: [(Node, Node)] = []
            for (key, value) in mapping {
                let field = try expanded(key, depth: depth + 1, budget: &budget)
                guard let name = field.scalar?.string else { throw TUNServiceError("Invalid TUN profile key.") }
                let child = try expanded(value, depth: depth + 1, budget: &budget)
                if key.tag == Tag(.merge) {
                    let sources = child.sequence.map(Array.init) ?? [child]
                    for source in sources.reversed() {
                        guard let fields = source.mapping else { throw TUNServiceError("Invalid TUN profile merge.") }
                        inherited.append(contentsOf: fields.map { ($0.key, $0.value) })
                    }
                } else {
                    if ["certificate", "private-key", "client-cert", "client-key", "ca"].contains(name),
                       let path = child.scalar?.string, !path.isEmpty, !path.contains("-----BEGIN ") {
                        throw TUNServiceError("TUN requires inline PEM certificates; external certificate files are not read with administrator privileges.")
                    }
                    explicit.append((field, child))
                }
            }
            var seen = Set<String>()
            let fields = (inherited + explicit).reversed().filter { seen.insert($0.0.scalar!.string).inserted }
            return Node(Array(fields.reversed()), mapping.tag, mapping.style)
        case .alias:
            throw TUNServiceError("Unresolved TUN profile alias.")
        }
    }
}
