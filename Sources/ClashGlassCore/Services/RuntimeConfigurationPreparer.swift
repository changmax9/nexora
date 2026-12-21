import Darwin
import Foundation
import NexoraTUNSupport
import Yams

public struct PreparedRuntimeConfiguration: Equatable, Sendable {
    public let configURL: URL
    public let runtimeDirectoryURL: URL
    public let mixedPort: Int
    public let controllerURL: URL
    public let controllerSecret: String?
    public let dnsListenPort: Int?
    public let privilegedConfigurationData: Data?
    public let settings: MihomoConfigurationSettings?

    public init(
        configURL: URL,
        runtimeDirectoryURL: URL,
        mixedPort: Int,
        controllerURL: URL,
        controllerSecret: String?,
        dnsListenPort: Int?,
        privilegedConfigurationData: Data? = nil,
        settings: MihomoConfigurationSettings? = nil
    ) {
        self.configURL = configURL
        self.runtimeDirectoryURL = runtimeDirectoryURL
        self.mixedPort = mixedPort
        self.controllerURL = controllerURL
        self.controllerSecret = controllerSecret
        self.dnsListenPort = dnsListenPort
        self.privilegedConfigurationData = privilegedConfigurationData
        self.settings = settings
    }
}

public struct RuntimePortAllocator: Sendable {
    private let isTCPPortAvailable: @Sendable (String, Int) -> Bool
    private let isUDPPortAvailable: @Sendable (String, Int) -> Bool
    private let canReusePrivilegedTCPPort: @Sendable (String, Int) -> Bool

    public init() {
        isTCPPortAvailable = Self.canBindTCP
        isUDPPortAvailable = Self.canBindUDP
        canReusePrivilegedTCPPort = Self.hasNoActiveTCPListener
    }

    public init(
        isTCPPortAvailable: @escaping @Sendable (String, Int) -> Bool,
        isUDPPortAvailable: @escaping @Sendable (String, Int) -> Bool,
        canReusePrivilegedTCPPort: @escaping @Sendable (String, Int) -> Bool = { _, _ in false }
    ) {
        self.isTCPPortAvailable = isTCPPortAvailable
        self.isUDPPortAvailable = isUDPPortAvailable
        self.canReusePrivilegedTCPPort = canReusePrivilegedTCPPort
    }

    public func availableTCPPort(
        host: String,
        preferredPort: Int,
        excluding: Set<Int> = [],
        privileged: Bool = false
    ) throws -> Int {
        try availablePort(host: host, preferredPort: preferredPort, excluding: excluding) { host, port in
            isTCPPortAvailable(host, port) || (privileged && canReusePrivilegedTCPPort(host, port))
        }
    }

    public func availableTCPAndUDPPort(host: String, preferredPort: Int, excluding: Set<Int> = []) throws -> Int {
        try availablePort(host: host, preferredPort: preferredPort, excluding: excluding) { host, port in
            isTCPPortAvailable(host, port) && isUDPPortAvailable(host, port)
        }
    }

    private func availablePort(
        host: String,
        preferredPort: Int,
        excluding: Set<Int>,
        isAvailable: (String, Int) -> Bool
    ) throws -> Int {
        guard (1...65_535).contains(preferredPort) else {
            throw RuntimeConfigurationError.noAvailablePort(preferredPort)
        }
        for port in preferredPort...min(preferredPort + 200, 65_535)
            where !excluding.contains(port) && isAvailable(host, port) {
            return port
        }
        throw RuntimeConfigurationError.noAvailablePort(preferredPort)
    }

    private static func canBindTCP(host: String, port: Int) -> Bool {
        let bindHost = normalizedBindHost(host)
        guard canBind(host: bindHost, port: port, socketType: SOCK_STREAM, reuseAddress: true) else {
            return false
        }
        // On macOS/BSD, SO_REUSEADDR lets a specific loopback bind succeed alongside
        // an active wildcard listener (0.0.0.0 or dual-stack [::]). Check 0.0.0.0 too
        // so TIME_WAIT sockets can be reused without colliding with wildcard listeners.
        if bindHost != "0.0.0.0" {
            return canBind(host: "0.0.0.0", port: port, socketType: SOCK_STREAM, reuseAddress: true)
        }
        return true
    }

    private static func canBindUDP(host: String, port: Int) -> Bool {
        canBind(host: normalizedBindHost(host), port: port, socketType: SOCK_DGRAM, reuseAddress: false)
    }

    private static func normalizedBindHost(_ host: String) -> String {
        host == "localhost" ? "127.0.0.1" : host
    }

    private static func canBind(host: String, port: Int, socketType: Int32, reuseAddress: Bool) -> Bool {
        let descriptor = socket(AF_INET, socketType, 0)
        guard descriptor >= 0 else {
            return false
        }
        defer { close(descriptor) }

        if reuseAddress {
            var enabled: Int32 = 1
            guard setsockopt(
                descriptor,
                SOL_SOCKET,
                SO_REUSEADDR,
                &enabled,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                return false
            }
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
            return false
        }

        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.bind(descriptor, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    /// On macOS/BSD, a non-root bind(..., SO_REUSEADDR) returns EADDRINUSE when
    /// TIME_WAIT/FIN_WAIT_2 sockets from an earlier root-owned TUN Mihomo remain
    /// on the port, even though the replacement root-owned Mihomo can reuse it.
    /// Confirm no live TCP listener is accepting connections on loopback before
    /// allowing privileged TUN launches to keep the preferred port.
    private static func hasNoActiveTCPListener(host: String, port: Int) -> Bool {
        let probeHost: String
        let normalized = normalizedBindHost(host)
        probeHost = normalized == "0.0.0.0" ? "127.0.0.1" : normalized

        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }

        let flags = fcntl(descriptor, F_GETFL, 0)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            return false
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, probeHost, &address.sin_addr) == 1 else {
            return false
        }

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.connect(descriptor, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 {
            return false
        }
        if errno == ECONNREFUSED {
            return true
        }
        guard errno == EINPROGRESS else {
            return false
        }

        var descriptorSet = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        guard Darwin.poll(&descriptorSet, 1, 30) > 0 else {
            return false
        }
        var socketError: Int32 = 0
        var errorLength = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &socketError, &errorLength) == 0 else {
            return false
        }
        return socketError == ECONNREFUSED
    }
}

public struct RuntimeConfigurationPreparer: Sendable {
    public let geoDataSourceURL: URL?
    public let portAllocator: RuntimePortAllocator

    public init(
        geoDataSourceURL: URL? = Self.defaultGeoDataSourceURL(),
        portAllocator: RuntimePortAllocator = RuntimePortAllocator()
    ) {
        self.geoDataSourceURL = geoDataSourceURL
        self.portAllocator = portAllocator
    }

    public func prepare(
        sourceURL: URL,
        runtimeDirectoryURL: URL,
        routingOverrides: [RoutingOverride] = [],
        privilegedTUN: Bool = false,
        disableTUN: Bool = false,
        unifiedDelay: Bool = false,
        protocolOptimization: ProtocolOptimizationSettings = .standard,
        performanceProfile: CorePerformanceProfile = .lightweight,
        allowInsecureTrojan: Bool = false
    ) throws -> PreparedRuntimeConfiguration {
        let sourceYAML = try String(contentsOf: sourceURL, encoding: .utf8)
        guard let sourceNode = try Yams.compose(yaml: sourceYAML), sourceNode.mapping != nil else {
            throw MihomoConfigurationInspectionError.invalidMapping
        }
        let settings = try MihomoConfigurationInspector.inspect(node: sourceNode)
        let vpnRuleTarget = try resolveVPNRuleTarget(
            sourceNode: sourceNode,
            routingOverrides: routingOverrides
        )
        let mixedPort = try portAllocator.availableTCPPort(
            host: "127.0.0.1",
            preferredPort: settings.httpPort,
            privileged: privilegedTUN
        )
        let controllerPort = try portAllocator.availableTCPPort(
            host: "127.0.0.1",
            preferredPort: settings.controllerPort,
            excluding: [mixedPort],
            privileged: privilegedTUN
        )
        let dnsListenPort: Int?
        if let preferredDNSPort = settings.dnsListenPort {
            dnsListenPort = try portAllocator.availableTCPAndUDPPort(
                host: "127.0.0.1",
                preferredPort: preferredDNSPort,
                excluding: [mixedPort, controllerPort]
            )
        } else {
            dnsListenPort = nil
        }

        return try finalizePreparedConfiguration(
            sourceYAML: sourceYAML,
            sourceNode: sourceNode,
            runtimeDirectoryURL: runtimeDirectoryURL,
            mixedPort: mixedPort,
            controllerPort: controllerPort,
            dnsListenPort: dnsListenPort,
            routingOverrides: routingOverrides,
            vpnRuleTarget: vpnRuleTarget,
            privilegedTUN: privilegedTUN,
            disableTUN: disableTUN,
            unifiedDelay: unifiedDelay,
            protocolOptimization: protocolOptimization,
            performanceProfile: performanceProfile,
            allowInsecureTrojan: allowInsecureTrojan
        )
    }

    public func prepareForHotReload(
        sourceURL: URL,
        runtimeDirectoryURL: URL,
        routingOverrides: [RoutingOverride] = [],
        mixedPort: Int,
        controllerPort: Int,
        dnsListenPort: Int?,
        controllerSecret: String? = nil,
        unifiedDelay: Bool = false,
        protocolOptimization: ProtocolOptimizationSettings = .standard
    ) throws -> PreparedRuntimeConfiguration {
        let sourceYAML = try String(contentsOf: sourceURL, encoding: .utf8)
        guard let sourceNode = try Yams.compose(yaml: sourceYAML), sourceNode.mapping != nil else {
            throw MihomoConfigurationInspectionError.invalidMapping
        }
        let settings = try MihomoConfigurationInspector.inspect(node: sourceNode)
        let vpnRuleTarget = try resolveVPNRuleTarget(
            sourceNode: sourceNode,
            routingOverrides: routingOverrides
        )
        return try finalizePreparedConfiguration(
            sourceYAML: sourceYAML,
            sourceNode: sourceNode,
            runtimeDirectoryURL: runtimeDirectoryURL,
            mixedPort: mixedPort,
            controllerPort: controllerPort,
            dnsListenPort: settings.dnsListenPort == nil ? nil : (dnsListenPort ?? settings.dnsListenPort),
            routingOverrides: routingOverrides,
            vpnRuleTarget: vpnRuleTarget,
            privilegedTUN: false,
            disableTUN: true,
            existingControllerSecret: controllerSecret,
            unifiedDelay: unifiedDelay,
            protocolOptimization: protocolOptimization,
            performanceProfile: .lightweight,
            allowInsecureTrojan: false
        )
    }

    private func resolveVPNRuleTarget(
        sourceNode: Node,
        routingOverrides: [RoutingOverride]
    ) throws -> String? {
        guard routingOverrides.contains(where: { $0.policy == .vpn }) else {
            return nil
        }
        guard let target = RoutingVPNTargetResolver.target(fromNode: sourceNode) else {
            throw RuntimeConfigurationError.missingVPNPolicyGroup
        }
        return target
    }

    private func finalizePreparedConfiguration(
        sourceYAML: String,
        sourceNode: Node,
        runtimeDirectoryURL: URL,
        mixedPort: Int,
        controllerPort: Int,
        dnsListenPort: Int?,
        routingOverrides: [RoutingOverride],
        vpnRuleTarget: String?,
        privilegedTUN: Bool,
        disableTUN: Bool,
        existingControllerSecret: String? = nil,
        unifiedDelay: Bool,
        protocolOptimization: ProtocolOptimizationSettings,
        performanceProfile: CorePerformanceProfile,
        allowInsecureTrojan: Bool
    ) throws -> PreparedRuntimeConfiguration {
        let controllerSecret = existingControllerSecret ?? (UUID().uuidString + UUID().uuidString)
        let rewritten = try rewriteMapping(
            sourceYAML: sourceYAML,
            sourceNode: sourceNode,
            mixedPort: mixedPort,
            controllerPort: controllerPort,
            controllerSecret: controllerSecret,
            dnsListenPort: dnsListenPort,
            routingOverrides: routingOverrides,
            vpnRuleTarget: vpnRuleTarget,
            disableTUN: disableTUN,
            unifiedDelay: unifiedDelay,
            protocolOptimization: protocolOptimization
        )
        let runtimeYAML: String
        let privilegedConfigurationData: Data?
        let effectiveSettings: MihomoConfigurationSettings
        var mapping = rewritten.mapping
        mapping.style = .block
        if privilegedTUN {
            let normalized = try TUNConfiguration.normalizedPair(from: mapping, secret: controllerSecret)
            let privilegedYAML = TUNConfiguration.embeddingDirectives(
                performanceProfile: performanceProfile,
                allowInsecureTrojan: allowInsecureTrojan,
                in: normalized.privilegedYAML
            )
            privilegedConfigurationData = Data(privilegedYAML.utf8)
            runtimeYAML = normalized.redactedYAML
            effectiveSettings = try MihomoConfigurationInspector.inspect(node: .mapping(normalized.mapping))
        } else {
            privilegedConfigurationData = nil
            var output = try Yams.serialize(node: .mapping(mapping), allowUnicode: true)
            if !routingOverrides.isEmpty {
                output = Self.insertingRoutingOverrideComment(in: output, indentation: rewritten.ruleIndentation)
            }
            runtimeYAML = output
            effectiveSettings = try MihomoConfigurationInspector.inspect(node: .mapping(mapping))
        }
        try PrivateFileStorage.ensurePrivateDirectory(at: runtimeDirectoryURL)
        let configURL = runtimeDirectoryURL.appendingPathComponent("config.yaml")
        try PrivateFileStorage.writePrivateString(runtimeYAML, to: configURL)
        try copyGeoData(to: runtimeDirectoryURL)

        return PreparedRuntimeConfiguration(
            configURL: configURL,
            runtimeDirectoryURL: runtimeDirectoryURL,
            mixedPort: mixedPort,
            controllerURL: URL(string: "http://127.0.0.1:\(controllerPort)")!,
            controllerSecret: controllerSecret,
            dnsListenPort: dnsListenPort,
            privilegedConfigurationData: privilegedConfigurationData,
            settings: effectiveSettings
        )
    }

    public static func defaultGeoDataSourceURL() -> URL? {
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("GeoData", isDirectory: true),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("runtime-assets", isDirectory: true),
        ]
        return candidates.compactMap { $0 }.first {
            FileManager.default.fileExists(atPath: $0.path)
        }
    }

    /// The imported file remains the source of truth. Validate a compatible
    /// temporary copy only when an old DNS policy needs the same runtime fix.
    func validationConfiguration(yaml: String) throws -> String? {
        guard yaml.utf8.count <= ManagedProfileDownloader.maximumPayloadBytes else {
            throw ManagedProfileDownloadError.payloadTooLarge
        }
        guard var configuration = try Yams.compose(yaml: yaml),
              configuration.mapping != nil,
              ManagedProfileDownloader.withinExpansionBudget(configuration) else {
            throw MihomoConfigurationInspectionError.invalidMapping
        }
        guard normalizeLegacyDNSPolicies(in: &configuration) else { return nil }
        var mapping = configuration.mapping!
        mapping.style = .block
        return try Yams.serialize(node: .mapping(mapping), allowUnicode: true)
    }

    private func rewriteMapping(
        sourceYAML: String,
        sourceNode: Node,
        mixedPort: Int,
        controllerPort: Int,
        controllerSecret: String,
        dnsListenPort: Int?,
        routingOverrides: [RoutingOverride],
        vpnRuleTarget: String?,
        disableTUN: Bool,
        unifiedDelay: Bool,
        protocolOptimization: ProtocolOptimizationSettings
    ) throws -> (mapping: Node.Mapping, ruleIndentation: String) {
        var configuration = Node.mapping(try TUNConfiguration.managedMapping(
            from: sourceNode,
            rawByteCount: sourceYAML.utf8.count
        ))
        if disableTUN {
            // Replace inherited TUN settings too. Only a connection may take over routes.
            configuration["tun"] = [
                "enable": Node("false", Tag(.bool)),
                "auto-route": Node("false", Tag(.bool))
            ]
        }
        configuration["mixed-port"] = Node(String(mixedPort), Tag(.int))
        // Both macOS proxy protocols use the managed mixed listener. Leaving
        // imported dedicated listeners enabled can bind the same port twice.
        for key in ["port", "socks-port", "redir-port", "tproxy-port"]
            where MihomoYAMLValue.value(key, in: configuration) != nil {
            configuration[key] = Node("0", Tag(.int))
        }
        configuration["allow-lan"] = Node("false", Tag(.bool))
        configuration["bind-address"] = Node("127.0.0.1")
        configuration["external-controller"] = Node("127.0.0.1:\(controllerPort)", Tag(.str), .singleQuoted)
        configuration["external-controller-cors"] = [
            "allow-origins": Node([Node](), .implicit, Node.Sequence.Style.flow),
            "allow-private-network": Node("false", Tag(.bool)),
        ]
        configuration["secret"] = Node(controllerSecret, Tag(.str), .singleQuoted)
        // Always apply Nexora's unified-delay preference so toggling RTT-only
        // measurements in Settings overrides any profile default on next reload/start.
        configuration["unified-delay"] = Node(unifiedDelay ? "true" : "false", Tag(.bool))
        configuration["tcp-concurrent"] = Node("true", Tag(.bool))
        if MihomoYAMLValue.value("find-process-mode", in: configuration) == nil {
            configuration["find-process-mode"] = Node("always", Tag(.str))
        }
        if let dnsListenPort, var dns = MihomoYAMLValue.value("dns", in: configuration), dns.mapping != nil {
            dns["listen"] = Node("127.0.0.1:\(dnsListenPort)", Tag(.str), .singleQuoted)
            configuration["dns"] = dns
        }

        _ = normalizeLegacyDNSPolicies(in: &configuration)
        applyProtocolOptimizations(protocolOptimization, to: &configuration)

        // YAML's block and flow collections have the same meaning. Build the rule
        // list from parsed nodes so adding a rule never introduces a second key or
        // mixes an unindented list with indented list entries.
        let existingRules = MihomoYAMLValue.value("rules", in: configuration)
        let ruleIndentation: String
        if let mark = existingRules?.sequence?.mark,
           let line = sourceYAML.split(separator: "\n", omittingEmptySubsequences: false)
            .dropFirst(mark.line - 1).first,
           line.unicodeScalars.dropFirst(mark.column - 1).first == "-" {
            ruleIndentation = String(repeating: " ", count: max(0, mark.column - 1))
        } else {
            ruleIndentation = "  "
        }
        if !routingOverrides.isEmpty {
            try prependRoutingOverrides(routingOverrides, vpnTarget: vpnRuleTarget, to: &configuration)
        }

        return (configuration.mapping!, ruleIndentation)
    }

    private static func insertingRoutingOverrideComment(in output: String, indentation: String) -> String {
        var lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let ruleKeyIndex = lines.firstIndex(where: { line in
            line == "rules:" || line == "'rules':" || line == "\"rules\":"
        }) else {
            return output
        }
        lines.insert("\(indentation)# Nexora routing overrides", at: ruleKeyIndex + 1)
        return lines.joined(separator: "\n")
    }

    private func prependRoutingOverrides(
        _ overrides: [RoutingOverride], vpnTarget: String?, to configuration: inout Node
    ) throws {
        let existingRules = MihomoYAMLValue.value("rules", in: configuration)
        guard existingRules == nil || existingRules?.null != nil || existingRules?.sequence != nil else {
            throw RuntimeConfigurationError.invalidRules
        }

        var groups = MihomoYAMLValue.value("proxy-groups", in: configuration)?.array() ?? []
        let proxies = MihomoYAMLValue.value("proxies", in: configuration)?.array() ?? []
        let staticNames = Set((proxies + groups).compactMap { MihomoYAMLValue.value("name", in: $0)?.string })
        let hasProviders = MihomoYAMLValue.value("proxy-providers", in: configuration)?.mapping?.isEmpty == false
        var usedNames = staticNames
        var aliases: [String: String] = [:]
        var rules: [Node] = []

        // Mihomo takes the first matching suffix. A child domain must precede its parent.
        let ordered = overrides.sorted {
            let lhs = $0.domain.split(separator: ".").count
            let rhs = $1.domain.split(separator: ".").count
            return lhs == rhs ? $0.domain < $1.domain : lhs > rhs
        }
        for rule in ordered {
            guard let target = rule.resolvedRuleTarget(vpnTarget: vpnTarget) else { continue }
            let fromProvider = rule.policy == .customNode && hasProviders && !staticNames.contains(target)
            var destination = target
            if fromProvider || target.contains(",") {
                if let existing = aliases[target] {
                    destination = existing
                } else {
                    let base = RoutingOverrideTargetBridge.bridgeGroupName(for: target)
                    destination = base
                    var suffix = 1
                    while !usedNames.insert(destination).inserted {
                        destination = "\(base)-\(suffix)"
                        suffix += 1
                    }
                    aliases[target] = destination
                    groups.append(RoutingOverrideTargetBridge.group(
                        named: destination, target: target, fromProvider: fromProvider
                    ))
                }
            }
            rules.append(Node("DOMAIN-SUFFIX,\(rule.domain),\(destination)", Tag(.str), .singleQuoted))
        }
        if !aliases.isEmpty {
            configuration["proxy-groups"] = Node(groups, .implicit, .block)
        }
        configuration["rules"] = Node(rules + (existingRules?.array() ?? []), .implicit, .block)
    }

    private func normalizeLegacyDNSPolicies(in configuration: inout Node) -> Bool {
        guard var dns = MihomoYAMLValue.value("dns", in: configuration), dns.mapping != nil else { return false }
        var changedDNS = false
        for field in ["nameserver-policy", "proxy-server-nameserver-policy"] {
            guard let policy = MihomoYAMLValue.value(field, in: dns), policy.mapping != nil else { continue }
            var changedPolicy = false
            let compatible = removingLegacyLiteralDNSPolicies(policy, changed: &changedPolicy)
            if changedPolicy {
                dns[field] = compatible
                changedDNS = true
            }
        }
        if changedDNS { configuration["dns"] = dns }
        return changedDNS
    }

    private func applyProtocolOptimizations(
        _ optimization: ProtocolOptimizationSettings,
        to configuration: inout Node
    ) {
        if optimization.enabled,
           MihomoYAMLValue.value("disable-keep-alive", in: configuration)?.bool != true {
            if MihomoYAMLValue.value("keep-alive-idle", in: configuration) == nil {
                configuration["keep-alive-idle"] = Node(
                    String(ProtocolOptimizationSettings.tcpKeepAliveIdle),
                    Tag(.int)
                )
            }
            if MihomoYAMLValue.value("keep-alive-interval", in: configuration) == nil {
                configuration["keep-alive-interval"] = Node(
                    String(ProtocolOptimizationSettings.tcpKeepAliveInterval),
                    Tag(.int)
                )
            }
        }

        let overridesBandwidth = optimization.hysteriaBandwidth != .profileDefault
        guard optimization.enabled || overridesBandwidth,
              var proxies = MihomoYAMLValue.value("proxies", in: configuration)?.array(),
              !proxies.isEmpty else {
            return
        }

        var changed = false
        for index in proxies.indices where proxies[index].mapping != nil {
            let proxyType = MihomoYAMLValue.value("type", in: proxies[index])?.string?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            switch proxyType {
            case "vless":
                guard optimization.enabled else { continue }
                if MihomoYAMLValue.value("udp", in: proxies[index])?.bool == true,
                   MihomoYAMLValue.value("packet-encoding", in: proxies[index]) == nil {
                    proxies[index]["packet-encoding"] = Node("xudp", Tag(.str))
                    changed = true
                }
                let usesTLS = MihomoYAMLValue.value("tls", in: proxies[index])?.bool == true
                    || MihomoYAMLValue.value("reality-opts", in: proxies[index]) != nil
                if usesTLS, MihomoYAMLValue.value("client-fingerprint", in: proxies[index]) == nil {
                    proxies[index]["client-fingerprint"] = Node("chrome", Tag(.str))
                    changed = true
                }
            case "hysteria2":
                if optimization.enabled {
                    let windowDefaults: [(String, Int)] = [
                        ("initial-stream-receive-window", ProtocolOptimizationSettings.hysteriaInitStreamWindow),
                        ("max-stream-receive-window", ProtocolOptimizationSettings.hysteriaMaxStreamWindow),
                        ("initial-connection-receive-window", ProtocolOptimizationSettings.hysteriaInitConnWindow),
                        ("max-connection-receive-window", ProtocolOptimizationSettings.hysteriaMaxConnWindow),
                    ]
                    for (key, value) in windowDefaults where MihomoYAMLValue.value(key, in: proxies[index]) == nil {
                        proxies[index][key] = Node(String(value), Tag(.int))
                        changed = true
                    }
                    if MihomoYAMLValue.value("udp-mtu", in: proxies[index]) == nil {
                        proxies[index]["udp-mtu"] = Node(
                            String(ProtocolOptimizationSettings.hysteriaUDPMTU),
                            Tag(.int)
                        )
                        changed = true
                    }
                    if MihomoYAMLValue.value("ports", in: proxies[index]) != nil,
                       MihomoYAMLValue.value("hop-interval", in: proxies[index]) == nil {
                        proxies[index]["hop-interval"] = Node(
                            ProtocolOptimizationSettings.hysteriaHopInterval,
                            Tag(.str),
                            .singleQuoted
                        )
                        changed = true
                    }
                }
                if let up = optimization.hysteriaBandwidth.up,
                   let down = optimization.hysteriaBandwidth.down {
                    proxies[index]["up"] = Node(up, Tag(.str))
                    proxies[index]["down"] = Node(down, Tag(.str))
                    changed = true
                }
            default:
                continue
            }
        }
        if changed {
            configuration["proxies"] = Node(proxies, .implicit, .block)
        }
    }

    private func removingLegacyLiteralDNSPolicies(_ node: Node, changed: inout Bool) -> Node {
        if let sequence = node.sequence {
            let values = sequence.map { removingLegacyLiteralDNSPolicies($0, changed: &changed) }
            return Node(values, sequence.tag, sequence.style)
        }
        guard let mapping = node.mapping else { return node }
        var occupiedKeys = Set(mapping.compactMap { $0.key.string })
        var pairs: [(Node, Node)] = []
        for pair in mapping {
            if pair.key.tag == Tag(.merge) {
                pairs.append((pair.key, removingLegacyLiteralDNSPolicies(pair.value, changed: &changed)))
                continue
            }
            guard let key = pair.key.string,
                  !key.lowercased().hasPrefix("geosite:"),
                  !key.lowercased().hasPrefix("rule-set:") else {
                pairs.append((pair.key, pair.value))
                continue
            }
            let domains = key.components(separatedBy: ",")
            let retained = domains.filter { domain in
                !domain.components(separatedBy: ".").enumerated().contains { index, label in
                    label.contains("+") && (index > 0 || label != "+")
                }
            }
            guard retained.count != domains.count else {
                pairs.append((pair.key, pair.value))
                continue
            }
            // The old DNS DomainTrie treated a misplaced '+' as a literal label,
            // so it never matched ordinary hostnames. Omit only those ineffective
            // domains in the private runtime; changing '+' to '*' would widen the
            // policy. A bare '+' had broad matching behavior and is left untouched.
            // https://github.com/MetaCubeX/mihomo/blob/v1.19.27/component/trie/domain.go
            changed = true
            guard let first = retained.first else { continue }
            var compatibleKey = retained.joined(separator: ",")
            // Preserve ordered policy entries without creating duplicate YAML keys.
            // Repeating a retained domain has no effect on the trie insertion.
            while occupiedKeys.contains(compatibleKey) {
                compatibleKey += "," + first
            }
            occupiedKeys.insert(compatibleKey)
            pairs.append((Node(compatibleKey, Tag(.str), .singleQuoted), pair.value))
        }
        return Node(pairs, mapping.tag, mapping.style)
    }

    private func copyGeoData(to runtimeDirectoryURL: URL) throws {
        guard let geoDataSourceURL else {
            throw RuntimeConfigurationError.geoDataMissing
        }

        let files: [(destination: String, candidates: [String])] = [
            ("geoip.dat", ["geoip.dat", "GEOIP.dat"]),
            ("geosite.dat", ["geosite.dat", "GEOSITE.dat"]),
            ("geoip.metadb", ["geoip.metadb", "GEOIP.metadb"]),
            ("ASN.mmdb", ["ASN.mmdb"]),
        ]

        var copiedRequiredFiles = Set<String>()
        for file in files {
            guard let source = file.candidates
                .map({ geoDataSourceURL.appendingPathComponent($0) })
                .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
                continue
            }
            let destination = runtimeDirectoryURL.appendingPathComponent(file.destination)
            if !Self.geoDataMatches(source: source, destination: destination) {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: source, to: destination)
            }
            copiedRequiredFiles.insert(file.destination)
        }

        guard copiedRequiredFiles.contains("geoip.dat"),
              copiedRequiredFiles.contains("geosite.dat") else {
            throw RuntimeConfigurationError.geoDataMissing
        }
    }

    private static func geoDataMatches(source: URL, destination: URL) -> Bool {
        guard let sourceAttributes = try? FileManager.default.attributesOfItem(atPath: source.path),
              let destinationAttributes = try? FileManager.default.attributesOfItem(atPath: destination.path),
              let sourceSize = sourceAttributes[.size] as? NSNumber,
              let destinationSize = destinationAttributes[.size] as? NSNumber,
              let sourceModified = sourceAttributes[.modificationDate] as? Date,
              let destinationModified = destinationAttributes[.modificationDate] as? Date else {
            return false
        }
        return sourceSize == destinationSize && sourceModified == destinationModified
    }
}

public enum RuntimeConfigurationError: Error, LocalizedError, Equatable {
    case noAvailablePort(Int)
    case geoDataMissing
    case missingVPNPolicyGroup
    case invalidRules

    public var errorDescription: String? {
        switch self {
        case let .noAvailablePort(preferredPort):
            "No free local port was found near \(preferredPort)."
        case .geoDataMissing:
            "Nexora is missing the GeoIP and GeoSite runtime data."
        case .missingVPNPolicyGroup:
            "This profile has no selectable proxy group for VPN routing rules."
        case .invalidRules:
            "The profile's 'rules' field must be a YAML list."
        }
    }
}
