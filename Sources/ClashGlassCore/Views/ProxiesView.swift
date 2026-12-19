import SwiftUI

private enum ProxiesDisplayMode: String, CaseIterable, Identifiable {
    case tab
    case list

    var id: Self { self }
}

enum ProxyNodeSortOrder: String, CaseIterable, Identifiable, Sendable {
    case `default`
    case latency

    var id: Self { self }

    func sorted(_ nodes: [ProxyNode]) -> [ProxyNode] {
        guard self == .latency else { return nodes }
        return nodes.enumerated()
            .sorted { lhs, rhs in
                let left = lhs.element
                let right = rhs.element
                if left.isGroup != right.isGroup {
                    return !left.isGroup
                }
                switch (left.latency, right.latency) {
                case let (l?, r?) where l != r:
                    return l < r
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    return lhs.offset < rhs.offset
                }
            }
            .map(\.element)
    }
}

struct ProxiesView: View {
    @Bindable var store: AppStore
    @State private var query = ""
    @State private var displayMode: ProxiesDisplayMode = .tab
    @State private var nodeFilter: ProxyNodeFilter = .all
    @State private var sortOrder: ProxyNodeSortOrder = .default
    @State private var expansionState = ProxyGroupExpansionState()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    var body: some View {
        let groups = filteredGroups
        FeaturePage(
            searchText: $query,
            placeholder: "\(store.text(.search)) \(store.text(.proxies))",
            actions: toolbarActions
        ) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    if let profile = store.selectedManagedProfile {
                        Label(profile.name, systemImage: "doc.text")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack {
                        PillSegment(
                            values: ProxiesDisplayMode.allCases,
                            selection: $displayMode
                        ) { displayModeTitle($0) }
                        Spacer()
                        if store.isLatencyTesting {
                            ProgressView(value: store.latencyTestProgress.fraction)
                                .progressViewStyle(.linear)
                                .frame(width: 72)
                            StatusChip(
                                text: store.latencyTestProgress.text(language: store.language),
                                symbol: "waveform.path.ecg"
                            )
                        } else {
                            StatusChip(
                                text: "\(uniqueNodeCount(in: groups)) \(store.text(.nodes))",
                                symbol: "point.3.connected.trianglepath.dotted"
                            )
                        }
                    }

                    HStack(spacing: 10) {
                        PillSegment(
                            values: ProxyNodeFilter.allCases,
                            selection: $nodeFilter
                        ) { $0.title(language: store.language) }
                        Spacer(minLength: 8)
                        PillSegment(
                            values: ProxyNodeSortOrder.allCases,
                            selection: $sortOrder
                        ) { sortOrderTitle($0) }
                    }
                }

                if groups.isEmpty {
                    EmptyGlassState(title: store.text(.noProxyNodes), symbol: "point.3.connected.trianglepath.dotted")
                } else if displayMode == .tab {
                    tabContent(groups)
                } else {
                    listContent(groups)
                }
            }
        }
        .task(id: store.selectedManagedProfileID) {
            guard store.selectedManagedProfileID != nil else { return }
            await store.refreshProxies()
        }
        .onChange(of: store.selectedManagedProfileID) {
            query = ""
            nodeFilter = .all
            expansionState = ProxyGroupExpansionState()
        }
    }

    private var toolbarActions: [FeatureAction] {
        [
            FeatureAction(
                id: "refresh",
                title: store.isLatencyTesting ? store.latencyTestProgress.text(language: store.language) : store.text(.refresh),
                symbol: store.isLatencyTesting ? "hourglass" : "arrow.clockwise",
                isDisabled: store.isLatencyTesting || store.isRuntimeTransitioning
            ) {
                Task { await store.refreshProxiesAndLatency() }
            },
            FeatureAction(id: "settings", title: store.text(.settings), symbol: "slider.horizontal.3") {
                store.selectedSection = .settings
            },
        ]
    }

    private var filteredGroups: [ProxyGroup] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let modeFilteredGroups = ProxiesGroupVisibilityPolicy.visibleGroups(
            from: store.selectedProfileProxyGroups,
            mode: store.selectedMode
        )
        return modeFilteredGroups.compactMap { group in
            let groupMatchesQuery = trimmed.isEmpty
                || group.name.localizedCaseInsensitiveContains(trimmed)
            let nodes = sortOrder.sorted(group.nodes.filter {
                let matchesNodeFilter = nodeFilter.matches($0)
                let matchesQuery = groupMatchesQuery
                    || $0.name.localizedCaseInsensitiveContains(trimmed)
                    || $0.region.localizedCaseInsensitiveContains(trimmed)
                return matchesNodeFilter && matchesQuery
            })
            guard !nodes.isEmpty else { return nil }
            return ProxyGroup(
                name: group.name,
                policy: group.policy,
                kind: group.kind,
                testURL: group.testURL,
                nodes: nodes
            )
        }
    }

    private func uniqueNodeCount(in groups: [ProxyGroup]) -> Int {
        var seen = Set<String>()
        for group in groups {
            for node in group.nodes where !node.isGroup {
                seen.insert(node.name)
            }
        }
        return seen.count
    }

    private func tabContent(_ groups: [ProxyGroup]) -> some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        return LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(groups) { group in
                let isExpanded = expansionState.isExpanded(group.name)
                GlassCard(radius: 16, padding: 0, interactive: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.20)) {
                                expansionState.toggle(group.name)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "square.stack.3d.down.right.fill")
                                    .font(.system(size: 15, weight: .bold))
                                Text(group.name)
                                    .font(.system(size: 15, weight: .bold, design: .rounded))
                                StatusChip(
                                    text: group.kind.isAutomatic
                                        ? "\(store.text(.automatic)) · \(store.language.localizedProxyType(group.policy))"
                                        : store.language.localizedProxyType(group.policy),
                                    symbol: group.kind.isAutomatic ? "bolt.horizontal.circle" : nil,
                                    tint: palette.rose
                                )
                                Spacer()
                                StatusChip(text: "\(group.nodes.count)", symbol: "server.rack")
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 11, weight: .bold))
                                    .frame(width: 24, height: 24)
                                    .rotationEffect(.degrees(isExpanded ? 0 : -90))
                            }
                            .foregroundStyle(palette.secondaryText)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(LiquidRowStyle(radius: 16))
                        .help(
                            "\(isExpanded ? store.text(.collapse) : store.text(.expand)) \(group.name)"
                        )
                        .accessibilityLabel(
                            "\(isExpanded ? store.text(.collapse) : store.text(.expand)) \(group.name)"
                        )

                        ClippedDisclosureContent(isExpanded: isExpanded) {
                            Divider().opacity(0.16)

                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 176), spacing: 10)], spacing: 10) {
                                ForEach(group.nodes) { node in
                                    ProxyNodeCard(
                                        node: node,
                                        displayRegion: store.language.localizedProxyType(node.region),
                                        isTesting: store.isLatencyTesting || store.testingLatencyNodeNames.contains(node.name),
                                        testLatencyTitle: store.text(.testLatency),
                                        onTestLatency: node.isGroup ? nil : {
                                            Task {
                                                await store.delayTestNode(groupName: group.name, nodeName: node.name)
                                            }
                                        }
                                    ) {
                                        Task {
                                            await store.selectProxyRemote(groupName: group.name, nodeName: node.name)
                                        }
                                    }
                                }
                            }
                            .padding(12)
                        }
                    }
                }
            }
        }
    }

    private func listContent(_ groups: [ProxyGroup]) -> some View {
        GlassCard(radius: 16, padding: 0, interactive: false) {
            LazyVStack(spacing: 0) {
                ForEach(groups) { group in
                    ForEach(group.nodes) { node in
                        ProxyNodeRow(
                            group: group.name,
                            node: node,
                            displayRegion: store.language.localizedProxyType(node.region),
                            isTesting: store.isLatencyTesting || store.testingLatencyNodeNames.contains(node.name),
                            testLatencyTitle: store.text(.testLatency),
                            onTestLatency: node.isGroup ? nil : {
                                Task {
                                    await store.delayTestNode(groupName: group.name, nodeName: node.name)
                                }
                            }
                        ) {
                            Task {
                                await store.selectProxyRemote(groupName: group.name, nodeName: node.name)
                            }
                        }
                        Divider().padding(.leading, 46).opacity(0.14)
                    }
                }
            }
        }
    }

    private func displayModeTitle(_ mode: ProxiesDisplayMode) -> String {
        switch mode {
        case .tab: store.text(.tab)
        case .list: store.text(.list)
        }
    }

    private func sortOrderTitle(_ order: ProxyNodeSortOrder) -> String {
        switch order {
        case .default: store.text(.sortDefault)
        case .latency: store.text(.sortByLatency)
        }
    }
}

enum ProxiesGroupVisibilityPolicy {
    static func visibleGroups(from groups: [ProxyGroup], mode: OutboundMode) -> [ProxyGroup] {
        guard mode != .global else { return groups }
        let nonGlobal = groups.filter { $0.name != "GLOBAL" }
        return nonGlobal.isEmpty ? groups : nonGlobal
    }
}

private struct ProxyNodeCard: View {
    let node: ProxyNode
    let displayRegion: String
    let isTesting: Bool
    let testLatencyTitle: String
    let onTestLatency: (() -> Void)?
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        let button = Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: node.isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(node.isSelected ? palette.rose : palette.tertiaryText)
                    Spacer()
                    Text(latencyText)
                        .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(latencyColor(palette: palette))
                }
                Text(node.name)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                Text(displayRegion)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
        }

        Group {
            if node.isSelected {
                button.buttonStyle(LiquidGlassButtonStyle(
                    radius: 12, tint: palette.rose.opacity(0.33),
                    hoverScale: 1.012, pressedScale: 0.985
                ))
            } else {
                button.buttonStyle(ProxyNodeLightweightCardStyle(radius: 12))
            }
        }
        .accessibilityAddTraits(node.isSelected ? .isSelected : [])
        .help(node.name)
        .contextMenu {
            if let onTestLatency {
                Button(action: onTestLatency) {
                    Label(testLatencyTitle, systemImage: "waveform.path.ecg")
                }
                .disabled(isTesting)
            }
        }
    }

    private var latencyText: String {
        node.latency.map { "\($0) ms" } ?? (isTesting ? "…" : "—")
    }

    private func latencyColor(palette: GlassPalette) -> Color {
        palette.latencyColor(for: node.latency)
    }
}

/// Keeps dense unselected proxy cards free of per-item native glass compositing
/// passes while preserving crisp rounded framing and subtle hover/press feedback.
private struct ProxyNodeLightweightCardStyle: ButtonStyle {
    let radius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        ProxyNodeLightweightCardBody(
            label: configuration.label,
            radius: radius,
            isPressed: configuration.isPressed
        )
    }
}

private struct ProxyNodeLightweightCardBody<Label: View>: View {
    let label: Label
    let radius: CGFloat
    let isPressed: Bool
    @State private var isHovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let fill: Color = if solid {
            Color(nsColor: .controlBackgroundColor)
        } else if isPressed {
            palette.selectionFill.opacity(0.62)
        } else if isHovering {
            palette.selectionHover
        } else {
            palette.cardFill
        }
        let stroke = isHovering ? palette.selectionStroke.opacity(0.55) : palette.cardStroke.opacity(0.75)

        label
            .background {
                shape.fill(fill)
                    .overlay {
                        shape.strokeBorder(stroke, lineWidth: 0.75)
                    }
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            .opacity(isPressed ? 0.90 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovering)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: isPressed)
            .onHover { isHovering = $0 }
    }
}

private struct ProxyNodeRow: View {
    let group: String
    let node: ProxyNode
    let displayRegion: String
    let isTesting: Bool
    let testLatencyTitle: String
    let onTestLatency: (() -> Void)?
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: node.isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(node.isSelected ? palette.rose : palette.secondaryText)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(node.name)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                    Text(group)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(palette.tertiaryText)
                }
                Spacer()
                StatusChip(text: displayRegion, symbol: nil)
                Text(latencyText)
                    .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(latencyColor(palette: palette))
                    .frame(width: 58, alignment: .trailing)
            }
            .foregroundStyle(palette.primaryText)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
        .buttonStyle(LiquidRowStyle(selected: node.isSelected))
        .accessibilityAddTraits(node.isSelected ? .isSelected : [])
        .help(node.name)
        .contextMenu {
            if let onTestLatency {
                Button(action: onTestLatency) {
                    Label(testLatencyTitle, systemImage: "waveform.path.ecg")
                }
                .disabled(isTesting)
            }
        }
    }

    private var latencyText: String {
        node.latency.map { "\($0) ms" } ?? (isTesting ? "…" : "—")
    }

    private func latencyColor(palette: GlassPalette) -> Color {
        palette.latencyColor(for: node.latency)
    }
}
