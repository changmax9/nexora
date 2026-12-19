import Foundation

/// Strictly non-identifying daily aggregate payload.
/// Contains ONLY coarse app/platform fields — never any device ID, IP, username, or proxy metadata.
public struct AnonymousTelemetryPayload: Codable, Equatable, Sendable {
    public let appVersion: String
    public let osMajor: String
    public let arch: String
    public let tunEnabled: Bool

    public init(appVersion: String, osMajor: String, arch: String, tunEnabled: Bool) {
        self.appVersion = appVersion
        self.osMajor = osMajor
        self.arch = arch
        self.tunEnabled = tunEnabled
    }
}

public struct AnonymousTelemetryService: Sendable {
    public static let defaultEndpointURL = URL(
        string: "https://nexora-telemetry.dous-club-changmax9.workers.dev/v1/telemetry"
    )!
    public static let lastSentDayStorageKey = "nexora.anonymousTelemetryLastUTCDay.v1"

    public let endpointURL: URL
    public let session: URLSession
    public let allowInTestProcess: Bool

    private static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 8
        return URLSession(configuration: configuration)
    }()

    public static func defaultSession() -> URLSession {
        sharedSession
    }

    public init(
        endpointURL: URL = defaultEndpointURL,
        session: URLSession = defaultSession(),
        allowInTestProcess: Bool = false
    ) {
        self.endpointURL = endpointURL
        self.session = session
        self.allowInTestProcess = allowInTestProcess
    }

    public static func utcDayString(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func currentArchitecture() -> String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "arm64"
        #endif
    }

    public static func currentOSMajorVersion() -> String {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        return String(format: "%02d", max(0, min(99, major)))
    }

    public static func isValidAppVersion(_ value: String?) -> Bool {
        guard let value, !value.isEmpty, value.count <= 32 else { return false }
        return value.range(
            of: #"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?$"#,
            options: .regularExpression
        ) != nil
    }

    private static var isRunningUnderTests: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["SWIFT_TESTING_ENABLED"] != nil
    }

    /// Sends at most one anonymous aggregate ping per UTC day when enabled.
    /// Returns the UTC day string (`YYYY-MM-DD`) when accepted (HTTP 2xx), or `nil` if skipped or failed.
    public func sendDailyPingIfNeeded(
        enabled: Bool,
        appVersion: String?,
        tunEnabled: Bool,
        osMajor: String = currentOSMajorVersion(),
        arch: String = currentArchitecture(),
        lastSentUTCDay: String?,
        now: Date = Date()
    ) async -> String? {
        guard enabled else { return nil }
        guard allowInTestProcess || !Self.isRunningUnderTests else { return nil }
        guard let appVersion, Self.isValidAppVersion(appVersion) else { return nil }

        let today = Self.utcDayString(for: now)
        if lastSentUTCDay == today {
            return nil
        }

        let payload = AnonymousTelemetryPayload(
            appVersion: appVersion,
            osMajor: osMajor,
            arch: arch,
            tunEnabled: tunEnabled
        )
        guard let body = try? JSONEncoder().encode(payload) else { return nil }

        var request = URLRequest(
            url: endpointURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 6
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Nexora/\(appVersion)", forHTTPHeaderField: "User-Agent")
        request.httpBody = body

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                return nil
            }
            return today
        } catch {
            return nil
        }
    }
}
