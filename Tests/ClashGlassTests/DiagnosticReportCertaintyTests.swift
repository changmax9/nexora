import Darwin
import Foundation
import NexoraTUNSupport
import Testing
@testable import ClashGlassCore

@Test(arguments: [429, 503])
func diagnosticReportTreatsServiceHTTPFailuresAsLimitedEvidence(status: Int) throws {
    let report = NetworkDiagnosticEngine.report(snapshot: certaintySnapshot(
        egress: .unavailable,
        externalIP: "Unavailable",
        endpoints: [certaintyEndpoint(status: status, reachable: false)]
    ))

    // An IP lookup and its HTTP probe can both fail on the same service. They
    // must not combine into a claim that the machine has no internet access.
    #expect(report.severity == .warning)
    let probe = try #require(report.findings.first { $0.title == "External probes" })
    #expect(probe.severity == .warning)
    #expect(probe.detail.contains("HTTP \(status)"))
    #expect(!report.summary.localizedCaseInsensitiveContains("blocking"))
    #expect(!report.suggestedAction.localizedCaseInsensitiveContains("restart"))
}

@Test func diagnosticReportPreservesASuccessfulProbeAlongsideARateLimit() {
    let report = NetworkDiagnosticEngine.report(snapshot: certaintySnapshot(endpoints: [
        certaintyEndpoint(status: 429, reachable: false),
        certaintyEndpoint(status: 200, reachable: true),
    ]))
    #expect(report.severity == .warning)
    #expect(report.copyText.contains("HTTP 200"))
    #expect(report.copyText.contains("HTTP 429"))
}

@Test func diagnosticReportStillFlagsATransportFailure() throws {
    let report = NetworkDiagnosticEngine.report(snapshot: certaintySnapshot(endpoints: [
        certaintyEndpoint(status: nil, reachable: false),
    ]))
    let probe = try #require(report.findings.first { $0.title == "External probes" })
    #expect(probe.severity == .critical)
    #expect(report.severity == .critical)
}

@Test func diagnosticReportDoesNotTreatMissingExitMetadataAsABlockingProbe() {
    let report = NetworkDiagnosticEngine.report(snapshot: certaintySnapshot(
        egress: .unavailable, externalIP: "Unavailable"
    ))
    #expect(report.severity == .warning)
    #expect(report.findings.first { $0.title == "Exit lookup failed" }?.severity == .warning)
}

@Test func diagnosticReportDoesNotBlameAnotherVPNForItsOwnTUNSetting() {
    let report = NetworkDiagnosticEngine.report(snapshot: certaintySnapshot(
        tun: true, activeSystemTunnel: true, egress: .systemTunnel
    ))
    #expect(report.summary.contains("Nexora TUN"))
    #expect(!report.copyText.localizedCaseInsensitiveContains("overriding"))
    #expect(!report.suggestedAction.localizedCaseInsensitiveContains("other VPN"))
    #expect(!report.suggestedAction.localizedCaseInsensitiveContains("turn off"))
    #expect(report.findings.contains { $0.title.contains("utun") })
}

@Test func diagnosticReportDoesNotInferTunnelOwnershipFromARoute() {
    let report = NetworkDiagnosticEngine.report(snapshot: certaintySnapshot(
        activeSystemTunnel: true, egress: .systemTunnel
    ))
    #expect(report.summary.contains("unverified"))
    #expect(!report.copyText.localizedCaseInsensitiveContains("overriding"))
    #expect(!report.suggestedAction.localizedCaseInsensitiveContains("turn off"))
}

@Test(arguments: [true, false])
func diagnosticReportDoesNotInventPortConflictsWhenAPIDIsUnknown(corePIDKnown: Bool) throws {
    let report = NetworkDiagnosticEngine.report(snapshot: certaintySnapshot(
        started: false,
        egress: .direct,
        ports: [.init(
            label: "HTTP Proxy", port: 7890, isListening: true,
            ownerName: corePIDKnown ? nil : "mihomo",
            ownerPID: corePIDKnown ? nil : 99
        )],
        corePID: corePIDKnown ? 42 : nil
    ))
    let port = try #require(report.findings.first { $0.title == "HTTP Proxy :7890" })
    #expect(port.severity == .warning)
    #expect(port.detail.localizedCaseInsensitiveContains("could not be verified"))
    #expect(!report.summary.localizedCaseInsensitiveContains("another process"))
    #expect(!port.detail.contains("No listener"))
}

@Test func diagnosticReportKeepsKnownPortOwnershipConflictsCritical() throws {
    let report = NetworkDiagnosticEngine.report(snapshot: certaintySnapshot(ports: [
        .init(label: "HTTP Proxy", port: 7890, isListening: true, ownerName: "mihomo", ownerPID: 99),
    ]))
    let port = try #require(report.findings.first { $0.title == "HTTP Proxy :7890" })
    #expect(report.severity == .critical)
    #expect(port.severity == .critical)
    #expect(report.copyText.contains("pid 99"))
    #expect(report.copyText.contains("corePID=42"))
}

private func certaintySnapshot(
    started: Bool = true,
    tun: Bool = false,
    activeSystemTunnel: Bool = false,
    egress: NetworkEgressKind = .proxy,
    externalIP: String = "203.0.113.10",
    ports: [NetworkPortCheck] = [
        .init(label: "HTTP Proxy", port: 7890, isListening: true, ownerName: "mihomo", ownerPID: 42),
    ],
    corePID: Int? = 42,
    endpoints: [NetworkEndpointCheck] = []
) -> NetworkDiagnosticSnapshot {
    NetworkDiagnosticSnapshot(
        isStarted: started, isSystemProxyEnabled: started, isTunEnabled: tun,
        activeSystemTunnel: activeSystemTunnel, egressKind: egress,
        externalIP: externalIP, countryCode: "US", countryName: "United States",
        intranetIP: "192.0.2.10", httpPort: 7890, socksPort: 7891,
        selectedMode: .rule, selectedProfile: "Fixture",
        portChecks: ports, endpointChecks: endpoints, coreProcessID: corePID
    )
}

private func certaintyEndpoint(status: Int?, reachable: Bool) -> NetworkEndpointCheck {
    NetworkEndpointCheck(
        name: "Fixture \(status ?? 0)",
        url: URL(string: "https://example.com/\(status ?? 0)")!,
        isReachable: reachable, statusCode: status,
        latencyMilliseconds: status == nil ? nil : 100,
        errorMessage: status == nil ? "Timed out" : nil
    )
}

@Test func diagnosticReportTreatsUtunRouteConsistentWithActiveTUNAndProxyEgressAsHealthy() throws {
    let report = NetworkDiagnosticEngine.report(snapshot: certaintySnapshot(
        started: true,
        tun: true,
        activeSystemTunnel: true,
        egress: .proxy,
        ports: [
            .init(label: "HTTP Proxy", port: 7890, isListening: true, ownerName: "mihomo", ownerPID: 42),
            .init(label: "Socks Proxy", port: 7890, isListening: true, ownerName: "mihomo", ownerPID: 42),
            .init(label: "Controller", port: 9090, isListening: true, ownerName: "mihomo", ownerPID: 42),
        ],
        corePID: 42
    ))
    let utun = try #require(report.findings.first { $0.title.contains("utun") })
    #expect(utun.severity == .healthy)
    #expect(utun.detail.localizedCaseInsensitiveContains("consistent with active Nexora TUN"))
    #expect(utun.detail.localizedCaseInsensitiveContains("does not independently verify"))
    #expect(report.severity == .healthy)
    #expect(report.summary == "Nexora proxy egress is active.")
}

@Test func helperVerificationOnlyFillsMissingOwnershipAndPreservesConflicts() {
    let checks = [
        NetworkPortCheck(label: "HTTP Proxy", port: 7890, isListening: true, ownerName: nil, ownerPID: nil),
        NetworkPortCheck(label: "Socks Proxy", port: 7891, isListening: false, ownerName: nil, ownerPID: nil),
        NetworkPortCheck(label: "Controller", port: 9090, isListening: true, ownerName: "other", ownerPID: 99),
    ]
    let merged = NetworkPortProbe.applyingHelperVerification(
        to: checks,
        verifiedPorts: [7890, 7891, 9090],
        coreProcessID: 42
    )
    #expect(merged[0].isListening && merged[0].ownerName == "mihomo" && merged[0].ownerPID == 42)
    #expect(merged[1].isListening && merged[1].ownerName == "mihomo" && merged[1].ownerPID == 42)
    #expect(merged[2].isListening && merged[2].ownerName == "other" && merged[2].ownerPID == 99)

    let unchanged = NetworkPortProbe.applyingHelperVerification(
        to: checks,
        verifiedPorts: [7890],
        coreProcessID: nil
    )
    #expect(unchanged == checks)
}

@Test func tunListeningPortInspectorSanitizesAndMatchesOwnLoopbackSocket() throws {
    let invalidAndExcess = [0, -1, 70_000, 7890, 7890] + Array(8000...8025)
    let sanitized = TUNListeningPortInspector.sanitizedPorts(invalidAndExcess)
    #expect(sanitized.count == TUNListeningPortInspector.maximumQueryPorts)
    #expect(sanitized.first == 7890)
    #expect(sanitized.allSatisfy { (1...65_535).contains($0) })
    #expect(TUNListeningPortInspector.decodePorts(TUNListeningPortInspector.encodePorts(sanitized)) == sanitized)
    #expect(TUNListeningPortInspector.decodePorts(Data([0x1E])).isEmpty)
    #expect(TUNListeningPortInspector.decodePorts(Data(repeating: 0x01, count: TUNListeningPortInspector.maximumQueryPorts * 2 + 2)).isEmpty)

    let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    try #require(listenFD >= 0)
    defer { Darwin.close(listenFD) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
    address.sin_port = 0
    let bindStatus = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    try #require(bindStatus == 0)
    try #require(Darwin.listen(listenFD, 1) == 0)

    var bound = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameStatus = withUnsafeMutablePointer(to: &bound) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.getsockname(listenFD, $0, &length)
        }
    }
    try #require(nameStatus == 0)
    let listeningPort = Int(UInt16(bigEndian: bound.sin_port))

    let closedFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    try #require(closedFD >= 0)
    var closedAddress = address
    _ = withUnsafePointer(to: &closedAddress) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(closedFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    var closedBound = sockaddr_in()
    var closedLength = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &closedBound) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.getsockname(closedFD, $0, &closedLength)
        }
    }
    let closedPort = Int(UInt16(bigEndian: closedBound.sin_port))
    Darwin.close(closedFD)

    let matched = TUNListeningPortInspector.listeningTCPPorts(
        pid: getpid(),
        matching: [listeningPort, closedPort]
    )
    #expect(matched == [listeningPort])
}

@Test func diagnosticReportLocalizesFindingsAndRebuildsOnLanguageChange() async throws {
    let snapshot = certaintySnapshot(
        started: true,
        tun: true,
        activeSystemTunnel: true,
        egress: .proxy,
        ports: [
            .init(label: "HTTP Proxy", port: 7890, isListening: true, ownerName: nil, ownerPID: nil),
            .init(label: "Controller", port: 9090, isListening: true, ownerName: "mihomo", ownerPID: 42),
        ],
        corePID: 42
    )
    let zhReport = NetworkDiagnosticEngine.report(snapshot: snapshot, language: .simplifiedChinese)
    #expect(zhReport.severity == .warning)
    #expect(zhReport.findings.contains { $0.title == "检测到宽泛 utun 路由" && $0.severity == .healthy })
    let zhHTTP = try #require(zhReport.findings.first { $0.portCheckID == "HTTP Proxy:7890" })
    #expect(zhHTTP.title == "HTTP 代理 :7890")
    #expect(zhHTTP.detail.contains("监听归属暂不可用"))
    let zhController = try #require(zhReport.findings.first { $0.portCheckID == "Controller:9090" })
    #expect(zhController.title == "控制器 :9090")
    #expect(zhController.detail == "mihomo PID 42")

    let brief = NetworkDiagnosticBrief.make(
        report: zhReport,
        totalChecks: 8,
        egressTitle: AppLanguage.simplifiedChinese.text(.proxyEgress),
        profileTitle: "Los Angeles",
        language: .simplifiedChinese
    )
    #expect(brief.headline == "路由需要处理")
    #expect(brief.detail == "HTTP 代理 :7890 · 8 项检查")

    await MainActor.run {
        let store = DiagnosticsStore(service: DiagnosticExplanationService())
        store.publish(snapshot, hasSystemProxyError: false, language: .english)
        #expect(store.networkDiagnosticReport.findings.contains { $0.title == "HTTP Proxy :7890" })
        store.changeLanguage(.simplifiedChinese)
        #expect(store.networkDiagnosticReport.findings.contains { $0.title == "HTTP 代理 :7890" })
    }
}
