import Foundation
import NexoraRuntime
import Synchronization
import Testing
@testable import ClashGlassCore

@Test func activationPolicyTransitionsRespectHideDockSettingAndWindowState() {
    #expect(MenuBarActivationPolicy.desiredMode(hideDockIconWhenClosed: false, hasOpenMainWindow: true) == .regular)
    #expect(MenuBarActivationPolicy.desiredMode(hideDockIconWhenClosed: false, hasOpenMainWindow: false) == .regular)
    #expect(MenuBarActivationPolicy.desiredMode(hideDockIconWhenClosed: true, hasOpenMainWindow: true) == .regular)
    #expect(MenuBarActivationPolicy.desiredMode(hideDockIconWhenClosed: true, hasOpenMainWindow: false) == .accessory)
}

@Test func statusIconStateMapsAllRuntimePhasesAndErrors() {
    var snapshot = RuntimeSnapshot()
    #expect(MenuBarStatusIconState.resolve(snapshot: snapshot, hasSystemProxyError: false) == .stopped)

    // Offline controller (previewing nodes) is not connected yet.
    snapshot.controller = .ordinary
    #expect(snapshot.phase == .controllerOnly)
    #expect(MenuBarStatusIconState.resolve(snapshot: snapshot, hasSystemProxyError: false) == .stopped)

    // Offline TUN pre-selection should not display TUN active while disconnected.
    snapshot.desiredTUN = true
    #expect(MenuBarStatusIconState.resolve(snapshot: snapshot, hasSystemProxyError: false) == .stopped)

    // Connecting transition stays stopped until connected.
    snapshot.status = .starting
    #expect(snapshot.phase == .connecting)
    #expect(MenuBarStatusIconState.resolve(snapshot: snapshot, hasSystemProxyError: false) == .stopped)

    // Connected without active TUN.
    snapshot.status = .running
    snapshot.connected = true
    snapshot.tun = false
    #expect(snapshot.phase == .connected)
    #expect(MenuBarStatusIconState.resolve(snapshot: snapshot, hasSystemProxyError: false) == .connected)

    // Connected with active TUN.
    snapshot.tun = true
    #expect(MenuBarStatusIconState.resolve(snapshot: snapshot, hasSystemProxyError: false) == .tunActive)

    // System proxy error overrides connected / TUN state to attention.
    #expect(MenuBarStatusIconState.resolve(snapshot: snapshot, hasSystemProxyError: true) == .attention)

    // Recovering overrides connected / TUN state to attention.
    snapshot.recovering = true
    #expect(snapshot.phase == .recovering)
    #expect(MenuBarStatusIconState.resolve(snapshot: snapshot, hasSystemProxyError: false) == .attention)
    snapshot.recovering = false

    // Pending proxy cleanup maps to attention.
    snapshot.cleanupPending = true
    #expect(snapshot.phase == .cleanupPending)
    #expect(MenuBarStatusIconState.resolve(snapshot: snapshot, hasSystemProxyError: false) == .attention)
    snapshot.cleanupPending = false

    // Core failure maps to attention.
    snapshot.didStop()
    snapshot.status = .failed("Mihomo exited unexpectedly.")
    #expect(snapshot.phase == .failed)
    #expect(MenuBarStatusIconState.resolve(snapshot: snapshot, hasSystemProxyError: false) == .attention)
}

@MainActor
@Test func appStoreMenuBarStatusIconStateTracksRuntimeAndProxyErrors() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let suiteName = "nexora.tests.menubar.icon.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = AppStore(
        profileRepository: ManagedProfileRepository(rootURL: tempDir),
        userDefaults: defaults,
        automaticallyMonitorsRuntime: false
    )

    #expect(store.menuBarStatusIconState == .stopped)

    store.isStarted = true
    #expect(store.menuBarStatusIconState == .connected)

    store.runtime.snapshot.tun = true
    #expect(store.menuBarStatusIconState == .tunActive)

    store.systemProxyErrorMessage = "Failed to restore system proxy."
    #expect(store.menuBarStatusIconState == .attention)

    store.systemProxyErrorMessage = nil
    #expect(store.menuBarStatusIconState == .tunActive)

    store.isStarted = false
    store.runtime.snapshot.tun = false
    store.coreStatus = .failed("Controller crashed")
    #expect(store.menuBarStatusIconState == .attention)
}

@Test func nativeMenuProxyGroupsOrderSelectorsAndHideGlobalOutsideGlobalMode() {
    let hk = ProxyNode(name: "HK-01", region: "HK", latency: 42, isSelected: true)
    let jp = ProxyNode(name: "JP-02", region: "JP", latency: 68, isSelected: false)
    let sg = ProxyNode(name: "SG-03", region: "SG", latency: nil, isSelected: true)

    let groups: [ProxyGroup] = [
        ProxyGroup(name: "GLOBAL", policy: "Selector", kind: .selector, nodes: [
            ProxyNode(name: "MainRoutes", region: "", latency: nil, isSelected: true, isGroup: true),
            hk,
            jp,
        ]),
        ProxyGroup(name: "Streaming", policy: "Selector", kind: .selector, nodes: [sg, jp]),
        ProxyGroup(name: "MainRoutes", policy: "Selector", kind: .selector, nodes: [hk, jp]),
        ProxyGroup(name: "AutoFast", policy: "URLTest", kind: .urlTest, nodes: [hk, jp]),
        ProxyGroup(name: "EmptySelector", policy: "Selector", kind: .selector, nodes: []),
    ]

    // Rule mode: hides GLOBAL, promotes primary entry selector (MainRoutes) first, omits automatic & empty groups.
    let ruleMenu = MenuBarNativeMenuModel.proxyMenuGroups(from: groups, mode: .rule)
    #expect(ruleMenu.map(\.name) == ["MainRoutes", "Streaming"])
    #expect(ruleMenu.map(\.isSelectable) == [true, true])

    // Global mode: puts GLOBAL first, followed by remaining selector groups.
    let globalMenu = MenuBarNativeMenuModel.proxyMenuGroups(from: groups, mode: .global)
    #expect(globalMenu.map(\.name) == ["GLOBAL", "Streaming", "MainRoutes"])
    #expect(globalMenu.map(\.isSelectable) == [true, true, true])

    // Automatic-only subscription falls back to read-only automatic groups.
    let autoOnly = [
        ProxyGroup(name: "AutoFast", policy: "URLTest", kind: .urlTest, nodes: [hk, jp]),
    ]
    let autoMenu = MenuBarNativeMenuModel.proxyMenuGroups(from: autoOnly, mode: .rule)
    #expect(autoMenu.map(\.name) == ["AutoFast"])
    #expect(!autoMenu[0].isSelectable)
    #expect(autoMenu[0].selectedNodeDisplay == "HK-01 · 42 ms")
}

@Test func nativeMenuProxyNodesFormatLatencyAndNestedLeafSummary() {
    let hk = ProxyNode(name: "HK-01", region: "HK", latency: 42, isSelected: true)
    let jp = ProxyNode(name: "JP-02", region: "JP", latency: nil, isSelected: false)
    let autoGroupNode = ProxyNode(name: "Auto", region: "", latency: 99, isSelected: true, isGroup: true)
    let sg = ProxyNode(name: "SG-03", region: "SG", latency: 18, isSelected: true)

    let groups: [ProxyGroup] = [
        ProxyGroup(name: "Proxy", policy: "Selector", kind: .selector, nodes: [autoGroupNode, hk, jp]),
        ProxyGroup(name: "Auto", policy: "URLTest", kind: .urlTest, nodes: [hk, jp]),
        ProxyGroup(name: "Streaming", policy: "Selector", kind: .selector, nodes: [sg, jp]),
    ]

    let menuGroups = MenuBarNativeMenuModel.proxyMenuGroups(from: groups, mode: .rule)
    let proxy = menuGroups.first { $0.name == "Proxy" }
    let streaming = menuGroups.first { $0.name == "Streaming" }

    // Nested automatic group displays both group and resolved leaf node + leaf latency.
    #expect(proxy?.selectedNodeDisplay == "Auto → HK-01 · 42 ms")
    #expect(proxy?.nodes.map(\.displayTitle) == ["Auto", "HK-01  (42 ms)", "JP-02"])
    #expect(proxy?.nodes.map(\.isSelected) == [true, true, false])

    // Direct leaf node displays node name + measured latency.
    #expect(streaming?.selectedNodeDisplay == "SG-03 · 18 ms")
    #expect(streaming?.nodes.map(\.displayTitle) == ["SG-03  (18 ms)", "JP-02"])
}

@MainActor
@Test func nativeMenuModelFormatsStatusEmptyHintsAndDelayProgress() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let suiteName = "nexora.tests.menubar.model.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = AppStore(
        profileRepository: ManagedProfileRepository(rootURL: tempDir),
        userDefaults: defaults,
        automaticallyMonitorsRuntime: false
    )
    store.language = .english

    // Disconnected with no nodes shows connect hint and hides delay test.
    let stopped = MenuBarNativeMenuModel.build(store: store)
    #expect(stopped.statusTitle == "Stopped")
    #expect(stopped.connectionTitle == "Connect")
    #expect(stopped.isConnectionEnabled)
    #expect(stopped.emptyNodesHint == "Connect to select nodes")
    #expect(!stopped.showsDelayTest)

    // Connected with no nodes shows empty nodes hint.
    store.isStarted = true
    store.selectedMode = .rule
    let connectedEmpty = MenuBarNativeMenuModel.build(store: store)
    #expect(connectedEmpty.statusTitle == "Connected · Rule")
    #expect(connectedEmpty.connectionTitle == "Disconnect")
    #expect(connectedEmpty.emptyNodesHint == "No Proxy Nodes Available")
    #expect(!connectedEmpty.showsDelayTest)

    // Connected with TUN + nodes shows TUN in status, nodes section, and enabled delay test.
    store.selectedMode = .global
    store.runtime.snapshot.tun = true
    store.proxyGroups = [
        ProxyGroup(name: "GLOBAL", policy: "Selector", kind: .selector, nodes: [
            ProxyNode(name: "HK-01", region: "HK", latency: 30, isSelected: true),
        ]),
    ]
    let connectedTUN = MenuBarNativeMenuModel.build(store: store)
    #expect(connectedTUN.statusTitle == "Connected · Global · TUN")
    #expect(connectedTUN.emptyNodesHint == nil)
    #expect(connectedTUN.proxyGroups.count == 1)
    #expect(connectedTUN.showsDelayTest)
    #expect(connectedTUN.isDelayTestEnabled)
    #expect(connectedTUN.delayTestTitle == "Delay Test")

    // Active latency test disables the delay test action and reports progress.
    store.isLatencyTesting = true
    store.latencyTestProgress = LatencyTestProgress(completed: 3, total: 10)
    let testing = MenuBarNativeMenuModel.build(store: store)
    #expect(!testing.isDelayTestEnabled)
    #expect(testing.delayTestTitle == "Checking 3/10")

    // Recovering phase surfaces recovering status title.
    store.isLatencyTesting = false
    store.runtime.snapshot.recovering = true
    let recovering = MenuBarNativeMenuModel.build(store: store)
    #expect(recovering.statusTitle == "Recovering…")
}

private final class MenuBarProxyControllerStub: Sendable {
    private let state = Mutex<State>(State())

    struct State: Sendable {
        var selectedNode = "HK-01"
        var selectedRequests: [(group: String, node: String)] = []
    }

    var selectedNode: String {
        state.withLock { $0.selectedNode }
    }

    var requests: [(group: String, node: String)] {
        state.withLock { $0.selectedRequests }
    }

    func select(group: String, node: String) {
        state.withLock {
            $0.selectedNode = node
            $0.selectedRequests.append((group, node))
        }
    }
}

private final class MenuBarProxyURLProtocol: URLProtocol, @unchecked Sendable {
    private static let stubs = Mutex<[String: MenuBarProxyControllerStub]>([:])

    static func register(host: String, stub: MenuBarProxyControllerStub) {
        stubs.withLock { $0[host] = stub }
    }

    static func unregister(host: String) {
        _ = stubs.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let host = url.host,
              let stub = Self.stubs.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        if request.httpMethod == "PUT", url.path.hasPrefix("/proxies/") {
            let group = url.path.replacingOccurrences(of: "/proxies/", with: "").removingPercentEncoding ?? ""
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
               let node = json["name"] as? String {
                stub.select(group: group, node: node)
            }
            let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        if request.httpMethod == "GET", url.path == "/proxies" {
            let payload = Data("""
            {
              "proxies": {
                "Proxy": {
                  "name": "Proxy",
                  "type": "Selector",
                  "now": "\(stub.selectedNode)",
                  "all": ["HK-01", "JP-02"]
                },
                "HK-01": {
                  "name": "HK-01",
                  "type": "Shadowsocks",
                  "history": [{"delay": 42}]
                },
                "JP-02": {
                  "name": "JP-02",
                  "type": "Shadowsocks",
                  "history": [{"delay": 55}]
                }
              }
            }
            """.utf8)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let emptyPayload: Data = url.path == "/connections"
            ? Data(#"{"connections":[]}"#.utf8)
            : Data("{}".utf8)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: emptyPayload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
@Test func selectingProxyNodeRoutesThroughAppStoreAndUpdatesNativeMenuModel() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fakeCoreURL = tempDir.appendingPathComponent("fake-mihomo")
    try """
    #!/bin/sh
    if [ "$1" = "-t" ]; then exit 0; fi
    exec /bin/sleep 30
    """.write(to: fakeCoreURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCoreURL.path)

    let configURL = tempDir.appendingPathComponent("config.yaml")
    try "mixed-port: 7890\nmode: rule\nrules:\n  - MATCH,DIRECT\n".write(
        to: configURL,
        atomically: true,
        encoding: .utf8
    )

    let fakeCurl = tempDir.appendingPathComponent("fake-curl")
    try """
    #!/bin/sh
    echo '{"success":true,"ip":"192.0.2.10","country_code":"US","country":"Fixture"}'
    """.write(to: fakeCurl, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCurl.path)

    let suiteName = "nexora.tests.menubar.select.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let host = "menubar-\(UUID().uuidString.lowercased()).local"
    let stub = MenuBarProxyControllerStub()
    MenuBarProxyURLProtocol.register(host: host, stub: stub)
    defer { MenuBarProxyURLProtocol.unregister(host: host) }

    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MenuBarProxyURLProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    let core = MihomoCoreService(coreBinaryURL: fakeCoreURL)
    await core.start(configPath: configURL.path, runtimeDirectoryURL: tempDir)
    #expect(core.isProcessRunning)
    defer {
        Task { await core.stop(userInitiated: true) }
    }

    let store = AppStore(
        coreService: core,
        apiService: MihomoAPIService(
            requestBuilder: MihomoAPIRequest(baseURL: URL(string: "http://\(host):9090")!),
            session: session
        ),
        profileRepository: ManagedProfileRepository(rootURL: tempDir),
        networkIdentityService: NetworkIdentityService(
            ipv4Endpoint: URL(string: "fixture-only://identity")!,
            directFetcher: DirectNetworkIdentityFetcher(executableURL: fakeCurl),
            systemTunnelDetector: { false }
        ),
        userDefaults: defaults,
        automaticallyMonitorsRuntime: false
    )
    store.isCoreRunning = true
    store.isStarted = true
    store.proxyGroups = [
        ProxyGroup(name: "Proxy", policy: "Selector", kind: .selector, nodes: [
            ProxyNode(name: "HK-01", region: "HK", latency: 42, isSelected: true),
            ProxyNode(name: "JP-02", region: "JP", latency: 55, isSelected: false),
        ]),
    ]

    let before = MenuBarNativeMenuModel.build(store: store)
    #expect(before.proxyGroups.first?.selectedNodeDisplay == "HK-01 · 42 ms")
    #expect(before.proxyGroups.first?.nodes.first(where: { $0.name == "HK-01" })?.isSelected == true)

    await store.selectProxyRemote(groupName: "Proxy", nodeName: "JP-02")

    #expect(stub.requests.count == 1)
    #expect(stub.requests.first?.group == "Proxy")
    #expect(stub.requests.first?.node == "JP-02")

    let after = MenuBarNativeMenuModel.build(store: store)
    #expect(after.proxyGroups.first?.selectedNodeDisplay == "JP-02 · 55 ms")
    #expect(after.proxyGroups.first?.nodes.first(where: { $0.name == "JP-02" })?.isSelected == true)
    #expect(after.proxyGroups.first?.nodes.first(where: { $0.name == "HK-01" })?.isSelected == false)

    await core.stop(userInitiated: true)
}

@MainActor
@Test func hideDockIconWhenClosedSettingPersistsAndDefaultsToFalse() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let suiteName = "nexora.tests.menubar.dock.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = AppStore(
        profileRepository: ManagedProfileRepository(rootURL: tempDir),
        userDefaults: defaults,
        automaticallyMonitorsRuntime: false
    )
    #expect(!store.hideDockIconWhenClosed)

    store.hideDockIconWhenClosed = true
    #expect(defaults.bool(forKey: "hideDockIconWhenClosed"))

    let reloaded = AppStore(
        profileRepository: ManagedProfileRepository(rootURL: tempDir),
        userDefaults: defaults,
        automaticallyMonitorsRuntime: false
    )
    #expect(reloaded.hideDockIconWhenClosed)

    reloaded.hideDockIconWhenClosed = false
    let reloadedOff = AppStore(
        profileRepository: ManagedProfileRepository(rootURL: tempDir),
        userDefaults: defaults,
        automaticallyMonitorsRuntime: false
    )
    #expect(!reloadedOff.hideDockIconWhenClosed)
}

@Test func nativeMenuBarAndDockStringsAreLocalizedInAllEightLanguages() {
    let keys: [AppString] = [
        .hideDockIconWhenClosed,
        .hideDockIconWhenClosedHint,
        .menuConnect,
        .menuDisconnect,
        .menuTunMode,
        .menuOpenMainWindow,
        .menuQuitNexora,
        .menuRecovering,
        .menuAttention,
        .menuConnectToSelectNodes,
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
