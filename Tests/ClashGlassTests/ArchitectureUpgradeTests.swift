import Foundation
import NexoraTUNSupport
import Testing
@testable import ClashGlassCore

@Test func boundedProcessStopsAtDeadline() async throws {
    let start = ContinuousClock.now
    await #expect(throws: BoundedProcess.Failure.self) {
        try await BoundedProcess.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                     arguments: ["10"], timeout: .milliseconds(120), limit: 100)
    }
    #expect(start.duration(to: .now) < .seconds(3))
}

@Test func boundedProcessCancelsAnActiveChild() async throws {
    let task = Task {
        try await BoundedProcess.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                     arguments: ["10"], timeout: .seconds(12), limit: 100)
    }
    try await Task.sleep(for: .milliseconds(120))
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test func boundedProcessRetainsOnlyTheTail() async throws {
    let output = try await BoundedProcess.run(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "/usr/bin/head -c 262144 /dev/zero; printf final-message >&2"],
        timeout: .seconds(5), limit: 13
    )
    #expect(output.status == 0 && output.truncated)
    #expect(String(decoding: output.data, as: UTF8.self) == "final-message")
}

@MainActor
@Test func connectionSearchAndGroupingCannotLeakAcrossSessions() async throws {
    let list = ConnectionListStore()
    let request = ConnectionListStore.Request(
        session: 1, revision: 1, language: .english, query: "EXAMPLE", grouped: true, lookup: false, visible: true
    )
    let entries = (0..<2_000).map { index in
        ConnectionEntry(remoteID: String(index), host: index.isMultiple(of: 2) ? "example.net" : "test.net",
                        rule: "MATCH", chain: "DIRECT", traffic: .init(uploadBytes: 1, downloadBytes: 3),
                        application: .named("App"))
    }
    await list.refresh(request, entries: entries)
    let rows = list.rows(for: request)
    #expect(rows.entries.count == 1000 && rows.groups.count == 1)
    #expect(rows.groups.first?.traffic.downloadBytes == 3000)
    let next = ConnectionListStore.Request(
        session: 2, revision: 1, language: .english, query: "", grouped: true, lookup: false, visible: true
    )
    #expect(list.rows(for: next).entries.isEmpty)
}

@MainActor
@Test func version122ProfileRulesAndNodeChoicesOpenInPlace() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let profileID = UUID()
    let defaultsName = "NexoraUpgradeTests-\(profileID)"
    let defaults = try #require(UserDefaults(suiteName: defaultsName))
    defaults.set(true, forKey: "unifiedDelay")
    defaults.set("ocean", forKey: "accent")
    defer {
        defaults.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: root)
    }
    let directory = root.appendingPathComponent("Profiles/\(profileID)/")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let source = directory.appendingPathComponent("config.yaml")
    let yaml = Data("mode: global\nmixed-port: 17789\nproxies: []\nrules: [MATCH]\n".utf8)
    try yaml.write(to: source)
    // Literal v1.2.2 JSON avoids an accidental round-trip through the new encoder.
    let registry = """
    {"profiles":[{"id":"\(profileID)","name":"Legacy","managedConfigURL":"\(source.absoluteString)",
    "importedAt":"2026-12-01T01:02:03Z","subscriptionURL":"https://fixture.invalid/example"}],
    "selectedProfileID":"\(profileID)"}
    """
    let entries = [
        "profiles.json": registry,
        "routing-overrides.json": "{\"\(profileID)\":[{\"domain\":\"example.org\",\"policy\":\"direct\"}]}",
        "proxy-selections.json": "{\"\(profileID)\":{\"Routes\":\"Alpha\"}}"
    ]
    for (name, data) in entries {
        try Data(data.utf8).write(to: root.appendingPathComponent(name))
    }
    let repo = ManagedProfileRepository(rootURL: root)
    let store = AppStore(coreService: MihomoCoreService(coreBinaryURL: nil, privilegedTUN: nil),
                         profileRepository: repo, userDefaults: defaults, automaticallyMonitorsRuntime: false)
    #expect(store.selectedManagedProfileID == profileID)
    #expect(store.selectedManagedProfile?.managedConfigURL == source)
    #expect(store.selectedManagedProfile?.subscriptionURL?.host == "fixture.invalid")
    #expect(store.unifiedDelay && store.accent == .ocean && store.selectedMode == .global)
    #expect(store.routingOverrides == [RoutingOverride(domain: "example.org", policy: .direct)])
    #expect(try ProxySelectionRepository(rootURL: root).selections(profileID: profileID) == ["Routes": "Alpha"])
    #expect(try Data(contentsOf: source) == yaml)
    for (name, data) in entries {
        #expect(try Data(contentsOf: root.appendingPathComponent(name)) == Data(data.utf8))
    }
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["NEXORA_OFFLINE_CORE"] != nil))
func bundledCoreAcceptsPreviewAndPrivilegedDerivedConfigurations() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["NEXORA_OFFLINE_CORE"])
    let coreURL = URL(fileURLWithPath: path)
    let validator = MihomoCoreService(coreBinaryURL: coreURL, privilegedTUN: nil)
    let geo = coreURL.deletingLastPathComponent().appendingPathComponent("GeoData")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("synthetic.yaml")
    try """
    mode: rule
    mixed-port: 17789
    tun: {enable: true, auto-route: true}
    proxies: []
    rules:
      - MATCH,DIRECT
    """.write(to: source, atomically: true, encoding: .utf8)
    let service = ConfigurationService(RuntimeConfigurationPreparer(
        geoDataSourceURL: geo,
        portAllocator: RuntimePortAllocator(isTCPPortAvailable: { _, _ in true }, isUDPPortAvailable: { _, _ in true })
    ))
    for privileged in [false, true] {
        let target = root.appendingPathComponent(privileged ? "tun-check" : "preview")
        let candidate = try await service.prepare(
            sourceURL: source, runtimeDirectoryURL: target,
            routingOverrides: [RoutingOverride(domain: "example.org", policy: .direct)],
            privilegedTUN: privileged, disableTUN: !privileged, unifiedDelay: false
        )
        #expect(candidate.settings.tunEnabled == privileged)
        if privileged {
            let payload = try #require(candidate.prepared.privilegedConfigurationData)
            let checked = try TUNConfiguration.validateAtBoundary(payload)
            try PrivateFileStorage.writePrivateData(checked, to: candidate.prepared.configURL)
        }
        let result = await validator.validateConfig(path: candidate.prepared.configURL.path, runtimeDirectoryURL: target)
        #expect(result == .success)
    }
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["NEXORA_OFFLINE_CORE"] != nil))
func isolatedLoopbackControllerConfirmsRealRuleChangesWithoutRouteTakeover() async throws {
    let coreURL = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["NEXORA_OFFLINE_CORE"]))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("test.yaml")
    try """
    mixed-port: 41492
    external-controller: 127.0.0.1:41493
    allow-lan: false
    tun: {enable: true, auto-route: true}
    mode: rule
    proxies: []
    rules:
      - MATCH,DIRECT
    """.write(to: path, atomically: true, encoding: .utf8)
    let repo = ManagedProfileRepository(rootURL: root)
    _ = try await repo.importProfile(from: path) { _ in .success }
    let core = MihomoCoreService(coreBinaryURL: coreURL, privilegedTUN: nil)
    let proxy = SystemProxyService(
        capture: { _ in Issue.record("Unexpected system proxy read"); throw SystemProxyError.noActiveService },
        apply: { _ in Issue.record("Unexpected system proxy write") }
    )
    let service = RuntimeConfigurationPreparer(geoDataSourceURL: coreURL.deletingLastPathComponent().appendingPathComponent("GeoData"))
    let store = AppStore(coreService: core, systemProxyService: proxy, profileRepository: repo,
                         runtimeConfigurationPreparer: service, automaticallyMonitorsRuntime: false,
                         loadProfilesInBackground: true)
    defer { store.shutdownForApplicationTermination() }
    await store.refreshProxies()
    let pid = try #require(core.processIdentifier)
    try #require(store.runtimeSnapshot.phase == .controllerOnly && !store.runtimeSnapshot.tun)
    #expect(store.stagedTunEnabled == true)
    await store.setOutboundMode(.global)
    await store.addRoutingOverride(input: "child.example.org", policy: .direct)
    #expect(store.lastErrorMessage == nil)
    #expect(store.routingOverrides.count == 1 && core.processIdentifier == pid)
    await store.removeRoutingOverride(domain: "child.example.org")
    #expect(store.lastErrorMessage == nil)
    #expect(store.routingOverrides.isEmpty && store.selectedMode == .global)
    #expect(!store.isStarted && !store.isSystemProxyEnabled && core.processIdentifier == pid)
    #expect(store.stagedTunEnabled == true && !store.runtimeSnapshot.tun)
    await store.shutdownRuntime()
    #expect(!core.isProcessRunning)
}
