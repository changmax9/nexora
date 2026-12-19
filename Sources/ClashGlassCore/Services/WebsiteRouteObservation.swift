import Foundation

public struct WebsiteRouteSource: Sendable {
    let controller: MihomoAPIService
    let recentOutput: @Sendable () async -> String

    public init(controller: MihomoAPIService, recentOutput: @escaping @Sendable () async -> String = { "" }) {
        self.controller = controller
        self.recentOutput = recentOutput
    }
}

/// Curl reports this tuple for the final transfer, including after a redirect.
struct WebsiteProbeSocket: Hashable, Sendable {
    let address: String
    let port: UInt16
    let host: String
    let destinationPort: UInt16

    init?(address: String?, port: Int?, host: String?, destinationPort: Int?) {
        guard let address, !address.isEmpty, let port, let port = UInt16(exactly: port), port > 0,
              let host, !host.isEmpty, let destinationPort,
              let destinationPort = UInt16(exactly: destinationPort), destinationPort > 0 else { return nil }
        self.address = address.lowercased()
        self.port = port
        self.host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        self.destinationPort = destinationPort
    }
}

struct WebsiteRouteObservation {
    private let started: Date
    private let listenerPort: Int
    private var matches: [WebsiteProbeSocket: WebsiteRouteEvidence] = [:]

    init(started: Date = Date(), listenerPort: Int) {
        self.started = started
        self.listenerPort = listenerPort
    }

    mutating func record(_ data: Data) throws {
        let snapshot = try JSONDecoder().decode(ConnectionsResponse.self, from: data)
        for item in snapshot.connections {
            let meta = item.metadata
            guard meta.inboundPort == listenerPort, meta.network?.lowercased() == "tcp",
                  let start = item.start,
                  let date = Self.timestamp(start), date >= started,
                  let socket = WebsiteProbeSocket(
                    address: meta.sourceIP, port: meta.sourcePort,
                    host: meta.host.flatMap { $0.isEmpty ? nil : $0 } ?? meta.destinationIP,
                    destinationPort: meta.destinationPort.flatMap(Int.init)
                  ), !item.chains.isEmpty,
                  matches.count < 128 || matches[socket] != nil else { continue }
            matches[socket] = WebsiteRouteEvidence(host: socket.host, rule: item.rule,
                                                    payload: item.rulePayload, chain: item.chains.reversed())
        }
    }

    subscript(socket: WebsiteProbeSocket?) -> WebsiteRouteEvidence? {
        socket.flatMap { matches[$0] }
    }

    private static let iso8601Fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let iso8601 = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    private static func timestamp(_ value: String) -> Date? {
        (try? Date(value, strategy: iso8601Fractional))
            ?? (try? Date(value, strategy: iso8601))
    }

    // A short connection may open and close between snapshots. In that case
    // the core's own routing event still identifies the source and destination.
    func loggedRoute(for socket: WebsiteProbeSocket, in output: String) -> WebsiteRouteEvidence? {
        func endpoint(_ host: String, _ port: UInt16) -> String {
            host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        }
        let source = endpoint(socket.address, socket.port)
        let destination = endpoint(socket.host, socket.destinationPort)
        let prefix = "[TCP] "
        for line in output.split(whereSeparator: \.isNewline).reversed() where line.contains(source) {
            guard line.hasPrefix("time=\""), let end = line.dropFirst(6).firstIndex(of: "\""),
                  let date = Self.timestamp(String(line.dropFirst(6)[..<end])), date >= started,
                  let marker = line.range(of: " level=info msg="),
                  let message = try? JSONDecoder().decode(String.self, from: Data(line[marker.upperBound...].utf8)),
                  message.hasPrefix(prefix), let arrow = message.dropFirst(prefix.count).range(of: " --> "),
                  message.dropFirst(prefix.count)[..<arrow.lowerBound]
                    .prefix(while: { $0 != "(" }) == source else { continue }
            let targetAndDecision = message[arrow.upperBound...]
            guard let space = targetAndDecision.firstIndex(of: " "),
                  targetAndDecision[..<space].lowercased() == destination else { continue }
            let decision = targetAndDecision[targetAndDecision.index(after: space)...]
            if decision == "using GLOBAL" {
                return .init(host: socket.host, rule: nil, payload: nil, chain: [], reportsOnlyGlobalPolicy: true)
            }
            if decision == "using DIRECT" {
                return .init(host: socket.host, rule: nil, payload: nil, chain: ["DIRECT"])
            }
            guard decision.hasPrefix("match "), let using = decision.range(of: " using "),
                  using.lowerBound >= decision.index(decision.startIndex, offsetBy: 6) else { continue }
            let rule = decision.dropFirst(6)[..<using.lowerBound]
            let chain = decision[using.upperBound...]
            guard !rule.isEmpty, !chain.isEmpty else { continue }
            // Only split group[node] when the names contain no brackets of their own.
            var hops = [String(chain)]
            if let opening = chain.firstIndex(of: "["), chain.last == "]" {
                let group = chain[..<opening]
                let node = chain[chain.index(after: opening)..<chain.index(before: chain.endIndex)]
                if !group.isEmpty, !node.isEmpty, !group.contains("]"), !node.contains(where: { $0 == "[" || $0 == "]" }) {
                    hops = [String(group), String(node)]
                }
            }
            return .init(host: socket.host, rule: String(rule), payload: nil, chain: hops)
        }
        return nil
    }

    static func capture(controller: MihomoAPIService, listenerPort: Int, started: Date) async -> Self {
        var observations = Self(started: started, listenerPort: listenerPort)
        guard var request = try? controller.requestBuilder.urlRequest(for: .connections),
              let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return observations }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        parts.queryItems = [URLQueryItem(name: "interval", value: "120")]
        request.url = parts.url
        let stream = controller.session.webSocketTask(with: request)
        return await withTaskCancellationHandler {
            stream.resume()
            defer { stream.cancel(with: .goingAway, reason: nil) }
            do {
                while !Task.isCancelled {
                    switch try await stream.receive() {
                    case .data(let data): try observations.record(data)
                    case .string(let text): try observations.record(Data(text.utf8))
                    @unknown default: break
                    }
                }
            } catch { /* An unavailable tracker leaves the HTTP comparison usable. */ }
            return observations
        } onCancel: {
            stream.cancel(with: .goingAway, reason: nil)
        }
    }
}
