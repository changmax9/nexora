import SwiftUI

public struct AppSettingsView: View {
    @Bindable private var store: AppStore
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isLatencyTestURLFocused: Bool
    @State private var latencyTestURLDraft: String

    public init(store: AppStore) {
        self.store = store
        _latencyTestURLDraft = State(initialValue: store.latencyTestURL)
    }

    public var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(store.text(.settings))
                        .font(.system(size: 23, weight: .bold, design: .rounded))
                    Text(store.text(.settingsSubtitle))
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }

                glassSettings
                startupSettings
                appearanceSettings
                languageSettings
                latencySettings
                aboutSettings
            }
            .padding(PageSurfaceMetrics.horizontalInset)
        }
        .scrollIndicators(.hidden)
        .foregroundStyle(palette.primaryText)
        .environment(\.locale, store.language.locale)
    }

    private var glassSettings: some View {
        SettingsGroup(title: store.text(.glassAppearance), symbol: "square.on.square") {
            VStack(alignment: .leading, spacing: 18) {
                Text(store.text(.glassBlurHint))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                blurSlider(title: store.text(.blurStrength), value: $store.blurStrength)
                HStack {
                    Text(store.text(.glassAccessibilityHint))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 12)
                    Button(store.text(.resetGlassAppearance)) { store.resetGlassAppearance() }
                        .controlSize(.small)
                }
            }
            .padding(16)
        }
    }

    private func blurSlider(title: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                    .font(.system(size: 12, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: 0...1, step: 0.05)
                .accessibilityLabel(title)
                .accessibilityValue(value.wrappedValue.formatted(.percent.precision(.fractionLength(0))))
        }
    }

    private var startupSettings: some View {
        SettingsGroup(title: store.text(.startup), symbol: "power") {
            VStack(spacing: 0) {
                HStack {
                    Text(store.text(.launchAtLogin))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                    Spacer()
                    LiquidToggle(isOn: store.launchAtLogin) {
                        store.setLaunchAtLogin(!store.launchAtLogin)
                    }
                    .accessibilityLabel(store.text(.launchAtLogin))
                    .accessibilityAddTraits(store.launchAtLogin ? .isSelected : [])
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)

                Divider().opacity(0.12)

                HStack {
                    Text(store.text(.autoConnectOnLaunch))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                    Spacer()
                    LiquidToggle(isOn: store.autoConnectOnLaunch) {
                        store.autoConnectOnLaunch.toggle()
                    }
                    .accessibilityLabel(store.text(.autoConnectOnLaunch))
                    .accessibilityAddTraits(store.autoConnectOnLaunch ? .isSelected : [])
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }
        }
    }

    private var appearanceSettings: some View {
        SettingsGroup(title: store.text(.appearance), symbol: "paintbrush") {
            VStack(spacing: 0) {
                HStack {
                    Text(store.text(.colorScheme))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                    Spacer()
                    PillSegment(
                        values: AppAppearance.allCases,
                        selection: $store.appearanceMode
                    ) { appearanceTitle($0) }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                Divider().opacity(0.12)

                AccentColorPicker(
                    title: store.text(.accentColor),
                    selectedTitle: store.text(.selected),
                    selection: $store.accent
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                Divider().opacity(0.12)

                HStack {
                    Text(store.text(.reduceMotion))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                    Spacer()
                    LiquidToggle(isOn: store.reduceMotion) {
                        store.reduceMotion.toggle()
                    }
                    .accessibilityLabel(store.text(.reduceMotion))
                    .accessibilityAddTraits(store.reduceMotion ? .isSelected : [])
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }
        }
    }

    private var latencySettings: some View {
        SettingsGroup(title: store.text(.latencyTesting), symbol: "speedometer") {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 18) {
                        Text(store.text(.latencyTestURL))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                        Spacer()
                        TextField(LatencyTestPlan.defaultTestURL, text: $latencyTestURLDraft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .modifier(SettingsControlGlass())
                            .overlay {
                                RoundedRectangle(cornerRadius: 10)
                                    .strokeBorder(isLatencyTestURLFocused ? Color.accentColor : .clear, lineWidth: 2)
                            }
                            .accessibilityLabel(store.text(.latencyTestURL))
                            .focused($isLatencyTestURLFocused)
                            .onSubmit(commitLatencyTestURL)
                            .onChange(of: isLatencyTestURLFocused) { _, isFocused in
                                if !isFocused {
                                    commitLatencyTestURL()
                                }
                            }
                            .frame(maxWidth: 360)
                    }
                    HStack(spacing: 6) {
                        Spacer()
                        ForEach(LatencyTestPlan.presetURLs) { preset in
                            let isSelected = store.latencyTestURL == preset.url
                            Button(preset.title) {
                                latencyTestURLDraft = preset.url
                                commitLatencyTestURL()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                isSelected
                                    ? store.accent.color(for: colorScheme).opacity(0.22)
                                    : Color.primary.opacity(0.06),
                                in: Capsule(style: .continuous)
                            )
                            .foregroundStyle(isSelected ? store.accent.color(for: colorScheme) : .secondary)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Divider().opacity(0.12)

                HStack(alignment: .center, spacing: 18) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.text(.unifiedDelay))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                        Text(store.text(.unifiedDelayHint))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    LiquidToggle(isOn: store.unifiedDelay) {
                        store.unifiedDelay.toggle()
                    }
                    .accessibilityLabel(store.text(.unifiedDelay))
                    .accessibilityAddTraits(store.unifiedDelay ? .isSelected : [])
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)

                Divider().opacity(0.12)

                HStack(alignment: .firstTextBaseline, spacing: 18) {
                    Text(store.text(.latencyTestTimeout))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                    Spacer()
                    HStack(spacing: 10) {
                        Button {
                            store.latencyTestTimeoutMilliseconds -= 500
                        } label: {
                            Image(systemName: "minus")
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .disabled(store.latencyTestTimeoutMilliseconds <= LatencyTestSettings.minimumTimeoutMilliseconds)
                        .accessibilityLabel("\(store.text(.latencyTestTimeout)) − 500 ms")
                        Text("\(store.latencyTestTimeoutMilliseconds) ms")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .frame(width: 76)
                        Button {
                            store.latencyTestTimeoutMilliseconds += 500
                        } label: {
                            Image(systemName: "plus")
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .disabled(store.latencyTestTimeoutMilliseconds >= LatencyTestSettings.maximumTimeoutMilliseconds)
                        .accessibilityLabel("\(store.text(.latencyTestTimeout)) + 500 ms")
                    }
                    .buttonStyle(.plain)
                    .padding(5)
                    .modifier(SettingsControlGlass())
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }
        }
        .onAppear {
            latencyTestURLDraft = store.latencyTestURL
            store.refreshLaunchAtLoginStatus()
        }
        .onDisappear(perform: commitLatencyTestURL)
    }

    private var languageSettings: some View {
        SettingsGroup(title: store.text(.language), symbol: "globe") {
            HStack {
                Text(store.text(.language))
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                Spacer()
                LanguageGlassSelector(selection: $store.language, title: store.text(.language), accent: store.accent.color(for: colorScheme))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
    }

    private var aboutSettings: some View {
        VStack(spacing: 14) {
            SettingsGroup(title: store.text(.about), symbol: "info.circle") {
                HStack(alignment: .center, spacing: 14) {
                    Text(store.text(.version))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                    Spacer()
                    Text(appVersion)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    LiquidActionButton(
                        title: store.isCheckingForUpdates
                            ? store.text(.checkingForUpdates)
                            : store.text(.checkForUpdates),
                        symbol: "arrow.triangle.2.circlepath",
                        tint: store.accent.color(for: colorScheme).opacity(0.24),
                        compact: true
                    ) {
                        store.requestManualUpdateCheck()
                    }
                    .disabled(store.isCheckingForUpdates)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)

                Divider().opacity(0.12)

                SettingsValueRow(
                    title: store.text(.engine),
                    value: store.text(.poweredByMihomo)
                )

                if let latest = store.latestAnnouncement {
                    Divider().opacity(0.12)

                    HStack(alignment: .center, spacing: 14) {
                        Text(store.text(.announcementRowTitle))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                        Spacer()
                        Text(latest.resolvedContent(for: store.language).title)
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        LiquidActionButton(
                            title: store.text(.viewLatestAnnouncement),
                            symbol: "megaphone",
                            tint: store.accent.color(for: colorScheme).opacity(0.24),
                            compact: true
                        ) {
                            store.reopenLatestAnnouncement()
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                }
            }

            SettingsGroup(title: store.text(.legalNotice), symbol: "exclamationmark.shield") {
                SettingsLegalNotice(
                    title: store.text(.permittedUse),
                    text: store.text(.disclaimerPurpose)
                )
                SettingsLegalNotice(
                    title: store.text(.yourResponsibility),
                    text: store.text(.disclaimerResponsibility)
                )
                SettingsLegalNotice(
                    title: store.text(.noWarranty),
                    text: store.text(.disclaimerLiability)
                )
                SettingsLegalNotice(
                    title: store.text(.thirdPartyServices),
                    text: store.text(.disclaimerThirdParties)
                )
                SettingsLegalNotice(
                    title: store.text(.indemnification),
                    text: store.text(.disclaimerIndemnity)
                )
            }
        }
    }

    private func appearanceTitle(_ appearance: AppAppearance) -> String {
        switch appearance {
        case .system: store.text(.system)
        case .light: store.text(.light)
        case .dark: store.text(.dark)
        }
    }

    private func commitLatencyTestURL() {
        store.latencyTestURL = latencyTestURLDraft
        latencyTestURLDraft = store.latencyTestURL
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "Development"
    }
}

private struct AccentColorPicker: View {
    let title: String
    let selectedTitle: String
    @Binding var selection: NexoraAccent
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                Spacer(minLength: 0)
                Text(selection.title)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(palette.secondaryText)
            }

            HStack(spacing: 8) {
                ForEach(NexoraAccent.allCases) { accent in
                    let isSelected = accent == selection
                    let swatch = accent.color(for: colorScheme)
                    Button {
                        selection = accent
                    } label: {
                        ZStack {
                            Circle()
                                .fill(swatch)
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .heavy))
                                    .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                            }
                        }
                        .frame(width: 26, height: 26)
                        .padding(3)
                        .overlay {
                            Circle()
                                .strokeBorder(
                                    isSelected ? palette.primaryText : palette.cardStroke,
                                    lineWidth: isSelected ? 1.8 : 0.8
                                )
                        }
                        .scaleEffect(isSelected ? 1 : 0.94)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(accent.title)
                    .accessibilityLabel(accent.title)
                    .accessibilityValue(isSelected ? selectedTitle : "")
                    .animation(
                        reduceMotion ? nil : .easeOut(duration: 0.16),
                        value: isSelected
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct SettingsGroup<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let content: Content

    var body: some View {
        GlassCard(radius: 16, padding: 0) {
            VStack(spacing: 0) {
                Label(title, systemImage: symbol)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                Divider().opacity(0.12)
                content
            }
        }
    }
}

private struct SettingsValueRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 18) {
            Text(title)
                .font(.system(size: 12, weight: .bold, design: .rounded))
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }
}

private struct SettingsLegalNotice: View {
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 12, weight: .bold, design: .rounded))
            Text(text)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }
}

private struct SettingsControlGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: .rect(cornerRadius: 10))
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
    }
}
