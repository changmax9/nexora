import Foundation
import Synchronization
import Testing
@testable import ClashGlassCore

@Test func proxyReceiptRecognizesItsLiveOwnerWithoutConfusingAReusedPID() {
    let proxy = SystemProxySnapshot.enabled(host: "127.0.0.1", httpPort: 7890, socksPort: 7890)
    let state = SystemProxyRecoveryState.ownedByCurrentProcess(service: "Wi-Fi", snapshot: proxy, managedProxy: proxy)
    #expect(state.isOwnedByRunningProcess)
    let reusedPID = SystemProxyRecoveryState(
        service: state.service, snapshot: state.snapshot, managedProxy: proxy,
        ownerPID: state.ownerPID, ownerExecutablePath: "/a/different/application"
    )
    #expect(!reusedPID.isOwnedByRunningProcess)
}

@Test func legacyProxyReceiptStillDecodesWithoutOwnershipMetadata() throws {
    let data = Data(#"{"service":"Wi-Fi","snapshot":{"web":{"enabled":false,"host":"","port":0},"secureWeb":{"enabled":false,"host":"","port":0},"socks":{"enabled":false,"host":"","port":0}}}"#.utf8)
    let state = try JSONDecoder().decode(SystemProxyRecoveryState.self, from: data)
    #expect(state.managedProxy == nil)
    #expect(!state.isOwnedByRunningProcess)
}

@Test func restoringAProxyDoesNotOverwriteProtocolsTakenOverByAnotherApp() throws {
    let previous = SystemProxySettings(enabled: false, host: "", port: 0)
    let ours = SystemProxySettings(enabled: true, host: "127.0.0.1", port: 7890)
    let other = SystemProxySettings(enabled: true, host: "127.0.0.1", port: 8888)
    let current = SystemProxySnapshot(web: other, secureWeb: ours, socks: other)
    let restored = SystemProxySnapshot(web: other, secureWeb: previous, socks: other)
    let captureCount = Mutex(0)
    let recorder = ProxyRecoveryRecorder()
    let service = SystemProxyService(
        capture: { _ in
            captureCount.withLock { count in
                count += 1
                return count == 1 ? current : restored
            }
        },
        apply: { command in recorder.commands.withLock { $0.append(contentsOf: command.steps.map(\.arguments)) } }
    )

    try service.restore(
        service: "Wi-Fi", snapshot: .init(web: previous, secureWeb: previous, socks: previous),
        ownedSnapshot: .init(web: ours, secureWeb: ours, socks: ours)
    )

    #expect(recorder.commands.withLock { $0 } == [["-setsecurewebproxystate", "Wi-Fi", "off"]])
}

@Test func removingNexorasProxyPreservesUnrelatedEndpoints() {
    let snapshot = SystemProxySnapshot(
        web: .init(enabled: true, host: "localhost", port: 7891),
        secureWeb: .init(enabled: true, host: "company-proxy", port: 7891),
        socks: .init(enabled: true, host: "127.0.0.1", port: 1080)
    )
    let restored = snapshot.removingProxy(host: "127.0.0.1", httpPort: 7891, socksPort: 7891)

    #expect(!restored.web.enabled)
    #expect(restored.secureWeb == snapshot.secureWeb)
    #expect(restored.socks == snapshot.socks)
}

@Test func restoringProxyRequiresReadbackOfEveryProtocol() {
    let service = SystemProxyService(
        capture: { _ in
            SystemProxySnapshot(
                web: .init(enabled: false, host: "127.0.0.1", port: 7891),
                secureWeb: .init(enabled: true, host: "127.0.0.1", port: 7891),
                socks: .init(enabled: false, host: "127.0.0.1", port: 7891)
            )
        },
        apply: { _ in }
    )
    let disabled = SystemProxySettings(enabled: false, host: "", port: 0)

    #expect(throws: SystemProxyError.restorationNotVerified("Wi-Fi")) {
        try service.restore(service: "Wi-Fi", snapshot: .init(web: disabled, secureWeb: disabled, socks: disabled))
    }
}

@Test func restoringDisabledProxyAcceptsInactiveCachedEndpoints() throws {
    let disabled = SystemProxySettings(enabled: false, host: "", port: 0)
    let cached = SystemProxySettings(enabled: false, host: "127.0.0.1", port: 7891)
    let service = SystemProxyService(
        capture: { _ in .init(web: cached, secureWeb: cached, socks: cached) },
        apply: { _ in }
    )

    try service.restore(service: "Wi-Fi", snapshot: .init(web: disabled, secureWeb: disabled, socks: disabled))
}

@Test func untouchedSystemProxySnapshotCanBeRestoredWithoutAnInvalidEndpoint() throws {
    let untouched = try SystemProxySettings.parse(networksetupOutput: """
    Enabled: No
    Server:
    Port: 0
    Authenticated Proxy Enabled: 0
    """)
    let snapshot = SystemProxySnapshot(web: untouched, secureWeb: untouched, socks: untouched)
    let recorder = ProxyRecoveryRecorder()
    let service = SystemProxyService(run: { executable, arguments in
        #expect(executable == "/usr/sbin/networksetup")
        recorder.commands.withLock { $0.append(arguments) }
        if arguments.last == "0" { throw SystemProxyError.commandFailed(arguments) }
        return ""
    })

    try service.apply(.restore(service: "Fixture Ethernet", snapshot: snapshot))

    #expect(recorder.commands.withLock { $0 } == [
        ["-setwebproxystate", "Fixture Ethernet", "off"],
        ["-setsecurewebproxystate", "Fixture Ethernet", "off"],
        ["-setsocksfirewallproxystate", "Fixture Ethernet", "off"],
    ])
}

@Test func restoringDisabledProxiesNeverActivatesCachedServersAndAttemptsEveryProtocol() throws {
    let disabled = SystemProxySettings(enabled: false, host: "previous-proxy", port: 8080)
    let snapshot = SystemProxySnapshot(web: disabled, secureWeb: disabled, socks: disabled)
    let recorder = ProxyRecoveryRecorder()
    let service = SystemProxyService(run: { _, arguments in
        recorder.commands.withLock { $0.append(arguments) }
        if arguments.first == "-setwebproxystate" { throw SystemProxyError.commandFailed(arguments) }
        return ""
    })

    #expect(throws: SystemProxyError.commandFailed(["-setwebproxystate", "Wi-Fi", "off"])) {
        try service.apply(.restore(service: "Wi-Fi", snapshot: snapshot))
    }

    #expect(recorder.commands.withLock { $0 } == [
        ["-setwebproxystate", "Wi-Fi", "off"],
        ["-setsecurewebproxystate", "Wi-Fi", "off"],
        ["-setsocksfirewallproxystate", "Wi-Fi", "off"],
    ])
}

@Test func disablingProxyAttemptsEveryProtocolAndReportsTheFirstFailure() {
    let recorder = ProxyRecoveryRecorder()
    let service = SystemProxyService(run: { _, arguments in
        recorder.commands.withLock { $0.append(arguments) }
        throw SystemProxyError.commandFailed(arguments)
    })

    #expect(throws: SystemProxyError.commandFailed(["-setwebproxystate", "Wi-Fi", "off"])) {
        try service.apply(.disable(service: "Wi-Fi"))
    }

    #expect(recorder.commands.withLock { $0.count } == 3)
}

@Test func enablingProxyStopsOnFailureSoItsOwnerCanRollBack() {
    let recorder = ProxyRecoveryRecorder()
    let service = SystemProxyService(run: { _, arguments in
        recorder.commands.withLock { $0.append(arguments) }
        throw SystemProxyError.commandFailed(arguments)
    })

    #expect(throws: SystemProxyError.commandFailed(["-setwebproxy", "Wi-Fi", "127.0.0.1", "7890"])) {
        try service.apply(.enable(service: "Wi-Fi", host: "127.0.0.1", httpPort: 7890, socksPort: 7891))
    }

    #expect(recorder.commands.withLock { $0.count } == 1)
}

private final class ProxyRecoveryRecorder: Sendable {
    let commands = Mutex<[[String]]>([])
}

@Test func bypassRecoveryRemovesOnlyDomainsAddedByNexora() throws {
    let off = SystemProxySettings(enabled: false, host: "", port: 0)
    let original = SystemProxySnapshot(web: off, secureWeb: off, socks: off, bypassDomains: ["corp.example", "*.LOCAL"])
    let owned = SystemProxySnapshot.enabled(host: "127.0.0.1", httpPort: 7890, socksPort: 7890,
                                            bypassDomains: original.managedBypassDomains)
    #expect(owned.bypassDomains == ["corp.example", "*.LOCAL", "169.254/16"])
    let edited = SystemProxySnapshot(web: owned.web, secureWeb: owned.secureWeb, socks: owned.socks,
                                    bypassDomains: ["*.LOCAL", "169.254/16", "added.example"])
    let recovery = SystemProxyCommand.restore(service: "USB", snapshot: original, current: edited, ownedSnapshot: owned)
    #expect(recovery.steps.last?.arguments == ["-setproxybypassdomains", "USB", "*.LOCAL", "added.example"])

    let empty = SystemProxySnapshot(web: off, secureWeb: off, socks: off, bypassDomains: [])
    #expect(SystemProxyCommand.restore(service: "USB", snapshot: empty).steps.last?.arguments
            == ["-setproxybypassdomains", "USB", "Empty"])
}

@Test func networksetupCapturesAnEmptyBypassListAndBoundsTheChildLifetime() throws {
    let capture = SystemProxyService(run: { _, arguments in
        if arguments.first == "-getproxybypassdomains" { return "There aren't any bypass domains set on USB.\n" }
        return "Enabled: No\nServer:\nPort: 0\n"
    })
    #expect(try capture.capture(service: "USB").bypassDomains == [])
    let runner = SystemProxyService(commandTimeout: 0.1)
    let start = ContinuousClock.now
    #expect(throws: SystemProxyError.commandTimedOut) {
        try runner.apply(.init(executable: "/bin/sleep", steps: [.init(arguments: ["10"])]))
    }
    #expect(start.duration(to: .now) < .seconds(3))
}

@MainActor
@Test func switchingPrimaryNetworkRestoresTheRenamedServiceBeforeCapturingTheNext() async throws {
    let old = PrimaryNetworkPath(serviceID: "a", name: "Office Wi-Fi", addresses: [], routers: [])
    let new = PrimaryNetworkPath(serviceID: "b", name: "Dock Ethernet", addresses: [], routers: [])
    let path = Mutex<PrimaryNetworkPath?>(old)
    let events = Mutex<[String]>([])
    let off = SystemProxySettings(enabled: false, host: "", port: 0)
    let original = SystemProxySnapshot(web: off, secureWeb: off, socks: off, bypassDomains: ["internal"])
    let simulation = SimulatedProxySettings(original)
    var proxy = SystemProxyService(capture: { service in
        events.withLock { $0.append("read " + service) }
        return simulation.snapshot
    }, apply: { command in
        simulation.apply(command)
        let service = try #require(command.steps.first?.arguments[1])
        let action = command.continuesAfterFailure ? "restore " : "enable "
        events.withLock { $0.append(action + service) }
        if !command.continuesAfterFailure {
            #expect(command.steps.last?.arguments == ["-setproxybypassdomains", service, "internal", "*.local", "169.254/16"])
        }
    })
    proxy.primaryNetwork = { path.withLock { $0 } }
    proxy.nameForServiceID = { $0 == "a" ? "Renamed Wireless" : "Dock Ethernet" }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(systemProxyService: proxy, profileRepository: ManagedProfileRepository(rootURL: root),
                         networkIdentityService: .init(ipv4Endpoint: URL(string: "fixture-only://identity")!,
                             directFetcher: .init(executableURL: URL(fileURLWithPath: "/usr/bin/false")),
                             systemTunnelDetector: { false }))
    store.isStarted = true
    await store.applySystemProxy(enabled: true)
    path.withLock { $0 = new }
    await store.primaryNetworkDidChange()
    #expect(events.withLock { $0 } == ["read Office Wi-Fi", "enable Office Wi-Fi", "read Office Wi-Fi", "read Renamed Wireless",
            "restore Renamed Wireless", "read Renamed Wireless", "read Dock Ethernet", "enable Dock Ethernet", "read Dock Ethernet"])
    #expect(try SystemProxyRecoveryRepository(rootURL: root).load()?.serviceID == "b")
    await store.applySystemProxy(enabled: false)
    #expect(try SystemProxyRecoveryRepository(rootURL: root).load() == nil)
}
