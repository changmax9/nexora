import Darwin
import Foundation
import Synchronization
import Testing
@testable import ClashGlassCore

final class CustomSubscriptionURLProtocol: URLProtocol, @unchecked Sendable {
    private static let payloads = Mutex<[String: Data]>([:])

    static func register(host: String, body: Data) {
        payloads.withLock { $0[host] = body }
    }

    static func unregister(host: String) {
        _ = payloads.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return payloads.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let body = Self.payloads.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/yaml"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class SingleNodeMockController: @unchecked Sendable {
    struct State {
        var delayRequests: [String] = []
        var nodeDelays: [String: Int] = ["LA-01": 142]
    }

    let state = Mutex(State())

    func handle(_ request: URLRequest) -> (Int, Data) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        if method == "GET", path.hasPrefix("/proxies/"), path.hasSuffix("/delay") {
            let trimmed = String(path.dropFirst("/proxies/".count).dropLast("/delay".count))
            let proxyName = trimmed.removingPercentEncoding ?? trimmed
            state.withLock { $0.delayRequests.append(proxyName) }
            if let delay = state.withLock({ $0.nodeDelays[proxyName] }) {
                return (200, Data("{\"delay\":\(delay)}".utf8))
            }
            return (504, Data(#"{"message":"timeout"}"#.utf8))
        }
        return (200, Data("{}".utf8))
    }
}

private final class SingleNodeMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let controllers = Mutex<[String: SingleNodeMockController]>([:])

    static func register(host: String, controller: SingleNodeMockController) {
        controllers.withLock { $0[host] = controller }
    }

    static func unregister(host: String) {
        _ = controllers.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return controllers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let controller = Self.controllers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let (status, payload) = controller.handle(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !payload.isEmpty {
            client?.urlProtocol(self, didLoad: payload)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class AnonymousTelemetryMockURLProtocol: URLProtocol, @unchecked Sendable {
    struct Record: Sendable {
        let userAgent: String?
        let body: Data
    }

    struct State: Sendable {
        var statusCode: Int = 204
        var records: [Record] = []
    }

    private static let states = Mutex<[String: State]>([:])

    static func register(host: String, statusCode: Int = 204) {
        states.withLock { $0[host] = State(statusCode: statusCode, records: []) }
    }

    static func setStatus(host: String, statusCode: Int) {
        states.withLock { $0[host]?.statusCode = statusCode }
    }

    static func records(for host: String) -> [Record] {
        states.withLock { $0[host]?.records ?? [] }
    }

    static func unregister(host: String) {
        _ = states.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return states.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count > 0 { body.append(buffer, count: count) } else { break }
            }
        }
        let status = Self.states.withLock { map -> Int in
            guard var entry = map[host] else { return 500 }
            entry.records.append(Record(userAgent: request.value(forHTTPHeaderField: "User-Agent"), body: body))
            map[host] = entry
            return entry.statusCode
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized)
struct SecondPassUpgradesTests {
    @Test func automaticUpdateInstallPolicyRespectsActiveConnectionAndWake() {
        #expect(AutomaticUpdateInstallPolicy.action(
            isConnected: true, isRuntimeTransitioning: false, isMainWindowVisible: false, isCriticalUpdate: false
        ) == .deferUntilIdleOrWake)
        #expect(AutomaticUpdateInstallPolicy.action(
            isConnected: true, isRuntimeTransitioning: false, isMainWindowVisible: true, isCriticalUpdate: true
        ) == .deferUntilIdleOrWake)
        #expect(AutomaticUpdateInstallPolicy.action(
            isConnected: true, isRuntimeTransitioning: false, isMainWindowVisible: false, isCriticalUpdate: false, onSystemWake: true
        ) == .installImmediately(reconnectOnRelaunch: true))
        #expect(AutomaticUpdateInstallPolicy.action(
            isConnected: false, isRuntimeTransitioning: false, isMainWindowVisible: false, isCriticalUpdate: false
        ) == .installImmediately(reconnectOnRelaunch: false))
        #expect(AutomaticUpdateInstallPolicy.action(
            isConnected: false, isRuntimeTransitioning: false, isMainWindowVisible: true, isCriticalUpdate: false
        ) == .deferUntilIdleOrWake)
        #expect(AutomaticUpdateInstallPolicy.action(
            isConnected: false, isRuntimeTransitioning: false, isMainWindowVisible: true, isCriticalUpdate: true
        ) == .installImmediately(reconnectOnRelaunch: false))
        #expect(AutomaticUpdateInstallPolicy.action(
            isConnected: false, isRuntimeTransitioning: true, isMainWindowVisible: false, isCriticalUpdate: true, onSystemWake: true
        ) == .deferUntilIdleOrWake)
    }

    @Test func autoUpdateReconnectMarkerIsOneShotAndExpires() {
        let suite = "nexora.tests.autoupdate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let now = Date(timeIntervalSince1970: 1_760_000_000)
        AutoUpdateReconnectMarker.arm(
            in: defaults,
            tunEnabled: true,
            systemProxyEnabled: false,
            mode: .global,
            now: now,
            ttl: 120
        )
        let snapshot = AutoUpdateReconnectMarker.consumeSnapshotIfValid(in: defaults, now: now.addingTimeInterval(30))
        #expect(snapshot?.tunEnabled == true)
        #expect(snapshot?.systemProxyEnabled == false)
        #expect(snapshot?.mode == .global)
        #expect(!AutoUpdateReconnectMarker.consumeIfValid(in: defaults, now: now.addingTimeInterval(31)))

        AutoUpdateReconnectMarker.arm(in: defaults, now: now, ttl: 60)
        #expect(AutoUpdateReconnectMarker.consumeSnapshotIfValid(in: defaults, now: now.addingTimeInterval(61)) == nil)
        #expect(!AutoUpdateReconnectMarker.consumeIfValid(in: defaults, now: now))
    }

    @MainActor
    @Test func updateAnnouncementTriggersBackgroundUpdateCheckOncePerID() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let suite = "nexora.tests.announce-update.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let announcementFile = directory.appendingPathComponent("current.json")
        let payload = """
        {
          "schemaVersion": 1,
          "announcement": {
            "id": "update-1.3.1",
            "kind": "update",
            "title": "新版本发布",
            "body": "已推送后台更新",
            "displayPolicy": "once",
            "localizations": {
              "en": { "title": "Update Available", "body": "Background update ready" }
            }
          }
        }
        """
        try payload.write(to: announcementFile, atomically: true, encoding: .utf8)

        let store = AppStore(
            profileRepository: ManagedProfileRepository(rootURL: directory.appendingPathComponent("Managed")),
            announcementService: AnnouncementService(localOverridePath: announcementFile.path),
            userDefaults: defaults,
            automaticallyMonitorsRuntime: false
        )
        #expect(store.automaticallyInstallUpdates)

        var backgroundCheckCount = 0
        var preferenceChanges: [Bool] = []
        store.onBackgroundUpdateCheckRequested = { backgroundCheckCount += 1 }
        store.onAutomaticUpdatesPreferenceChanged = { preferenceChanges.append($0) }

        await store.checkForAnnouncement(force: true)
        await store.checkForAnnouncement(force: true)
        #expect(backgroundCheckCount == 1)

        store.automaticallyInstallUpdates = false
        #expect(preferenceChanges == [false])
        #expect(!defaults.bool(forKey: "automaticallyInstallUpdates"))
    }

    @Test func dnsProbeRunsConcurrentlyAndTimesOutWithoutBlocking() async {
        let targets = [
            NetworkDNSTarget(host: "fast-a.example.test"),
            NetworkDNSTarget(host: "hung.example.test"),
            NetworkDNSTarget(host: "fast-b.example.test"),
        ]
        let clock = ContinuousClock()
        let start = clock.now
        let results = await NetworkDNSProbe.resolve(targets: targets, timeout: .milliseconds(150)) { target in
            if target.host == "hung.example.test" {
                Thread.sleep(forTimeInterval: 5.0)
                return NetworkDNSCheck(host: target.host, addresses: ["198.51.100.99"])
            }
            return NetworkDNSCheck(host: target.host, addresses: ["192.0.2.1"])
        }
        let elapsed = clock.now - start

        #expect(elapsed < .seconds(1))
        #expect(results.map(\.host) == ["fast-a.example.test", "hung.example.test", "fast-b.example.test"])
        #expect(results[0].isResolved)
        #expect(!results[1].isResolved)
        #expect(results[1].errorMessage == "Timed out")
        #expect(results[2].isResolved)
    }

    @Test func dnsProbeCancellationReturnsPromptly() async {
        let targets = [NetworkDNSTarget(host: "hung-cancel.example.test")]
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task {
            await NetworkDNSProbe.resolve(targets: targets, timeout: .seconds(5)) { target in
                Thread.sleep(forTimeInterval: 5.0)
                return NetworkDNSCheck(host: target.host, addresses: ["192.0.2.2"])
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let results = await task.value
        let elapsed = clock.now - start

        #expect(elapsed < .seconds(1))
        #expect(results.count == 1)
        #expect(results[0].errorMessage == "Cancelled")
    }

    @Test func regionCodeCoversCitiesCountriesAndAvoidsFalseMatches() {
        #expect(MihomoAPIDecoder.regionCode(from: "洛杉矶-01") == "US")
        #expect(MihomoAPIDecoder.regionCode(from: "LA-01") == "US")
        #expect(MihomoAPIDecoder.regionCode(from: "US-LAX-02") == "US")
        #expect(MihomoAPIDecoder.regionCode(from: "圣何塞 CN2") == "US")
        #expect(MihomoAPIDecoder.regionCode(from: "伦敦节点") == "UK")
        #expect(MihomoAPIDecoder.regionCode(from: "法兰克福 01") == "DE")
        #expect(MihomoAPIDecoder.regionCode(from: "巴黎节点") == "FR")
        #expect(MihomoAPIDecoder.regionCode(from: "悉尼节点") == "AU")
        #expect(MihomoAPIDecoder.regionCode(from: "加拿大 01") == "CA")
        #expect(MihomoAPIDecoder.regionCode(from: "荷兰 AMS") == "NL")
        #expect(MihomoAPIDecoder.regionCode(from: "大阪 02") == "JP")
        #expect(MihomoAPIDecoder.regionCode(from: "🇺🇸 West") == "US")

        #expect(MihomoAPIDecoder.regionCode(from: "CLASH-DIRECT") == "Proxy")
        #expect(MihomoAPIDecoder.regionCode(from: "RELAY-01") == "Proxy")
        #expect(MihomoAPIDecoder.regionCode(from: "DEFAULT") == "Proxy")
        #expect(MihomoAPIDecoder.regionCode(from: "CUSTOM-NODE") == "Proxy")
        #expect(MihomoAPIDecoder.regionCode(from: "FREE-NODE") == "Proxy")
    }

    @Test func proxyNodeSortOrderLatencyRanksMeasuredFastestFirstAndGroupsLast() {
        let nodes = [
            ProxyNode(name: "Auto", region: "Proxy", latency: 10, isSelected: false, isGroup: true),
            ProxyNode(name: "Slow", region: "US", latency: 220, isSelected: false),
            ProxyNode(name: "Untested-A", region: "JP", latency: nil, isSelected: false),
            ProxyNode(name: "Fast", region: "HK", latency: 45, isSelected: true),
            ProxyNode(name: "Medium", region: "SG", latency: 120, isSelected: false),
            ProxyNode(name: "Untested-B", region: "US", latency: nil, isSelected: false),
        ]

        #expect(ProxyNodeSortOrder.default.sorted(nodes).map(\.name) == nodes.map(\.name))
        #expect(ProxyNodeSortOrder.latency.sorted(nodes).map(\.name) == [
            "Fast",
            "Medium",
            "Slow",
            "Untested-A",
            "Untested-B",
            "Auto",
        ])
    }

    @MainActor
    @Test func singleNodeDelayTestUpdatesOnlyTargetNodeAcrossGroups() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let geoDir = directory.appendingPathComponent("GeoData", isDirectory: true)
        try FileManager.default.createDirectory(at: geoDir, withIntermediateDirectories: true)
        try Data("geoip".utf8).write(to: geoDir.appendingPathComponent("geoip.dat"))
        try Data("geosite".utf8).write(to: geoDir.appendingPathComponent("geosite.dat"))

        let executable = directory.appendingPathComponent("fake-mihomo")
        try "#!/bin/sh\nif [ \"$1\" = \"-t\" ]; then exit 0; fi\nexec /bin/sleep 60\n"
            .write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let host = "single-node-\(UUID().uuidString.lowercased()).local"
        let controller = SingleNodeMockController()
        SingleNodeMockURLProtocol.register(host: host, controller: controller)
        defer { SingleNodeMockURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SingleNodeMockURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let core = MihomoCoreService(coreBinaryURL: executable)
        let dummyConfig = directory.appendingPathComponent("dummy.yaml")
        try "mixed-port: 7890\n".write(to: dummyConfig, atomically: true, encoding: .utf8)
        await core.start(configPath: dummyConfig.path, runtimeDirectoryURL: directory)
        try #require(core.isProcessRunning)

        let suite = "nexora.tests.single-node.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            coreService: core,
            apiService: MihomoAPIService(
                requestBuilder: MihomoAPIRequest(baseURL: URL(string: "http://\(host):9090")!),
                session: session
            ),
            profileRepository: ManagedProfileRepository(rootURL: directory.appendingPathComponent("Managed")),
            userDefaults: defaults,
            automaticallyMonitorsRuntime: false
        )
        store.proxyGroups = [
            ProxyGroup(name: "Routes", policy: "Selector", kind: .selector, nodes: [
                ProxyNode(name: "Auto", region: "Proxy", latency: nil, isSelected: false, isGroup: true),
                ProxyNode(name: "LA-01", region: "US", latency: 310, isSelected: true),
                ProxyNode(name: "HK-01", region: "HK", latency: 55, isSelected: false),
            ]),
            ProxyGroup(name: "Fallback", policy: "Fallback", kind: .fallback, nodes: [
                ProxyNode(name: "LA-01", region: "US", latency: 310, isSelected: false),
            ]),
        ]

        // Group node should be ignored.
        await store.delayTestNode(groupName: "Routes", nodeName: "Auto")
        #expect(controller.state.withLock { $0.delayRequests.isEmpty })

        await store.delayTestNode(groupName: "Routes", nodeName: "LA-01")
        #expect(controller.state.withLock { $0.delayRequests } == ["LA-01"])
        #expect(store.testingLatencyNodeNames.isEmpty)
        #expect(store.proxyGroups[0].nodes.first(where: { $0.name == "LA-01" })?.latency == 142)
        #expect(store.proxyGroups[1].nodes.first(where: { $0.name == "LA-01" })?.latency == 142)
        #expect(store.proxyGroups[0].nodes.first(where: { $0.name == "HK-01" })?.latency == 55)
        await core.stop(userInitiated: true)
    }

    @Test func managedProfileRepositoryRollbackPreservesPrimaryWriteError() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let repository = ManagedProfileRepository(rootURL: directory.appendingPathComponent("Managed"))
        let source = directory.appendingPathComponent("source.yaml")
        try "mixed-port: 7890\n".write(to: source, atomically: true, encoding: .utf8)
        let profile = try await repository.importProfile(from: source, name: "Test") { _ in .success }

        // Replace managedConfigURL with a non-empty directory so rename() fails with EISDIR.
        try FileManager.default.removeItem(at: profile.managedConfigURL)
        try FileManager.default.createDirectory(at: profile.managedConfigURL, withIntermediateDirectories: true)
        try "blocker".write(
            to: profile.managedConfigURL.appendingPathComponent("keep"),
            atomically: true,
            encoding: .utf8
        )

        let usage = ProfileTrafficUsage(remainingBytes: 100, updatedAt: Date())
        do {
            try repository.saveSubscriptionUpdate(
                profile.id,
                data: Data("mixed-port: 7891\n".utf8),
                configurationChanged: true,
                trafficUsage: usage
            )
            Issue.record("Expected saveSubscriptionUpdate to throw when target file is a directory")
        } catch {
            // Original metadata must be rolled back cleanly.
            let loaded = try repository.loadProfiles().first(where: { $0.id == profile.id })
            #expect(loaded?.trafficUsage == nil)
        }
    }

    @MainActor
    @Test func validateAllManagedProfilesGuardsAgainstConcurrentRuns() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let counterFile = directory.appendingPathComponent("count.txt")
        let executable = directory.appendingPathComponent("fake-mihomo")
        try """
        #!/bin/sh
        echo x >> "\(counterFile.path)"
        /bin/sleep 0.15
        exit 0
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let repository = ManagedProfileRepository(rootURL: directory.appendingPathComponent("Managed"))
        let source = directory.appendingPathComponent("source.yaml")
        try "mixed-port: 7890\n".write(to: source, atomically: true, encoding: .utf8)
        _ = try await repository.importProfile(from: source, name: "P1") { _ in .success }

        let suite = "nexora.tests.validate-guard.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            coreService: MihomoCoreService(coreBinaryURL: executable),
            profileRepository: repository,
            userDefaults: defaults,
            automaticallyMonitorsRuntime: false
        )

        let first = Task { await store.validateAllManagedProfiles() }
        try await Task.sleep(for: .milliseconds(20))
        #expect(store.isValidatingProfiles)
        let second = Task { await store.validateAllManagedProfiles() }
        await first.value
        await second.value

        #expect(!store.isValidatingProfiles)
        let lines = try String(contentsOf: counterFile, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
        #expect(lines.count == 1)
    }

    @MainActor
    @Test func anonymousTelemetrySendsAllowlistedFieldsAtMostOncePerUTCDayAndRespectsToggle() async throws {
        let host = "telemetry-\(UUID().uuidString.lowercased()).example.test"
        AnonymousTelemetryMockURLProtocol.register(host: host, statusCode: 204)
        defer { AnonymousTelemetryMockURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AnonymousTelemetryMockURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let suite = "nexora.tests.telemetry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let service = AnonymousTelemetryService(
            endpointURL: URL(string: "https://\(host)/v1/telemetry")!,
            session: session,
            allowInTestProcess: true
        )
        let day1 = Date(timeIntervalSince1970: 1_766_102_400) // 2025-12-19T00:00:00Z
        let clock = Mutex(day1)
        let store = AppStore(
            profileRepository: ManagedProfileRepository(rootURL: directory.appendingPathComponent("Managed")),
            anonymousTelemetryService: service,
            appVersionProvider: { "1.3.0" },
            nowProvider: { clock.withLock { $0 } },
            userDefaults: defaults,
            automaticallyMonitorsRuntime: false
        )
        #expect(store.anonymousTelemetryEnabled)

        // First ping on Day 1 succeeds with strictly allowlisted keys only.
        #expect(await store.sendAnonymousTelemetryIfDue())
        #expect(AnonymousTelemetryMockURLProtocol.records(for: host).count == 1)
        let firstRecord = try #require(AnonymousTelemetryMockURLProtocol.records(for: host).first)
        #expect(firstRecord.userAgent == "Nexora/1.3.0")
        let object = try #require(try JSONSerialization.jsonObject(with: firstRecord.body) as? [String: Any])
        #expect(Set(object.keys) == ["appVersion", "osMajor", "arch", "tunEnabled"])
        #expect(object["appVersion"] as? String == "1.3.0")

        // Second ping same UTC day is skipped.
        #expect(!(await store.sendAnonymousTelemetryIfDue()))
        #expect(AnonymousTelemetryMockURLProtocol.records(for: host).count == 1)

        // Next UTC day sends once more.
        clock.withLock { $0 = day1.addingTimeInterval(86_400) }
        #expect(await store.sendAnonymousTelemetryIfDue())
        #expect(AnonymousTelemetryMockURLProtocol.records(for: host).count == 2)

        // Turning off toggle persists preference and stops future pings.
        store.anonymousTelemetryEnabled = false
        #expect(!defaults.bool(forKey: "anonymousTelemetryEnabled"))
        clock.withLock { $0 = day1.addingTimeInterval(2 * 86_400) }
        #expect(!(await store.sendAnonymousTelemetryIfDue()))
        #expect(AnonymousTelemetryMockURLProtocol.records(for: host).count == 2)
    }

    @Test func anonymousTelemetryRetriesAfterTransientFailureAndSkipsInvalidVersion() async {
        let host = "telemetry-retry-\(UUID().uuidString.lowercased()).example.test"
        AnonymousTelemetryMockURLProtocol.register(host: host, statusCode: 503)
        defer { AnonymousTelemetryMockURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AnonymousTelemetryMockURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let suite = "nexora.tests.telemetry-retry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let service = AnonymousTelemetryService(
            endpointURL: URL(string: "https://\(host)/v1/telemetry")!,
            session: session,
            allowInTestProcess: true
        )
        let now = Date(timeIntervalSince1970: 1_766_102_400)

        // Non-semver development strings never send network traffic.
        #expect(await service.sendDailyPingIfNeeded(
            enabled: true, appVersion: "Development", tunEnabled: false, lastSentUTCDay: nil, now: now
        ) == nil)
        #expect(AnonymousTelemetryMockURLProtocol.records(for: host).isEmpty)

        // 503 failure returns nil so a retry succeeds and returns the UTC day marker.
        #expect(await service.sendDailyPingIfNeeded(
            enabled: true, appVersion: "1.3.0", tunEnabled: true, lastSentUTCDay: nil, now: now
        ) == nil)
        AnonymousTelemetryMockURLProtocol.setStatus(host: host, statusCode: 204)
        let sentDay = await service.sendDailyPingIfNeeded(
            enabled: true, appVersion: "1.3.0", tunEnabled: true, lastSentUTCDay: nil, now: now
        )
        #expect(sentDay == "2025-12-19")
        #expect(await service.sendDailyPingIfNeeded(
            enabled: true, appVersion: "1.3.0", tunEnabled: true, lastSentUTCDay: sentDay, now: now
        ) == nil)
        #expect(AnonymousTelemetryMockURLProtocol.records(for: host).count == 2)
    }

    @Test func portProbeDetectsPrivilegedRootListenersViaLoopbackWhenLsofCannotSeeThem() async throws {
        // Bind a real ephemeral loopback TCP listener to exercise probeConnect end-to-end.
        let serverFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        try #require(serverFD >= 0)
        defer { Darwin.close(serverFD) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
        let bindResult = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                Darwin.bind(serverFD, sockAddr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(bindResult == 0)
        try #require(Darwin.listen(serverFD, 4) == 0)

        var bound = sockaddr_in()
        var boundLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                Darwin.getsockname(serverFD, sockAddr, &boundLength)
            }
        }
        try #require(nameResult == 0)
        let listeningPort = Int(UInt16(bigEndian: bound.sin_port))

        // Pick a closed ephemeral port by binding and immediately closing.
        let closedFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        try #require(closedFD >= 0)
        var closedAddr = sockaddr_in()
        closedAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        closedAddr.sin_family = sa_family_t(AF_INET)
        closedAddr.sin_port = 0
        closedAddr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
        _ = withUnsafePointer(to: &closedAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                Darwin.bind(closedFD, sockAddr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var closedBound = sockaddr_in()
        var closedLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &closedBound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                Darwin.getsockname(closedFD, sockAddr, &closedLen)
            }
        }
        let closedPort = Int(UInt16(bigEndian: closedBound.sin_port))
        Darwin.close(closedFD)

        // Simulate non-root lsof returning nil (exit 1) when sockets belong to root TUN helper.
        let checks = await NetworkPortProbe.check(
            targets: [
                NetworkPortTarget(label: "HTTP Proxy", port: listeningPort),
                NetworkPortTarget(label: "Controller", port: closedPort),
            ],
            lsofRunner: { _ in nil }
        )
        #expect(checks.count == 2)
        #expect(checks[0].isListening == true)
        #expect(checks[0].ownerPID == nil)
        #expect(checks[1].isListening == false)
    }
}
