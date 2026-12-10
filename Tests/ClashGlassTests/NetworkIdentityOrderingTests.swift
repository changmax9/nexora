import Foundation
import Synchronization
import Testing
@testable import ClashGlassCore

@MainActor
@Test func newerIdentityRefreshWinsAndKeepsTheLastSnapshotWhileLoading() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("fake-curl")
    try """
    #!/bin/sh
    echo '{"success":true,"ip":"203.0.113.42","country_code":"JP","country":"Japan"}'
    """.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let gate = IdentityOrderingGate()
    defer { gate.release.signal() }
    let store = AppStore(
        profileRepository: ManagedProfileRepository(rootURL: directory.appendingPathComponent("Profiles")),
        networkIdentityService: NetworkIdentityService(
            directFetcher: DirectNetworkIdentityFetcher(executableURL: executable),
            systemTunnelDetector: { gate.detect() }
        )
    )
    store.externalIP = "198.51.100.1"
    store.networkCountryCode = "US"
    store.networkEgressKind = .direct
    let older = Task { await store.refreshNetworkIdentity() }
    await gate.waitUntilStarted()
    #expect(store.isRefreshingNetworkIdentity)
    #expect(store.externalIP == "198.51.100.1")
    #expect(store.networkCountryCode == "US")

    await store.refreshNetworkIdentity()
    #expect(store.externalIP == "203.0.113.42")
    #expect(store.networkEgressKind == .direct)
    gate.release.signal()
    await older.value
    // The older detector returns a tunnel, but must not overwrite the newer result.
    #expect(store.networkEgressKind == .direct)
    #expect(!store.isRefreshingNetworkIdentity)
}

private final class IdentityOrderingGate: Sendable {
    let calls = Mutex(0)
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)

    func waitUntilStarted() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                _ = self.started.wait(timeout: .now() + 10)
                continuation.resume()
            }
        }
    }

    func detect() -> Bool {
        let first = calls.withLock { count in
            count += 1
            return count == 1
        }
        guard first else { return false }
        started.signal()
        _ = release.wait(timeout: .now() + 10)
        return true
    }
}

@MainActor
@Test func rateLimitedLookupPreservesConfirmedEgressAndDiagnosisAndPanelHasCooldown() async throws {
    let clock = Mutex(Date())
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    var service = NetworkIdentityService(
        endpoint: URL(string: "https://location.invalid/")!,
        ipv4Endpoint: URL(string: "https://address.invalid/")!,
        directFetcher: DirectNetworkIdentityFetcher(executableURL: URL(fileURLWithPath: "/usr/bin/false")),
        systemTunnelDetector: { false }
    )
    service.proxySessionConfiguration = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RateLimitedIdentityProtocol.self]
        return config
    }
    let store = AppStore(profileRepository: ManagedProfileRepository(rootURL: directory),
                         networkIdentityService: service, networkPortProbe: { _ in [] },
                         networkDNSProbe: { _ in [] }, networkEndpointProbe: { _ in [] },
                         nowProvider: { clock.withLock { $0 } })
    store.isStarted = true
    await store.runNetworkDiagnosis()
    let date = try #require(store.networkDiagnosticReportDate)
    #expect(store.networkEgressKind == .proxy)
    await store.refreshNetworkIdentityIfNeeded()
    #expect(RateLimitedIdentityProtocol.requests.withLock { $0 } == 2)
    clock.withLock { $0.addTimeInterval(61) }
    await store.refreshNetworkIdentityIfNeeded()
    #expect(RateLimitedIdentityProtocol.requests.withLock { $0 } == 4)
    #expect(store.externalIP == "203.0.113.42")
    #expect(store.networkEgressKind == .proxy)
    #expect(store.networkDiagnosticReportDate == date)
    #expect(!store.isDiagnosticExplanationStale)
    store.selectedMode = .global
    await store.refreshNetworkIdentity()
    #expect(store.networkEgressKind == .unavailable)
}

private final class RateLimitedIdentityProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex(0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let count = Self.requests.withLock { count in count += 1; return count }
        let status = request.url?.host == "location.invalid" && count > 2 ? 429 : 200
        let body = request.url?.host == "address.invalid" ? #"{"ip":"203.0.113.42"}"#
            : #"{"success":true,"ip":"203.0.113.42","country_code":"JP","country":"Japan"}"#
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                            httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Test func networkIdentityServiceFallsBackToSecondaryProviderOnRateLimit() async throws {
    #expect(
        NetworkIdentityService.lookupURL(
            for: URL(string: "https://ipwho.is/")!,
            ipv4: "198.51.100.8"
        ).absoluteString == "https://ipwho.is/198.51.100.8"
    )
    #expect(
        NetworkIdentityService.lookupURL(
            for: URL(string: "https://get.geojs.io/v1/ip/geo.json")!,
            ipv4: "198.51.100.8"
        ).absoluteString == "https://get.geojs.io/v1/ip/geo/198.51.100.8.json"
    )
    FallbackIdentityProtocol.requestedHosts.withLock { $0.removeAll() }
    var service = NetworkIdentityService(
        endpoint: URL(string: "https://primary.invalid/")!,
        fallbackEndpoints: [URL(string: "https://fallback.invalid/geoip")!],
        ipv4Endpoint: URL(string: "https://ipv4.invalid/")!,
        directFetcher: DirectNetworkIdentityFetcher(executableURL: URL(fileURLWithPath: "/usr/bin/false")),
        systemTunnelDetector: { false }
    )
    service.proxySessionConfiguration = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FallbackIdentityProtocol.self]
        return config
    }

    let identity = try await service.fetchViaProxy(host: "127.0.0.1", port: 7890)
    #expect(identity == NetworkIdentity(ip: "198.51.100.8", countryCode: "US", countryName: "United States"))
    #expect(FallbackIdentityProtocol.requestedHosts.withLock { $0 } == [
        "ipv4.invalid", "primary.invalid", "fallback.invalid"
    ])
}

private final class FallbackIdentityProtocol: URLProtocol, @unchecked Sendable {
    static let requestedHosts = Mutex<[String]>([])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url?.host ?? ""
        Self.requestedHosts.withLock { $0.append(host) }
        let status: Int
        let body: String
        switch host {
        case "ipv4.invalid":
            status = 200
            body = #"{"ip":"198.51.100.8"}"#
        case "primary.invalid":
            status = 429
            body = #"{"success":false,"message":"rate limited"}"#
        default:
            status = 200
            body = #"{"ip":"198.51.100.8","country_code":"US","country":"United States"}"#
        }
        client?.urlProtocol(
            self,
            didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
