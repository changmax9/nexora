import Darwin
import Foundation
import Testing
import Yams
@testable import ClashGlassCore

@Suite("Configuration parsing regressions")
struct ConfigurationParsingRegressionTests {
    @Test(arguments: [
        ("", "always"), ("find-process-mode: 'off'", "off"), ("find-process-mode: strict", "strict"),
        ("defaults: &base {find-process-mode: 'off'}\n<<: *base", "off"),
    ])
    func applicationAttributionRespectsProfileProcessSettings(setting: (String, String)) throws {
        let yaml = "mode: rule\n" + setting.0 + "\n"
        let fixture = try ParsingFixture(yaml: yaml)
        defer { fixture.remove() }
        let result = try fixture.preparer.prepare(sourceURL: fixture.sourceURL, runtimeDirectoryURL: fixture.runtimeURL)
        let runtime = try Yams.compose(yaml: String(contentsOf: result.configURL, encoding: .utf8))
        #expect(MihomoYAMLValue.value("find-process-mode", in: runtime)?.string == setting.1)
        #expect(try MihomoConfigurationInspector.inspect(url: result.configURL).allowsProcessLookup == (setting.1 != "off"))
        #expect(try String(contentsOf: fixture.sourceURL, encoding: .utf8) == yaml)
    }

    @Test func inlineCommentsDoNotBecomeRuntimeValues() throws {
        let settings = try MihomoConfigurationInspector.inspect(yaml: """
        mixed-port: 17890 # local listener
        external-controller: '127.0.0.1:19090' # controller
        secret: 'abc # inside secret' # controller authentication
        mode: global # default mode
        tun: {enable: true} # compact mapping
        dns: {listen: '[::]:15353'}
        """)
        #expect(settings.httpPort == 17890)
        #expect(settings.socksPort == 17890)
        #expect(settings.controllerHost == "127.0.0.1")
        #expect(settings.controllerPort == 19090)
        #expect(settings.secret == "abc # inside secret")
        #expect(settings.mode == .global)
        #expect(settings.tunEnabled)
        #expect(settings.dnsListenHost == "::")
        #expect(settings.dnsListenPort == 15353)
    }

    @Test func IPv6ControllerAddressKeepsItsCompleteHostAndPort() throws {
        let settings = try MihomoConfigurationInspector.inspect(yaml: "external-controller: '[::1]:19090'\n")
        #expect(settings.controllerHost == "::1")
        #expect(settings.controllerPort == 19090)
    }

    @Test(arguments: [-1, 65_536, Int.max])
    func invalidPortsFailWithoutCreatingAnInvalidAllocatorRange(port: Int) {
        #expect(throws: MihomoConfigurationInspectionError.invalidPort("mixed-port")) {
            try MihomoConfigurationInspector.inspect(yaml: "mixed-port: \(port)\n")
        }
        #expect(throws: RuntimeConfigurationError.noAvailablePort(port)) {
            try RuntimePortAllocator().availableTCPPort(host: "127.0.0.1", preferredPort: port)
        }
    }

    @Test(arguments: [
        "proxy-groups:\n- name: Proxy # primary selector\n  type: select\n  proxies: [DIRECT]\n",
        "proxy-groups: [{name: Proxy, type: select, proxies: [DIRECT]}]\n",
        "proxy-groups:\n  - {name: Proxy, type: select, proxies: [DIRECT]}\n",
    ])
    func selectorResolutionUsesYAMLStructure(yaml: String) {
        #expect(RoutingVPNTargetResolver.target(from: yaml) == "Proxy")
    }

    @Test(arguments: [
        "proxy-groups:\n- name: Proxy\n  type: select\n  proxies: [DIRECT]\nrules:\n- MATCH,DIRECT\n",
        "proxy-groups: [{name: Proxy, type: select, proxies: [DIRECT]}]\nrules: ['MATCH,DIRECT']\n",
        "{proxy-groups: [{name: Proxy, type: select, proxies: [DIRECT]}], rules: ['MATCH,DIRECT']}\n",
    ])
    func routingOverridesPreserveBlockAndFlowCollections(yaml: String) throws {
        let fixture = try ParsingFixture(yaml: yaml)
        defer { fixture.remove() }
        let prepared = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL,
            routingOverrides: [
                RoutingOverride(domain: "openai.com", policy: .vpn),
                RoutingOverride(domain: "example.com", policy: .direct),
            ]
        )
        let runtime = try String(contentsOf: prepared.configURL, encoding: .utf8)
        let parsedDocument = try Yams.compose(yaml: runtime)
        let document = try #require(parsedDocument)
        #expect(document["rules"]?.array(of: String.self) == [
            "DOMAIN-SUFFIX,example.com,DIRECT",
            "DOMAIN-SUFFIX,openai.com,Proxy",
            "MATCH,DIRECT",
        ])
        #expect(RoutingVPNTargetResolver.target(from: runtime) == "Proxy")
        #expect(try String(contentsOf: fixture.sourceURL, encoding: .utf8) == yaml)
    }

    @Test func specificDomainRoutesToAnExactProviderNodeWithoutShadowingExistingGroups() throws {
        let node = "US, [01]`A"
        let reserved = RoutingOverrideTargetBridge.bridgeGroupName(for: node)
        let fixture = try ParsingFixture(yaml: """
        proxy-providers: {sub: {type: file, path: sub.yaml}}
        proxy-groups:
          - {name: 'VPN, Group', type: select, use: [sub]}
          - {name: '\(reserved)', type: select, proxies: [DIRECT]}
        rules: ['MATCH,DIRECT']
        """)
        defer { fixture.remove() }
        let prepared = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL, runtimeDirectoryURL: fixture.runtimeURL,
            routingOverrides: [
                RoutingOverride(domain: "example.com", policy: .direct),
                RoutingOverride(domain: "video.example.com", policy: .customNode, proxyName: node),
                RoutingOverride(domain: "vpn.example", policy: .vpn),
            ]
        )
        let yaml = try String(contentsOf: prepared.configURL, encoding: .utf8)
        let doc = try #require(try Yams.compose(yaml: yaml))
        let rules = try #require(doc["rules"]?.array(of: String.self))
        let groups = try #require(doc["proxy-groups"]?.array())
        let provider = try #require(groups.first { $0["include-all-providers"]?.bool == true })
        let name = try #require(provider["name"]?.string)
        #expect(name != reserved)
        let filter = try #require(provider["filter"]?.string)
        #expect(!filter.contains("`"))
        #expect(node.range(of: filter, options: .regularExpression) != nil)
        #expect((node + " Extra").range(of: filter, options: .regularExpression) == nil)
        #expect("US, 0`A".range(of: filter, options: .regularExpression) == nil)
        #expect(provider["empty-fallback"]?.string == "REJECT")
        #expect(rules.first == "DOMAIN-SUFFIX,video.example.com,\(name)")
        #expect(rules[1] == "DOMAIN-SUFFIX,example.com,DIRECT")
        let vpn = try #require(groups.first { $0["proxies"]?.array(of: String.self) == ["VPN, Group"] })
        let vpnGroup = try #require(vpn["name"]?.string)
        #expect(rules[2] == "DOMAIN-SUFFIX,vpn.example,\(vpnGroup)")
    }

    @Test func runtimeRewritingPreservesUnrelatedScalarValuesAndDNSOptions() throws {
        let yaml = """
        mixed-port: 17890 # listener
        external-controller: '[::1]:19090'
        secret: 'abc # secret' # comment
        mode: global # actual mode
        dns: {enable: true, listen: '[::]:15353', nameserver: ['https://1.1.1.1/dns-query']}
        proxy-groups: [{name: "Bob's Proxy", type: select, proxies: [DIRECT]}]
        rules: ['MATCH,DIRECT']
        """
        let fixture = try ParsingFixture(yaml: yaml)
        defer { fixture.remove() }
        let prepared = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL,
            routingOverrides: [RoutingOverride(domain: "openai.com", policy: .vpn)]
        )
        let runtime = try String(contentsOf: prepared.configURL, encoding: .utf8)
        let parsedDocument = try Yams.compose(yaml: runtime)
        let document = try #require(parsedDocument)
        #expect((prepared.controllerSecret?.count ?? 0) >= 32)
        #expect(document["secret"]?.string == prepared.controllerSecret)
        #expect(document["mode"]?.string == "global")
        #expect(document["dns"]?["listen"]?.string == "127.0.0.1:15353")
        #expect(document["dns"]?["nameserver"]?.array(of: String.self) == ["https://1.1.1.1/dns-query"])
        #expect(document["rules"]?.array(of: String.self) == [
            "DOMAIN-SUFFIX,openai.com,Bob's Proxy", "MATCH,DIRECT",
        ])
    }

    @Test func legacyMisplacedPlusDNSPoliciesAreOmittedOnlyFromTheRuntime() throws {
        let yaml = """
        dns:
          enable: true
          nameserver: [1.1.1.1]
          nameserver-policy:
            '+.bilivideo.+': [9.9.9.9]
            '+.bilivideo.com': [223.5.5.5]
            'obsolete.+,+.example.com': [8.8.8.8]
            '+.example.com': [1.0.0.1]
            'geosite:category+literal': [223.6.6.6]
            '+': [192.0.2.53]
          proxy-server-nameserver-policy:
            '+.legacy.+': [9.9.9.9]
            '+.example.net': [1.1.1.1]
        x-extension: {'+.bilivideo.+': keep-this-value}
        rules: ['MATCH,DIRECT']
        """
        let fixture = try ParsingFixture(yaml: yaml)
        defer { fixture.remove() }
        let prepared = try fixture.preparer.prepare(sourceURL: fixture.sourceURL, runtimeDirectoryURL: fixture.runtimeURL)
        let runtime = try String(contentsOf: prepared.configURL, encoding: .utf8)
        let parsedRuntime = try Yams.compose(yaml: runtime)
        let document = try #require(parsedRuntime)
        let dns = try #require(document["dns"])
        let policy = try #require(dns["nameserver-policy"])
        #expect(policy["+.bilivideo.+"] == nil)
        #expect(policy["+.bilivideo.*"] == nil)
        #expect(policy["+.bilivideo.com"]?.array(of: String.self) == ["223.5.5.5"])
        #expect(policy["+.example.com"]?.array(of: String.self) == ["1.0.0.1"])
        #expect(policy["+.example.com,+.example.com"]?.array(of: String.self) == ["8.8.8.8"])
        #expect(policy["geosite:category+literal"]?.array(of: String.self) == ["223.6.6.6"])
        #expect(policy["+"]?.array(of: String.self) == ["192.0.2.53"])
        #expect(dns["proxy-server-nameserver-policy"]?["+.legacy.+"] == nil)
        #expect(dns["proxy-server-nameserver-policy"]?["+.example.net"]?.array(of: String.self) == ["1.1.1.1"])
        #expect(document["x-extension"]?["+.bilivideo.+"]?.string == "keep-this-value")
        #expect(try String(contentsOf: fixture.sourceURL, encoding: .utf8) == yaml)
    }

    @Test func validationUsesACompatibleCopyOnlyForLegacyDNSPolicies() throws {
        let yaml = """
        dns:
          nameserver-policy:
            '+.bilivideo.+': [9.9.9.9]
            '+.bilivideo.com': [1.1.1.1]
        rules: ['MATCH,DIRECT']
        """
        let fixture = try ParsingFixture(yaml: yaml)
        defer { fixture.remove() }
        let compatible = try fixture.preparer.validationConfiguration(yaml: yaml)
        let normalized = try #require(compatible)
        let parsedDocument = try Yams.compose(yaml: normalized)
        let document = try #require(parsedDocument)
        #expect(document["dns"]?["nameserver-policy"]?["+.bilivideo.+"] == nil)
        #expect(document["dns"]?["nameserver-policy"]?["+.bilivideo.com"]?.array(of: String.self) == ["1.1.1.1"])
        #expect(document["mixed-port"] == nil)
        #expect(document["external-controller"] == nil)
        #expect(try String(contentsOf: fixture.sourceURL, encoding: .utf8) == yaml)
        #expect(try fixture.preparer.validationConfiguration(yaml: normalized) == nil)
    }

    @Test(arguments: [
        "# formatting must stay unchanged\ndns: {nameserver-policy: {'+.bilivideo.com': [1.1.1.1]}}\n",
        "dns: {nameserver-policy: {'+': [1.1.1.1], 'geosite:category+literal': [8.8.8.8]}}\n",
        "mode: rule\nproxy-groups: []\nrules: ['MATCH,DIRECT']\n",
    ])
    func validationLeavesOrdinaryInputUntouched(yaml: String) throws {
        #expect(try RuntimeConfigurationPreparer().validationConfiguration(yaml: yaml) == nil)
    }

    @Test func inheritedLegacyDNSPolicyEntriesAreOmittedWithoutLosingValidDefaults() throws {
        let fixture = try ParsingFixture(yaml: """
        x-policy-defaults: &policy-defaults
          '+.legacy.+': [9.9.9.9]
          '+.example.com': [1.1.1.1]
        dns:
          nameserver-policy:
            <<: *policy-defaults
            '+.example.net': [8.8.8.8]
        rules: ['MATCH,DIRECT']
        """)
        defer { fixture.remove() }
        let prepared = try fixture.preparer.prepare(sourceURL: fixture.sourceURL, runtimeDirectoryURL: fixture.runtimeURL)
        let runtime = try String(contentsOf: prepared.configURL, encoding: .utf8)
        let parsedRuntime = try Yams.load(yaml: runtime) as? [String: Any]
        let document = try #require(parsedRuntime)
        let dns = try #require(document["dns"] as? [String: Any])
        let policies = try #require(dns["nameserver-policy"] as? [String: Any])
        #expect(policies["+.legacy.+"] == nil)
        #expect(policies["+.example.com"] as? [String] == ["1.1.1.1"])
        #expect(policies["+.example.net"] as? [String] == ["8.8.8.8"])
        let extensionDefaults = try #require(document["x-policy-defaults"] as? [String: Any])
        #expect(extensionDefaults["+.legacy.+"] as? [String] == ["9.9.9.9"])
    }

    @MainActor
    @Test func persistedIPv6ProfileInitializesTheControllerWithoutCrashing() async throws {
        let fixture = try ParsingFixture(yaml: """
        external-controller: '[::1]:19090' # IPv6 loopback controller
        secret: 'abc # secret' # authentication
        mode: global # configured mode
        proxy-groups: []
        rules: ['MATCH,DIRECT']
        """)
        defer { fixture.remove() }
        let repository = ManagedProfileRepository(rootURL: fixture.rootURL.appendingPathComponent("Managed"))
        let profile = try await repository.importProfile(from: fixture.sourceURL) { _ in .success }
        let suite = "Nexora.ConfigurationParsing.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(profileRepository: repository, userDefaults: defaults)
        #expect(store.selectedManagedProfileID == profile.id)
        #expect(store.controllerURL.absoluteString == "http://[::1]:19090")
        #expect(store.controllerURL.port == 19090)
        #expect(store.controllerSecret == nil)
        #expect(store.selectedMode == .global)
        #expect(store.lastErrorMessage == nil)
    }

    @Test func anchorsMergeDefaultsAndUnknownFieldsKeepTheirMeaning() throws {
        let yaml = """
        x-runtime-defaults: &runtime-defaults
          mixed-port: 17890
          external-controller: '[::1]:19090'
          secret: 'merged # secret'
          mode: global
        <<: *runtime-defaults
        x-proxy-defaults: &proxy-defaults
          type: ss
          server: 192.0.2.1
          port: 443
          cipher: aes-128-gcm
          password: 'password # literal'
        proxies:
          - <<: *proxy-defaults
            name: Alpha
          - <<: [*proxy-defaults, {udp: true}]
            name: Beta
            server: 192.0.2.2
        x-selector-defaults: &selector-defaults
          type: select
          proxies: [Alpha, Beta]
        proxy-groups:
          - <<: *selector-defaults
            name: Proxy
        x-dns-defaults: &dns-defaults
          enable: true
          listen: '[::]:15353'
          nameserver: ['https://1.1.1.1/dns-query']
        dns: {<<: *dns-defaults, prefer-h3: true}
        x-extra:
          description: |+
            Preserve a multiline string.


          flags: {enabled: true, label: 'true', count: 7}
        rules: ['MATCH,DIRECT']
        """
        let fixture = try ParsingFixture(yaml: yaml)
        defer { fixture.remove() }
        let settings = try MihomoConfigurationInspector.inspect(yaml: yaml)
        #expect(settings.httpPort == 17890)
        #expect(settings.controllerHost == "::1")
        #expect(settings.controllerPort == 19090)
        #expect(settings.secret == "merged # secret")
        #expect(settings.mode == .global)
        #expect(settings.dnsListenPort == 15353)
        #expect(RoutingVPNTargetResolver.target(from: yaml) == "Proxy")
        let prepared = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL,
            routingOverrides: [RoutingOverride(domain: "openai.com", policy: .vpn)]
        )
        let runtime = try String(contentsOf: prepared.configURL, encoding: .utf8)
        let parsedSource = try Yams.load(yaml: yaml) as? [String: Any]
        let parsedRuntime = try Yams.load(yaml: runtime) as? [String: Any]
        let sourceDocument = try #require(parsedSource)
        let runtimeDocument = try #require(parsedRuntime)
        for key in ["proxies", "proxy-groups", "x-extra", "x-proxy-defaults", "x-selector-defaults", "x-runtime-defaults"] {
            let sourceValue = try #require(sourceDocument[key])
            let runtimeValue = try #require(runtimeDocument[key])
            #expect(
                try JSONSerialization.data(withJSONObject: sourceValue, options: .sortedKeys)
                    == JSONSerialization.data(withJSONObject: runtimeValue, options: .sortedKeys)
            )
        }
        #expect(runtimeDocument["secret"] as? String == prepared.controllerSecret && prepared.controllerSecret != "merged # secret")
        #expect(runtimeDocument["mode"] as? String == "global")
        let dns = try #require(runtimeDocument["dns"] as? [String: Any])
        #expect(dns["listen"] as? String == "127.0.0.1:15353")
        #expect(dns["prefer-h3"] as? Bool == true)
        #expect(dns["nameserver"] as? [String] == ["https://1.1.1.1/dns-query"])
        #expect(runtimeDocument["rules"] as? [String] == ["DOMAIN-SUFFIX,openai.com,Proxy", "MATCH,DIRECT"])
        #expect(try String(contentsOf: fixture.sourceURL, encoding: .utf8) == yaml)
    }

    @Test func tcpPortAllocatorReusesTimeWaitPortWhileSkippingActiveListeners() throws {
        let allocator = RuntimePortAllocator()

        // 1. Active listener on 127.0.0.1 must be skipped.
        let loopbackListener = try openTCPListener(host: "127.0.0.1")
        defer { close(loopbackListener.fd) }
        let allocatedAfterLoopback = try allocator.availableTCPPort(
            host: "127.0.0.1", preferredPort: loopbackListener.port
        )
        #expect(allocatedAfterLoopback > loopbackListener.port)

        // 2. Active wildcard listener on 0.0.0.0 must also be skipped despite SO_REUSEADDR.
        let wildcardListener = try openTCPListener(host: "0.0.0.0")
        defer { close(wildcardListener.fd) }
        let allocatedAfterWildcard = try allocator.availableTCPPort(
            host: "127.0.0.1", preferredPort: wildcardListener.port
        )
        #expect(allocatedAfterWildcard > wildcardListener.port)

        // 3. A port with only a closed server connection in TIME_WAIT must still be reusable.
        let timeWaitServer = try openTCPListener(host: "127.0.0.1")
        let clientFD = socket(AF_INET, SOCK_STREAM, 0)
        #expect(clientFD >= 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(timeWaitServer.port).bigEndian
        #expect(inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr) == 1)
        let connectResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(clientFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(connectResult == 0)
        let acceptedFD = Darwin.accept(timeWaitServer.fd, nil, nil)
        #expect(acceptedFD >= 0)
        // Server closes first to place (127.0.0.1, port) into TIME_WAIT.
        close(acceptedFD)
        close(timeWaitServer.fd)
        var drainByte: UInt8 = 0
        _ = Darwin.read(clientFD, &drainByte, 1)
        close(clientFD)

        let reusedPort = try allocator.availableTCPPort(
            host: "127.0.0.1", preferredPort: timeWaitServer.port
        )
        #expect(reusedPort == timeWaitServer.port)
    }

    @Test func privilegedTUNPortAllocationReusesClosedPortWithoutCollidingWithActiveListeners() throws {
        let realAllocator = RuntimePortAllocator()

        // Active loopback and wildcard listeners must still be skipped even in privileged mode.
        let loopbackListener = try openTCPListener(host: "127.0.0.1")
        defer { close(loopbackListener.fd) }
        #expect(
            try realAllocator.availableTCPPort(
                host: "127.0.0.1",
                preferredPort: loopbackListener.port,
                privileged: true
            ) > loopbackListener.port
        )

        let wildcardListener = try openTCPListener(host: "0.0.0.0")
        defer { close(wildcardListener.fd) }
        #expect(
            try realAllocator.availableTCPPort(
                host: "127.0.0.1",
                preferredPort: wildcardListener.port,
                privileged: true
            ) > wildcardListener.port
        )

        // When non-root bind fails due to root-owned TIME_WAIT residue (no active listener),
        // privileged TUN launches reuse the preferred port while unprivileged launches advance.
        let simulatedRootTimeWait = RuntimePortAllocator(
            isTCPPortAvailable: { _, port in port != 7890 && port != 9090 },
            isUDPPortAvailable: { _, _ in true },
            canReusePrivilegedTCPPort: { _, port in port == 7890 || port == 9090 }
        )
        #expect(try simulatedRootTimeWait.availableTCPPort(host: "127.0.0.1", preferredPort: 7890, privileged: false) == 7891)
        #expect(try simulatedRootTimeWait.availableTCPPort(host: "127.0.0.1", preferredPort: 7890, privileged: true) == 7890)
        #expect(try simulatedRootTimeWait.availableTCPPort(host: "127.0.0.1", preferredPort: 9090, privileged: false) == 9091)
        #expect(try simulatedRootTimeWait.availableTCPPort(host: "127.0.0.1", preferredPort: 9090, privileged: true) == 9090)
    }

    @Test func nonTUNRuntimeSanitizesUntrustedFieldsGeneratesSecretAndLocksPermissions() throws {
        let yaml = """
        mixed-port: 17890
        external-controller: '0.0.0.0:19090'
        allow-lan: true
        bind-address: '*'
        secret: imported-secret
        <<: {tuic-server: {}, ss-config: inert, vmess-config: inert}
        tunnels:
          - tcp/0.0.0.0:2222/127.0.0.1:22
        external-ui: /tmp/ui
        listeners:
          - name: extra
            type: http
            port: 8888
        proxies: []
        proxy-groups: []
        rules: ['MATCH,DIRECT']
        """
        let fixture = try ParsingFixture(yaml: yaml)
        defer { fixture.remove() }
        let prepared = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL
        )
        let generatedSecret = try #require(prepared.controllerSecret)
        #expect(generatedSecret.count >= 32)
        #expect(prepared.privilegedConfigurationData == nil)

        let runtime = try String(contentsOf: prepared.configURL, encoding: .utf8)
        let doc = try #require(try Yams.compose(yaml: runtime))
        #expect(doc["secret"]?.string == generatedSecret)
        #expect(doc["allow-lan"]?.bool == false)
        #expect(doc["bind-address"]?.string == "127.0.0.1")
        #expect(doc["external-controller-cors"]?["allow-private-network"]?.bool == false)
        #expect(doc["tunnels"] == nil)
        #expect(doc["external-ui"] == nil)
        #expect(doc["listeners"] == nil)
        #expect(doc["tuic-server"] == nil && doc["ss-config"] == nil && doc["vmess-config"] == nil)

        let attrs = try FileManager.default.attributesOfItem(atPath: prepared.configURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let hotReloaded = try fixture.preparer.prepareForHotReload(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL,
            mixedPort: prepared.mixedPort,
            controllerPort: prepared.controllerURL.port ?? 19090,
            dnsListenPort: prepared.dnsListenPort,
            controllerSecret: generatedSecret
        )
        #expect(hotReloaded.controllerSecret == generatedSecret)
    }

    @Test func privilegedTUNPreparationKeepsSecretOutOfDiskConfig() throws {
        let yaml = """
        mixed-port: 17890
        external-controller: '127.0.0.1:19090'
        proxies: []
        proxy-groups: []
        rules: ['MATCH,DIRECT']
        """
        let fixture = try ParsingFixture(yaml: yaml)
        defer { fixture.remove() }
        let prepared = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL,
            privilegedTUN: true
        )
        let secret = try #require(prepared.controllerSecret)
        #expect(secret.count >= 32)
        let privilegedData = try #require(prepared.privilegedConfigurationData)
        let privilegedText = String(decoding: privilegedData, as: UTF8.self)
        #expect(privilegedText.contains(secret))

        let diskText = try String(contentsOf: prepared.configURL, encoding: .utf8)
        #expect(!diskText.contains(secret))
        let diskDoc = try #require(try Yams.compose(yaml: diskText))
        #expect(diskDoc["secret"] == nil)
        #expect(diskDoc["tun"]?["enable"]?.bool == true)
    }

    @MainActor
    @Test func nonLoopbackControllerHostIsClampedToLoopback() async throws {
        let fixture = try ParsingFixture(yaml: """
        external-controller: '198.51.100.10:19090'
        mode: rule
        proxy-groups: []
        rules: ['MATCH,DIRECT']
        """)
        defer { fixture.remove() }
        let repository = ManagedProfileRepository(rootURL: fixture.rootURL.appendingPathComponent("Managed"))
        _ = try await repository.importProfile(from: fixture.sourceURL) { _ in .success }
        let suite = "Nexora.LoopbackClamp.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(profileRepository: repository, userDefaults: defaults)
        #expect(store.controllerURL.host == "127.0.0.1")
        #expect(store.controllerURL.port == 19090)
    }

    @Test func ordinaryRuntimeStripsNTPAndTLSCAConfigsAndAppliesUnifiedDelayOverride() throws {
        let yaml = """
        mixed-port: 17890
        external-controller: '127.0.0.1:19090'
        unified-delay: false
        ntp:
          enable: true
          server: evil.ntp.example
          write-to-system: true
        tls:
          custom-certifactes:
            - "-----BEGIN CERTIFICATE-----\\nMIIB\\n-----END CERTIFICATE-----"
        geox-url:
          geoip: https://evil.example/geoip.dat
        geo-auto-update: true
        geo-update-interval: 1
        ebpf:
          redirect-to-tun: [eth0]
        proxies:
          - name: TrojanNode
            type: trojan
            server: example.com
            port: 443
            password: secret
            tls: true
        proxy-groups: []
        rules: ['MATCH,DIRECT']
        """
        let fixture = try ParsingFixture(yaml: yaml)
        defer { fixture.remove() }
        let prepared = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL,
            unifiedDelay: true
        )
        let runtime = try String(contentsOf: prepared.configURL, encoding: .utf8)
        let doc = try #require(try Yams.compose(yaml: runtime))
        #expect(doc["ntp"] == nil)
        #expect(doc["tls"] == nil)
        #expect(doc["geox-url"] == nil)
        #expect(doc["geo-auto-update"] == nil)
        #expect(doc["geo-update-interval"] == nil)
        #expect(doc["ebpf"] == nil)
        #expect(doc["unified-delay"]?.bool == true)
        // Per-proxy tls fields inside proxies must remain intact.
        #expect(doc["proxies"]?.sequence?.first?["tls"]?.bool == true)

        let disabled = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL,
            unifiedDelay: false
        )
        let disabledDoc = try #require(try Yams.compose(yaml: String(contentsOf: disabled.configURL, encoding: .utf8)))
        #expect(disabledDoc["unified-delay"]?.bool == false)
    }

    @Test func validationConfigurationRejectsAliasExpansionBomb() throws {
        let bombYAML = """
        a: &a ["x", "x", "x", "x", "x", "x", "x", "x", "x", "x"]
        b: &b [*a, *a, *a, *a, *a, *a, *a, *a, *a, *a]
        c: &c [*b, *b, *b, *b, *b, *b, *b, *b, *b, *b]
        d: &d [*c, *c, *c, *c, *c, *c, *c, *c, *c, *c]
        e: &e [*d, *d, *d, *d, *d, *d, *d, *d, *d, *d]
        f: &f [*e, *e, *e, *e, *e, *e, *e, *e, *e, *e]
        g: [*f, *f, *f, *f, *f, *f, *f, *f, *f, *f]
        rules: ['MATCH,DIRECT']
        """
        let preparer = RuntimeConfigurationPreparer(geoDataSourceURL: nil)
        #expect(throws: (any Error).self) {
            _ = try preparer.validationConfiguration(yaml: bombYAML)
        }
    }

    private func openTCPListener(host: String) throws -> (fd: Int32, port: Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        try #require(inet_pton(AF_INET, host, &address.sin_addr) == 1)
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(bindResult == 0)
        try #require(Darwin.listen(fd, 4) == 0)
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        try #require(nameResult == 0)
        return (fd, Int(UInt16(bigEndian: bound.sin_port)))
    }

}

private struct ParsingFixture {
    let rootURL: URL
    var sourceURL: URL { rootURL.appendingPathComponent("source.yaml") }
    var runtimeURL: URL { rootURL.appendingPathComponent("Runtime", isDirectory: true) }
    var preparer: RuntimeConfigurationPreparer {
        RuntimeConfigurationPreparer(
            geoDataSourceURL: rootURL.appendingPathComponent("GeoData", isDirectory: true),
            portAllocator: RuntimePortAllocator(
                isTCPPortAvailable: { _, _ in true },
                isUDPPortAvailable: { _, _ in true }
            )
        )
    }

    init(yaml: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let geoDataURL = rootURL.appendingPathComponent("GeoData", isDirectory: true)
        try FileManager.default.createDirectory(at: geoDataURL, withIntermediateDirectories: true)
        try yaml.write(to: sourceURL, atomically: true, encoding: .utf8)
        for name in ["geoip.dat", "geosite.dat"] {
            try Data("fixture".utf8).write(to: geoDataURL.appendingPathComponent(name))
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}
