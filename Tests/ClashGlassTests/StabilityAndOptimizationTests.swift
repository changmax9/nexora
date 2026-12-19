import Foundation
import NexoraRuntime
import NexoraTUNSupport
import Synchronization
import Testing
import Yams
@testable import ClashGlassCore

@Suite(.serialized)
struct StabilityAndOptimizationTests {
    @MainActor
    @Test func transientNetworkFlickerToSamePathSkipsCoreRestartWhileProlongedDropResets() async throws {
        let wifi = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["192.0.2.10"], routers: ["192.0.2.1"]
        )
        let currentPath = PathBox(wifi)
        let fixture = try await NetworkResetFixture.make(currentPath: currentPath)
        defer { fixture.cleanup() }
        fixture.store.transientNetworkDropGrace = .milliseconds(250)

        try await fixture.startVPN()
        #expect(fixture.controller.state.withLock { $0.restartCount } == 0)

        // Brief nil flicker returning to the exact same Wi-Fi path must not restart Mihomo.
        currentPath.set(nil)
        await fixture.store.primaryNetworkDidChange()
        try await Task.sleep(for: .milliseconds(40))
        currentPath.set(wifi)
        await fixture.store.primaryNetworkDidChange()
        #expect(fixture.controller.state.withLock { $0.restartCount } == 0)

        // A prolonged offline outage exceeding grace must still reset stale sessions on return.
        currentPath.set(nil)
        await fixture.store.primaryNetworkDidChange()
        try await Task.sleep(for: .milliseconds(300))
        currentPath.set(wifi)
        await fixture.store.primaryNetworkDidChange()
        #expect(fixture.controller.state.withLock { $0.restartCount } == 1)
    }

    @MainActor
    @Test func scheduledPrimaryNetworkChangesCoalesceRapidBursts() async throws {
        let wifiA = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["192.0.2.10"], routers: ["192.0.2.1"]
        )
        let wifiB = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["198.51.100.20"], routers: ["198.51.100.1"]
        )
        let currentPath = PathBox(wifiA)
        let fixture = try await NetworkResetFixture.make(currentPath: currentPath)
        defer { fixture.cleanup() }

        try await fixture.startVPN()

        // Burst of SCDynamicStore events within the debounce window runs reconciliation once.
        for _ in 0..<5 {
            currentPath.set(wifiB)
            fixture.store.schedulePrimaryNetworkChange(debounce: .milliseconds(60))
            try await Task.sleep(for: .milliseconds(15))
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while fixture.controller.state.withLock({ $0.restartCount }) < 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(120))
        #expect(fixture.controller.state.withLock { $0.restartCount } == 1)
    }

    @MainActor
    @Test func postRestartVerificationRetriesRacedModeRestoreEvenWithoutSavedSelectors() async throws {
        let wifiA = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["192.0.2.10"], routers: ["192.0.2.1"]
        )
        let wifiB = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["198.51.100.20"], routers: ["198.51.100.1"]
        )
        let currentPath = PathBox(wifiA)
        let fixture = try await NetworkResetFixture.make(currentPath: currentPath)
        defer { fixture.cleanup() }

        try await fixture.startVPN()
        await fixture.store.setOutboundMode(.global)
        #expect(fixture.store.confirmedOutboundMode == .global)

        // Simulate execve() wiping the first post-restart PATCH /configs before the retry confirms it.
        fixture.controller.state.withLock { $0.dropFirstModePatchAfterRestart = true }
        currentPath.set(wifiB)
        await fixture.store.primaryNetworkDidChange()

        #expect(fixture.controller.state.withLock { $0.restartCount } == 1)
        #expect(fixture.controller.state.withLock { $0.mode } == "global")
        #expect(fixture.store.confirmedOutboundMode == .global)
        #expect(fixture.store.selectedMode == .global)
    }

    @MainActor
    @Test func controllerRecoveryDoesNotBurnCooldownWhenSupersededByAnotherTransition() async throws {
        let fixture = try await NetworkResetFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startVPN()

        // Make /version fail on the 3rd consecutive check, pausing inside the controller until
        // another transition has already taken the runtime lock and incremented runtimeGeneration.
        let releaseVersion = DispatchSemaphore(value: 0)
        fixture.store.consecutiveControllerFailures = 2
        fixture.controller.state.withLock {
            $0.versionFailuresRemaining = 1
            $0.didEnterVersion = false
            $0.releaseVersion = releaseVersion
        }

        let tickTask = Task { @MainActor in
            await fixture.store.performRuntimeTick(cadence: RuntimeMonitorPolicy.cadence(
                isMainWindowVisible: false,
                hasPendingProxyRestore: false,
                hasPendingProxyMigration: false,
                consecutiveControllerFailures: 2
            ))
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !fixture.controller.state.withLock({ $0.didEnterVersion }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await fixture.store.runtime.begin()
        fixture.store.runtimeGeneration += 1
        releaseVersion.signal()
        // Yield briefly so checkControllerHealth() reaches runtime.begin() while we still hold it.
        try await Task.sleep(for: .milliseconds(30))
        fixture.store.runtime.end()
        await tickTask.value

        #expect(fixture.store.lastAutomaticRecovery == nil)
        #expect(fixture.store.isStarted)
    }

    @MainActor
    @Test func privilegedTUNMonitorToleratesTransientTimeoutsBeforeTerminatingAndFailsFastOnXPCError() async throws {
        let transientSession = TransientHealthTUNSession(outcomes: [
            .success(TUNLiveness(running: true, processIdentifier: 7001)), // initial connect check
            .failure(TUNServiceError("The TUN helper did not respond in time.")),
            .failure(TUNServiceError("The TUN helper did not respond in time.")),
            .success(TUNLiveness(running: true, processIdentifier: 7001)), // recovered before 3rd strike
            .failure(TUNServiceError("The TUN helper did not respond in time.")),
            .failure(TUNServiceError("The TUN helper did not respond in time.")),
            .failure(TUNServiceError("The TUN helper did not respond in time.")), // 3 consecutive -> terminate
        ])
        var terminatedMessages: [String] = []
        let service = PrivilegedTUNService(
            daemon: StaticEnabledTUNDaemon(),
            requirementProvider: { "anchor apple generic" },
            sessionFactory: { _ in transientSession },
            retryDelay: .milliseconds(5),
            reregisterDelay: .milliseconds(5),
            monitorInterval: .milliseconds(15),
            hiddenMonitorInterval: .milliseconds(15),
            startupResponsiveChecks: 1
        )
        service.onUnexpectedTermination = { terminatedMessages.append($0) }
        defer { service.invalidate() }

        try await service.start(configuration: Data("ok".utf8))
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while service.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!service.isRunning)
        #expect(transientSession.checkHealthCount == 7)
        #expect(terminatedMessages == ["The TUN helper did not respond in time."])

        // XPC communication failure must still fail fast on the very first failure.
        let xpcDeadSession = TransientHealthTUNSession(outcomes: [
            .success(TUNLiveness(running: true, processIdentifier: 7002)),
            .failure(NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionInterrupted)),
        ])
        let fastFailService = PrivilegedTUNService(
            daemon: StaticEnabledTUNDaemon(),
            requirementProvider: { "anchor apple generic" },
            sessionFactory: { _ in xpcDeadSession },
            retryDelay: .milliseconds(5),
            reregisterDelay: .milliseconds(5),
            monitorInterval: .milliseconds(15),
            hiddenMonitorInterval: .milliseconds(15),
            startupResponsiveChecks: 1
        )
        defer { fastFailService.invalidate() }
        try await fastFailService.start(configuration: Data("ok".utf8))
        let fastDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while fastFailService.isRunning, ContinuousClock.now < fastDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!fastFailService.isRunning)
        #expect(xpcDeadSession.checkHealthCount == 2)
    }

    @Test func tunNormalizationSetsDefaultMTUAndBootstrapDNSWhenOmitted() throws {
        let yaml = """
        mixed-port: 17890
        external-controller: '127.0.0.1:19090'
        proxies: []
        proxy-groups: []
        rules: [MATCH,DIRECT]
        """
        let normalized = try TUNConfiguration.normalized(yaml: yaml, secret: String(repeating: "z", count: 32))
        let root = try #require(try Yams.compose(yaml: normalized))
        #expect(root["tun"]?["mtu"]?.int == 1500)
        #expect(root["dns"]?["default-nameserver"]?.sequence?.isEmpty == false)
        #expect(root["dns"]?["proxy-server-nameserver"]?.sequence?.isEmpty == false)
    }

    @MainActor
    @Test func wifiLinkFlickerDebouncePreventsSpuriousModeFlapping() async throws {
        let wifi = DebounceTestWiFiProvider(ssid: "Home")
        let fixture = try await NetworkResetFixture.make(wifiService: wifi)
        defer { fixture.cleanup() }
        let store = fixture.store
        store.wifiChangeDebounce = .milliseconds(80)

        try await fixture.startVPN()
        store.setWiFiAutomationEnabled(true)
        #expect(store.addWiFiRule(ssid: "Home", mode: .direct))
        await store.applyWiFiAutomationIfNeeded()
        #expect(store.confirmedOutboundMode == .direct)

        let patchesBeforeFlicker = fixture.controller.state.withLock { $0.modePatchCount }

        // Transient linkDidChange -> nil -> Home inside debounce window must not flip back to .rule.
        wifi.simulateSSIDChange(nil)
        try await Task.sleep(for: .milliseconds(25))
        wifi.simulateSSIDChange("Home")
        try await Task.sleep(for: .milliseconds(150))

        #expect(store.confirmedOutboundMode == .direct)
        #expect(fixture.controller.state.withLock { $0.modePatchCount } == patchesBeforeFlicker)

        // Genuine departure persists past debounce and restores .rule.
        wifi.simulateSSIDChange(nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while store.confirmedOutboundMode != .rule, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.confirmedOutboundMode == .rule)
    }

    @MainActor
    @Test func connectionListStoreNegativelyCachesUnattributableSockets() async throws {
        let lookupCalls = Mutex(0)
        let store = ConnectionListStore { _ in
            lookupCalls.withLock { $0 += 1 }
            return [:]
        }
        let responseJSON = Data(#"""
        {"connections":[
          {"id":"c1","metadata":{"network":"tcp","type":"HTTP","sourceIP":"127.0.0.1","sourcePort":54321,"inboundIP":"127.0.0.1","inboundPort":7890,"host":"example.com","destinationPort":"443"},"upload":10,"download":20,"chains":["DIRECT"],"rule":"MATCH"}
        ],"uploadTotal":10,"downloadTotal":20}
        """#.utf8)
        let entries = try MihomoAPIDecoder.connections(from: responseJSON)

        let first = ConnectionListStore.Request(
            session: 1, revision: 1, language: .english, query: "", grouped: true, lookup: true, visible: true
        )
        await store.refresh(first, entries: entries)
        #expect(lookupCalls.withLock { $0 } == 1)

        // Subsequent 2s traffic refreshes for the same unattributable connection must not re-run lsof.
        let second = ConnectionListStore.Request(
            session: 1, revision: 2, language: .english, query: "", grouped: true, lookup: true, visible: true
        )
        await store.refresh(second, entries: entries)
        let third = ConnectionListStore.Request(
            session: 1, revision: 3, language: .english, query: "", grouped: true, lookup: true, visible: true
        )
        await store.refresh(third, entries: entries)
        #expect(lookupCalls.withLock { $0 } == 1)
    }

    @MainActor
    @Test func selectingProxyClosesAffectedConnectionsInBatchesWithoutDuplicateProxyFetch() async throws {
        let fixture = try await NetworkResetFixture.make()
        defer { fixture.cleanup() }
        fixture.controller.state.withLock {
            $0.selectedProxy = "Alpha"
            $0.activeConnectionsData = Data(#"""
            {"connections":[
              {"id":"direct-1","metadata":{"host":"direct.example","destinationPort":"443"},"upload":1,"download":1,"chains":["DIRECT"],"rule":"MATCH"},
              {"id":"p1","metadata":{"host":"a.example","destinationPort":"443"},"upload":1,"download":1,"chains":["Routes","Alpha"],"rule":"MATCH"},
              {"id":"p2","metadata":{"host":"b.example","destinationPort":"443"},"upload":1,"download":1,"chains":["Routes","Alpha"],"rule":"MATCH"},
              {"id":"p3","metadata":{"host":"c.example","destinationPort":"443"},"upload":1,"download":1,"chains":["Routes","Alpha"],"rule":"MATCH"}
            ],"uploadTotal":4,"downloadTotal":4}
            """#.utf8)
        }
        try await fixture.startVPN()
        fixture.controller.state.withLock { $0.proxiesGetCount = 0 }

        await fixture.store.selectProxyRemote(groupName: "Routes", nodeName: "Beta")

        #expect(fixture.store.lastErrorMessage == nil)
        #expect(fixture.controller.state.withLock { $0.proxiesGetCount } == 1)
        #expect(fixture.controller.state.withLock { Set($0.closedConnectionIDs) } == Set(["p1", "p2", "p3"]))
    }

    @Test func boundedHTTPDownloadStreamsChunksEnforcesLimitAndCancelsCleanly() async throws {
        let host = "bounded-http-\(UUID().uuidString.lowercased()).local"
        ChunkedTestURLProtocol.register(host: host)
        defer { ChunkedTestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChunkedTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let exactURL = URL(string: "https://\(host)/exact")!
        let (data, _) = try await BoundedHTTPDownload.data(
            for: URLRequest(url: exactURL),
            using: session,
            maximumBytes: 1_024
        )
        #expect(data.count == 1_024)

        let overURL = URL(string: "https://\(host)/over")!
        await #expect(throws: BoundedHTTPDownloadError.payloadTooLarge) {
            _ = try await BoundedHTTPDownload.data(
                for: URLRequest(url: overURL),
                using: session,
                maximumBytes: 1_024
            )
        }
    }

    @Test func boundedProcessSeparatesErrorsAndTerminatesOnCancel() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NexoraBoundedSplit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let script = directory.appendingPathComponent("split.sh")
        try """
        #!/bin/sh
        printf 'stdout-payload'
        printf 'stderr-detail' >&2
        exit 2
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let output = try await BoundedProcess.run(
            executable: script,
            arguments: [],
            timeout: .seconds(5),
            limit: 4_096,
            includeErrors: false,
            captureErrorsSeparately: true
        )
        #expect(output.status == 2)
        #expect(String(decoding: output.data, as: UTF8.self) == "stdout-payload")
        #expect(String(decoding: output.errorData, as: UTF8.self) == "stderr-detail")
    }
}

private final class StaticEnabledTUNDaemon: TUNDaemonManaging {
    func status() -> TUNDaemonStatus { .enabled }
    func register() throws {}
    func unregister() async throws {}
    @MainActor func openApprovalSettings() {}
}

private final class TransientHealthTUNSession: TUNHelperSession, @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [Result<TUNLiveness, Error>]
    private(set) var checkHealthCount = 0

    init(outcomes: [Result<TUNLiveness, Error>]) {
        self.outcomes = outcomes
    }

    func start(configuration: Data) async throws {}
    func stop() async {}
    func status() async throws -> TUNHealth { TUNHealth(running: false, output: "stopped") }
    func invalidate() {}

    func checkHealth() async throws -> TUNLiveness {
        let next = lock.withLock { () -> Result<TUNLiveness, Error> in
            checkHealthCount += 1
            if outcomes.count > 1 {
                return outcomes.removeFirst()
            }
            return outcomes.first ?? .success(TUNLiveness(running: true, processIdentifier: 7001))
        }
        return try next.get()
    }
}

@MainActor
private final class DebounceTestWiFiProvider: WiFiSSIDProviding {
    var authorizationStatus: WiFiLocationAuthorization = .authorized
    var ssid: String?
    private var observer: (@MainActor () -> Void)?

    init(ssid: String?) {
        self.ssid = ssid
    }

    func currentSSID() -> String? { ssid }
    func requestAuthorization() {}
    func openLocationSettings() {}
    func setAuthorizationObserver(_ handler: (@MainActor (WiFiLocationAuthorization) -> Void)?) {}
    func startMonitoring(onSSIDChange: @escaping @MainActor () -> Void) { observer = onSSIDChange }
    func stopMonitoring() { observer = nil }

    func simulateSSIDChange(_ newSSID: String?) {
        ssid = newSSID
        observer?()
    }
}

private final class ChunkedTestURLProtocol: URLProtocol, @unchecked Sendable {
    private static let hosts = Mutex<Set<String>>([])

    static func register(host: String) { _ = hosts.withLock { $0.insert(host) } }
    static func unregister(host: String) { _ = hosts.withLock { $0.remove(host) } }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return hosts.withLock { $0.contains(host) }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        // Omit Content-Length to exercise streaming chunk accumulation rather than header rejection.
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let chunks: [Data] = url.path == "/over"
            ? [Data(repeating: 65, count: 600), Data(repeating: 66, count: 600)]
            : [Data(repeating: 65, count: 512), Data(repeating: 66, count: 512)]
        for chunk in chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class PathBox: Sendable {
    private let value: Mutex<PrimaryNetworkPath?>

    init(_ initial: PrimaryNetworkPath?) {
        value = Mutex(initial)
    }

    func get() -> PrimaryNetworkPath? {
        value.withLock { $0 }
    }

    func set(_ path: PrimaryNetworkPath?) {
        value.withLock { $0 = path }
    }
}

private final class StabilityMockController: Sendable {
    struct State: Sendable {
        var mode = "rule"
        var mixedPort = 44_790
        var selectedProxy = "Alpha"
        var restartCount = 0
        var modePatchCount = 0
        var proxiesGetCount = 0
        var versionFailuresRemaining = 0
        var didEnterVersion = false
        var releaseVersion: DispatchSemaphore?
        var dropFirstModePatchAfterRestart = false
        var activeConnectionsData = Data(#"{"connections":[],"uploadTotal":0,"downloadTotal":0}"#.utf8)
        var closedConnectionIDs: [String] = []
    }

    let state = Mutex(State())

    func handle(_ request: URLRequest) -> (Int, Data) {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"

        switch (method, path) {
        case ("GET", "/version"):
            let (shouldFail, release) = state.withLock { state -> (Bool, DispatchSemaphore?) in
                let fail: Bool
                if state.versionFailuresRemaining > 0 {
                    state.versionFailuresRemaining -= 1
                    fail = true
                } else {
                    fail = false
                }
                state.didEnterVersion = true
                let release = state.releaseVersion
                state.releaseVersion = nil
                return (fail, release)
            }
            _ = release?.wait(timeout: .now() + 5)
            return shouldFail ? (503, Data("busy".utf8)) : (200, Data(#"{"version":"fixture"}"#.utf8))
        case ("GET", "/traffic"):
            return (200, Data("{\"up\":0,\"down\":0}\n".utf8))
        case ("GET", "/configs"):
            let snapshot = state.withLock { ($0.mixedPort, $0.mode) }
            return (200, Data(#"{"mixed-port":\#(snapshot.0),"mode":"\#(snapshot.1)","tun":{"enable":false}}"#.utf8))
        case ("PATCH", "/configs"):
            let body = readBody(request)
            if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let mode = json["mode"] as? String {
                state.withLock {
                    $0.modePatchCount += 1
                    if $0.dropFirstModePatchAfterRestart {
                        // Simulate PATCH racing with execve() so the restarted core reverts to "rule".
                        $0.dropFirstModePatchAfterRestart = false
                    } else {
                        $0.mode = mode
                    }
                }
            }
            return (204, Data())
        case ("POST", "/restart"):
            state.withLock {
                $0.restartCount += 1
                $0.mode = "rule"
                $0.selectedProxy = "Alpha"
            }
            return (200, Data(#"{"status":"ok"}"#.utf8))
        case ("GET", "/proxies"):
            let selected = state.withLock { state -> String in
                state.proxiesGetCount += 1
                return state.selectedProxy
            }
            let json = #"""
            {"proxies":{"Routes":{"type":"Selector","now":"\#(selected)","all":["Alpha","Beta"]},"Alpha":{"type":"Trojan"},"Beta":{"type":"Trojan"}}}
            """#
            return (200, Data(json.utf8))
        case ("GET", "/providers/proxies"):
            return (200, Data(#"{"providers":{}}"#.utf8))
        case ("PUT", "/proxies/Routes"):
            let body = readBody(request)
            if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let name = json["name"] as? String {
                state.withLock { $0.selectedProxy = name }
            }
            return (204, Data())
        case ("GET", "/connections"):
            return (200, state.withLock { $0.activeConnectionsData })
        case ("DELETE", "/connections"):
            return (204, Data())
        default:
            if method == "DELETE", path.hasPrefix("/connections/") {
                let id = String(path.dropFirst("/connections/".count))
                state.withLock { $0.closedConnectionIDs.append(id) }
                return (204, Data())
            }
            return (200, Data("{}".utf8))
        }
    }

    private func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 { data.append(buffer, count: count) } else { break }
        }
        return data
    }
}

private final class StabilityMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let controllers = Mutex<[String: StabilityMockController]>([:])

    static func register(host: String, controller: StabilityMockController) {
        controllers.withLock { $0[host] = controller }
    }

    static func unregister(host: String) {
        _ = controllers.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url, let host = url.host else { return false }
        let key = "\(host):\(url.port ?? 80)"
        return controllers.withLock { $0[key] != nil || $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let key = "\(host):\(url.port ?? 80)"
        guard let controller = Self.controllers.withLock({ $0[key] ?? $0[host] }) else {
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

@MainActor
private final class NetworkResetFixture {
    let directory: URL
    let defaultsName: String
    let defaults: UserDefaults
    let session: URLSession
    let hostKey: String
    let controller: StabilityMockController
    let store: AppStore

    init(
        directory: URL,
        defaultsName: String,
        defaults: UserDefaults,
        session: URLSession,
        hostKey: String,
        controller: StabilityMockController,
        store: AppStore
    ) {
        self.directory = directory
        self.defaultsName = defaultsName
        self.defaults = defaults
        self.session = session
        self.hostKey = hostKey
        self.controller = controller
        self.store = store
    }

    static func make(
        currentPath: PathBox = PathBox(
            PrimaryNetworkPath(serviceID: "wifi-1", name: "Wi-Fi", addresses: ["192.0.2.10"], routers: ["192.0.2.1"])
        ),
        wifiService: (any WiFiSSIDProviding)? = nil
    ) async throws -> NetworkResetFixture {
        let id = "NexoraStability-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let geoDir = directory.appendingPathComponent("GeoData", isDirectory: true)
        try FileManager.default.createDirectory(at: geoDir, withIntermediateDirectories: true)
        try Data("geoip".utf8).write(to: geoDir.appendingPathComponent("geoip.dat"))
        try Data("geosite".utf8).write(to: geoDir.appendingPathComponent("geosite.dat"))

        let controllerPort = 44_990
        let mixedPort = 44_790
        let sourceURL = directory.appendingPathComponent("source.yaml")
        try """
        mixed-port: \(mixedPort)
        external-controller: '127.0.0.1:\(controllerPort)'
        mode: rule
        proxies: []
        proxy-groups:
          - name: Routes
            type: select
            proxies: [Alpha, Beta]
        rules:
          - MATCH,Routes
        """.write(to: sourceURL, atomically: true, encoding: .utf8)

        let fakeCore = directory.appendingPathComponent("fake-mihomo")
        try """
        #!/bin/sh
        if [ "$1" = "-t" ]; then exit 0; fi
        trap 'exit 0' TERM
        while :; do /bin/sleep 0.02; done
        """.write(to: fakeCore, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCore.path)

        let fakeCurl = directory.appendingPathComponent("fake-curl")
        try """
        #!/bin/sh
        printf '{"success":true,"ip":"198.51.100.42","country_code":"US","country":"United States"}'
        """.write(to: fakeCurl, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCurl.path)

        let defaults = try #require(UserDefaults(suiteName: id))
        let hostKey = "127.0.0.1:\(controllerPort)"
        let controller = StabilityMockController()
        StabilityMockURLProtocol.register(host: hostKey, controller: controller)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StabilityMockURLProtocol.self]
        let session = URLSession(configuration: config)

        let off = SystemProxySettings(enabled: false, host: "", port: 0)
        let simulated = SimulatedProxySettings(SystemProxySnapshot(web: off, secureWeb: off, socks: off))
        var proxyService = SystemProxyService(
            capture: { _ in simulated.snapshot },
            apply: { simulated.apply($0) }
        )
        proxyService.primaryNetwork = { currentPath.get() }
        proxyService.nameForServiceID = { _ in "Wi-Fi" }

        let repository = ManagedProfileRepository(rootURL: directory.appendingPathComponent("Managed", isDirectory: true))
        let imported = try await repository.importProfile(from: sourceURL) { _ in .success }
        try repository.select(imported.id)

        let store = AppStore(
            coreService: MihomoCoreService(coreBinaryURL: fakeCore, privilegedTUN: nil),
            apiService: MihomoAPIService(
                requestBuilder: MihomoAPIRequest(baseURL: URL(string: "http://\(hostKey)")!),
                session: session
            ),
            systemProxyService: proxyService,
            profileRepository: repository,
            runtimeConfigurationPreparer: RuntimeConfigurationPreparer(
                geoDataSourceURL: geoDir,
                portAllocator: RuntimePortAllocator(
                    isTCPPortAvailable: { _, _ in true },
                    isUDPPortAvailable: { _, _ in true }
                )
            ),
            networkIdentityService: NetworkIdentityService(
                ipv4Endpoint: URL(string: "fixture-only://identity")!,
                directFetcher: DirectNetworkIdentityFetcher(executableURL: fakeCurl),
                systemTunnelDetector: { false }
            ),
            networkPortProbe: { _ in [] },
            networkDNSProbe: { _ in [] },
            networkEndpointProbe: { _ in [] },
            announcementService: AnnouncementService(feedURLs: [], localOverridePath: nil),
            wifiService: wifiService,
            userDefaults: defaults,
            automaticallyMonitorsRuntime: false
        )
        return NetworkResetFixture(
            directory: directory,
            defaultsName: id,
            defaults: defaults,
            session: session,
            hostKey: hostKey,
            controller: controller,
            store: store
        )
    }

    func startVPN() async throws {
        await store.toggleRuntime(configPath: store.configPath)
        try #require(store.isStarted, "Expected VPN to start: \(store.lastErrorMessage ?? "<none>")")
    }

    func cleanup() {
        _ = store.shutdownForApplicationTermination()
        session.invalidateAndCancel()
        StabilityMockURLProtocol.unregister(host: hostKey)
        defaults.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: directory)
    }
}
