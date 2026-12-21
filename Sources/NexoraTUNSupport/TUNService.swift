import Darwin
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
    func checkHealth(reply: @escaping @Sendable (Bool, Int32) -> Void)
    func flushDNSCache(reply: @escaping @Sendable () -> Void)
    func verifiedListeningPorts(for encodedPorts: Data, reply: @escaping @Sendable (Data) -> Void)
}

public enum TUNListeningPortInspector {
    public static let maximumQueryPorts = 16
    private static let maximumDescriptorCount = 65_536

    public static func encodePorts(_ ports: [Int]) -> Data {
        let sanitized = sanitizedPorts(ports)
        var data = Data(capacity: sanitized.count * 2)
        for port in sanitized {
            var value = UInt16(port).bigEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        return data
    }

    public static func decodePorts(_ data: Data) -> [Int] {
        guard data.count <= maximumQueryPorts * 2, data.count.isMultiple(of: 2) else {
            return []
        }
        let bytes = [UInt8](data)
        var ports: [Int] = []
        ports.reserveCapacity(bytes.count / 2)
        var index = 0
        while index + 1 < bytes.count {
            let port = Int(UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1]))
            if (1...65_535).contains(port) {
                ports.append(port)
            }
            index += 2
        }
        return sanitizedPorts(ports)
    }

    public static func sanitizedPorts(_ ports: [Int]) -> [Int] {
        var unique = Set<Int>()
        for port in ports where (1...65_535).contains(port) {
            unique.insert(port)
            if unique.count >= maximumQueryPorts {
                break
            }
        }
        return unique.sorted()
    }

    public static func listeningTCPPorts(pid: Int32, matching ports: [Int]) -> Set<Int> {
        guard pid > 0 else { return [] }
        let wanted = Set(sanitizedPorts(ports))
        guard !wanted.isEmpty else { return [] }
        let descriptors = listFileDescriptors(for: pid)
        guard !descriptors.isEmpty else { return [] }

        var matched = Set<Int>()
        let socketInfoSize = Int32(MemoryLayout<socket_fdinfo>.stride)
        for descriptor in descriptors where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let bytes = withUnsafeMutablePointer(to: &info) { pointer in
                proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, pointer, socketInfoSize)
            }
            guard bytes == socketInfoSize,
                  info.psi.soi_kind == SOCKINFO_TCP,
                  info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else {
                continue
            }
            let rawPort = UInt16(truncatingIfNeeded: info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport)
            let port = Int(UInt16(bigEndian: rawPort))
            if wanted.contains(port) {
                matched.insert(port)
                if matched.count == wanted.count {
                    break
                }
            }
        }
        return matched
    }

    private static func listFileDescriptors(for pid: Int32) -> [proc_fdinfo] {
        let entrySize = MemoryLayout<proc_fdinfo>.stride
        guard entrySize > 0 else { return [] }
        var capacity = 64
        for _ in 0..<4 {
            let estimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard estimate > 0 else { return [] }
            let estimatedCount = Int(estimate) / entrySize
            capacity = min(maximumDescriptorCount, max(capacity, estimatedCount + 32))
            let bufferSize = Int32(capacity * entrySize)
            var descriptors = [proc_fdinfo](
                repeating: proc_fdinfo(proc_fd: 0, proc_fdtype: 0),
                count: capacity
            )
            let filled = descriptors.withUnsafeMutableBytes { raw in
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, bufferSize)
            }
            guard filled >= 0 else { return [] }
            let count = Int(filled) / entrySize
            if count < capacity || capacity >= maximumDescriptorCount {
                return Array(descriptors.prefix(count))
            }
            capacity = min(maximumDescriptorCount, capacity * 2)
        }
        return []
    }
}

public enum CorePerformanceProfile: String, CaseIterable, Codable, Equatable, Identifiable, Sendable {
    case lightweight
    case highThroughput

    public var id: Self { self }

    public var goMemoryLimit: String {
        switch self {
        case .lightweight:
            "128MiB"
        case .highThroughput:
            "256MiB"
        }
    }

    public var goGC: String {
        switch self {
        case .lightweight:
            "50"
        case .highThroughput:
            "100"
        }
    }
}

public enum TUNConfiguration {
    public static let maximumSize = 8 * 1024 * 1024
    public static let highThroughputDirective = "# nexora-performance: high-throughput\n"
    public static let insecureTrojanDirective = "# nexora-allow-insecure-trojan: 1\n"

    public static func embeddingPerformanceProfile(_ profile: CorePerformanceProfile, in yaml: String) -> String {
        embeddingDirectives(performanceProfile: profile, allowInsecureTrojan: false, in: yaml)
    }

    public static func embeddingDirectives(
        performanceProfile: CorePerformanceProfile,
        allowInsecureTrojan: Bool,
        in yaml: String
    ) -> String {
        var prefix = ""
        if performanceProfile == .highThroughput {
            prefix += highThroughputDirective
        }
        if allowInsecureTrojan {
            prefix += insecureTrojanDirective
        }
        return prefix + yaml
    }

    public static func parseDirectives(in data: Data) -> (performanceProfile: CorePerformanceProfile, allowInsecureTrojan: Bool) {
        let highThroughput = Data(highThroughputDirective.utf8)
        let insecureTrojan = Data(insecureTrojanDirective.utf8)
        var offset = 0
        var profile: CorePerformanceProfile = .lightweight
        var allowInsecure = false
        while offset < data.count {
            let remaining = data[offset...]
            if remaining.starts(with: highThroughput) {
                profile = .highThroughput
                offset += highThroughput.count
            } else if remaining.starts(with: insecureTrojan) {
                allowInsecure = true
                offset += insecureTrojan.count
            } else {
                break
            }
        }
        return (profile, allowInsecure)
    }

    public static func requestedPerformanceProfile(in data: Data) -> CorePerformanceProfile {
        parseDirectives(in: data).performanceProfile
    }

    public static func requestedAllowInsecureTrojan(in data: Data) -> Bool {
        parseDirectives(in: data).allowInsecureTrojan
    }

    public struct NormalizedPair {
        public let privilegedYAML: String
        public let redactedYAML: String
        public let mapping: Node.Mapping
    }

    /// Converts the selected profile to a private helper configuration. The helper
    /// repeats this normalization at the privilege boundary, never accepting paths
    /// or executable names supplied by the caller.
    public static func normalized(yaml: String, secret: String) throws -> String {
        var config = try profileNode(yaml)
        return try normalized(config: &config, secret: secret)
    }

    /// Normalizes an already-composed mapping directly into privileged and secret-redacted
    /// YAML without serializing and re-parsing intermediate copies.
    public static func normalizedPair(from mapping: Node.Mapping, secret: String) throws -> NormalizedPair {
        var budget = maximumSize
        guard var config = try expanded(.mapping(mapping), depth: 0, budget: &budget, privileged: true).mapping else {
            throw TUNServiceError("The TUN profile must be a YAML mapping.")
        }
        let privilegedYAML = try normalized(config: &config, secret: secret)
        let redactedYAML = try serializeRedactingSecret(from: config)
        return NormalizedPair(privilegedYAML: privilegedYAML, redactedYAML: redactedYAML, mapping: config)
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
        config["external-controller-cors"] = [
            "allow-origins": Node([Node](), .implicit, Node.Sequence.Style.flow),
            "allow-private-network": Node("false", Tag(.bool)),
        ]
        config = removingUnmanagedListeners(from: config)
        for key in ["redir-port", "tproxy-port"] where config[key] != nil {
            config[key] = Node("0", Tag(.int))
        }
        for key in ["mixed-port", "port", "socks-port"] {
            guard let raw = config[key], raw.null == nil else { continue }
            guard let portValue = raw.int ?? raw.string.flatMap(Int.init),
                  portValue == 0 || (1024...65_535).contains(portValue) else {
                throw TUNServiceError("TUN requires unprivileged listener ports (1024-65535).")
            }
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
                let providerType = provider["type"]?.string?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if providerType == "file" {
                    throw TUNServiceError("TUN cannot copy external file provider '\(name)'. Use an inline or HTTP provider.")
                }
                if let providerType, !["http", "inline"].contains(providerType) {
                    throw TUNServiceError("TUN provider '\(name)' has an unsupported type.")
                }
                if providerType == "http" {
                    guard let rawURL = provider["url"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                          let url = URL(string: rawURL),
                          let scheme = url.scheme?.lowercased(),
                          ["http", "https"].contains(scheme),
                          let host = url.host, !host.isEmpty else {
                        throw TUNServiceError("TUN HTTP provider '\(name)' requires an http:// or https:// URL.")
                    }
                }
                provider["path"] = Node("providers/\(UUID().uuidString).yaml")
                providers[index].value = provider
            }
            config[group] = .mapping(providers)
        }
        // Only carry tuning options understood by the privileged helper.
        // Use the mixed TUN stack (system TCP and gVisor UDP).
        let requested = config["tun"]
        let enabled = Node("true", Tag(.bool))
        var tun: Node = ["enable": enabled, "stack": "mixed", "auto-route": enabled,
                         "auto-detect-interface": enabled, "endpoint-independent-nat": enabled,
                         "mtu": Node("1500", Tag(.int)),
                         "dns-hijack": ["any:53", "tcp://any:53"]]
        for key in [
            "mtu",
            "strict-route",
            "endpoint-independent-nat",
            "udp-timeout",
            "exclude-interface",
            "route-exclude-address",
            "inet4-route-exclude-address",
            "inet6-route-exclude-address",
        ] {
            if let value = requested?[key] {
                tun[key] = value
            }
        }
        config["tun"] = tun
        var dns: Node = config["dns"]?.mapping.map(Node.mapping) ?? [:]
        if let listenNode = dns["listen"], listenNode.null == nil {
            guard let listen = listenNode.string,
                  isValidLoopbackUnprivilegedEndpoint(listen) else {
                throw TUNServiceError("TUN DNS listener must use a loopback address and unprivileged port.")
            }
        }
        dns["enable"] = Node("true", Tag(.bool))
        if dns["nameserver"] == nil {
            dns["nameserver"] = ["https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query"]
            if dns["default-nameserver"] == nil {
                dns["default-nameserver"] = ["223.5.5.5", "119.29.29.29", "1.1.1.1", "8.8.8.8"]
            }
            if dns["proxy-server-nameserver"] == nil {
                dns["proxy-server-nameserver"] = ["https://223.5.5.5/dns-query", "https://doh.pub/dns-query", "https://1.1.1.1/dns-query"]
            }
        }
        config["dns"] = dns
        if dns["enhanced-mode"]?.string?.lowercased() == "fake-ip" {
            normalizeFakeIPSniffer(in: &config)
        }
        let yaml = try Yams.serialize(node: .mapping(config), allowUnicode: true)
        guard yaml.utf8.count <= maximumSize else { throw TUNServiceError("The normalized TUN profile is too large.") }
        return yaml
    }

    /// Each privileged TUN launch uses a fresh private runtime directory without a
    /// persisted fake-ip cache. When an app reconnects using a cached 198.18.x.x
    /// address, sniffing must override the destination with the TLS/HTTP/QUIC
    /// hostname so proxies without server-side sniffing (such as Hysteria2) do
    /// not dial the unroutable fake IP.
    private static func normalizeFakeIPSniffer(in config: inout Node.Mapping) {
        let enabled = Node("true", Tag(.bool))
        let defaultSniff: Node = [
            "HTTP": ["ports": [Node("80", Tag(.int)), "8080-8880"], "override-destination": enabled],
            "TLS": ["ports": [Node("443", Tag(.int)), Node("8443", Tag(.int))]],
            "QUIC": ["ports": [Node("443", Tag(.int)), Node("8443", Tag(.int))]],
        ]
        var sniffer: Node
        if let existing = config["sniffer"], existing.mapping != nil {
            if existing["enable"]?.bool == false { return }
            sniffer = existing
        } else if config["sniffer"] == nil {
            sniffer = [:]
        } else {
            return
        }
        sniffer["enable"] = enabled
        sniffer["force-dns-mapping"] = enabled
        sniffer["parse-pure-ip"] = enabled
        sniffer["override-destination"] = enabled
        if var sniff = sniffer["sniff"]?.mapping {
            for index in sniff.indices {
                var rule = sniff[index].value
                if rule["override-destination"]?.bool == false {
                    rule["override-destination"] = enabled
                    sniff[index].value = rule
                }
            }
            sniffer["sniff"] = .mapping(sniff)
        } else {
            sniffer["sniff"] = defaultSniff
        }
        config["sniffer"] = sniffer
    }

    public static func validateAtBoundary(_ data: Data) throws -> Data {
        guard data.count <= maximumSize, let yaml = String(data: data, encoding: .utf8) else {
            throw TUNServiceError("The TUN profile is invalid or too large.")
        }
        var config = try profileNode(yaml)
        guard let secret = config["secret"]?.string else { throw TUNServiceError("Missing authenticated TUN configuration.") }
        return Data(try normalized(config: &config, secret: secret).utf8)
    }

    public static func redactingSecret(from normalizedYAML: String) throws -> String {
        try serializeRedactingSecret(from: try profileNode(normalizedYAML))
    }

    private static func serializeRedactingSecret(from config: Node.Mapping) throws -> String {
        let redacted = Node.Mapping(
            config.compactMap { pair in
                if pair.key.string?.lowercased() == "secret" {
                    return nil
                }
                return (pair.key, pair.value)
            },
            config.tag,
            config.style,
            config.mark,
            config.anchor
        )
        return try Yams.serialize(node: .mapping(redacted), allowUnicode: true)
    }

    private static func isValidLoopbackUnprivilegedEndpoint(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: "http://\(trimmed)"),
              let host = components.host,
              ["127.0.0.1", "[::1]"].contains(host),
              components.user == nil,
              components.password == nil,
              components.path.isEmpty,
              components.query == nil,
              components.fragment == nil,
              let port = components.port,
              (1024...65_535).contains(port) else {
            return false
        }
        return true
    }

    /// Both launch paths use the same effective mapping before removing network entry points.
    public static func managedMapping(yaml: String) throws -> Node.Mapping {
        removingUnmanagedListeners(from: try profileNode(yaml, privileged: false))
    }

    /// Expands an already-composed root node and strips unmanaged entry points without re-parsing YAML.
    public static func managedMapping(from node: Node, rawByteCount: Int) throws -> Node.Mapping {
        guard rawByteCount <= maximumSize, node.mapping != nil else {
            throw TUNServiceError("The TUN profile is invalid or too large.")
        }
        var budget = maximumSize
        guard let mapping = try expanded(node, depth: 0, budget: &budget, privileged: false).mapping else {
            throw TUNServiceError("The TUN profile must be a YAML mapping.")
        }
        return removingUnmanagedListeners(from: mapping)
    }

    private static func removingUnmanagedListeners(from mapping: Node.Mapping) -> Node.Mapping {
        // Strip unmanaged inbound listeners, system/TLS trust overrides, NTP clock sync,
        // and external asset updaters in both ordinary proxy and privileged TUN modes.
        let restricted: Set<String> = [
            "listeners", "tunnels", "ss-config", "vmess-config", "tuic-server",
            "external-controller-unix", "external-controller-pipe", "external-controller-tls",
            "external-ui", "external-ui-url", "external-ui-name", "external-doh-server",
            "tls", "ntp", "geox-url", "geo-auto-update", "geo-update-interval", "ebpf",
        ]
        return Node.Mapping(mapping.filter { !restricted.contains($0.key.string?.lowercased() ?? "") },
                            mapping.tag, mapping.style, mapping.mark, mapping.anchor)
    }

    private static func profileNode(_ yaml: String, privileged: Bool = true) throws -> Node.Mapping {
        guard yaml.utf8.count <= maximumSize, let node = try Yams.compose(yaml: yaml), node.mapping != nil else {
            throw TUNServiceError("The TUN profile is invalid or too large.")
        }
        var budget = maximumSize
        guard let mapping = try expanded(node, depth: 0, budget: &budget, privileged: privileged).mapping else {
            throw TUNServiceError("The TUN profile must be a YAML mapping.")
        }
        return mapping
    }

    /// Resolve merges before enforcing helper policy. Keep the scalar's original spelling
    /// and quoting, even when a password or short-id looks like a YAML number.
    private static func expanded(_ node: Node, depth: Int, budget: inout Int, privileged: Bool) throws -> Node {
        budget -= 1
        guard depth < 64, budget >= 0 else { throw TUNServiceError("The expanded TUN profile is too large or deeply nested.") }
        switch node {
        case .scalar(var scalar):
            budget -= scalar.string.utf8.count
            guard budget >= 0 else { throw TUNServiceError("The expanded TUN profile is too large.") }
            scalar.anchor = nil
            return .scalar(scalar)
        case .sequence(let sequence):
            let items = try sequence.map { try expanded($0, depth: depth + 1, budget: &budget, privileged: privileged) }
            return .sequence(Node.Sequence(items, sequence.tag, sequence.style, sequence.mark))
        case .mapping(let mapping):
            var inherited: [(Node, Node)] = []
            var explicit: [(Node, Node)] = []
            for (key, value) in mapping {
                let field = try expanded(key, depth: depth + 1, budget: &budget, privileged: privileged)
                guard let name = field.scalar?.string else { throw TUNServiceError("Invalid TUN profile key.") }
                let child = try expanded(value, depth: depth + 1, budget: &budget, privileged: privileged)
                if key.tag == Tag(.merge) {
                    let sources = child.sequence.map(Array.init) ?? [child]
                    for source in sources.reversed() {
                        guard let fields = source.mapping else { throw TUNServiceError("Invalid TUN profile merge.") }
                        inherited.append(contentsOf: fields.map { ($0.key, $0.value) })
                    }
                } else {
                    if privileged, ["certificate", "private-key", "client-cert", "client-key", "ca", "ca-file"].contains(name),
                       let path = child.scalar?.string {
                        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty, !(trimmed.hasPrefix("-----BEGIN ") && trimmed.contains("-----END ")) {
                            throw TUNServiceError("TUN requires inline PEM certificates; external certificate files are not read with administrator privileges.")
                        }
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
