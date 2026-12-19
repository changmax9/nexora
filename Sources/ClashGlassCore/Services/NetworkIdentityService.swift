import CFNetwork
import Darwin
import Foundation

public struct NetworkIdentity: Equatable, Sendable {
    public let ip: String
    public let countryCode: String
    public let countryName: String

    public init(ip: String, countryCode: String, countryName: String) {
        self.ip = ip
        self.countryCode = countryCode.uppercased()
        self.countryName = countryName
    }

    public var flagEmoji: String {
        let scalars = countryCode.unicodeScalars.compactMap { scalar -> UnicodeScalar? in
            guard scalar.value >= 65, scalar.value <= 90 else {
                return nil
            }
            return UnicodeScalar(127_397 + scalar.value)
        }
        guard scalars.count == 2 else {
            return "🌐"
        }
        return String(String.UnicodeScalarView(scalars))
    }
}

public enum NetworkAddressPolicy {
    public static func isIPv4(_ address: String) -> Bool {
        var storage = in_addr()
        return address.withCString {
            inet_pton(AF_INET, $0, &storage) == 1
        }
    }
}

public enum SystemTunnelRouteDetector {
    public static func isActive() -> Bool {
        guard let output = try? BoundedProcess.runSynchronously(
            executable: URL(fileURLWithPath: "/usr/sbin/netstat"),
            arguments: ["-rn", "-f", "inet"],
            timeout: .seconds(3),
            limit: 262_144,
            includeErrors: false
        ), output.status == 0 else {
            return false
        }
        return isActive(in: String(decoding: output.data, as: UTF8.self))
    }

    static func isActiveAsync() async -> Bool {
        guard let output = try? await BoundedProcess.run(
            executable: URL(fileURLWithPath: "/usr/sbin/netstat"),
            arguments: ["-rn", "-f", "inet"],
            timeout: .seconds(3),
            limit: 262_144,
            includeErrors: false
        ), output.status == 0 else {
            return false
        }
        return isActive(in: String(decoding: output.data, as: UTF8.self))
    }

    public static func isActive(in routingTable: String) -> Bool {
        routingTable.split(whereSeparator: \.isNewline).contains { line in
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 4,
                  let networkInterface = fields.last,
                  networkInterface.hasPrefix("utun") else {
                return false
            }

            let destination = String(fields[0])
            let gateway = String(fields[1])
            guard gateway.hasPrefix("198.18."),
                  !destination.hasPrefix("198.18.") else {
                return false
            }
            return true
        }
    }
}

public enum NetworkIdentityDecoder {
    public static func decode(_ data: Data) throws -> NetworkIdentity {
        let response = try JSONDecoder().decode(NetworkIdentityResponse.self, from: data)
        guard response.success != false,
              let ip = response.ip,
              let countryCode = response.countryCode,
              let country = response.country ?? response.countryName else {
            throw NetworkIdentityError.invalidResponse(response.message)
        }
        return NetworkIdentity(ip: ip, countryCode: countryCode, countryName: country)
    }
}

public struct DirectNetworkIdentityFetcher: Sendable {
    public let executableURL: URL

    public init(executableURL: URL = URL(fileURLWithPath: "/usr/bin/curl")) {
        self.executableURL = executableURL
    }

    public func fetch(endpoint: URL) async throws -> NetworkIdentity {
        let arguments = [
            "--disable",
            "--silent",
            "--show-error",
            "--fail",
            "--globoff",
            "--location",
            "--max-redirs", "3",
            "--proto", "=https",
            "--proto-redir", "=https",
            "--max-filesize", "65536",
            "--max-time", "8",
            "--ipv4",
            "--noproxy", "*",
            "--proxy", "",
            "--url",
            endpoint.absoluteString,
        ]
        let output: BoundedProcess.Output
        do {
            output = try await BoundedProcess.run(
                executable: executableURL,
                arguments: arguments,
                timeout: .seconds(10),
                limit: 65_536,
                includeErrors: false,
                captureErrorsSeparately: true
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw NetworkIdentityError.commandFailed(error.localizedDescription)
        }
        guard output.status == 0 else {
            let message = String(decoding: output.errorData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw NetworkIdentityError.commandFailed(
                message.isEmpty ? "Direct IP lookup failed." : message
            )
        }
        return try NetworkIdentityDecoder.decode(output.data)
    }
}

public struct NetworkIdentityService: Sendable {
    public static let defaultEndpoint = URL(string: "https://ipwho.is/")!
    public static let defaultFallbackEndpoints: [URL] = [
        URL(string: "https://get.geojs.io/v1/ip/geo.json")!,
    ]

    public static func lookupURL(for endpoint: URL, ipv4: String) -> URL {
        guard endpoint.path.hasSuffix(".json") else {
            return endpoint.appendingPathComponent(ipv4)
        }
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        if let path = components?.path {
            components?.path = String(path.dropLast(".json".count)) + "/\(ipv4).json"
            if let resolved = components?.url {
                return resolved
            }
        }
        return endpoint.appendingPathComponent(ipv4)
    }

    public let endpoint: URL
    public let fallbackEndpoints: [URL]
    public let ipv4Endpoint: URL
    var proxySessionConfiguration: @Sendable () -> URLSessionConfiguration = { .ephemeral }
    public let directFetcher: DirectNetworkIdentityFetcher
    public let systemTunnelDetector: @Sendable () -> Bool
    private let usesDefaultTunnelDetector: Bool

    public init(
        endpoint: URL = NetworkIdentityService.defaultEndpoint,
        fallbackEndpoints: [URL]? = nil,
        ipv4Endpoint: URL = URL(string: "https://api4.ipify.org?format=json")!,
        directFetcher: DirectNetworkIdentityFetcher = DirectNetworkIdentityFetcher(),
        systemTunnelDetector: (@Sendable () -> Bool)? = nil
    ) {
        self.endpoint = endpoint
        self.fallbackEndpoints = fallbackEndpoints
            ?? (endpoint == Self.defaultEndpoint ? Self.defaultFallbackEndpoints : [])
        self.ipv4Endpoint = ipv4Endpoint
        self.directFetcher = directFetcher
        self.usesDefaultTunnelDetector = systemTunnelDetector == nil
        self.systemTunnelDetector = systemTunnelDetector ?? SystemTunnelRouteDetector.isActive
    }

    public func fetchDirect() async throws -> NetworkIdentity {
        let candidates = [endpoint] + fallbackEndpoints
        var lastError: Error?
        for candidate in candidates {
            do {
                return try await directFetcher.fetch(endpoint: candidate)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NetworkIdentityError.invalidResponse(nil)
    }

    public func fetchViaProxy(host: String, port: Int) async throws -> NetworkIdentity {
        let configuration = proxySessionConfiguration()
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 8
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: host,
            kCFNetworkProxiesHTTPPort as String: port,
            kCFNetworkProxiesHTTPSEnable as String: 1,
            kCFNetworkProxiesHTTPSProxy as String: host,
            kCFNetworkProxiesHTTPSPort as String: port,
        ]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let ipv4Data = try await fetchData(from: ipv4Endpoint, session: session)
        let ipv4 = try JSONDecoder().decode(IPv4LookupResponse.self, from: ipv4Data).ip
        guard NetworkAddressPolicy.isIPv4(ipv4) else {
            throw NetworkIdentityError.invalidResponse("The proxy did not return an IPv4 address.")
        }
        let candidates = [endpoint] + fallbackEndpoints
        var lastError: Error?
        var sawRateLimit = false
        for candidate in candidates {
            do {
                let identityURL = Self.lookupURL(for: candidate, ipv4: ipv4)
                let identityData = try await fetchData(from: identityURL, session: session)
                return try NetworkIdentityDecoder.decode(identityData)
            } catch let error as NetworkIdentityError where error == .rateLimited {
                sawRateLimit = true
                lastError = error
            } catch {
                lastError = error
            }
        }
        if sawRateLimit {
            throw NetworkIdentityError.rateLimited
        }
        throw lastError ?? NetworkIdentityError.invalidResponse(nil)
    }

    public func hasActiveSystemTunnel() async -> Bool {
        if usesDefaultTunnelDetector {
            return await SystemTunnelRouteDetector.isActiveAsync()
        }
        let detector = systemTunnelDetector
        return await Task.detached(priority: .utility) {
            detector()
        }.value
    }

    public func localIPv4Address() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else {
            return nil
        }
        defer { freeifaddrs(interfaces) }

        var candidates: [(name: String, address: String)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let address = interface.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  interface.ifa_flags & UInt32(IFF_UP) != 0 else {
                continue
            }
            var socketAddress = address.pointee
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                &socketAddress,
                socklen_t(address.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 else {
                continue
            }
            let hostBytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            candidates.append((
                name: String(cString: interface.ifa_name),
                address: String(decoding: hostBytes, as: UTF8.self)
            ))
        }

        let preferredNames = ["en0", "en1", "bridge0"]
        for name in preferredNames {
            if let candidate = candidates.first(where: { $0.name == name }) {
                return candidate.address
            }
        }
        return candidates.first?.address
    }

    private func fetchData(from url: URL, session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        if (response as? HTTPURLResponse)?.statusCode == 429 { throw NetworkIdentityError.rateLimited }
        guard let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode) else {
            throw NetworkIdentityError.invalidResponse(nil)
        }
        return data
    }
}

public enum NetworkIdentityError: Error, LocalizedError, Equatable {
    case rateLimited
    case invalidResponse(String?)
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .rateLimited:
            "The network location service is temporarily rate limited."
        case let .invalidResponse(message):
            message ?? "Could not determine the current network location."
        case let .commandFailed(message):
            message
        }
    }
}

private struct NetworkIdentityResponse: Decodable {
    let success: Bool?
    let message: String?
    let ip: String?
    let country: String?
    let countryName: String?
    let countryCode: String?

    enum CodingKeys: String, CodingKey {
        case success
        case message
        case ip
        case country
        case countryName = "country_name"
        case countryCode = "country_code"
    }
}

private struct IPv4LookupResponse: Decodable {
    let ip: String
}
