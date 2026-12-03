import Foundation
import Synchronization
import Testing
@testable import ClashGlassCore

@Test(arguments: [false, true])
func networkDoctorRecognizesItsOwnListenersWithOrWithoutVPN(isStarted: Bool) {
    let report = NetworkDiagnosticEngine.report(snapshot: ownershipSnapshot(
        isStarted: isStarted,
        checks: [.init(label: "HTTP Proxy", port: 7890, isListening: true, ownerName: "mihomo", ownerPID: 42)]
    ))
    #expect(report.severity == .healthy)
    #expect(report.findings.first(where: { $0.title == "HTTP Proxy :7890" })?.severity == .healthy)
    #expect(report.copyText.contains("corePID=42"))
    if !isStarted { #expect(report.copyText.contains("controller-only")) }
}

@Test(arguments: [false, true])
func networkDoctorDoesNotTrustAnotherMihomoProcess(isStarted: Bool) {
    let report = NetworkDiagnosticEngine.report(snapshot: ownershipSnapshot(
        isStarted: isStarted,
        checks: [.init(label: "HTTP Proxy", port: 7890, isListening: true, ownerName: "mihomo", ownerPID: 99)]
    ))
    #expect(report.severity == (isStarted ? .critical : .warning))
    if !isStarted {
        #expect(report.summary.contains("Another process"))
        #expect(!report.suggestedAction.contains("No Nexora route conflict"))
    }
}

@Test func networkDoctorRequiresTheControllerOnlyCoresExpectedListeners() {
    let report = NetworkDiagnosticEngine.report(snapshot: ownershipSnapshot(
        isStarted: false,
        checks: [.init(label: "Controller", port: 9090, isListening: false)]
    ))
    #expect(report.severity == .critical)
    #expect(report.findings.first(where: { $0.title == "Controller :9090" })?.severity == .critical)
}

@MainActor
@Test(arguments: [false, true])
func simultaneousNetworkDiagnosesDoNotPublishStaleOrDuplicateProbes(changeRouteDuringProbe: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let executable = directory.appendingPathComponent("fake-curl")
    try """
    #!/bin/sh
    echo '{"success":true,"ip":"203.0.113.1","country_code":"US","country":"United States"}'
    """.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let calls = Mutex(0)
    let probeStarted = AsyncStream<Void>.makeStream()
    let resumeProbe = AsyncStream<Void>.makeStream()
    let store = AppStore(
        profileRepository: ManagedProfileRepository(rootURL: directory.appendingPathComponent("Managed")),
        networkIdentityService: NetworkIdentityService(
            directFetcher: DirectNetworkIdentityFetcher(executableURL: executable),
            systemTunnelDetector: { false }
        ),
        networkPortProbe: { targets in
            let isFirst = calls.withLock { count in
                count += 1
                return count == 1
            }
            if isFirst {
                probeStarted.continuation.yield(())
                var resume = resumeProbe.stream.makeAsyncIterator()
                _ = await resume.next()
            }
            return targets.map { .init(label: $0.label, port: $0.port, isListening: false) }
        },
        networkDNSProbe: { _ in [] }, networkEndpointProbe: { _ in [] }
    )
    let first = Task {
        defer { probeStarted.continuation.finish() }
        await store.runNetworkDiagnosis()
    }
    var started = probeStarted.stream.makeAsyncIterator()
    let didStart = await started.next() != nil
    try #require(didStart)
    #expect(store.isRunningNetworkDiagnosis)
    await store.runNetworkDiagnosis()
    #expect(store.isRunningNetworkDiagnosis)
    if changeRouteDuringProbe {
        store.selectedMode = .global
    }
    resumeProbe.continuation.finish()
    await first.value
    #expect(!store.isRunningNetworkDiagnosis)
    #expect(calls.withLock { $0 } == 1)
    if changeRouteDuringProbe {
        #expect(store.networkDiagnosticReport == .placeholder)
        #expect(store.networkDiagnosticReportDate == nil)
        #expect(store.networkPortChecks.isEmpty)
    } else {
        #expect(store.networkDiagnosticReport.severity == .healthy)
        #expect(store.networkDiagnosticReportDate != nil)
        store.externalIP = "Unavailable"
        #expect(store.networkDiagnosticReport == .placeholder)
        #expect(store.networkDiagnosticReportDate == nil)
        #expect(store.networkPortChecks.isEmpty)
    }
}

private func ownershipSnapshot(isStarted: Bool, checks: [NetworkPortCheck]) -> NetworkDiagnosticSnapshot {
    NetworkDiagnosticSnapshot(
        isStarted: isStarted, isSystemProxyEnabled: isStarted, isTunEnabled: false,
        activeSystemTunnel: false, egressKind: isStarted ? .proxy : .direct,
        externalIP: "203.0.113.1", countryCode: "US", countryName: "United States",
        intranetIP: "192.168.1.2", httpPort: 7890, socksPort: 7891,
        selectedMode: .rule, selectedProfile: "Local",
        portChecks: checks, coreProcessID: 42
    )
}
