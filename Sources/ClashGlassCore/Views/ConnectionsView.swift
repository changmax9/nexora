import SwiftUI

struct ConnectionsView: View {
    @Bindable var store: AppStore
    @State private var query = ""
    @State private var localOwners: [ConnectionOwnerQuery: ConnectionApplication] = [:]
    @AppStorage("connectionListGrouping") private var grouping = ConnectionGrouping.connections

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesLocalLookup = grouping == .applications && store.allowsConnectionProcessLookup
        let ownerQueries: Set<ConnectionOwnerQuery> = usesLocalLookup ? Set(store.connections.compactMap(\.ownerQuery)) : []
        let entries = ownerQueries.isEmpty ? store.connections : store.connections.map { entry in
            guard let key = entry.ownerQuery, let owner = localOwners[key] else { return entry }
            var resolved = entry
            resolved.application = owner
            return resolved
        }
        let visibleConnections = search.isEmpty ? entries : entries.filter { $0.matches(search, language: store.language) }
        FeaturePage(
            searchText: $query,
            placeholder: "\(store.text(.search)) \(store.text(.connections))",
            actions: [
                .init(id: "closeAll", title: store.text(.closeAll), symbol: "trash") {
                    Task {
                        await store.closeAllConnections()
                    }
                },
                .init(id: "refresh", title: store.text(.refresh), symbol: "arrow.clockwise") {
                    Task {
                        await store.refreshConnections()
                    }
                },
            ]
        ) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    PillSegment(values: ConnectionGrouping.allCases, selection: $grouping) { mode in
                        store.text(mode == .connections ? .allConnections : .connectionsByApp)
                    }
                    Spacer(minLength: 0)
                    StatusChip(
                        text: "\(visibleConnections.count) \(store.text(.connections))",
                        symbol: "network"
                    )
                }
                if visibleConnections.isEmpty {
                    EmptyGlassState(
                        title: store.text(store.connections.isEmpty ? .noConnections : .noMatchingConnections),
                        symbol: store.connections.isEmpty ? "network.slash" : "magnifyingglass"
                    )
                } else if grouping == .applications {
                    Text(store.text(.activeConnectionTrafficHint))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    LazyVStack(spacing: 8) {
                        ForEach(ApplicationConnectionGroup.groups(for: visibleConnections, language: store.language)) { group in
                            ApplicationConnectionsSection(group: group, language: store.language, query: search) {
                                connectionTable(group.connections)
                            }
                        }
                    }
                } else {
                    GlassCard(radius: 16, padding: 0) { connectionTable(visibleConnections) }
                }
            }
        }
        .task(id: ownerQueries) {
            let retained = localOwners.filter { ownerQueries.contains($0.key) }
            let missing = ownerQueries.subtracting(retained.keys)
            guard !missing.isEmpty else {
                if retained.count != localOwners.count {
                    localOwners = retained
                }
                return
            }
            if !retained.isEmpty {
                do {
                    try await Task.sleep(for: .milliseconds(350))
                } catch {
                    return
                }
            }
            let found = await LocalConnectionAttribution.lookup(missing)
            guard !Task.isCancelled else { return }
            localOwners = retained.merging(found) { _, new in new }
        }
    }

    private func connectionTable(_ connections: [ConnectionEntry]) -> some View {
        LazyVStack(spacing: 0) {
            ConnectionHeader(language: store.language)
            Divider().opacity(0.16)
            ForEach(connections) { connection in
                ConnectionRow(connection: connection, showsBlock: true, closeTitle: store.text(.closeConnection)) {
                    Task { await store.closeConnection(connection) }
                }
                if connection.id != connections.last?.id {
                    Divider().padding(.leading, 16).opacity(0.12)
                }
            }
        }
    }
}

private enum ConnectionGrouping: String, CaseIterable, Identifiable {
    case connections, applications
    var id: Self { self }
}

private struct ApplicationConnectionsSection<Rows: View>: View {
    let group: ApplicationConnectionGroup
    let language: AppLanguage
    let query: String
    @ViewBuilder let rows: () -> Rows
    @State private var isExpanded = false
    @State private var searchExpanded = true
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    private var currentlyExpanded: Bool {
        query.isEmpty ? isExpanded : searchExpanded
    }

    var body: some View {
        GlassCard(radius: 14, padding: 0) {
            VStack(alignment: .leading, spacing: 0) {
                VStack {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                            if query.isEmpty {
                                isExpanded.toggle()
                            } else {
                                searchExpanded.toggle()
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 14, height: 14)
                                .rotationEffect(.degrees(currentlyExpanded ? 0 : -90))
                            Text(group.id.title(language: language))
                                .font(.system(size: 14, weight: .bold, design: .rounded))
                                .lineLimit(1)
                                .help(group.id == .unknown ? language.text(.applicationNotReported) : group.id.identityLabel)
                            Text("\(group.connections.count)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("\(group.connections.count) \(language.text(.connections))")
                            Spacer(minLength: 4)
                            amount(group.traffic.uploadText, label: .upload, symbol: "arrow.up")
                            amount(group.traffic.downloadText, label: .download, symbol: "arrow.down")
                        }
                        .font(.system(size: 12, weight: .medium))
                        .padding(12)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(language.text(currentlyExpanded ? .collapse : .expand))
                }
                .accessibilityElement(children: .contain)

                ClippedDisclosureContent(isExpanded: currentlyExpanded) {
                    rows()
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                }
            }
        }
        .onChange(of: query) { searchExpanded = true }
    }

    private func amount(_ text: String, label: AppString, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .monospacedDigit()
            .fixedSize()
            .accessibilityLabel("\(language.text(label)) \(text)")
            .help(language.text(label))
    }
}

private struct ConnectionHeader: View {
    let language: AppLanguage

    var body: some View {
        HStack(spacing: 12) {
            Group {
                HeaderText(language.text(.host))
                    .frame(maxWidth: .infinity, alignment: .leading)
                HeaderText(language.text(.rule))
                    .frame(maxWidth: .infinity, alignment: .leading)
                HeaderText(language.text(.chain))
                    .frame(maxWidth: .infinity, alignment: .leading)
                HeaderText(language.text(.upload))
                    .frame(width: 64, alignment: .trailing)
                HeaderText(language.text(.download))
                    .frame(width: 64, alignment: .trailing)
                Color.clear.frame(width: 32, height: 1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

struct ConnectionRow: View {
    let connection: ConnectionEntry
    let showsBlock: Bool
    var closeTitle = "Close Connection"
    var closeAction: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        HStack(spacing: 12) {
            Group {
                Text(connection.host)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(connection.host)
                Text(connection.rule)
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(connection.rule)
                Text(connection.chain)
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(connection.chain)
                Text(connection.traffic.uploadText)
                    .monospacedDigit()
                    .lineLimit(1)
                    .frame(width: 64, alignment: .trailing)
                Text(connection.traffic.downloadText)
                    .monospacedDigit()
                    .lineLimit(1)
                    .frame(width: 64, alignment: .trailing)
                if showsBlock {
                    LiquidIconButton(
                        title: closeTitle,
                        symbol: "xmark",
                        tint: palette.secondaryText.opacity(0.14),
                        size: 24
                    ) {
                        closeAction?()
                    }
                    .frame(width: 32)
                }
            }
        }
        .font(.system(size: 12, weight: .semibold, design: .rounded))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

private struct HeaderText: View {
    let value: String

    init(_ value: String) {
        self.value = value
    }

    var body: some View {
        Text(value)
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}
