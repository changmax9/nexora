import Darwin
import Foundation
import Network

struct ConnectionOwnerQuery: Hashable {
    let connectionID: String
    let endpoints: String
    let listenerPort: Int?

    init?(_ item: ConnectionResponse) {
        let meta = item.metadata
        guard let id = item.id, !id.isEmpty, meta.network?.lowercased() == "tcp",
              let source = Self.endpoint(meta.sourceIP, meta.sourcePort) else { return nil }
        let target: String?
        switch meta.type?.lowercased() {
        case "http", "http connect", "https", "socks4", "socks5":
            target = Self.endpoint(meta.inboundIP, meta.inboundPort)
            listenerPort = meta.inboundPort
        case "tun":
            target = Self.endpoint(meta.destinationIP, meta.destinationPort.flatMap(Int.init))
            listenerPort = nil
        default: return nil
        }
        guard let target else { return nil }
        connectionID = id
        endpoints = source + "->" + target
    }

    private static func endpoint(_ ip: String?, _ port: Int?) -> String? {
        guard let ip, let port, (1...65535).contains(port) else { return nil }
        if let v4 = IPv4Address(ip) { return "\(v4.debugDescription):\(port)" }
        if let v6 = IPv6Address(ip) { return "[\(v6.debugDescription)]:\(port)" }
        return nil
    }
}

enum LocalConnectionAttribution {
    static func lookup(_ queries: Set<ConnectionOwnerQuery>) async -> [ConnectionOwnerQuery: ConnectionApplication] {
        guard !queries.isEmpty else { return [:] }
        return await Task.detached(priority: .utility) {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            let ports = Set(queries.map(\.listenerPort))
            let filter = ports.count == 1 ? ports.compactMap { $0 }.first : nil
            process.arguments = ["-nP", "-a", filter.map { "-iTCP:\($0)" } ?? "-iTCP", "-sTCP:ESTABLISHED", "-F0pcn"]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return [:] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return [:] }
            return owners(in: data, queries: queries) { pid in
                var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
                guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
                return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            }
        }.value
    }

    static func owners(in data: Data, queries: Set<ConnectionOwnerQuery>,
                       processPath: (pid_t) -> String?) -> [ConnectionOwnerQuery: ConnectionApplication] {
        let wanted = Set(queries.map(\.endpoints))
        var candidates: [String: Set<ConnectionApplication>] = [:]
        var applications: [pid_t: ConnectionApplication] = [:]
        var pid: pid_t?
        var name: String?
        for raw in data.split(separator: 0) {
            // lsof terminates fields with NUL and prefixes each new record with a newline.
            let field = raw.drop(while: { $0 == 10 })
            guard let tag = field.first else { continue }
            let value = String(decoding: field.dropFirst(), as: UTF8.self)
            switch tag {
            case Character("p").asciiValue:
                pid = pid_t(value)
                name = nil
            case Character("c").asciiValue: name = value
            case Character("n").asciiValue:
                guard let pid, wanted.contains(value) else { continue }
                let app = applications[pid] ?? ConnectionApplication(process: name, path: processPath(pid))
                applications[pid] = app
                candidates[value, default: []].insert(app)
            default: continue
            }
        }
        var owners: [ConnectionOwnerQuery: ConnectionApplication] = [:]
        for query in queries {
            if let matches = candidates[query.endpoints], matches.count == 1, let app = matches.first, app != .unknown {
                owners[query] = app
            }
        }
        return owners
    }
}
