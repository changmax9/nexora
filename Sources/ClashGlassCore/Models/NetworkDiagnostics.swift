import Darwin
import Foundation
import Synchronization

public enum NetworkDiagnosticSeverity: String, Equatable, Sendable {
    case healthy
    case warning
    case critical

    var symbol: String {
        switch self {
        case .healthy: "checkmark.seal.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .critical: "xmark.octagon.fill"
        }
    }
}

public struct NetworkDiagnosticSnapshot: Equatable, Sendable {
    public let isStarted: Bool
    public let isSystemProxyEnabled: Bool
    public let isTunEnabled: Bool
    public let activeSystemTunnel: Bool
    public let egressKind: NetworkEgressKind
    public let externalIP: String
    public let countryCode: String
    public let countryName: String
    public let intranetIP: String
    public let httpPort: Int
    public let socksPort: Int
    public let selectedMode: OutboundMode
    public let selectedProfile: String
    public let portChecks: [NetworkPortCheck]
    public let dnsChecks: [NetworkDNSCheck]
    public let endpointChecks: [NetworkEndpointCheck]
    public let coreProcessID: Int?

    public init(
        isStarted: Bool,
        isSystemProxyEnabled: Bool,
        isTunEnabled: Bool,
        activeSystemTunnel: Bool,
        egressKind: NetworkEgressKind,
        externalIP: String,
        countryCode: String,
        countryName: String,
        intranetIP: String,
        httpPort: Int,
        socksPort: Int,
        selectedMode: OutboundMode,
        selectedProfile: String,
        portChecks: [NetworkPortCheck] = [],
        dnsChecks: [NetworkDNSCheck] = [],
        endpointChecks: [NetworkEndpointCheck] = [],
        coreProcessID: Int? = nil
    ) {
        self.isStarted = isStarted
        self.isSystemProxyEnabled = isSystemProxyEnabled
        self.isTunEnabled = isTunEnabled
        self.activeSystemTunnel = activeSystemTunnel
        self.egressKind = egressKind
        self.externalIP = externalIP
        self.countryCode = countryCode
        self.countryName = countryName
        self.intranetIP = intranetIP
        self.httpPort = httpPort
        self.socksPort = socksPort
        self.selectedMode = selectedMode
        self.selectedProfile = selectedProfile
        self.portChecks = portChecks
        self.dnsChecks = dnsChecks
        self.endpointChecks = endpointChecks
        self.coreProcessID = coreProcessID
    }
}

public struct NetworkPortTarget: Equatable, Sendable {
    public let label: String
    public let port: Int

    public init(label: String, port: Int) {
        self.label = label
        self.port = port
    }

    public static func standard(httpPort: Int, socksPort: Int, controllerPort: Int) -> [Self] {
        [
            NetworkPortTarget(label: "HTTP Proxy", port: httpPort),
            NetworkPortTarget(label: "Socks Proxy", port: socksPort),
            NetworkPortTarget(label: "Controller", port: controllerPort),
        ]
    }
}

public struct NetworkPortCheck: Equatable, Identifiable, Sendable {
    public var id: String { "\(label):\(port)" }
    public let label: String
    public let port: Int
    public let isListening: Bool
    public let ownerName: String?
    public let ownerPID: Int?

    public init(
        label: String,
        port: Int,
        isListening: Bool,
        ownerName: String? = nil,
        ownerPID: Int? = nil
    ) {
        self.label = label
        self.port = port
        self.isListening = isListening
        self.ownerName = ownerName
        self.ownerPID = ownerPID
    }

    public var ownerDescription: String {
        ownerDescription(language: .english)
    }

    public func ownerDescription(language: AppLanguage) -> String {
        guard let ownerName else {
            if let ownerPID {
                return String(
                    format: language.text(.diagnosticPortOwnerProcessFormat),
                    locale: language.locale,
                    ownerPID
                )
            }
            return language.text(isListening ? .diagnosticPortOwnerUnavailable : .diagnosticPortNoListener)
        }
        if let ownerPID {
            return String(
                format: language.text(.diagnosticPortOwnerNamedFormat),
                locale: language.locale,
                ownerName,
                ownerPID
            )
        }
        return ownerName
    }

    public static func localizedLabel(_ rawLabel: String, language: AppLanguage) -> String {
        switch rawLabel {
        case "HTTP Proxy": language.text(.diagnosticPortHTTPProxy)
        case "Socks Proxy": language.text(.diagnosticPortSocksProxy)
        case "Controller": language.text(.diagnosticPortController)
        default: rawLabel
        }
    }
}

public enum NetworkPortProbe {
    public static func check(targets: [NetworkPortTarget]) async -> [NetworkPortCheck] {
        await check(targets: targets, lsofRunner: runLsof(ports:), loopbackProbe: isLoopbackPortListening)
    }

    static func check(
        targets: [NetworkPortTarget],
        lsofRunner: @escaping @Sendable ([Int]) async -> String?,
        loopbackProbe: @escaping @Sendable (Int) -> Bool = isLoopbackPortListening
    ) async -> [NetworkPortCheck] {
        guard !targets.isEmpty else { return [] }
        let uniquePorts = Array(Set(targets.map(\.port))).sorted()
        let parsed: [NetworkPortCheck]
        if let text = await lsofRunner(uniquePorts) {
            parsed = parse(output: text, targets: targets)
        } else {
            parsed = targets.map { NetworkPortCheck(label: $0.label, port: $0.port, isListening: false) }
        }

        // Non-root lsof cannot inspect root-owned sockets (such as the privileged
        // NexoraTUNHelper Mihomo process). Probe loopback TCP so active privileged
        // listeners are not falsely reported as missing.
        let missingPorts = Set(parsed.filter { !$0.isListening }.map(\.port))
        guard !missingPorts.isEmpty else { return parsed }
        let probedListening: Set<Int> = await Task.detached(priority: .utility) {
            var listening = Set<Int>()
            for port in missingPorts where loopbackProbe(port) {
                listening.insert(port)
            }
            return listening
        }.value
        guard !probedListening.isEmpty else { return parsed }
        return parsed.map { check in
            guard !check.isListening, probedListening.contains(check.port) else { return check }
            return NetworkPortCheck(
                label: check.label,
                port: check.port,
                isListening: true,
                ownerName: nil,
                ownerPID: nil
            )
        }
    }

    private static func runLsof(ports: [Int]) async -> String? {
        let portList = ports.map(String.init).joined(separator: ",")
        guard let output = try? await BoundedProcess.run(
            executable: URL(fileURLWithPath: "/usr/sbin/lsof"),
            arguments: ["-nP", "-iTCP:\(portList)", "-sTCP:LISTEN"],
            timeout: .seconds(3),
            limit: 262_144,
            includeErrors: false
        ), output.status == 0 else {
            return nil
        }
        return String(decoding: output.data, as: UTF8.self)
    }

    static func isLoopbackPortListening(_ port: Int) -> Bool {
        guard (1...65_535).contains(port) else { return false }
        return probeIPv4Loopback(UInt16(port)) || probeIPv6Loopback(UInt16(port))
    }

    private static func probeIPv4Loopback(_ port: UInt16) -> Bool {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                probeConnect(family: AF_INET, address: sockAddr, length: socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private static func probeIPv6Loopback(_ port: UInt16) -> Bool {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_loopback
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                probeConnect(family: AF_INET6, address: sockAddr, length: socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
    }

    private static func probeConnect(family: Int32, address: UnsafePointer<sockaddr>, length: socklen_t) -> Bool {
        let fd = Darwin.socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let result = Darwin.connect(fd, address, length)
        if result == 0 {
            return true
        }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard Darwin.poll(&pfd, 1, 200) > 0 else { return false }
        var socketError: Int32 = 0
        var errorLength = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLength) == 0 else { return false }
        return socketError == 0
    }

    public static func parse(
        output: String,
        targets: [NetworkPortTarget]
    ) -> [NetworkPortCheck] {
        targets.map { target in
            guard let line = output
                .split(whereSeparator: \.isNewline)
                .first(where: { line in
                    line.contains(":\(target.port) ")
                        || line.contains(":\(target.port) (LISTEN)")
                }) else {
                return NetworkPortCheck(label: target.label, port: target.port, isListening: false)
            }

            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            let ownerName = fields.first.map(String.init)
            let ownerPID = fields.dropFirst().first.flatMap { Int($0) }
            return NetworkPortCheck(
                label: target.label,
                port: target.port,
                isListening: true,
                ownerName: ownerName,
                ownerPID: ownerPID
            )
        }
    }

    public static func applyingHelperVerification(
        to checks: [NetworkPortCheck],
        verifiedPorts: Set<Int>,
        coreProcessID: Int?
    ) -> [NetworkPortCheck] {
        guard let coreProcessID, coreProcessID > 0, !verifiedPorts.isEmpty else {
            return checks
        }
        return checks.map { check in
            guard check.ownerPID == nil, verifiedPorts.contains(check.port) else {
                return check
            }
            return NetworkPortCheck(
                label: check.label,
                port: check.port,
                isListening: true,
                ownerName: "mihomo",
                ownerPID: coreProcessID
            )
        }
    }
}

public struct NetworkDNSTarget: Equatable, Sendable {
    public let host: String

    public init(host: String) {
        self.host = host
    }

    public static let standard: [Self] = [
        NetworkDNSTarget(host: "ipwho.is"),
        NetworkDNSTarget(host: "api4.ipify.org"),
        NetworkDNSTarget(host: "github.com"),
    ]
}

public struct NetworkDNSCheck: Equatable, Identifiable, Sendable {
    public var id: String { host }
    public let host: String
    public let addresses: [String]
    public let errorMessage: String?

    public init(host: String, addresses: [String], errorMessage: String? = nil) {
        self.host = host
        self.addresses = addresses
        self.errorMessage = errorMessage
    }

    public var isResolved: Bool {
        !addresses.isEmpty && errorMessage == nil
    }

    public var detail: String {
        detail(language: .english)
    }

    public func detail(language: AppLanguage) -> String {
        if isResolved {
            return addresses.prefix(3).joined(separator: ", ")
        }
        return errorMessage ?? language.text(.diagnosticDNSResolutionFailed)
    }
}

public enum NetworkDNSProbe {
    public static let defaultTimeout: Duration = .seconds(5)

    public static func resolve(targets: [NetworkDNSTarget]) async -> [NetworkDNSCheck] {
        await resolve(targets: targets, timeout: defaultTimeout, resolver: resolve(target:))
    }

    static func resolve(
        targets: [NetworkDNSTarget],
        timeout: Duration = defaultTimeout,
        resolver: @escaping @Sendable (NetworkDNSTarget) -> NetworkDNSCheck = resolve(target:)
    ) async -> [NetworkDNSCheck] {
        guard !targets.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, NetworkDNSCheck).self) { group in
            for (index, target) in targets.enumerated() {
                group.addTask {
                    let check = await resolveSingle(target: target, timeout: timeout, resolver: resolver)
                    return (index, check)
                }
            }
            var ordered = Array<NetworkDNSCheck?>(repeating: nil, count: targets.count)
            for await (index, check) in group {
                ordered[index] = check
            }
            return ordered.enumerated().map { index, check in
                check ?? NetworkDNSCheck(host: targets[index].host, addresses: [], errorMessage: "Cancelled")
            }
        }
    }

    private final class ResolutionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<NetworkDNSCheck, Never>?
        private var timer: DispatchWorkItem?
        private var pendingResult: NetworkDNSCheck?
        private var completed = false

        func attach(
            _ continuation: CheckedContinuation<NetworkDNSCheck, Never>,
            timer: DispatchWorkItem
        ) -> Bool {
            let immediate: NetworkDNSCheck? = lock.withLock {
                if let pending = pendingResult {
                    completed = true
                    return pending
                }
                self.continuation = continuation
                self.timer = timer
                return nil
            }
            if let immediate {
                timer.cancel()
                continuation.resume(returning: immediate)
                return false
            }
            return true
        }

        func complete(with check: NetworkDNSCheck) {
            let action: (CheckedContinuation<NetworkDNSCheck, Never>?, DispatchWorkItem?) = lock.withLock {
                guard !completed else { return (nil, nil) }
                if let continuation {
                    completed = true
                    self.continuation = nil
                    let timer = self.timer
                    self.timer = nil
                    return (continuation, timer)
                }
                if pendingResult == nil {
                    pendingResult = check
                }
                return (nil, nil)
            }
            action.1?.cancel()
            action.0?.resume(returning: check)
        }
    }

    private static func resolveSingle(
        target: NetworkDNSTarget,
        timeout: Duration,
        resolver: @escaping @Sendable (NetworkDNSTarget) -> NetworkDNSCheck
    ) async -> NetworkDNSCheck {
        if Task.isCancelled {
            return NetworkDNSCheck(host: target.host, addresses: [], errorMessage: "Cancelled")
        }
        let gate = ResolutionGate()
        let timeoutSeconds = Double(timeout.components.seconds)
            + Double(timeout.components.attoseconds) / 1e18
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timeoutItem = DispatchWorkItem {
                    gate.complete(with: NetworkDNSCheck(host: target.host, addresses: [], errorMessage: "Timed out"))
                }
                guard gate.attach(continuation, timer: timeoutItem) else { return }
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + max(0.05, timeoutSeconds),
                    execute: timeoutItem
                )
                DispatchQueue.global(qos: .utility).async {
                    gate.complete(with: resolver(target))
                }
            }
        } onCancel: {
            gate.complete(with: NetworkDNSCheck(host: target.host, addresses: [], errorMessage: "Cancelled"))
        }
    }

    private static func resolve(target: NetworkDNSTarget) -> NetworkDNSCheck {
        var hints = addrinfo(
            ai_flags: AI_ADDRCONFIG,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: 0,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(target.host, nil, &hints, &result)
        guard status == 0, let result else {
            let message = String(cString: gai_strerror(status))
            return NetworkDNSCheck(host: target.host, addresses: [], errorMessage: message)
        }
        defer { freeaddrinfo(result) }

        var addresses: [String] = []
        var pointer: UnsafeMutablePointer<addrinfo>? = result
        while let current = pointer {
            if let address = stringAddress(from: current.pointee) {
                addresses.append(address)
            }
            pointer = current.pointee.ai_next
        }
        return NetworkDNSCheck(
            host: target.host,
            addresses: Array(NSOrderedSet(array: addresses).compactMap { $0 as? String })
        )
    }

    private static func stringAddress(from info: addrinfo) -> String? {
        guard let socketAddress = info.ai_addr else {
            return nil
        }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let status = getnameinfo(
            socketAddress,
            info.ai_addrlen,
            &host,
            socklen_t(host.count),
            nil,
            0,
            NI_NUMERICHOST
        )
        guard status == 0 else {
            return nil
        }
        let hostBytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: hostBytes, as: UTF8.self)
    }
}

public struct NetworkEndpointTarget: Equatable, Sendable {
    public let name: String
    public let url: URL

    public init(name: String, url: URL) {
        self.name = name
        self.url = url
    }

    public static let standard: [Self] = [
        NetworkEndpointTarget(name: "ipwho.is", url: URL(string: "https://ipwho.is/")!),
        NetworkEndpointTarget(name: "api4.ipify", url: URL(string: "https://api4.ipify.org?format=json")!),
    ]
}

public struct NetworkEndpointCheck: Equatable, Identifiable, Sendable {
    public var id: String { url.absoluteString }
    public let name: String
    public let url: URL
    public let isReachable: Bool
    public let statusCode: Int?
    public let latencyMilliseconds: Int?
    public let errorMessage: String?

    public init(
        name: String,
        url: URL,
        isReachable: Bool,
        statusCode: Int?,
        latencyMilliseconds: Int?,
        errorMessage: String?
    ) {
        self.name = name
        self.url = url
        self.isReachable = isReachable
        self.statusCode = statusCode
        self.latencyMilliseconds = latencyMilliseconds
        self.errorMessage = errorMessage
    }

    public var statusDescription: String {
        if let statusCode {
            return "HTTP \(statusCode)"
        }
        return errorMessage ?? "Unavailable"
    }

    public var latencyDescription: String {
        guard let latencyMilliseconds else {
            return "--"
        }
        return "\(latencyMilliseconds) ms"
    }
}

public enum NetworkEndpointProbe {
    public static func check(targets: [NetworkEndpointTarget]) async -> [NetworkEndpointCheck] {
        await check(targets: targets, sessionFactory: makeProbeSession)
    }

    static func makeProbeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 5
        return URLSession(configuration: configuration)
    }

    static func check(
        targets: [NetworkEndpointTarget],
        sessionFactory: @Sendable () -> URLSession
    ) async -> [NetworkEndpointCheck] {
        guard !targets.isEmpty else { return [] }
        let session = sessionFactory()
        defer { session.finishTasksAndInvalidate() }
        return await withTaskCancellationHandler {
            await withTaskGroup(of: NetworkEndpointCheck.self) { group in
                for target in targets {
                    group.addTask {
                        await check(target: target, session: session)
                    }
                }

                var checks: [NetworkEndpointCheck] = []
                for await check in group {
                    checks.append(check)
                }
                return targets.compactMap { target in
                    checks.first { $0.url == target.url }
                }
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    private static func check(
        target: NetworkEndpointTarget,
        session: URLSession
    ) async -> NetworkEndpointCheck {
        let startedAt = ContinuousClock.now
        do {
            let (_, response) = try await session.data(from: target.url)
            let elapsed = startedAt.duration(to: ContinuousClock.now)
            let milliseconds = Int(
                Double(elapsed.components.seconds) * 1_000
                    + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000
            )
            let statusCode = (response as? HTTPURLResponse)?.statusCode
            return NetworkEndpointCheck(
                name: target.name,
                url: target.url,
                isReachable: statusCode.map { (200..<400).contains($0) } ?? true,
                statusCode: statusCode,
                latencyMilliseconds: milliseconds,
                errorMessage: nil
            )
        } catch {
            return NetworkEndpointCheck(
                name: target.name,
                url: target.url,
                isReachable: false,
                statusCode: nil,
                latencyMilliseconds: nil,
                errorMessage: error.localizedDescription
            )
        }
    }
}

public struct NetworkDiagnosticFinding: Equatable, Identifiable, Sendable {
    public var id: String { "\(title)-\(detail)" }
    public let title: String
    public let detail: String
    public let severity: NetworkDiagnosticSeverity
    public let symbol: String
    public let portCheckID: String?

    public init(
        title: String,
        detail: String,
        severity: NetworkDiagnosticSeverity,
        symbol: String,
        portCheckID: String? = nil
    ) {
        self.title = title
        self.detail = detail
        self.severity = severity
        self.symbol = symbol
        self.portCheckID = portCheckID
    }
}

public struct NetworkDiagnosticEvidenceSection: Equatable, Sendable {
    public let title: String
    public let rows: [String]

    public init(title: String, rows: [String]) {
        self.title = title
        self.rows = rows
    }
}

public struct NetworkDiagnosticReport: Equatable, Sendable {
    public let summary: String
    public let severity: NetworkDiagnosticSeverity
    public let suggestedAction: String
    public let findings: [NetworkDiagnosticFinding]
    public let evidenceSections: [NetworkDiagnosticEvidenceSection]

    public static let placeholder = NetworkDiagnosticReport(
        summary: "Run Network Doctor",
        severity: .healthy,
        suggestedAction: "Diagnose the current route, proxy, tunnel, and visible exit IP.",
        findings: [],
        evidenceSections: []
    )

    public var copyText: String {
        var lines = [
            "Nexora Network Doctor",
            "Summary: \(summary)",
            "Severity: \(severity.rawValue)",
            "Action: \(suggestedAction)",
        ]
        if !findings.isEmpty {
            lines.append("Findings:")
        }
        lines.append(contentsOf: findings.map { "- \($0.title): \($0.detail)" })
        for section in evidenceSections where !section.rows.isEmpty {
            lines.append("")
            if section.rows.count == 1 {
                lines.append("\(section.title): \(section.rows[0])")
            } else {
                lines.append("\(section.title):")
                lines.append(contentsOf: section.rows.map { "- \($0)" })
            }
        }
        return lines.joined(separator: "\n")
    }
}

public struct NetworkDiagnosticBriefMetric: Equatable, Sendable {
    public let title: String
    public let value: String
    public let symbol: String

    public init(title: String, value: String, symbol: String) {
        self.title = title
        self.value = value
        self.symbol = symbol
    }
}

public struct NetworkDiagnosticBrief: Equatable, Sendable {
    public let headline: String
    public let detail: String
    public let severity: NetworkDiagnosticSeverity
    public let symbol: String
    public let metrics: [NetworkDiagnosticBriefMetric]

    public init(
        headline: String,
        detail: String,
        severity: NetworkDiagnosticSeverity,
        symbol: String,
        metrics: [NetworkDiagnosticBriefMetric]
    ) {
        self.headline = headline
        self.detail = detail
        self.severity = severity
        self.symbol = symbol
        self.metrics = metrics
    }

    public static func make(
        report: NetworkDiagnosticReport,
        totalChecks: Int,
        egressTitle: String,
        profileTitle: String,
        language: AppLanguage = .english
    ) -> Self {
        let headline: String
        let detail: String
        let focus = report.findings.first { $0.severity == .critical }
            ?? report.findings.first { $0.severity == .warning }
            ?? report.findings.first

        if report.findings.isEmpty {
            headline = language.text(.diagnosticReadyHeadline)
            detail = String(
                format: language.text(.diagnosticReadyDetailFormat),
                locale: language.locale,
                totalChecks
            )
        } else if report.severity == .critical {
            headline = language.text(.diagnosticBlockingHeadline)
            detail = String(
                format: language.text(.diagnosticResultDetailFormat),
                locale: language.locale,
                focus?.title ?? report.summary,
                totalChecks
            )
        } else if report.severity == .warning {
            headline = language.text(.diagnosticAttentionHeadline)
            detail = String(
                format: language.text(.diagnosticResultDetailFormat),
                locale: language.locale,
                focus?.title ?? report.summary,
                totalChecks
            )
        } else {
            headline = language.text(.diagnosticCleanHeadline)
            detail = String(
                format: language.text(.diagnosticResultDetailFormat),
                locale: language.locale,
                report.summary,
                totalChecks
            )
        }

        return NetworkDiagnosticBrief(
            headline: headline,
            detail: detail,
            severity: report.severity,
            symbol: report.severity.symbol,
            metrics: [
                NetworkDiagnosticBriefMetric(
                    title: language.text(.diagnosticChecks),
                    value: "\(totalChecks)",
                    symbol: "checklist"
                ),
                NetworkDiagnosticBriefMetric(
                    title: language.text(.diagnosticExit),
                    value: egressTitle,
                    symbol: "globe"
                ),
                NetworkDiagnosticBriefMetric(
                    title: language.text(.profile),
                    value: profileTitle,
                    symbol: "doc.text"
                ),
            ]
        )
    }
}

public enum NetworkDiagnosticEngine {
    public static func report(
        snapshot: NetworkDiagnosticSnapshot,
        language: AppLanguage = .english
    ) -> NetworkDiagnosticReport {
        var findings: [NetworkDiagnosticFinding] = []
        let locale = language.locale
        func formatted(_ key: AppString, _ args: any CVarArg...) -> String {
            String(format: language.text(key), locale: locale, arguments: args)
        }

        if snapshot.externalIP == "Unavailable" || snapshot.egressKind == .unavailable {
            findings.append(NetworkDiagnosticFinding(
                title: language.text(.diagnosticExitLookupFailedTitle),
                detail: language.text(.diagnosticExitLookupFailedDetail),
                severity: .warning,
                symbol: "exclamationmark.triangle.fill"
            ))
        } else {
            let country = snapshot.countryName.isEmpty
                ? snapshot.countryCode
                : "\(snapshot.countryName) (\(snapshot.countryCode))"
            findings.append(NetworkDiagnosticFinding(
                title: language.text(.diagnosticVisibleExitTitle),
                detail: "\(snapshot.externalIP) \(country)",
                severity: .healthy,
                symbol: "globe"
            ))
        }

        if snapshot.activeSystemTunnel {
            let consistentWithActiveTUN = snapshot.isStarted
                && snapshot.isTunEnabled
                && snapshot.egressKind == .proxy
            let utunDetail: String = if consistentWithActiveTUN {
                language.text(.diagnosticBroadUtunRouteConsistentDetail)
            } else if snapshot.isTunEnabled {
                language.text(.diagnosticBroadUtunRouteConfiguredDetail)
            } else {
                language.text(.diagnosticBroadUtunRouteUnverifiedDetail)
            }
            findings.append(NetworkDiagnosticFinding(
                title: language.text(.diagnosticBroadUtunRouteTitle),
                detail: utunDetail,
                severity: consistentWithActiveTUN ? .healthy : .warning,
                symbol: "point.3.connected.trianglepath.dotted"
            ))
        }

        if snapshot.isStarted {
            let modeTitle = language.text(snapshot.selectedMode.titleKey)
            let fallback = snapshot.egressKind.diagnosticFallbackLabel(language: language)
            let runtimeDetail = snapshot.egressKind == .proxy
                ? formatted(.diagnosticRuntimeActiveProxyDetailFormat, modeTitle)
                : formatted(.diagnosticRuntimeActiveFallbackDetailFormat, modeTitle, fallback)
            findings.append(NetworkDiagnosticFinding(
                title: language.text(.diagnosticRuntimeTitle),
                detail: runtimeDetail,
                severity: snapshot.egressKind == .proxy ? .healthy : .warning,
                symbol: "bolt.horizontal.circle.fill"
            ))
        } else {
            findings.append(NetworkDiagnosticFinding(
                title: language.text(.diagnosticRuntimeTitle),
                detail: snapshot.coreProcessID == nil
                    ? language.text(.diagnosticRuntimeStoppedDetail)
                    : language.text(.diagnosticRuntimeControllerOnlyDetail),
                severity: snapshot.activeSystemTunnel ? .warning : .healthy,
                symbol: "power.circle"
            ))
        }

        if snapshot.isSystemProxyEnabled || snapshot.isTunEnabled {
            let routes = [
                snapshot.isSystemProxyEnabled ? formatted(.diagnosticRouteSwitchSystemProxyFormat, snapshot.httpPort) : nil,
                snapshot.isTunEnabled ? language.text(.diagnosticRouteSwitchTun) : nil,
            ].compactMap { $0 }.joined(separator: " + ")
            findings.append(NetworkDiagnosticFinding(
                title: language.text(.diagnosticRouteSwitchesTitle),
                detail: routes.isEmpty ? language.text(.diagnosticRouteSwitchNone) : routes,
                severity: .healthy,
                symbol: "switch.2"
            ))
        }

        for check in snapshot.portChecks {
            let localizedLabel = NetworkPortCheck.localizedLabel(check.label, language: language)
            if check.isListening {
                let portSeverity: NetworkDiagnosticSeverity
                let portDetail: String
                if let corePID = snapshot.coreProcessID, let ownerPID = check.ownerPID {
                    portSeverity = corePID == ownerPID ? .healthy : snapshot.isStarted ? .critical : .warning
                    portDetail = check.ownerDescription(language: language)
                } else {
                    // A missing owner PID (or a privileged core's hidden PID)
                    // cannot establish that another process took the port.
                    portSeverity = .warning
                    portDetail = formatted(
                        .diagnosticPortUnverifiedDetailFormat,
                        check.ownerDescription(language: language)
                    )
                }
                findings.append(NetworkDiagnosticFinding(
                    title: "\(localizedLabel) :\(check.port)",
                    detail: portDetail,
                    severity: portSeverity,
                    symbol: "dot.radiowaves.left.and.right",
                    portCheckID: check.id
                ))
            } else if snapshot.isStarted || snapshot.coreProcessID != nil {
                findings.append(NetworkDiagnosticFinding(
                    title: "\(localizedLabel) :\(check.port)",
                    detail: language.text(.diagnosticPortNotListeningDetail),
                    severity: .critical,
                    symbol: "xmark.octagon.fill",
                    portCheckID: check.id
                ))
            }
        }

        if !snapshot.dnsChecks.isEmpty {
            let failed = snapshot.dnsChecks.filter { !$0.isResolved }
            if failed.isEmpty {
                findings.append(NetworkDiagnosticFinding(
                    title: language.text(.diagnosticDNSResolutionTitle),
                    detail: formatted(
                        .diagnosticDNSResolvedDetailFormat,
                        snapshot.dnsChecks.count,
                        snapshot.dnsChecks.map(\.host).joined(separator: ", ")
                    ),
                    severity: .healthy,
                    symbol: "network"
                ))
            } else {
                findings.append(NetworkDiagnosticFinding(
                    title: language.text(.diagnosticDNSResolutionTitle),
                    detail: formatted(
                        .diagnosticDNSFailedDetailFormat,
                        failed.map { "\($0.host) (\($0.detail(language: language)))" }.joined(separator: ", ")
                    ),
                    severity: .critical,
                    symbol: "network.slash"
                ))
            }
        }

        if !snapshot.endpointChecks.isEmpty {
            let failed = snapshot.endpointChecks.filter { !$0.isReachable }
            let slow = snapshot.endpointChecks.filter { ($0.latencyMilliseconds ?? 0) > 1_500 }
            if !failed.isEmpty {
                // HTTP errors such as 429 and 503 are responses from a service,
                // not proof that the entire internet connection is unavailable.
                let onlyServiceErrors = failed.allSatisfy { $0.statusCode != nil }
                let detail = failed.map { "\($0.name) (\($0.statusDescription))" }.joined(separator: ", ")
                findings.append(NetworkDiagnosticFinding(
                    title: language.text(.diagnosticExternalProbesTitle),
                    detail: onlyServiceErrors
                        ? formatted(.diagnosticProbesServiceErrorsDetailFormat, detail)
                        : formatted(.diagnosticProbesFailedDetailFormat, detail),
                    severity: onlyServiceErrors ? .warning : .critical,
                    symbol: onlyServiceErrors ? "exclamationmark.triangle.fill" : "antenna.radiowaves.left.and.right.slash"
                ))
            } else if !slow.isEmpty {
                findings.append(NetworkDiagnosticFinding(
                    title: language.text(.diagnosticExternalProbesTitle),
                    detail: formatted(
                        .diagnosticProbesSlowDetailFormat,
                        slow.map { "\($0.name) \($0.latencyDescription)" }.joined(separator: ", ")
                    ),
                    severity: .warning,
                    symbol: "speedometer"
                ))
            } else {
                findings.append(NetworkDiagnosticFinding(
                    title: language.text(.diagnosticExternalProbesTitle),
                    detail: snapshot.endpointChecks.map { "\($0.name) \($0.latencyDescription)" }.joined(separator: ", "),
                    severity: .healthy,
                    symbol: "checkmark.seal.fill"
                ))
            }
        }

        let severity = findings.contains(where: { $0.severity == .critical })
            ? NetworkDiagnosticSeverity.critical
            : findings.contains(where: { $0.severity == .warning })
                ? .warning
                : .healthy
        let summary: String
        let action: String
        if severity == .critical {
            summary = language.text(.diagnosticSummaryCritical)
            action = language.text(.diagnosticActionCritical)
        } else if snapshot.activeSystemTunnel, snapshot.egressKind == .systemTunnel {
            summary = language.text(snapshot.isTunEnabled ? .diagnosticSummaryTunnelConfigured : .diagnosticSummaryTunnelUnverified)
            action = language.text(snapshot.isTunEnabled ? .diagnosticActionTunnelConfigured : .diagnosticActionTunnelUnverified)
        } else if snapshot.endpointChecks.contains(where: { !$0.isReachable && $0.statusCode != nil }) {
            summary = language.text(.diagnosticSummaryServiceHTTPError)
            action = language.text(.diagnosticActionServiceHTTPError)
        } else if snapshot.isStarted, snapshot.egressKind == .proxy {
            summary = language.text(.diagnosticSummaryProxyActive)
            action = language.text(.diagnosticActionProxyActive)
        } else if snapshot.isStarted, snapshot.egressKind == .direct {
            summary = language.text(.diagnosticSummaryDirectVisible)
            action = language.text(.diagnosticActionDirectVisible)
        } else if snapshot.isStarted {
            summary = formatted(
                .diagnosticSummaryFallbackVisibleFormat,
                snapshot.egressKind.diagnosticFallbackLabel(language: language)
            )
            action = language.text(.diagnosticActionFallbackVisible)
        } else if snapshot.portChecks.contains(where: {
            guard $0.isListening, let corePID = snapshot.coreProcessID, let ownerPID = $0.ownerPID else { return false }
            return ownerPID != corePID
        }) {
            summary = language.text(.diagnosticSummaryForeignPort)
            action = language.text(.diagnosticActionForeignPort)
        } else if snapshot.portChecks.contains(where: {
            $0.isListening && (snapshot.coreProcessID == nil || $0.ownerPID == nil)
        }) {
            summary = language.text(.diagnosticSummaryUnverifiedPort)
            action = language.text(.diagnosticActionUnverifiedPort)
        } else {
            summary = language.text(.diagnosticSummaryDirectHealthy)
            action = language.text(.diagnosticActionDirectHealthy)
        }

        return NetworkDiagnosticReport(
            summary: summary,
            severity: severity,
            suggestedAction: action,
            findings: findings,
            evidenceSections: evidenceSections(snapshot: snapshot)
        )
    }

    private static func evidenceSections(snapshot: NetworkDiagnosticSnapshot) -> [NetworkDiagnosticEvidenceSection] {
        let country = snapshot.countryName.isEmpty
            ? snapshot.countryCode
            : "\(snapshot.countryName) (\(snapshot.countryCode))"
        let routeDetails = [
            "profile=\(snapshot.selectedProfile)",
            "mode=\(snapshot.selectedMode.title)",
            "egress=\(snapshot.egressKind.rawValue)",
            "external=\(snapshot.externalIP)\(country.isEmpty ? "" : " \(country)")",
            "local=\(snapshot.intranetIP)",
            "started=\(snapshot.isStarted)",
            "corePID=\(snapshot.coreProcessID.map(String.init) ?? "unknown")",
            "systemProxy=\(snapshot.isSystemProxyEnabled)",
            "tun=\(snapshot.isTunEnabled)",
        ].joined(separator: ", ")

        var sections = [
            NetworkDiagnosticEvidenceSection(title: "Route", rows: [routeDetails]),
        ]

        if !snapshot.portChecks.isEmpty {
            sections.append(NetworkDiagnosticEvidenceSection(
                title: "Ports",
                rows: snapshot.portChecks.map { check in
                    if check.isListening {
                        return "\(check.label) :\(check.port) listening \(check.ownerDescription)"
                    }
                    return "\(check.label) :\(check.port) not listening"
                }
            ))
        }

        if !snapshot.dnsChecks.isEmpty {
            sections.append(NetworkDiagnosticEvidenceSection(
                title: "DNS",
                rows: snapshot.dnsChecks.map { check in
                    if check.isResolved {
                        return "\(check.host) \(check.detail)"
                    }
                    return "\(check.host) failed \(check.detail)"
                }
            ))
        }

        if !snapshot.endpointChecks.isEmpty {
            sections.append(NetworkDiagnosticEvidenceSection(
                title: "Endpoints",
                rows: snapshot.endpointChecks.map { check in
                    if check.isReachable {
                        return "\(check.name) \(check.statusDescription) \(check.latencyDescription)"
                    }
                    return "\(check.name) failed \(check.statusDescription)"
                }
            ))
        }

        return sections
    }
}

private extension NetworkEgressKind {
    func diagnosticFallbackLabel(language: AppLanguage) -> String {
        switch self {
        case .detecting: language.text(.diagnosticFallbackDetecting)
        case .direct: language.text(.diagnosticFallbackDirect)
        case .proxy: language.text(.diagnosticFallbackProxy)
        case .systemTunnel: language.text(.diagnosticFallbackSystemTunnel)
        case .unavailable: language.text(.diagnosticFallbackUnavailable)
        }
    }
}
