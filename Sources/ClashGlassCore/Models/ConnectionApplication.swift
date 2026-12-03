import Foundation

enum ConnectionApplication: Hashable {
    case bundle(String)
    case executable(String)
    case named(String)
    case unknown

    init(process: String?, path: String?) {
        let candidates = [path, process].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let path = candidates.first(where: { $0.hasPrefix("/") }) {
            // Helpers are often nested apps. Attribute them to the outer owning bundle.
            let components = (path as NSString).pathComponents
            for (index, component) in components.enumerated() where component.lowercased().hasSuffix(".app") {
                if index == components.count - 1 || components[index + 1] == "Contents" {
                    self = .bundle(NSString.path(withComponents: Array(components[...index])))
                    return
                }
            }
            self = .executable(path)
        } else if let name = candidates.first(where: { !$0.isEmpty }) {
            self = .named(name)
        } else {
            self = .unknown
        }
    }

    var identityLabel: String {
        switch self {
        case .bundle(let path), .executable(let path), .named(let path): path
        case .unknown: ""
        }
    }

    func title(language: AppLanguage) -> String {
        switch self {
        case .bundle(let path): ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        case .executable(let path): (path as NSString).lastPathComponent
        case .named(let name): name
        case .unknown: language.text(.unknownApplication)
        }
    }
}

extension ConnectionEntry {
    func matches(_ query: String, language: AppLanguage) -> Bool {
        query.isEmpty || host.localizedCaseInsensitiveContains(query)
            || rule.localizedCaseInsensitiveContains(query) || chain.localizedCaseInsensitiveContains(query)
            || application.title(language: language).localizedCaseInsensitiveContains(query)
    }
}

struct ApplicationConnectionGroup: Identifiable {
    let id: ConnectionApplication
    let connections: [ConnectionEntry]
    let traffic: TrafficUsageTotals

    private var totalBytes: UInt64 { UInt64(traffic.uploadBytes) + UInt64(traffic.downloadBytes) }

    static func groups(for connections: [ConnectionEntry], language: AppLanguage) -> [Self] {
        Dictionary(grouping: connections, by: \.application).map { app, entries in
            var upload = 0
            var download = 0
            for entry in entries {
                upload += min(Int.max - upload, entry.traffic.uploadBytes)
                download += min(Int.max - download, entry.traffic.downloadBytes)
            }
            return Self(id: app, connections: entries, traffic: .init(uploadBytes: upload, downloadBytes: download))
        }.sorted { lhs, rhs in
            if lhs.totalBytes != rhs.totalBytes { return lhs.totalBytes > rhs.totalBytes }
            let order = lhs.id.title(language: language).localizedStandardCompare(rhs.id.title(language: language))
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.id.identityLabel < rhs.id.identityLabel
        }
    }
}
