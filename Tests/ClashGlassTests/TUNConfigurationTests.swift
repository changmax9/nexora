import Darwin
import Foundation
import NexoraTUNSupport
import Testing
import Yams
@testable import ClashGlassCore

private let tunProfile = """
mixed-port: 17890
external-controller: 127.0.0.1:19090
allow-lan: true
external-controller-unix: /tmp/untrusted.sock
external-ui: /tmp/untrusted-ui
proxies: []
proxy-groups: []
rules: [MATCH,DIRECT]
"""

@Test func tunConfigurationCreatesAuthenticatedLoopbackRuntime() throws {
    let secret = UUID().uuidString + UUID().uuidString
    let yaml = try TUNConfiguration.normalized(yaml: tunProfile, secret: secret)
    let settings = try MihomoConfigurationInspector.inspect(yaml: yaml)
    #expect(settings.secret == secret)
    #expect(settings.tunEnabled)
    #expect(!yaml.contains("untrusted"))
    #expect(yaml.contains("stack: mixed"))
    #expect(yaml.contains("auto-route: true"))
    #expect(yaml.contains("auto-detect-interface: true"))
    #expect(yaml.contains("allow-lan: false"))
    #expect(yaml.contains("dns-hijack:"))
    #expect(!tunProfile.contains(secret))
    #expect(!(try TUNConfiguration.validateAtBoundary(Data(yaml.utf8))).isEmpty)
}

@Test func tunPreservesScalarSpellingAndRoutingOptionsAcrossBothNormalizations() throws {
    let yaml = """
    defaults: &defaults {external-controller: '127.0.0.1:19999', external-ui: /tmp/fixture}
    <<: *defaults
    proxies:
      - {name: Sample, password: 00001234, reality-opts: {short-id: 00123456}}
    tun: {mtu: 1400, route-exclude-address: [192.0.2.0/24], stack: system, auto-route: false}
    """
    let prepared = try TUNConfiguration.normalized(yaml: yaml, secret: String(repeating: "0", count: 32))
    let validated = try TUNConfiguration.validateAtBoundary(Data(prepared.utf8))
    for document in [prepared, String(decoding: validated, as: UTF8.self)] {
        let root = try #require(try Yams.compose(yaml: document))
        let proxy = try #require(root["proxies"]?.sequence?.first)
        #expect(proxy["password"]?.scalar?.string == "00001234")
        #expect(proxy["reality-opts"]?["short-id"]?.scalar?.string == "00123456")
        #expect(root["tun"]?["mtu"]?.int == 1400)
        #expect(root["tun"]?["route-exclude-address"]?.sequence?.first?.string == "192.0.2.0/24")
        #expect(root["tun"]?["stack"]?.string == "mixed")
        #expect(root["tun"]?["auto-route"]?.bool == true)
        #expect(root["external-ui"] == nil)
    }
}

@Test func tunNormalizesFakeIPSnifferToOverrideStaleFakeIPDestinations() throws {
    let secret = String(repeating: "a", count: 32)
    let profileWithDisabledOverride = """
    mixed-port: 17890
    external-controller: '127.0.0.1:19090'
    dns:
      enable: true
      enhanced-mode: fake-ip
      fake-ip-range: 198.18.0.1/16
      nameserver: ['https://1.1.1.1/dns-query']
    sniffer:
      enable: true
      force-dns-mapping: true
      override-destination: false
      parse-pure-ip: true
      skip-domain:
        - Mijia Cloud
      sniff:
        HTTP:
          ports: [80, 8080-8880]
          override-destination: true
        TLS:
          ports: [443, 8443]
          override-destination: false
        QUIC:
          ports: [443]
    proxies: []
    proxy-groups: []
    rules: ['MATCH,DIRECT']
    """
    let prepared = try TUNConfiguration.normalized(yaml: profileWithDisabledOverride, secret: secret)
    let validated = try TUNConfiguration.validateAtBoundary(Data(prepared.utf8))
    for document in [prepared, String(decoding: validated, as: UTF8.self)] {
        let root = try #require(try Yams.compose(yaml: document))
        let sniffer = try #require(root["sniffer"])
        #expect(sniffer["enable"]?.bool == true)
        #expect(sniffer["force-dns-mapping"]?.bool == true)
        #expect(sniffer["parse-pure-ip"]?.bool == true)
        #expect(sniffer["override-destination"]?.bool == true)
        #expect(sniffer["skip-domain"]?.array(of: String.self) == ["Mijia Cloud"])
        #expect(sniffer["sniff"]?["TLS"]?["override-destination"]?.bool == true)
        #expect(sniffer["sniff"]?["TLS"]?["ports"]?.sequence?.compactMap(\.int) == [443, 8443])
    }

    let profileWithoutSniffer = """
    mixed-port: 17890
    external-controller: '127.0.0.1:19090'
    dns:
      enable: true
      enhanced-mode: fake-ip
      nameserver: ['https://1.1.1.1/dns-query']
    proxies: []
    proxy-groups: []
    rules: ['MATCH,DIRECT']
    """
    let addedSnifferYAML = try TUNConfiguration.normalized(yaml: profileWithoutSniffer, secret: secret)
    let addedRoot = try #require(try Yams.compose(yaml: addedSnifferYAML))
    #expect(addedRoot["sniffer"]?["enable"]?.bool == true)
    #expect(addedRoot["sniffer"]?["override-destination"]?.bool == true)
    #expect(addedRoot["sniffer"]?["parse-pure-ip"]?.bool == true)
    #expect(addedRoot["sniffer"]?["sniff"]?["TLS"] != nil)
    #expect(addedRoot["sniffer"]?["sniff"]?["QUIC"] != nil)

    let explicitlyDisabledSniffer = profileWithoutSniffer + "\nsniffer:\n  enable: false\n"
    let disabledYAML = try TUNConfiguration.normalized(yaml: explicitlyDisabledSniffer, secret: secret)
    let disabledRoot = try #require(try Yams.compose(yaml: disabledYAML))
    #expect(disabledRoot["sniffer"]?["enable"]?.bool == false)

    let nonFakeIPYAML = try TUNConfiguration.normalized(yaml: tunProfile, secret: secret)
    let nonFakeIPRoot = try #require(try Yams.compose(yaml: nonFakeIPYAML))
    #expect(nonFakeIPRoot["sniffer"] == nil)
}

@Test func tunBoundaryRejectsMissingSecret() {
    #expect(throws: (any Error).self) { try TUNConfiguration.validateAtBoundary(Data(tunProfile.utf8)) }
}

@Test(arguments: ["0.0.0.0:19090", "127.0.0.1:22", "localhost:19090"])
func tunBoundaryRejectsPublicOrPrivilegedController(_ address: String) {
    #expect(throws: (any Error).self) {
        try TUNConfiguration.normalized(yaml: tunProfile.replacingOccurrences(of: "127.0.0.1:19090", with: address), secret: UUID().uuidString)
    }
}

@Test(arguments: ["/etc/sudoers", "../../outside", "~/outside", "../outside"])
func tunBoundaryRejectsProviderPathEscape(_ path: String) {
    let profile = tunProfile + "\nproxy-providers:\n  remote:\n    type: http\n    url: https://example.com/proxies.yaml\n    path: '\(path)'\n"
    #expect(throws: (any Error).self) {
        try TUNConfiguration.normalized(yaml: profile, secret: UUID().uuidString)
    }
}

@Test func tunBoundaryRejectsExternalFileProviders() {
    let profile = tunProfile + "\nproxy-providers:\n  local:\n    type: file\n    path: local.yaml\n"
    #expect(throws: (any Error).self) {
        try TUNConfiguration.normalized(yaml: profile, secret: UUID().uuidString)
    }
}

@Test func tunBoundaryRejectsOversizedConfiguration() {
    #expect(throws: (any Error).self) {
        try TUNConfiguration.validateAtBoundary(Data(repeating: 65, count: TUNConfiguration.maximumSize + 1))
    }
}

@Test func tunBoundaryRejectsPrivilegedCertificateFileReads() {
    let yaml = tunProfile.replacingOccurrences(of: "proxies: []", with: "proxies:\n  - name: tls\n    type: trojan\n    certificate: /var/root/private.pem")
    #expect(throws: (any Error).self) {
        try TUNConfiguration.normalized(yaml: yaml, secret: UUID().uuidString)
    }
}

@MainActor
final class FakePrivilegedTUNRuntime: PrivilegedTUNRuntime {
    var isRunning = false { didSet { onRunningChange?(isRunning) } }
    var onRunningChange: ((Bool) -> Void)?
    var onStart: ((Data) -> Void)?
    var onUnexpectedTermination: ((String) -> Void)?
    var output = ""
    func runtimeOutput() async -> String { output }
    var rejectAuthorization = false
    var rejectStart = false
    var startCount = 0
    var stopCount = 0
    func authorize() throws {
        if rejectAuthorization { throw TUNServiceError("fixture: approval required") }
    }
    func start(configuration: Data) async throws {
        startCount += 1
        if rejectStart { throw TUNServiceError("fixture: privileged launch rejected") }
        onStart?(configuration)
        isRunning = true
    }
    func stop() async { stopCount += 1; isRunning = false }
    func invalidate() { isRunning = false }
}

@MainActor
@Test func tunStartupReportsRouteConflictWithoutMislabelingOtherErrors() async {
    let runtime = FakePrivilegedTUNRuntime()
    runtime.isRunning = true
    let core = MihomoCoreService(coreBinaryURL: nil, privilegedTUN: runtime)
    runtime.output = "Start TUN listening error: configure tun interface: add route: 1.0.0.0/8: file exists"
    #expect(await core.tunStartupFailure() == "Another VPN or TUN connection already owns the required routes. Turn off its TUN mode before enabling Nexora TUN.")
    runtime.output = "Start TUN listening error: permission denied"
    #expect(await core.tunStartupFailure() == runtime.output)
    runtime.output = "info: controller ready"
    #expect(await core.tunStartupFailure() == nil)
}

@MainActor
@Test func disconnectedXPCServiceDoesNotCrashOnBackgroundErrorCallback() async {
    let connection = NSXPCConnection(machServiceName: "com.maxchang.Nexora.Tests.Missing.\(UUID().uuidString)")
    connection.remoteObjectInterface = NSXPCInterface(with: TUNHelperProtocol.self)
    connection.resume()
    let service = PrivilegedTUNService(connection: connection)
    #expect(await service.runtimeOutput().isEmpty)
    service.invalidate()
    #expect(!service.isRunning)
}

@Test func tunServiceIdentityRequirementValidatesTeamIdentifier() throws {
    let valid = try TUNServiceIdentity.requirement(
        identifier: "com.maxchang.Nexora",
        teamIdentifier: "WW3RYA2Y7G"
    )
    #expect(valid == "anchor apple generic and identifier \"com.maxchang.Nexora\" and certificate leaf[subject.OU] = \"WW3RYA2Y7G\"")
    #expect(throws: (any Error).self) {
        try TUNServiceIdentity.requirement(identifier: "com.maxchang.Nexora", teamIdentifier: "invalid-team!")
    }
}

@Test func tunExecutableSnapshotDetectsReplacementAndDeletion() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("tun-snapshot-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let targetURL = tempDir.appendingPathComponent("NexoraTUNHelper")
    let stagedURL = tempDir.appendingPathComponent("NexoraTUNHelper.new")
    try Data("v1".utf8).write(to: targetURL)
    try Data("v2".utf8).write(to: stagedURL)

    let snapshot = try #require(TUNExecutableSnapshot.capture(path: targetURL.path))
    #expect(snapshot.matchesCurrentOnDisk())

    #expect(Darwin.rename(stagedURL.path, targetURL.path) == 0)
    #expect(!snapshot.matchesCurrentOnDisk())

    let updatedSnapshot = try #require(TUNExecutableSnapshot.capture(path: targetURL.path))
    #expect(updatedSnapshot != snapshot)
    #expect(updatedSnapshot.matchesCurrentOnDisk())

    try FileManager.default.removeItem(at: targetURL)
    #expect(!updatedSnapshot.matchesCurrentOnDisk())
    #expect(TUNExecutableSnapshot.capture(path: targetURL.path) == nil)
}

@Test func tunHelperLifecyclePolicyHandlesStaleAndMinimumRuntime() {
    #expect(!TUNHelperLifecyclePolicy.shouldRejectAndExitOnIncomingConnection(binaryMatchesOnDisk: true, hasActiveProcess: false))
    #expect(!TUNHelperLifecyclePolicy.shouldRejectAndExitOnIncomingConnection(binaryMatchesOnDisk: true, hasActiveProcess: true))
    #expect(TUNHelperLifecyclePolicy.shouldRejectAndExitOnIncomingConnection(binaryMatchesOnDisk: false, hasActiveProcess: false))
    #expect(!TUNHelperLifecyclePolicy.shouldRejectAndExitOnIncomingConnection(binaryMatchesOnDisk: false, hasActiveProcess: true))

    #expect(TUNHelperLifecyclePolicy.idleExitDelay(binaryMatchesOnDisk: false, uptimeSeconds: 0) == 0)
    #expect(TUNHelperLifecyclePolicy.idleExitDelay(binaryMatchesOnDisk: false, uptimeSeconds: 100) == 0)
    #expect(
        TUNHelperLifecyclePolicy.idleExitDelay(
            binaryMatchesOnDisk: true,
            uptimeSeconds: 1,
            minimumRuntimeSeconds: 12,
            idleGraceSeconds: 3
        ) == 11
    )
    #expect(
        TUNHelperLifecyclePolicy.idleExitDelay(
            binaryMatchesOnDisk: true,
            uptimeSeconds: 10,
            minimumRuntimeSeconds: 12,
            idleGraceSeconds: 15
        ) == 15
    )
}

private final class FakeTUNDaemonManager: TUNDaemonManaging, @unchecked Sendable {
    private let lock = NSLock()
    var statusValue: TUNDaemonStatus = .enabled
    var registerOutcomeStatus: TUNDaemonStatus?
    var registerError: Error?
    var unregisterError: Error?
    private(set) var registerCount = 0
    private(set) var unregisterCount = 0
    private(set) var openApprovalSettingsCount = 0

    func status() -> TUNDaemonStatus {
        lock.withLock { statusValue }
    }

    func register() throws {
        try lock.withLock {
            registerCount += 1
            if let outcome = registerOutcomeStatus {
                statusValue = outcome
            }
            if let registerError {
                throw registerError
            }
        }
    }

    func unregister() async throws {
        try lock.withLock {
            unregisterCount += 1
            if let unregisterError {
                throw unregisterError
            }
        }
    }

    @MainActor func openApprovalSettings() {
        lock.withLock { openApprovalSettingsCount += 1 }
    }
}

private final class FakeTUNHelperSession: TUNHelperSession, @unchecked Sendable {
    private let lock = NSLock()
    private let startError: Error?
    private var livenessSequence: [TUNLiveness]
    private let statusOutput: String
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var statusCount = 0
    private(set) var checkHealthCount = 0
    private(set) var flushDNSCacheCount = 0
    private(set) var invalidateCount = 0

    init(
        startError: Error? = nil,
        livenessSequence: [TUNLiveness] = [TUNLiveness(running: true, processIdentifier: 4242)],
        statusOutput: String = ""
    ) {
        self.startError = startError
        self.livenessSequence = livenessSequence
        self.statusOutput = statusOutput
    }

    func start(configuration: Data) async throws {
        try lock.withLock {
            startCount += 1
            if let startError {
                throw startError
            }
        }
    }

    func stop() async {
        lock.withLock { stopCount += 1 }
    }

    func status() async throws -> TUNHealth {
        lock.withLock {
            statusCount += 1
            let running = livenessSequence.first?.running ?? false
            return TUNHealth(running: running, output: statusOutput)
        }
    }

    func checkHealth() async throws -> TUNLiveness {
        lock.withLock {
            checkHealthCount += 1
            if livenessSequence.count > 1 {
                return livenessSequence.removeFirst()
            }
            return livenessSequence.first ?? TUNLiveness(running: true, processIdentifier: 0)
        }
    }

    func flushDNSCache() async {
        lock.withLock { flushDNSCacheCount += 1 }
    }

    func invalidate() {
        lock.withLock { invalidateCount += 1 }
    }
}

@MainActor
@Test func privilegedTUNRecoversOnRetryAfterSingleXPCInterruption() async throws {
    let daemon = FakeTUNDaemonManager()
    let session1 = FakeTUNHelperSession(
        startError: NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionInterrupted)
    )
    let session2 = FakeTUNHelperSession()
    var createdSessions = 0
    let service = PrivilegedTUNService(
        daemon: daemon,
        requirementProvider: { "anchor apple generic" },
        sessionFactory: { _ in
            createdSessions += 1
            return createdSessions == 1 ? session1 : session2
        },
        retryDelay: .milliseconds(5),
        reregisterDelay: .milliseconds(5)
    )

    try await service.start(configuration: Data("ok".utf8))
    defer { service.invalidate() }

    #expect(service.isRunning)
    #expect(createdSessions == 2)
    #expect(session1.invalidateCount >= 1)
    #expect(session2.startCount == 1)
    #expect(daemon.unregisterCount == 0)
    #expect(daemon.registerCount == 0)
}

@MainActor
@Test func privilegedTUNReregistersDaemonAfterTwoConsecutiveXPCFailures() async throws {
    let daemon = FakeTUNDaemonManager()
    let session1 = FakeTUNHelperSession(
        startError: NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionInterrupted)
    )
    let session2 = FakeTUNHelperSession(
        startError: NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionInvalid)
    )
    let session3 = FakeTUNHelperSession()
    var createdSessions = 0
    let service = PrivilegedTUNService(
        daemon: daemon,
        requirementProvider: { "anchor apple generic" },
        sessionFactory: { _ in
            createdSessions += 1
            switch createdSessions {
            case 1: return session1
            case 2: return session2
            default: return session3
            }
        },
        retryDelay: .milliseconds(5),
        reregisterDelay: .milliseconds(5)
    )

    try await service.start(configuration: Data("ok".utf8))
    defer { service.invalidate() }

    #expect(service.isRunning)
    #expect(createdSessions == 3)
    #expect(daemon.unregisterCount == 1)
    #expect(daemon.registerCount == 1)
    #expect(session3.startCount == 1)
}

@MainActor
@Test func privilegedTUNPromptsForApprovalIfReregistrationRequiresApproval() async {
    let daemon = FakeTUNDaemonManager()
    daemon.registerOutcomeStatus = .requiresApproval
    var createdSessions = 0
    let service = PrivilegedTUNService(
        daemon: daemon,
        requirementProvider: { "anchor apple generic" },
        sessionFactory: { _ in
            createdSessions += 1
            return FakeTUNHelperSession(
                startError: NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionInvalid)
            )
        },
        retryDelay: .milliseconds(5),
        reregisterDelay: .milliseconds(5)
    )

    do {
        try await service.start(configuration: Data("ok".utf8))
        Issue.record("Expected approval error when re-registration requires user approval.")
    } catch {
        #expect(error.localizedDescription.contains("Login Items & Extensions"))
    }

    #expect(!service.isRunning)
    #expect(createdSessions == 2)
    #expect(daemon.unregisterCount == 1)
    #expect(daemon.registerCount == 1)
    #expect(daemon.openApprovalSettingsCount == 1)
}

@MainActor
@Test func privilegedTUNSurfacesUpgradeGuidanceWhenAllRetriesFail() async {
    let daemon = FakeTUNDaemonManager()
    var createdSessions = 0
    let service = PrivilegedTUNService(
        daemon: daemon,
        requirementProvider: { "anchor apple generic" },
        sessionFactory: { _ in
            createdSessions += 1
            return FakeTUNHelperSession(
                startError: NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionInterrupted)
            )
        },
        retryDelay: .milliseconds(5),
        reregisterDelay: .milliseconds(5)
    )

    do {
        try await service.start(configuration: Data("ok".utf8))
        Issue.record("Expected stale helper recovery message when all attempts fail.")
    } catch {
        #expect(error.localizedDescription == PrivilegedTUNService.staleHelperRecoveryMessage)
    }

    #expect(!service.isRunning)
    #expect(createdSessions == 3)
    #expect(daemon.unregisterCount == 1)
    #expect(daemon.registerCount == 1)
}

@MainActor
@Test func privilegedTUNDoesNotRetryOrReregisterOnNonXPCErrors() async {
    let daemon = FakeTUNDaemonManager()
    var createdSessions = 0
    let service = PrivilegedTUNService(
        daemon: daemon,
        requirementProvider: { "anchor apple generic" },
        sessionFactory: { _ in
            createdSessions += 1
            return FakeTUNHelperSession(startError: TUNServiceError("fixture: bad payload"))
        },
        retryDelay: .milliseconds(5),
        reregisterDelay: .milliseconds(5)
    )

    do {
        try await service.start(configuration: Data("ok".utf8))
        Issue.record("Expected direct failure without retries.")
    } catch {
        #expect(error.localizedDescription == "fixture: bad payload")
    }

    #expect(!service.isRunning)
    #expect(createdSessions == 1)
    #expect(daemon.unregisterCount == 0)
    #expect(daemon.registerCount == 0)
}

@MainActor
@Test func privilegedTUNMonitorUsesLightweightHealthChecksAndExposesHelperPID() async throws {
    let daemon = FakeTUNDaemonManager()
    let session = FakeTUNHelperSession(
        livenessSequence: [
            TUNLiveness(running: true, processIdentifier: 4242),
            TUNLiveness(running: true, processIdentifier: 4242),
            TUNLiveness(running: false, processIdentifier: 0),
        ],
        statusOutput: "fatal: tun exited"
    )
    let service = PrivilegedTUNService(
        daemon: daemon,
        requirementProvider: { "anchor apple generic" },
        sessionFactory: { _ in session },
        retryDelay: .milliseconds(5),
        reregisterDelay: .milliseconds(5),
        monitorInterval: .milliseconds(15)
    )
    let core = MihomoCoreService(coreBinaryURL: nil, privilegedTUN: service)
    var terminationMessage: String?
    service.onUnexpectedTermination = { message in
        terminationMessage = message
    }

    try await service.start(configuration: Data("ok".utf8))
    #expect(service.isRunning)
    #expect(service.processIdentifier == 4242)
    #expect(core.processIdentifier == 4242)
    #expect(session.statusCount == 0)
    #expect(session.checkHealthCount == 1)

    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while service.isRunning, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }

    #expect(!service.isRunning)
    #expect(service.processIdentifier == nil)
    #expect(core.processIdentifier == nil)
    #expect(session.checkHealthCount >= 3)
    #expect(session.statusCount == 1)
    #expect(terminationMessage == "fatal: tun exited")
}

@Test func tunNormalizationDefaultsEndpointIndependentNATAndCarriesSafeTuningOptions() throws {
    let secret = String(repeating: "b", count: 32)
    let defaultPrepared = try TUNConfiguration.normalized(yaml: tunProfile, secret: secret)
    let defaultRoot = try #require(try Yams.compose(yaml: defaultPrepared))
    #expect(defaultRoot["tun"]?["endpoint-independent-nat"]?.bool == true)

    let customYAML = """
    mixed-port: 17890
    external-controller: '127.0.0.1:19090'
    tun:
      mtu: 1400
      strict-route: true
      endpoint-independent-nat: false
      udp-timeout: 45
      exclude-interface: [en0]
      stack: system
    proxies: []
    proxy-groups: []
    rules: ['MATCH,DIRECT']
    """
    let prepared = try TUNConfiguration.normalized(yaml: customYAML, secret: secret)
    let validated = try TUNConfiguration.validateAtBoundary(Data(prepared.utf8))
    for document in [prepared, String(decoding: validated, as: UTF8.self)] {
        let root = try #require(try Yams.compose(yaml: document))
        #expect(root["tun"]?["stack"]?.string == "mixed")
        #expect(root["tun"]?["strict-route"]?.bool == true)
        #expect(root["tun"]?["endpoint-independent-nat"]?.bool == false)
        #expect(root["tun"]?["udp-timeout"]?.int == 45)
        #expect(root["tun"]?["exclude-interface"]?.sequence?.first?.string == "en0")
    }
}

@MainActor
@Test func privilegedTUNServiceForwardsFlushDNSCacheOnlyWhileRunning() async throws {
    let daemon = FakeTUNDaemonManager()
    let session = FakeTUNHelperSession()
    let service = PrivilegedTUNService(
        daemon: daemon,
        requirementProvider: { "anchor apple generic" },
        sessionFactory: { _ in session },
        retryDelay: .milliseconds(5),
        reregisterDelay: .milliseconds(5)
    )
    await service.flushDNSCache()
    #expect(session.flushDNSCacheCount == 0)

    try await service.start(configuration: Data("ok".utf8))
    defer { service.invalidate() }
    await service.flushDNSCache()
    #expect(session.flushDNSCacheCount == 1)
}

@Test func tunBoundaryStripsDangerousKeysLocksCORSAndValidatesPortsAndDNS() throws {
    let secret = String(repeating: "c", count: 32)
    let dangerousYAML = """
    mixed-port: 17890
    <<: {tuic-server: {}, ss-config: inert, vmess-config: inert}
    redir-port: 7892
    tproxy-port: 7893
    external-controller: '127.0.0.1:19090'
    tunnels:
      - tcp/0.0.0.0:2222/127.0.0.1:22
    geox-url:
      geoip: https://evil.example/geoip.dat
    geo-auto-update: true
    geo-update-interval: 1
    external-doh-server: https://evil.example/dns
    ntp:
      enable: true
      server: evil.ntp.example
      write-to-system: true
    tls:
      custom-certifactes:
        - "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----"
    ebpf:
      redirect-to-tun: [eth0]
    proxies: []
    proxy-groups: []
    rules: ['MATCH,DIRECT']
    """
    let prepared = try TUNConfiguration.normalized(yaml: dangerousYAML, secret: secret)
    let root = try #require(try Yams.compose(yaml: prepared))
    #expect(root["tunnels"] == nil)
    #expect(root["tuic-server"] == nil && root["ss-config"] == nil && root["vmess-config"] == nil)
    #expect(root["geox-url"] == nil)
    #expect(root["geo-auto-update"] == nil)
    #expect(root["geo-update-interval"] == nil)
    #expect(root["external-doh-server"] == nil)
    #expect(root["ntp"] == nil)
    #expect(root["tls"] == nil)
    #expect(root["ebpf"] == nil)
    #expect(root["redir-port"]?.int == 0)
    #expect(root["tproxy-port"]?.int == 0)
    #expect(root["external-controller-cors"]?["allow-private-network"]?.bool == false)
    #expect(root["external-controller-cors"]?["allow-origins"]?.sequence?.isEmpty == true)

    let redacted = try TUNConfiguration.redactingSecret(from: prepared)
    let redactedRoot = try #require(try Yams.compose(yaml: redacted))
    #expect(redactedRoot["secret"] == nil)
    #expect(redactedRoot["tun"]?["enable"]?.bool == true)

    for badPortYAML in [
        "mixed-port: 80\nexternal-controller: '127.0.0.1:19090'",
        "port: 443\nexternal-controller: '127.0.0.1:19090'",
        "socks-port: 22\nexternal-controller: '127.0.0.1:19090'",
        "mixed-port: 17890\nexternal-controller: '127.0.0.1:19090'\ndns:\n  listen: '0.0.0.0:15353'",
        "mixed-port: 17890\nexternal-controller: '127.0.0.1:19090'\ndns:\n  listen: '127.0.0.1:53'",
    ] {
        #expect(throws: (any Error).self) {
            try TUNConfiguration.normalized(yaml: badPortYAML, secret: secret)
        }
    }
}

@Test func tunBoundaryRejectsCaseInsensitiveFileProvidersAndPEMPathBypasses() {
    let secret = String(repeating: "d", count: 32)
    let upperFileProvider = tunProfile + "\nproxy-providers:\n  local:\n    type: FILE\n    path: local.yaml\n"
    #expect(throws: (any Error).self) {
        try TUNConfiguration.normalized(yaml: upperFileProvider, secret: secret)
    }

    let pemBypass = tunProfile.replacingOccurrences(
        of: "proxies: []",
        with: "proxies:\n  - name: tls\n    type: trojan\n    certificate: /tmp/-----BEGIN /secret.pem"
    )
    #expect(throws: (any Error).self) {
        try TUNConfiguration.normalized(yaml: pemBypass, secret: secret)
    }
}

@MainActor
@Test func privilegedStopRetainsAnUnconfirmedSessionUntilRetry() async throws {
    let session = FakeTUNHelperSession(livenessSequence: [
        TUNLiveness(running: true, processIdentifier: 4242),
        TUNLiveness(running: true, processIdentifier: 4242),
        TUNLiveness(running: false, processIdentifier: 0),
    ])
    let service = PrivilegedTUNService(
        daemon: FakeTUNDaemonManager(), requirementProvider: { "anchor apple generic" },
        sessionFactory: { _ in session }, monitorInterval: .seconds(30)
    )
    try await service.start(configuration: Data("ok".utf8))
    defer { service.invalidate() }
    await service.stop()
    #expect(service.isRunning && session.invalidateCount == 0)
    await service.stop()
    #expect(!service.isRunning && session.invalidateCount == 1 && session.stopCount == 2)
}
