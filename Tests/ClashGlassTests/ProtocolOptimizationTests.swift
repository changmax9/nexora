import Foundation
import NexoraRuntime
import NexoraTUNSupport
import Synchronization
import Testing
import Yams
@testable import ClashGlassCore

@Suite(.serialized)
struct ProtocolOptimizationTests {
    private let sampleYAML = """
    mixed-port: 7890
    external-controller: '127.0.0.1:9090'
    proxies:
      - name: Fixture-VLESS
        type: vless
        server: 198.51.100.10
        port: 443
        uuid: 11111111-1111-4111-8111-111111111111
        network: tcp
        tls: true
        udp: true
        flow: xtls-rprx-vision
        servername: example.com
        reality-opts:
          public-key: Qu3nidnh4gvEyiinPYzejUT82Ma7CjcfcVmuH7HsAAM
          short-id: cc0366
          support-x25519mlkem768: true
      - name: Fixture-VLESS-NoUDP
        type: vless
        server: 198.51.100.11
        port: 443
        uuid: 22222222-2222-4222-8222-222222222222
        network: tcp
        tls: true
        udp: false
        client-fingerprint: firefox
        packet-encoding: packetaddr
      - name: Fixture-Hy2-Hop
        type: hysteria2
        server: 198.51.100.10
        port: 443
        ports: 30000-40000
        password: fixture-password
        alpn:
          - h3
        udp: true
        up: 50 Mbps
        down: 300 Mbps
      - name: Fixture-Hy2-Fixed
        type: hysteria2
        server: 198.51.100.12
        port: 443
        password: fixture-password-2
        udp: true
        up: 40 Mbps
        down: 150 Mbps
        udp-mtu: 1350
        initial-stream-receive-window: 2097152
    proxy-groups:
      - name: Routes
        type: select
        proxies:
          - Fixture-Hy2-Hop
          - Fixture-VLESS
    rules:
      - MATCH,Routes
    """

    @Test func standardOptimizationInjectsMissingVLESSAndHysteria2DefaultsWithoutMutatingSource() throws {
        let fixture = try ProtocolFixture(yaml: sampleYAML)
        defer { fixture.cleanUp() }

        let prepared = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL,
            protocolOptimization: .standard
        )

        let sourceAfter = try String(contentsOf: fixture.sourceURL, encoding: .utf8)
        #expect(sourceAfter == sampleYAML)

        let runtimeYAML = try String(contentsOf: prepared.configURL, encoding: .utf8)
        #expect(!runtimeYAML.contains("global-client-fingerprint"))
        let doc = try #require(try Yams.compose(yaml: runtimeYAML))

        #expect(doc["keep-alive-idle"]?.int == 30)
        #expect(doc["keep-alive-interval"]?.int == 15)

        let proxies = try #require(doc["proxies"]?.sequence)
        let vless = try #require(proxies.first { $0["name"]?.string == "Fixture-VLESS" })
        #expect(vless["packet-encoding"]?.string == "xudp")
        #expect(vless["client-fingerprint"]?.string == "chrome")

        let vlessCustom = try #require(proxies.first { $0["name"]?.string == "Fixture-VLESS-NoUDP" })
        #expect(vlessCustom["packet-encoding"]?.string == "packetaddr")
        #expect(vlessCustom["client-fingerprint"]?.string == "firefox")

        let hy2Hop = try #require(proxies.first { $0["name"]?.string == "Fixture-Hy2-Hop" })
        #expect(hy2Hop["initial-stream-receive-window"]?.int == 4_194_304)
        #expect(hy2Hop["max-stream-receive-window"]?.int == 8_388_608)
        #expect(hy2Hop["initial-connection-receive-window"]?.int == 10_485_760)
        #expect(hy2Hop["max-connection-receive-window"]?.int == 16_777_216)
        #expect(hy2Hop["udp-mtu"]?.int == 1200)
        #expect(hy2Hop["hop-interval"]?.string == "30-90")

        let hy2Fixed = try #require(proxies.first { $0["name"]?.string == "Fixture-Hy2-Fixed" })
        #expect(hy2Fixed["udp-mtu"]?.int == 1350)
        #expect(hy2Fixed["initial-stream-receive-window"]?.int == 2_097_152)
        #expect(hy2Fixed["max-stream-receive-window"]?.int == 8_388_608)
        #expect(hy2Fixed["hop-interval"] == nil)
    }

    @Test func vlessWithoutUDPDoesNotReceivePacketEncoding() throws {
        let yaml = """
        mixed-port: 7890
        proxies:
          - name: NoUDP
            type: vless
            server: 198.51.100.10
            port: 443
            uuid: 11111111-1111-4111-8111-111111111111
            tls: true
            udp: false
        rules:
          - MATCH,DIRECT
        """
        let fixture = try ProtocolFixture(yaml: yaml)
        defer { fixture.cleanUp() }

        let prepared = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL,
            protocolOptimization: .standard
        )
        let doc = try #require(try Yams.compose(yaml: String(contentsOf: prepared.configURL, encoding: .utf8)))
        let node = try #require(doc["proxies"]?.sequence?.first)
        #expect(node["packet-encoding"] == nil)
        #expect(node["client-fingerprint"]?.string == "chrome")
    }

    @Test func explicitKeepAliveValuesAndDisableKeepAliveAreRespected() throws {
        let explicitYAML = """
        mixed-port: 7890
        keep-alive-idle: 90
        keep-alive-interval: 45
        rules:
          - MATCH,DIRECT
        """
        let explicitFixture = try ProtocolFixture(yaml: explicitYAML)
        defer { explicitFixture.cleanUp() }
        let explicitPrepared = try explicitFixture.preparer.prepare(
            sourceURL: explicitFixture.sourceURL,
            runtimeDirectoryURL: explicitFixture.runtimeURL,
            protocolOptimization: .standard
        )
        let explicitDoc = try #require(try Yams.compose(yaml: String(contentsOf: explicitPrepared.configURL, encoding: .utf8)))
        #expect(explicitDoc["keep-alive-idle"]?.int == 90)
        #expect(explicitDoc["keep-alive-interval"]?.int == 45)

        let disabledYAML = """
        mixed-port: 7890
        disable-keep-alive: true
        rules:
          - MATCH,DIRECT
        """
        let disabledFixture = try ProtocolFixture(yaml: disabledYAML)
        defer { disabledFixture.cleanUp() }
        let disabledPrepared = try disabledFixture.preparer.prepare(
            sourceURL: disabledFixture.sourceURL,
            runtimeDirectoryURL: disabledFixture.runtimeURL,
            protocolOptimization: .standard
        )
        let disabledDoc = try #require(try Yams.compose(yaml: String(contentsOf: disabledPrepared.configURL, encoding: .utf8)))
        #expect(disabledDoc["keep-alive-idle"] == nil)
        #expect(disabledDoc["keep-alive-interval"] == nil)
    }

    @Test func disabledOptimizationDoesNotInjectDefaultsAndBandwidthPresetsOverrideHysteria2() throws {
        let fixture = try ProtocolFixture(yaml: sampleYAML)
        defer { fixture.cleanUp() }

        let disabledPrepared = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL,
            protocolOptimization: .disabled
        )
        let disabledDoc = try #require(try Yams.compose(yaml: String(contentsOf: disabledPrepared.configURL, encoding: .utf8)))
        #expect(disabledDoc["keep-alive-idle"] == nil)
        #expect(disabledDoc["keep-alive-interval"] == nil)
        let disabledVLESS = try #require(disabledDoc["proxies"]?.sequence?.first { $0["name"]?.string == "Fixture-VLESS" })
        #expect(disabledVLESS["packet-encoding"] == nil)
        #expect(disabledVLESS["client-fingerprint"] == nil)
        let disabledHy2 = try #require(disabledDoc["proxies"]?.sequence?.first { $0["name"]?.string == "Fixture-Hy2-Hop" })
        #expect(disabledHy2["initial-stream-receive-window"] == nil)
        #expect(disabledHy2["hop-interval"] == nil)
        #expect(disabledHy2["up"]?.string == "50 Mbps")
        #expect(disabledHy2["down"]?.string == "300 Mbps")

        let presets: [(HysteriaBandwidthPreset, String, String)] = [
            (.mobile, "20 Mbps", "80 Mbps"),
            (.balanced, "50 Mbps", "200 Mbps"),
            (.gigabit, "100 Mbps", "500 Mbps"),
        ]
        for (preset, expectedUp, expectedDown) in presets {
            let prepared = try fixture.preparer.prepare(
                sourceURL: fixture.sourceURL,
                runtimeDirectoryURL: fixture.runtimeURL,
                protocolOptimization: ProtocolOptimizationSettings(enabled: true, hysteriaBandwidth: preset)
            )
            let doc = try #require(try Yams.compose(yaml: String(contentsOf: prepared.configURL, encoding: .utf8)))
            let hy2 = try #require(doc["proxies"]?.sequence?.first { $0["name"]?.string == "Fixture-Hy2-Hop" })
            #expect(hy2["up"]?.string == expectedUp)
            #expect(hy2["down"]?.string == expectedDown)
        }
        #expect(try String(contentsOf: fixture.sourceURL, encoding: .utf8) == sampleYAML)
    }

    @Test func privilegedTUNEmbedsAndValidatesHighThroughputPerformanceDirective() throws {
        let fixture = try ProtocolFixture(yaml: sampleYAML)
        defer { fixture.cleanUp() }

        let prepared = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL,
            privilegedTUN: true,
            disableTUN: false,
            protocolOptimization: .standard,
            performanceProfile: .highThroughput
        )
        let privilegedData = try #require(prepared.privilegedConfigurationData)
        let privilegedText = String(decoding: privilegedData, as: UTF8.self)
        #expect(privilegedText.hasPrefix(TUNConfiguration.highThroughputDirective))
        #expect(TUNConfiguration.requestedPerformanceProfile(in: privilegedData) == .highThroughput)

        let boundaryOutput = try TUNConfiguration.validateAtBoundary(privilegedData)
        #expect(!String(decoding: boundaryOutput, as: UTF8.self).contains("nexora-performance"))
        #expect(TUNConfiguration.requestedPerformanceProfile(in: boundaryOutput) == .lightweight)
    }

    @Test func generatedYAMLPassesRealMihomoValidationWhenCoreBinaryIsPresent() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let mihomoURL = repoRoot.appendingPathComponent("core/mihomo")
        guard FileManager.default.isExecutableFile(atPath: mihomoURL.path) else {
            return
        }

        let fixture = try ProtocolFixture(yaml: sampleYAML)
        defer { fixture.cleanUp() }

        let prepared = try fixture.preparer.prepare(
            sourceURL: fixture.sourceURL,
            runtimeDirectoryURL: fixture.runtimeURL,
            protocolOptimization: ProtocolOptimizationSettings(enabled: true, hysteriaBandwidth: .balanced)
        )
        let process = Process()
        let outputPipe = Pipe()
        process.executableURL = mihomoURL
        process.arguments = ["-t", "-d", fixture.runtimeURL.path, "-f", prepared.configURL.path]
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: outputPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0, "mihomo -t failed: \(output)")
        #expect(!output.contains("level=error"), "mihomo -t logged error: \(output)")
    }

    @MainActor
    @Test func appStorePersistsProtocolOptimizationAndPerformancePreferences() throws {
        let suiteName = "ProtocolOptimizationPrefs-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        let store = AppStore(
            coreService: MihomoCoreService(coreBinaryURL: nil, privilegedTUN: nil),
            profileRepository: ManagedProfileRepository(rootURL: root),
            userDefaults: defaults
        )
        #expect(store.protocolOptimizationEnabled)
        #expect(store.hysteriaBandwidthPreset == .profileDefault)
        #expect(store.corePerformanceProfile == .lightweight)
        #expect(!store.allowInsecureTrojan)

        store.protocolOptimizationEnabled = false
        store.hysteriaBandwidthPreset = .mobile
        store.corePerformanceProfile = .highThroughput
        store.allowInsecureTrojan = true

        let reloaded = AppStore(
            coreService: MihomoCoreService(coreBinaryURL: nil, privilegedTUN: nil),
            profileRepository: ManagedProfileRepository(rootURL: root),
            userDefaults: defaults
        )
        #expect(!reloaded.protocolOptimizationEnabled)
        #expect(reloaded.hysteriaBandwidthPreset == .mobile)
        #expect(reloaded.corePerformanceProfile == .highThroughput)
        #expect(reloaded.allowInsecureTrojan)
    }

    @Test func inspectorFlagsOnlyTrojanNodesWithSkipCertVerifyTrue() throws {
        let insecureYAML = """
        mixed-port: 7890
        proxies:
          - { name: InsecureTrojan, type: trojan, server: 198.51.100.10, port: 443, password: pw, sni: decoy.example.test, skip-cert-verify: true }
        rules:
          - MATCH,DIRECT
        """
        #expect(try MihomoConfigurationInspector.inspect(yaml: insecureYAML).hasInsecureTrojanSkipCertVerify)

        let safeYAML = """
        mixed-port: 7890
        proxies:
          - { name: SafeTrojan, type: trojan, server: 198.51.100.10, port: 443, password: pw, skip-cert-verify: false }
          - { name: OtherProto, type: vmess, server: 198.51.100.11, port: 443, uuid: 11111111-1111-4111-8111-111111111111, alterId: 0, cipher: auto, tls: true, skip-cert-verify: true }
        rules:
          - MATCH,DIRECT
        """
        #expect(try !MihomoConfigurationInspector.inspect(yaml: safeYAML).hasInsecureTrojanSkipCertVerify)
    }

    @MainActor
    @Test func postWakeRecoveryPrewarmsSelectedConcreteLeafWithoutRaisingErrorsOnFailure() async throws {
        let fixture = try await PrewarmRecoveryFixture.make()
        defer { fixture.cleanUp() }

        fixture.controller.state.withLock {
            $0.selectedProxy = "Fixture-Hy2"
            $0.delayByProxy = ["Fixture-Hy2": 84]
        }
        try await fixture.startConnected()
        await fixture.store.resumeRuntimeAfterWake()

        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while fixture.controller.state.withLock({ $0.delayRequests.isEmpty }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        let probed = fixture.controller.state.withLock { $0.delayRequests }
        #expect(probed == ["Fixture-Hy2"])

        let updatedDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while fixture.store.proxyGroups.first?.nodes.first(where: { $0.name == "Fixture-Hy2" })?.latency == nil,
              ContinuousClock.now < updatedDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(fixture.store.proxyGroups.first?.nodes.first(where: { $0.name == "Fixture-Hy2" })?.latency == 84)
        #expect(fixture.store.lastErrorMessage == nil)

        // Built-in target DIRECT must not be probed.
        fixture.controller.state.withLock {
            $0.delayRequests.removeAll()
            $0.selectedProxy = "DIRECT"
        }
        await fixture.store.fetchProxies()
        await fixture.store.resumeRuntimeAfterWake()
        try await Task.sleep(for: .milliseconds(100))
        #expect(fixture.controller.state.withLock { $0.delayRequests }.isEmpty)

        // Failed probe must remain silent and must not populate lastErrorMessage.
        fixture.controller.state.withLock {
            $0.selectedProxy = "Fixture-Hy2"
            $0.failDelay = true
        }
        await fixture.store.fetchProxies()
        await fixture.store.resumeRuntimeAfterWake()
        let failDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while fixture.controller.state.withLock({ $0.delayRequests.isEmpty }), ContinuousClock.now < failDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(fixture.controller.state.withLock { $0.delayRequests } == ["Fixture-Hy2"])
        #expect(fixture.store.lastErrorMessage == nil)
    }
}

private struct ProtocolFixture {
    let rootURL: URL
    let sourceURL: URL
    let runtimeURL: URL
    let geoDataURL: URL
    let preparer: RuntimeConfigurationPreparer

    init(yaml: String) throws {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("NexoraProtocolTest-\(UUID().uuidString)", isDirectory: true)
        sourceURL = rootURL.appendingPathComponent("source.yaml")
        runtimeURL = rootURL.appendingPathComponent("Runtime", isDirectory: true)
        geoDataURL = rootURL.appendingPathComponent("GeoData", isDirectory: true)
        try FileManager.default.createDirectory(at: geoDataURL, withIntermediateDirectories: true)
        try yaml.write(to: sourceURL, atomically: true, encoding: .utf8)
        try Data("geoip".utf8).write(to: geoDataURL.appendingPathComponent("geoip.dat"))
        try Data("geosite".utf8).write(to: geoDataURL.appendingPathComponent("geosite.dat"))
        preparer = RuntimeConfigurationPreparer(
            geoDataSourceURL: geoDataURL,
            portAllocator: RuntimePortAllocator(
                isTCPPortAvailable: { _, _ in true },
                isUDPPortAvailable: { _, _ in true }
            )
        )
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

@MainActor
private struct PrewarmRecoveryFixture {
    let rootURL: URL
    let core: MihomoCoreService
    let controller: PrewarmControllerBox
    let session: URLSession
    let store: AppStore
    let suiteName: String
    let defaults: UserDefaults

    static func make() async throws -> PrewarmRecoveryFixture {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("NexoraPrewarm-\(UUID().uuidString)", isDirectory: true)
        let geoDataURL = rootURL.appendingPathComponent("GeoData", isDirectory: true)
        try FileManager.default.createDirectory(at: geoDataURL, withIntermediateDirectories: true)
        try Data("geoip".utf8).write(to: geoDataURL.appendingPathComponent("geoip.dat"))
        try Data("geosite".utf8).write(to: geoDataURL.appendingPathComponent("geosite.dat"))

        let coreURL = rootURL.appendingPathComponent("fake-mihomo")
        try "#!/bin/sh\nif [ \"$1\" = \"-t\" ]; then exit 0; fi\ntrap 'exit 0' TERM\nwhile :; do /bin/sleep 0.02; done\n"
            .write(to: coreURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: coreURL.path)

        let sourceURL = rootURL.appendingPathComponent("profile.yaml")
        try """
        mixed-port: 17890
        external-controller: '127.0.0.1:19090'
        rules:
          - MATCH,DIRECT
        """.write(to: sourceURL, atomically: true, encoding: .utf8)

        let repository = ManagedProfileRepository(rootURL: rootURL.appendingPathComponent("Managed", isDirectory: true))
        _ = try await repository.importProfile(from: sourceURL) { _ in .success }

        let controller = PrewarmControllerBox()
        PrewarmURLProtocol.boxes.withLock { $0[controller.id] = controller }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PrewarmURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Prewarm-Fixture": controller.id]
        let session = URLSession(configuration: config)

        let suiteName = "PrewarmRecovery-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let simulatedProxy = SimulatedProxySettings(SystemProxySnapshot(
            web: SystemProxySettings(enabled: false, host: "", port: 0),
            secureWeb: SystemProxySettings(enabled: false, host: "", port: 0),
            socks: SystemProxySettings(enabled: false, host: "", port: 0),
            bypassDomains: []
        ))
        var systemProxy = SystemProxyService(
            capture: { _ in simulatedProxy.snapshot },
            apply: { simulatedProxy.apply($0) }
        )
        systemProxy.primaryNetwork = {
            PrimaryNetworkPath(serviceID: "wifi-1", name: "Wi-Fi", addresses: ["198.51.100.2"], routers: ["198.51.100.1"])
        }
        systemProxy.nameForServiceID = { _ in "Wi-Fi" }

        let core = MihomoCoreService(coreBinaryURL: coreURL, privilegedTUN: nil)
        let store = AppStore(
            coreService: core,
            apiService: MihomoAPIService(
                requestBuilder: MihomoAPIRequest(baseURL: URL(string: "http://127.0.0.1:19090")!),
                session: session
            ),
            systemProxyService: systemProxy,
            profileRepository: repository,
            runtimeConfigurationPreparer: RuntimeConfigurationPreparer(
                geoDataSourceURL: geoDataURL,
                portAllocator: RuntimePortAllocator(
                    isTCPPortAvailable: { _, _ in true },
                    isUDPPortAvailable: { _, _ in true }
                )
            ),
            userDefaults: defaults,
            automaticallyMonitorsRuntime: false
        )
        return PrewarmRecoveryFixture(
            rootURL: rootURL,
            core: core,
            controller: controller,
            session: session,
            store: store,
            suiteName: suiteName,
            defaults: defaults
        )
    }

    func startConnected() async throws {
        await store.toggleRuntime(configPath: store.configPath)
        try #require(store.isStarted)
    }

    func cleanUp() {
        _ = store.shutdownForApplicationTermination()
        core.stopImmediately()
        session.invalidateAndCancel()
        _ = PrewarmURLProtocol.boxes.withLock { $0.removeValue(forKey: controller.id) }
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private final class PrewarmControllerBox: Sendable {
    let id = UUID().uuidString
    let state = Mutex(State())

    struct State: Sendable {
        var selectedProxy = "Fixture-Hy2"
        var delayByProxy: [String: Int] = [:]
        var delayRequests: [String] = []
        var failDelay = false
    }
}

private final class PrewarmURLProtocol: URLProtocol, @unchecked Sendable {
    static let boxes = Mutex<[String: PrewarmControllerBox]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-Prewarm-Fixture"),
              let box = Self.boxes.withLock({ $0[id] }),
              let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let path = url.path
        let method = request.httpMethod ?? "GET"
        let (status, payload): (Int, Data) = {
            if method == "POST", path == "/restart" {
                return (200, Data(#"{"status":"ok"}"#.utf8))
            }
            if method == "GET", path == "/version" {
                return (200, Data(#"{"version":"fixture"}"#.utf8))
            }
            if method == "GET", path == "/configs" {
                return (200, Data(#"{"mode":"rule","mixed-port":17890,"tun":{"enable":false}}"#.utf8))
            }
            if method == "GET", path == "/providers/proxies" {
                return (200, Data(#"{"providers":{}}"#.utf8))
            }
            if method == "GET", path == "/proxies" {
                let selected = box.state.withLock { $0.selectedProxy }
                let json = #"""
                {"proxies":{"Routes":{"type":"Selector","now":"\#(selected)","all":["Fixture-Hy2","DIRECT"]},"Fixture-Hy2":{"type":"Hysteria2"},"DIRECT":{"type":"Direct"}}}
                """#
                return (200, Data(json.utf8))
            }
            if method == "GET", path == "/connections" {
                return (200, Data(#"{"connections":[],"uploadTotal":0,"downloadTotal":0}"#.utf8))
            }
            if method == "GET", path == "/traffic" {
                return (200, Data("{\"up\":0,\"down\":0}\n".utf8))
            }
            if method == "GET", path.hasPrefix("/proxies/"), path.hasSuffix("/delay") {
                let name = String(path.dropFirst("/proxies/".count).dropLast("/delay".count))
                return box.state.withLock { state in
                    state.delayRequests.append(name)
                    if state.failDelay {
                        return (504, Data(#"{"message":"timeout"}"#.utf8))
                    }
                    let delay = state.delayByProxy[name] ?? 50
                    return (200, Data(#"{"delay":\#(delay)}"#.utf8))
                }
            }
            return (200, Data("{}".utf8))
        }()
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
