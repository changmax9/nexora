import Foundation
import Observation

@MainActor @Observable
final class ConnectionListStore {
    var query = ""

    struct Request: Equatable, Sendable {
        let session: Int
        let revision: Int
        let language: AppLanguage
        let query: String
        let grouped: Bool
        let lookup: Bool
        let visible: Bool
    }

    struct Rows: Sendable {
        let entries: [ConnectionEntry]
        let groups: [ApplicationConnectionGroup]
        static let empty = Rows(entries: [], groups: [])
    }

    @ObservationIgnored private let lookupOwners: @Sendable (Set<ConnectionOwnerQuery>) async -> [ConnectionOwnerQuery: ConnectionApplication]
    @ObservationIgnored private var owners: [ConnectionOwnerQuery: ConnectionApplication] = [:]
    @ObservationIgnored private var requestID = 0
    private(set) var published: (Request, Rows)?

    init(
        lookupOwners: @escaping @Sendable (Set<ConnectionOwnerQuery>) async -> [ConnectionOwnerQuery: ConnectionApplication] = LocalConnectionAttribution.lookup
    ) {
        self.lookupOwners = lookupOwners
    }

    func rows(for request: Request) -> Rows {
        guard let (previous, rows) = published, previous.session == request.session,
              previous.grouped == request.grouped, previous.lookup == request.lookup else { return .empty }
        return rows
    }

    func refresh(_ request: Request, entries: [ConnectionEntry]) async {
        requestID &+= 1
        let id = requestID
        guard request.visible, !Task.isCancelled else { return }
        if published?.0.session != request.session || !request.lookup || !request.grouped {
            owners.removeAll()
        }
        let queries = await Self.queries(in: entries, enabled: request.lookup && request.grouped)
        guard id == requestID, !Task.isCancelled else { return }
        owners = owners.filter { queries.contains($0.key) }
        let initial = await Self.build(request, entries: entries, owners: owners)
        guard id == requestID, !Task.isCancelled else { return }
        published = (request, initial)

        let missing = queries.subtracting(owners.keys)
        guard !missing.isEmpty else { return }
        if !owners.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
        guard id == requestID, !Task.isCancelled else { return }
        let found = await lookupOwners(missing)
        guard id == requestID, !Task.isCancelled else { return }
        // Cache unresolved queries as `.unknown` for the lifetime of the connection so
        // periodic 2s refreshes do not repeatedly spawn lsof for unattributable sockets.
        for query in missing {
            owners[query] = found[query] ?? .unknown
        }
        guard !found.isEmpty else { return }
        let attributed = await Self.build(request, entries: entries, owners: owners)
        guard id == requestID, !Task.isCancelled else { return }
        published = (request, attributed)
    }

    nonisolated private static func queries(in entries: [ConnectionEntry], enabled: Bool) async -> Set<ConnectionOwnerQuery> {
        enabled ? Set(entries.compactMap(\.ownerQuery)) : []
    }

    nonisolated static func build(_ request: Request, entries: [ConnectionEntry],
                                  owners: [ConnectionOwnerQuery: ConnectionApplication]) async -> Rows {
        if !request.grouped, request.query.isEmpty { return Rows(entries: entries, groups: []) }
        var filtered = [ConnectionEntry]()
        filtered.reserveCapacity(entries.count)
        for var entry in entries {
            if Task.isCancelled { return .empty }
            if request.lookup, request.grouped, let key = entry.ownerQuery, let owner = owners[key] {
                entry.application = owner
            }
            if entry.matches(request.query, language: request.language) { filtered.append(entry) }
        }
        let groups = request.grouped ? ApplicationConnectionGroup.groups(for: filtered, language: request.language) : []
        return Rows(entries: filtered, groups: groups)
    }
}
