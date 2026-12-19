import Foundation
import NexoraRuntime
import Synchronization
import Testing
@testable import ClashGlassCore

@MainActor
private final class FakeWiFiSSIDProvider: WiFiSSIDProviding {
    var authorizationStatus: WiFiLocationAuthorization
    var ssid: String?
    private(set) var requestAuthorizationCount = 0
    private(set) var openLocationSettingsCount = 0
    private(set) var startMonitoringCount = 0
    private(set) var stopMonitoringCount = 0
    private(set) var isMonitoring = false
    private var ssidObserver: (@MainActor () -> Void)?
    private var authorizationObserver: (@MainActor (WiFiLocationAuthorization) -> Void)?

    init(
        authorizationStatus: WiFiLocationAuthorization = .authorized,
        ssid: String? = nil
    ) {
        self.authorizationStatus = authorizationStatus
        self.ssid = ssid
    }

    func currentSSID() -> String? {
        authorizationStatus.canReadSSID ? ssid : nil
    }

    func requestAuthorization() {
        requestAuthorizationCount += 1
    }

    func openLocationSettings() {
        openLocationSettingsCount += 1
    }

    func setAuthorizationObserver(_ handler: (@MainActor (WiFiLocationAuthorization) -> Void)?) {
        authorizationObserver = handler
    }

    func startMonitoring(onSSIDChange: @escaping @MainActor () -> Void) {
        ssidObserver = onSSIDChange
        isMonitoring = true
        startMonitoringCount += 1
    }

    func stopMonitoring() {
        ssidObserver = nil
        isMonitoring = false
        stopMonitoringCount += 1
    }

    func simulateSSIDChange(_ newSSID: String?) {
        ssid = newSSID
        ssidObserver?()
    }

    func simulateAuthorizationChange(_ newStatus: WiFiLocationAuthorization) {
        authorizationStatus = newStatus
        authorizationObserver?(newStatus)
    }
}

private final class StubControllerBox: Sendable {
    private let state: Mutex<State>

    struct State: Sendable {
        var mode: OutboundMode
        var mixedPort: Int
        var patchModes: [OutboundMode] = []
    }

    init(initialMode: OutboundMode = .rule, mixedPort: Int = 7890) {
        state = Mutex(State(mode: initialMode, mixedPort: mixedPort))
    }

    var currentMode: OutboundMode {
        state.withLock { $0.mode }
    }

    var mixedPort: Int {
        state.withLock { $0.mixedPort }
    }

    var patchedModes: [OutboundMode] {
        state.withLock { $0.patchModes }
    }

    func applyPatch(mode: OutboundMode) {
        state.withLock {
            $0.mode = mode
            $0.patchModes.append(mode)
        }
    }
}

private final class WiFiTestURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlers = Mutex<[String: StubControllerBox]>([:])

    static func register(host: String, box: StubControllerBox) {
        handlers.withLock { $0[host] = box }
    }

    static func unregister(host: String) {
        _ = handlers.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let hostPortKey = "\(host):\(url.port ?? 80)"
        guard let box = Self.handlers.withLock({ $0[hostPortKey] ?? $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        if request.httpMethod == "PATCH", url.path == "/configs" {
            let bodyData = request.httpBody ?? request.httpBodyStream.map { stream in
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read > 0 { data.append(buffer, count: read) } else { break }
                }
                return data
            }
            if let bodyData,
               let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
               let rawMode = json["mode"] as? String,
               let mode = OutboundMode(rawValue: rawMode) {
                box.applyPatch(mode: mode)
            }
            let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        if request.httpMethod == "GET", url.path == "/configs" {
            let payload = Data(#"{"mode":"\#(box.currentMode.rawValue)","mixed-port":\#(box.mixedPort),"tun":{"enable":false}}"#.utf8)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        if request.httpMethod == "GET", url.path == "/proxies" {
            let payload = Data(#"{"proxies":{}}"#.utf8)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        if request.httpMethod == "GET", url.path == "/connections" {
            let payload = Data(#"{"connections":[]}"#.utf8)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
private func makeTestFixture(
    initialMode: OutboundMode = .rule,
    authorization: WiFiLocationAuthorization = .authorized,
    ssid: String? = nil,
    prepopulateDefaults: ((UserDefaults) -> Void)? = nil
) throws -> (store: AppStore, wifi: FakeWiFiSSIDProvider, controller: StubControllerBox, cleanup: () -> Void) {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

    let suiteName = "nexora.tests.wifi.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    prepopulateDefaults?(defaults)

    let host = "wifi-\(UUID().uuidString.lowercased()).local"
    let controller = StubControllerBox(initialMode: initialMode)
    WiFiTestURLProtocol.register(host: host, box: controller)

    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [WiFiTestURLProtocol.self]
    let session = URLSession(configuration: config)
    let apiService = MihomoAPIService(
        requestBuilder: MihomoAPIRequest(baseURL: URL(string: "http://\(host):9090")!),
        session: session
    )
    let wifi = FakeWiFiSSIDProvider(authorizationStatus: authorization, ssid: ssid)
    let store = AppStore(
        apiService: apiService,
        profileRepository: ManagedProfileRepository(rootURL: tempDir),
        wifiService: wifi,
        userDefaults: defaults,
        automaticallyMonitorsRuntime: false
    )

    let cleanup = {
        session.invalidateAndCancel()
        WiFiTestURLProtocol.unregister(host: host)
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }
    return (store, wifi, controller, cleanup)
}

@Test func wifiRuleEvaluatorMatchesTrimmedCaseInsensitiveAndSkipsDisabled() {
    let disabledHome = WiFiNetworkRule(ssid: "Home-5G", mode: .global, isEnabled: false)
    let enabledHome = WiFiNetworkRule(ssid: "  home-5g \n", mode: .direct, isEnabled: true)
    let emptyRule = WiFiNetworkRule(ssid: "   ", mode: .global, isEnabled: true)
    let rules = [emptyRule, disabledHome, enabledHome]

    #expect(WiFiRuleEvaluator.targetMode(for: "HOME-5G", in: rules) == .direct)
    #expect(WiFiRuleEvaluator.targetMode(for: "  Home-5G  ", in: rules) == .direct)
    #expect(WiFiRuleEvaluator.matchingRule(for: "Home-5G", in: rules)?.id == enabledHome.id)
    #expect(WiFiRuleEvaluator.targetMode(for: "UnknownWiFi", in: rules) == nil)
    #expect(WiFiRuleEvaluator.targetMode(for: "   ", in: rules) == nil)
    #expect(WiFiRuleEvaluator.targetMode(for: nil, in: rules) == nil)
}

@MainActor
@Test func wifiAutomationNeverPromptsOrMonitorsAtLaunchByDefault() throws {
    let fixture = try makeTestFixture(authorization: .notDetermined)
    defer { fixture.cleanup() }

    #expect(!fixture.store.wifiAutomationEnabled)
    #expect(fixture.store.wifiAutomationRestorePreviousMode)
    #expect(fixture.wifi.requestAuthorizationCount == 0)
    #expect(fixture.wifi.startMonitoringCount == 0)
    #expect(!fixture.wifi.isMonitoring)

    // Explicit user toggle starts monitoring and requests authorization when undetermined.
    fixture.store.setWiFiAutomationEnabled(true)
    #expect(fixture.wifi.startMonitoringCount == 1)
    #expect(fixture.wifi.isMonitoring)
    #expect(fixture.wifi.requestAuthorizationCount == 1)

    // Disabling detaches monitoring cleanly.
    fixture.store.setWiFiAutomationEnabled(false)
    #expect(fixture.wifi.stopMonitoringCount == 1)
    #expect(!fixture.wifi.isMonitoring)

    // Persisted enabled state at launch monitors passively without prompting for Location access.
    let persisted = try makeTestFixture(authorization: .notDetermined) { defaults in
        defaults.set(true, forKey: "wifiAutomationEnabled")
    }
    defer { persisted.cleanup() }
    #expect(persisted.store.wifiAutomationEnabled)
    #expect(persisted.wifi.startMonitoringCount == 1)
    #expect(persisted.wifi.requestAuthorizationCount == 0)
}

@MainActor
@Test func enteringMatchedSSIDSavesPreRuleModeAndLeavingRestoresIt() async throws {
    let fixture = try makeTestFixture(initialMode: .rule, authorization: .authorized, ssid: "CoffeeShop")
    defer { fixture.cleanup() }
    let store = fixture.store
    let wifi = fixture.wifi

    store.isCoreRunning = true
    store.isStarted = true
    store.confirmedOutboundMode = .rule
    store.selectedMode = .rule
    store.setWiFiAutomationEnabled(true)
    #expect(store.addWiFiRule(ssid: "Office-WiFi", mode: .direct))
    let ruleID = try #require(store.wifiNetworkRules.first?.id)

    // Unmatched Wi-Fi leaves mode untouched.
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .rule)
    #expect(store.activeWiFiRuleID == nil)

    // Joining matched SSID (case/whitespace variant) switches to Direct and remembers Rule.
    wifi.ssid = "  office-wifi "
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .direct)
    #expect(store.selectedMode == .direct)
    #expect(store.activeWiFiRuleID == ruleID)

    // Leaving to an unmatched Wi-Fi restores Rule.
    wifi.ssid = "CoffeeShop"
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .rule)
    #expect(store.selectedMode == .rule)
    #expect(store.activeWiFiRuleID == nil)

    // Re-entering switches to Direct, and moving to wired Ethernet (nil SSID) restores Rule.
    wifi.ssid = "Office-WiFi"
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .direct)

    wifi.ssid = nil
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .rule)
    #expect(store.activeWiFiRuleID == nil)
}

@MainActor
@Test func switchingBetweenTwoMatchedSSIDsPreservesOriginalPreRuleMode() async throws {
    let fixture = try makeTestFixture(initialMode: .rule, authorization: .authorized, ssid: nil)
    defer { fixture.cleanup() }
    let store = fixture.store
    let wifi = fixture.wifi

    store.isCoreRunning = true
    store.isStarted = true
    store.confirmedOutboundMode = .rule
    store.selectedMode = .rule
    store.setWiFiAutomationEnabled(true)
    #expect(store.addWiFiRule(ssid: "Home", mode: .direct))
    #expect(store.addWiFiRule(ssid: "Office", mode: .global))

    wifi.ssid = "Home"
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .direct)

    // Moving straight to a second matched SSID keeps original pre-rule mode (.rule).
    wifi.ssid = "Office"
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .global)

    // Leaving to Ethernet restores original .rule, not .direct.
    wifi.ssid = nil
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .rule)
}

@MainActor
@Test func manualModeOverrideSuppressesAutoRestoreForCurrentSSIDSession() async throws {
    let fixture = try makeTestFixture(initialMode: .rule, authorization: .authorized, ssid: "Home")
    defer { fixture.cleanup() }
    let store = fixture.store
    let wifi = fixture.wifi

    store.isCoreRunning = true
    store.isStarted = true
    store.confirmedOutboundMode = .rule
    store.selectedMode = .rule
    store.setWiFiAutomationEnabled(true)
    #expect(store.addWiFiRule(ssid: "Home", mode: .direct))

    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .direct)

    // User manually switches to Global while on Home.
    await store.setOutboundMode(.global)
    #expect(store.confirmedOutboundMode == .global)

    // Subsequent reconcile on the same SSID must not fight the user.
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .global)

    // Leaving Home must not auto-restore .rule because user overrode manually.
    wifi.ssid = "Cafe"
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .global)
    #expect(store.activeWiFiRuleID == nil)

    // Re-entering Home later begins a new session, saves .global, and applies .direct.
    wifi.ssid = "Home"
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .direct)

    // Leaving without manual override restores .global.
    wifi.ssid = nil
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .global)
}

@MainActor
@Test func restorePreviousModeOffKeepsRuleModeWhenLeaving() async throws {
    let fixture = try makeTestFixture(initialMode: .rule, authorization: .authorized, ssid: "Home")
    defer { fixture.cleanup() }
    let store = fixture.store
    let wifi = fixture.wifi

    store.isCoreRunning = true
    store.isStarted = true
    store.confirmedOutboundMode = .rule
    store.selectedMode = .rule
    store.wifiAutomationRestorePreviousMode = false
    store.setWiFiAutomationEnabled(true)
    #expect(store.addWiFiRule(ssid: "Home", mode: .direct))

    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .direct)

    wifi.ssid = nil
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .direct)
    #expect(store.activeWiFiRuleID == nil)
}

@MainActor
@Test func disabledFeatureDisabledRulesDisconnectedAndUnauthorizedDoNothing() async throws {
    let fixture = try makeTestFixture(initialMode: .rule, authorization: .authorized, ssid: "Home")
    defer { fixture.cleanup() }
    let store = fixture.store
    let wifi = fixture.wifi
    let controller = fixture.controller

    store.isCoreRunning = true
    store.isStarted = true
    store.confirmedOutboundMode = .rule
    store.selectedMode = .rule
    #expect(store.addWiFiRule(ssid: "Home", mode: .direct))

    // Feature disabled -> no mode change.
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .rule)
    #expect(controller.patchedModes.isEmpty)

    // Enable feature, disable rule -> no mode change.
    let ruleID = try #require(store.wifiNetworkRules.first?.id)
    store.setWiFiRuleEnabled(id: ruleID, isEnabled: false)
    store.wifiAutomationEnabled = true
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .rule)
    #expect(controller.patchedModes.isEmpty)

    // Enable rule while disconnected -> updates current SSID, no mode change.
    store.setWiFiRuleEnabled(id: ruleID, isEnabled: true)
    store.isStarted = false
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.currentWiFiSSID == "Home")
    #expect(store.confirmedOutboundMode == .rule)
    #expect(controller.patchedModes.isEmpty)

    // Connected but Location Services denied -> no SSID read, no mode change.
    store.isStarted = true
    wifi.authorizationStatus = .denied
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.currentWiFiSSID == nil)
    #expect(store.confirmedOutboundMode == .rule)
    #expect(controller.patchedModes.isEmpty)
}

@MainActor
@Test func wifiAutomationPreferencesAndRulesPersistAcrossReloads() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let suiteName = "nexora.tests.wifi.persist.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let wifi = FakeWiFiSSIDProvider(authorizationStatus: .authorized, ssid: "Home")
    let store = AppStore(
        profileRepository: ManagedProfileRepository(rootURL: tempDir),
        wifiService: wifi,
        userDefaults: defaults,
        automaticallyMonitorsRuntime: false
    )

    store.wifiAutomationEnabled = true
    store.wifiAutomationRestorePreviousMode = false
    #expect(!store.addWiFiRule(ssid: "   ", mode: .direct))
    #expect(store.addWiFiRule(ssid: " Home ", mode: .direct))
    // Updating duplicate case-insensitive SSID deduplicates rather than appending a second rule.
    #expect(store.addWiFiRule(ssid: "home", mode: .global))
    #expect(store.wifiNetworkRules.count == 1)
    #expect(store.wifiNetworkRules[0].mode == .global)

    #expect(store.addWiFiRule(ssid: "Office", mode: .rule))
    let officeID = try #require(store.wifiNetworkRules.first(where: { $0.ssid == "Office" })?.id)
    store.setWiFiRuleEnabled(id: officeID, isEnabled: false)

    let reloaded = AppStore(
        profileRepository: ManagedProfileRepository(rootURL: tempDir),
        wifiService: FakeWiFiSSIDProvider(authorizationStatus: .authorized),
        userDefaults: defaults,
        automaticallyMonitorsRuntime: false
    )
    #expect(reloaded.wifiAutomationEnabled)
    #expect(!reloaded.wifiAutomationRestorePreviousMode)
    #expect(reloaded.wifiNetworkRules.count == 2)
    #expect(reloaded.wifiNetworkRules[0].ssid == "home")
    #expect(reloaded.wifiNetworkRules[0].mode == .global)
    #expect(reloaded.wifiNetworkRules[0].isEnabled)
    #expect(reloaded.wifiNetworkRules[1].ssid == "Office")
    #expect(reloaded.wifiNetworkRules[1].mode == .rule)
    #expect(!reloaded.wifiNetworkRules[1].isEnabled)
}

@MainActor
@Test func ssidAndAuthorizationCallbacksAndRuleDeletionDriveAutomation() async throws {
    let fixture = try makeTestFixture(initialMode: .rule, authorization: .notDetermined, ssid: "Home")
    defer { fixture.cleanup() }
    let store = fixture.store
    let wifi = fixture.wifi

    store.isCoreRunning = true
    store.isStarted = true
    store.confirmedOutboundMode = .rule
    store.selectedMode = .rule
    #expect(store.addWiFiRule(ssid: "Home", mode: .direct))
    let ruleID = try #require(store.wifiNetworkRules.first?.id)

    store.setWiFiAutomationEnabled(true)
    #expect(store.confirmedOutboundMode == .rule)

    // Authorization granted later asynchronously triggers rule application on the current SSID.
    wifi.simulateAuthorizationChange(.authorized)
    let authDeadline = ContinuousClock.now.advanced(by: .seconds(2))
    while store.confirmedOutboundMode != .direct, ContinuousClock.now < authDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(store.confirmedOutboundMode == .direct)
    #expect(store.activeWiFiRuleID == ruleID)

    // Live SSID change event to unmatched Wi-Fi restores previous mode.
    wifi.simulateSSIDChange("HotelWiFi")
    let leaveDeadline = ContinuousClock.now.advanced(by: .seconds(2))
    while store.confirmedOutboundMode != .rule, ContinuousClock.now < leaveDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(store.confirmedOutboundMode == .rule)
    #expect(store.activeWiFiRuleID == nil)

    // Rejoin via live SSID callback, then delete active rule -> restores previous mode.
    wifi.simulateSSIDChange("Home")
    let rejoinDeadline = ContinuousClock.now.advanced(by: .seconds(2))
    while store.confirmedOutboundMode != .direct, ContinuousClock.now < rejoinDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(store.confirmedOutboundMode == .direct)

    store.removeWiFiRule(id: ruleID)
    let deleteDeadline = ContinuousClock.now.advanced(by: .seconds(2))
    while store.confirmedOutboundMode != .rule, ContinuousClock.now < deleteDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(store.confirmedOutboundMode == .rule)
    #expect(store.activeWiFiRuleID == nil)
}

@MainActor
@Test func authorizationGrantAfterOpenLocationSettingsOrRefreshUpdatesUIEvenWhenDisabled() throws {
    let fixture = try makeTestFixture(authorization: .denied, ssid: "Home-5G")
    defer { fixture.cleanup() }
    let store = fixture.store
    let wifi = fixture.wifi

    #expect(!store.wifiAutomationEnabled)
    store.refreshWiFiStatus()
    #expect(store.wifiLocationAuthorization == .denied)
    #expect(store.currentWiFiSSID == nil)
    #expect(wifi.requestAuthorizationCount == 0)
    #expect(wifi.startMonitoringCount == 0)

    store.openWiFiLocationSettings()
    #expect(wifi.openLocationSettingsCount == 1)
    #expect(wifi.requestAuthorizationCount == 0)
    #expect(wifi.startMonitoringCount == 0)

    // User grants Location Services in macOS System Settings and returns to Settings view.
    wifi.simulateAuthorizationChange(.authorized)
    #expect(store.wifiLocationAuthorization == .authorized)
    #expect(store.currentWiFiSSID == "Home-5G")
    #expect(!wifi.isMonitoring)

    // Also verify refreshWiFiStatus alone (without openWiFiLocationSettings) wires the observer.
    let second = try makeTestFixture(authorization: .restricted, ssid: "Office-WiFi")
    defer { second.cleanup() }
    second.store.refreshWiFiStatus()
    #expect(second.store.wifiLocationAuthorization == .restricted)
    #expect(second.store.currentWiFiSSID == nil)
    second.wifi.simulateAuthorizationChange(.authorized)
    #expect(second.store.wifiLocationAuthorization == .authorized)
    #expect(second.store.currentWiFiSSID == "Office-WiFi")
    #expect(second.wifi.startMonitoringCount == 0)
}

@MainActor
@Test func automationConnectAppliesMatchingWiFiRuleImmediately() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let geoDir = tempDir.appendingPathComponent("GeoData", isDirectory: true)
    try FileManager.default.createDirectory(at: geoDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    try Data("geoip".utf8).write(to: geoDir.appendingPathComponent("geoip.dat"))
    try Data("geosite".utf8).write(to: geoDir.appendingPathComponent("geosite.dat"))

    let fakeCoreURL = tempDir.appendingPathComponent("fake-mihomo")
    try """
    #!/bin/sh
    if [ "$1" = "-t" ]; then exit 0; fi
    exec /bin/sleep 30
    """.write(to: fakeCoreURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCoreURL.path)

    let mixedPort = 48_980
    let controllerPort = 48_990
    let sourceYAML = tempDir.appendingPathComponent("source.yaml")
    try """
    mixed-port: \(mixedPort)
    mode: rule
    external-controller: '127.0.0.1:\(controllerPort)'
    rules:
      - MATCH,DIRECT
    """.write(to: sourceYAML, atomically: true, encoding: .utf8)

    let suiteName = "nexora.tests.wifi.autoconnect.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let key = "127.0.0.1:\(controllerPort)"
    let controller = StubControllerBox(initialMode: .rule, mixedPort: mixedPort)
    WiFiTestURLProtocol.register(host: key, box: controller)
    defer { WiFiTestURLProtocol.unregister(host: key) }

    let sessionConfig = URLSessionConfiguration.ephemeral
    sessionConfig.protocolClasses = [WiFiTestURLProtocol.self]
    let session = URLSession(configuration: sessionConfig)
    defer { session.invalidateAndCancel() }

    let off = SystemProxySettings(enabled: false, host: "", port: 0)
    let proxyState = SimulatedProxySettings(SystemProxySnapshot(web: off, secureWeb: off, socks: off))
    let primary = PrimaryNetworkPath(
        serviceID: "wifi-service",
        name: "Wi-Fi",
        addresses: ["192.0.2.2"],
        routers: ["192.0.2.1"]
    )
    var proxyService = SystemProxyService(
        capture: { _ in proxyState.snapshot },
        apply: { command in proxyState.apply(command) }
    )
    proxyService.primaryNetwork = { primary }
    proxyService.nameForServiceID = { $0 == primary.serviceID ? primary.name : nil }
    let fakeCurl = tempDir.appendingPathComponent("fake-curl")
    try """
    #!/bin/sh
    echo '{"success":true,"ip":"192.0.2.10","country_code":"US","country":"Fixture"}'
    """.write(to: fakeCurl, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCurl.path)
    let repository = ManagedProfileRepository(rootURL: tempDir.appendingPathComponent("Managed", isDirectory: true))
    let imported = try await repository.importProfile(from: sourceYAML) { _ in .success }
    try repository.select(imported.id)
    let preparer = RuntimeConfigurationPreparer(
        geoDataSourceURL: geoDir,
        portAllocator: RuntimePortAllocator(
            isTCPPortAvailable: { _, _ in true },
            isUDPPortAvailable: { _, _ in true }
        )
    )
    let wifi = FakeWiFiSSIDProvider(authorizationStatus: .authorized, ssid: "Office-WiFi")
    let store = AppStore(
        coreService: MihomoCoreService(coreBinaryURL: fakeCoreURL),
        apiService: MihomoAPIService(
            requestBuilder: MihomoAPIRequest(baseURL: URL(string: "http://127.0.0.1:\(controllerPort)")!),
            session: session
        ),
        systemProxyService: proxyService,
        profileRepository: repository,
        runtimeConfigurationPreparer: preparer,
        networkIdentityService: NetworkIdentityService(
            ipv4Endpoint: URL(string: "fixture-only://identity")!,
            directFetcher: DirectNetworkIdentityFetcher(executableURL: fakeCurl),
            systemTunnelDetector: { false }
        ),
        wifiService: wifi,
        userDefaults: defaults,
        automaticallyMonitorsRuntime: false
    )
    #expect(store.selectedManagedProfileID == imported.id)
    store.setWiFiAutomationEnabled(true)
    #expect(store.addWiFiRule(ssid: "Office-WiFi", mode: .direct))
    let ruleID = try #require(store.wifiNetworkRules.first?.id)

    try await store.setConnectionEnabledForAutomation(true)
    #expect(store.isStarted)
    #expect(store.confirmedOutboundMode == .direct)
    #expect(store.selectedMode == .direct)
    #expect(store.activeWiFiRuleID == ruleID)

    // Leaving the Wi-Fi restores the pre-rule Rule mode saved when automation connected.
    wifi.ssid = nil
    await store.applyWiFiAutomationIfNeeded()
    #expect(store.confirmedOutboundMode == .rule)
    #expect(store.activeWiFiRuleID == nil)

    try await store.setConnectionEnabledForAutomation(false)
    #expect(!store.isStarted)
}

@Test func wifiAutomationStringsAreLocalizedInAllEightLanguages() {
    let keys: [AppString] = [
        .wifiAutomation,
        .wifiAutomationEnable,
        .wifiAutomationHint,
        .wifiAutomationRestoreMode,
        .wifiAutomationRestoreModeHint,
        .wifiCurrentNetwork,
        .wifiNotConnected,
        .wifiUseCurrent,
        .wifiLocationPermissionTitle,
        .wifiLocationPermissionHint,
        .wifiGrantAccess,
        .wifiOpenLocationSettings,
        .wifiSSIDPlaceholder,
        .wifiNoRulesHint,
    ]
    let concreteLanguages = AppLanguage.allCases.filter { $0 != .system }
    #expect(concreteLanguages.count == 8)

    for language in concreteLanguages {
        for key in keys {
            #expect(
                AppLocalization.hasTranslation(key, language: language),
                "Missing translation for \(key.rawValue) in \(language.rawValue)"
            )
            #expect(!language.text(key).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
