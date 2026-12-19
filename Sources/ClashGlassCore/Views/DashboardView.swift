import SwiftUI

struct DashboardPageMetrics {
    let availableWidth: CGFloat
    let horizontalInset = PageSurfaceMetrics.horizontalInset

    var contentWidth: CGFloat {
        max(570, PageSurfaceMetrics.contentWidth(availableWidth: availableWidth))
    }
}

struct DashboardView: View {
    @Bindable var store: AppStore
    let availableWidth: Double

    init(store: AppStore, availableWidth: Double = 640) {
        self.store = store
        self.availableWidth = availableWidth
    }

    var body: some View {
        ScrollView(.vertical) {
            glassLayout
        }
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private var glassLayout: some View {
        responsiveLayout
            .padding(.top, PageSurfaceMetrics.topInset)
            .padding(.horizontal, PageSurfaceMetrics.horizontalInset)
            .padding(.bottom, 92)
    }

    private var proxySubtitle: AppString {
        if store.runtimeSnapshot.phase == .cleanupPending { return .proxyRestorePending }
        if store.isSystemProxyEnabled { return .switchOn }
        if store.runtimeSnapshot.phase == .connecting { return .updating }
        return store.isStarted ? .switchOff : .proxyOnStart
    }

    private var tunSubtitle: AppString {
        if store.runtimeSnapshot.tun { return .switchOn }
        if store.isTunEnabled { return .tunOnStart }
        return store.isStarted ? .switchOff : .tunManual
    }

    private var responsiveLayout: some View {
        let contentWidth = DashboardPageMetrics(
            availableWidth: CGFloat(availableWidth)
        ).contentWidth
        let gap = CGFloat(DashboardTopRowLayoutMetrics.gap)
        let rightWidth = max(205, min(260, contentWidth * 0.28))
        let networkWidth = contentWidth - rightWidth - gap
        let columnWidth = (contentWidth - gap * 2) / 3
        let lowerRowHeight = CGFloat(DashboardRowMetrics.standardTotalHeight)
        let topRowHeight = CGFloat(DashboardTopRowLayoutMetrics.networkSpeedHeight)
        let shortHeight = CGFloat(DashboardTopRowLayoutMetrics.toggleCardHeight)

        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: gap) {
                NetworkSpeedCard(store: store)
                    .frame(width: networkWidth, height: topRowHeight)

                VStack(spacing: gap) {
                    ToggleStatusCard(
                        title: store.text(.systemProxy),
                        subtitle: store.text(proxySubtitle),
                        symbol: "arrow.up.left.and.arrow.down.right",
                        isOn: store.isSystemProxyEnabled,
                        enabled: store.canToggleSystemProxy
                    ) {
                        Task {
                            await store.toggleSystemProxy()
                        }
                    }
                    .frame(width: rightWidth, height: shortHeight)

                    ToggleStatusCard(
                        title: "TUN",
                        subtitle: store.text(tunSubtitle),
                        symbol: "waveform.path.ecg",
                        isOn: store.isTunEnabled,
                        enabled: !store.isRuntimeTransitioning
                    ) {
                        Task {
                            await store.setTunEnabled(!store.isTunEnabled)
                        }
                    }
                    .frame(width: rightWidth, height: shortHeight)
                }
                .frame(width: rightWidth, height: topRowHeight, alignment: .top)
            }
            .frame(height: topRowHeight, alignment: .top)

            HStack(alignment: .top, spacing: 16) {
                DashboardLowerRowCell(
                    width: columnWidth,
                    height: lowerRowHeight
                ) {
                    OutboundModeCard(store: store)
                }

                DashboardLowerRowCell(
                    width: columnWidth,
                    height: lowerRowHeight
                ) {
                    VStack(spacing: 16) {
                        NetworkDetectionCard(store: store)
                            .frame(height: shortHeight, alignment: .top)

                        IntranetIPCard(store: store)
                            .frame(height: shortHeight, alignment: .top)
                    }
                    .frame(
                        width: columnWidth,
                        height: lowerRowHeight,
                        alignment: .top
                    )
                }

                DashboardLowerRowCell(
                    width: columnWidth,
                    height: lowerRowHeight
                ) {
                    TrafficUsageCard(store: store)
                }
            }
            .frame(height: lowerRowHeight, alignment: .top)
        }
        .frame(width: contentWidth, alignment: .leading)
    }
}

private struct DashboardLowerRowCell<Content: View>: View {
    let width: CGFloat
    let height: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        ZStack(alignment: .topLeading) {
            content
                .frame(width: width, height: height, alignment: .topLeading)
        }
        .frame(width: width, height: height, alignment: .topLeading)
    }
}

private struct CardHeader: View {
    let symbol: String
    let title: String
    var trailing: String?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .bold))
                .frame(width: 17)
            Text(title)
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(palette.tertiaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.70)
            }
        }
        .foregroundStyle(palette.secondaryText)
    }
}

private struct NetworkSpeedCard: View {
    @Bindable var store: AppStore

    var body: some View {
        let up = store.isStarted ? store.uploadSpeedText : "0B/s"
        let down = store.isStarted ? store.downloadSpeedText : "0B/s"
        GlassCard(radius: 14, padding: 0) {
            VStack(spacing: 0) {
                CardHeader(symbol: "speedometer", title: store.text(.networkSpeed), trailing: "↑ \(up)   ↓ \(down)")
                    .padding(.horizontal, 16)
                    .padding(.top, 15)

                NetworkCurve(samples: store.isStarted ? store.speedSamples : Array(repeating: 0.0, count: 12))
                    .padding(.top, 8)
            }
        }
    }
}

private struct NetworkCurve: View {
    let samples: [Double]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        Canvas { context, size in
            let values = samples.isEmpty ? [0, 0] : samples
            let maxValue = max(values.max() ?? 1, 1)
            let points = values.enumerated().map { index, value in
                let x = size.width * CGFloat(index) / CGFloat(max(values.count - 1, 1))
                let normalized = CGFloat(value / maxValue)
                let y = size.height * (0.83 - normalized * 0.60)
                return CGPoint(x: x, y: y)
            }

            var line = Path()
            line.move(to: points.first ?? CGPoint(x: 0, y: size.height * 0.83))
            for point in points.dropFirst() {
                line.addLine(to: point)
            }

            var fill = line
            fill.addLine(to: CGPoint(x: size.width, y: size.height))
            fill.addLine(to: CGPoint(x: 0, y: size.height))
            fill.closeSubpath()

            context.fill(
                fill,
                with: .linearGradient(
                    Gradient(colors: [
                        palette.rose.opacity(colorScheme == .dark ? 0.16 : 0.38),
                        palette.brown.opacity(0.04),
                    ]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )
            context.stroke(line, with: .color(palette.brown.opacity(colorScheme == .dark ? 0.92 : 0.78)), lineWidth: 2.2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ToggleStatusCard: View {
    let title: String
    let subtitle: String
    let symbol: String
    let isOn: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        GlassCard(radius: 14, padding: 15) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 7) {
                        Image(systemName: symbol)
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 15)
                        Text(title)
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.62)
                            .layoutPriority(1)
                    }
                    Text(subtitle)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                        .help(subtitle)
                }
                .layoutPriority(1)

                Spacer(minLength: 2)

                LiquidToggle(title: title, isOn: isOn, compact: true, action: action)
                    .disabled(!enabled)
                    .help(subtitle)
                    .accessibilityHint(subtitle)
            }
        }
    }
}

private struct OutboundModeCard: View {
    @Bindable var store: AppStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GlassCard(
            radius: 14,
            padding: CGFloat(OutboundModeLayoutMetrics.cardPadding)
        ) {
            VStack(
                alignment: .leading,
                spacing: CGFloat(OutboundModeLayoutMetrics.titleSpacing)
            ) {
                CardHeader(symbol: "arrow.triangle.branch", title: store.text(.outboundMode))
                    .frame(
                        height: CGFloat(OutboundModeLayoutMetrics.headerHeight),
                        alignment: .leading
                    )
                VStack(alignment: .leading, spacing: CGFloat(OutboundModeLayoutMetrics.rowSpacing)) {
                    ForEach(OutboundMode.allCases) { mode in
                        ModeRow(title: store.text(mode.titleKey), selected: store.selectedMode == mode) {
                            Task { await store.setOutboundMode(mode) }
                        }
                    }
                }
                .modifier(LiquidSelectionTrack {
                    let tint = GlassPalette(colorScheme: colorScheme).rose
                    Color.clear
                        .modifier(LiquidControlSurface(radius: 10, tint: tint.opacity(0.36)))
                        .overlay { Circle().fill(tint).frame(width: 9, height: 9) }
                })
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private struct ModeRow: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(title, action: action)
            .buttonStyle(ModeRowStyle(selected: selected, hovering: hovering))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .onHover { hovering = $0 }
    }
}

private struct ModeRowStyle: ButtonStyle {
    let selected: Bool
    let hovering: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        HStack(spacing: 10) {
            Circle()
                .strokeBorder(selected || hovering ? palette.selectionStroke : palette.secondaryText.opacity(0.68),
                              lineWidth: 1.2)
                .background {
                    Circle().fill(palette.selectionHover)
                        .opacity(!selected && (hovering || configuration.isPressed) ? 1 : 0)
                }
                .frame(width: 20, height: 20)
                .liquidSelectionAnchor(selected)
                .scaleEffect(SelectionControlMotion.indicatorScale(
                    isHovering: hovering, isPressed: configuration.isPressed, reduceMotion: reduceMotion
                ))
                .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.18), value: hovering)
                .animation(reduceMotion ? nil : .spring(duration: 0.21, bounce: 0.16), value: configuration.isPressed)
                .frame(width: 30, height: 30)

            configuration.label
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .foregroundStyle(palette.primaryText)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: ModeRowInteractionPolicy.minimumHitHeight, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct NetworkDetectionCard: View {
    @Bindable var store: AppStore

    var body: some View {
        GlassCard(radius: 14, padding: 15) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 9) {
                    FlagBadge(countryCode: store.networkCountryCode)
                    Text(store.text(.networkDetection))
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                    Spacer(minLength: 0)
                }
                Text(store.externalIP)
                    .font(.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
            }
        }
    }
}

private struct FlagBadge: View {
    let countryCode: String

    var body: some View {
        Text(NetworkIdentity(ip: "", countryCode: countryCode, countryName: "").flagEmoji)
            .font(.system(size: 18))
            .frame(width: 22, height: 16)
    }
}

private struct IntranetIPCard: View {
    @Bindable var store: AppStore

    var body: some View {
        GlassCard(radius: 14, padding: 15) {
            VStack(alignment: .leading, spacing: 10) {
                CardHeader(symbol: "rectangle.connected.to.line.below", title: store.text(.intranetIP))
                Text(store.intranetIP)
                    .font(.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
            }
        }
    }
}

struct TrafficUsageCard: View {
    @Bindable var store: AppStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        let totals = store.isStarted ? store.trafficUsageTotals : .zero
        GlassCard(radius: 14, padding: 15) {
            VStack(alignment: .leading, spacing: 12) {
                CardHeader(symbol: "chart.pie.fill", title: store.text(.trafficUsage))

                HStack(spacing: 14) {
                    DonutView(totals: totals)
                        .frame(width: 58, height: 58)
                    VStack(alignment: .leading, spacing: 8) {
                        LegendRow(
                            color: palette.rose,
                            title: store.text(.upload),
                            fraction: totals.uploadFraction
                        )
                        LegendRow(
                            color: palette.tertiaryText.opacity(0.75),
                            title: store.text(.download),
                            fraction: totals.downloadFraction
                        )
                    }
                }

                VStack(spacing: 8) {
                    TrafficLine(symbol: "arrow.up", value: store.isStarted ? store.uploadTotalText : "0", unit: store.isStarted ? store.uploadTrafficUnit : "B")
                    TrafficLine(symbol: "arrow.down", value: store.isStarted ? store.downloadTotalText : "0", unit: store.isStarted ? store.downloadTrafficUnit : "B")
                }
            }
        }
    }
}

private struct DonutView: View {
    let totals: TrafficUsageTotals
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        ZStack {
            Circle()
                .stroke(palette.cardStroke, lineWidth: 10)
            Circle()
                .stroke(palette.tertiaryText.opacity(0.75), lineWidth: 10)
                .opacity(totals.hasTraffic ? 1 : 0)
            Circle()
                .trim(from: 0, to: totals.uploadFraction ?? 0)
                .stroke(palette.rose, style: StrokeStyle(lineWidth: 10, lineCap: .butt))
                .rotationEffect(.degrees(-90))
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.30), value: totals)
        .accessibilityHidden(true)
    }
}

private struct LegendRow: View {
    let color: Color
    let title: String
    let fraction: Double?

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(color)
                .frame(width: 20, height: 8)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
                Group {
                    if let fraction {
                        Text(fraction, format: .percent.precision(.fractionLength(1)))
                    } else {
                        Text("—")
                    }
                }
                .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct TrafficLine: View {
    let symbol: String
    let value: String
    let unit: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        HStack {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(palette.tertiaryText)
                .frame(width: 15)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(unit)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(palette.tertiaryText)
                .lineLimit(1)
        }
    }
}
