import NexoraTUNSupport
import SwiftUI

public struct AppSettingsView: View {
    @Bindable private var store: AppStore
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isLatencyTestURLFocused: Bool
    @FocusState private var isWiFiSSIDFocused: Bool
    @State private var latencyTestURLDraft: String
    @State private var wifiSSIDDraft = ""
    @State private var wifiNewRuleMode: OutboundMode = .direct

    public init(store: AppStore) {
        self.store = store
        _latencyTestURLDraft = State(initialValue: store.latencyTestURL)
    }

    public var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(store.text(.settings))
                        .font(.system(size: 23, weight: .bold, design: .rounded))
                    Text(store.text(.settingsSubtitle))
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }

                glassSettings
                startupSettings
                wifiAutomationSettings
                appearanceSettings
                languageSettings
                latencySettings
                protocolOptimizationSettings
                aboutSettings
            }
            .padding(PageSurfaceMetrics.horizontalInset)
        }
        .scrollIndicators(.hidden)
        .foregroundStyle(palette.primaryText)
        .environment(\.locale, store.language.locale)
        .onAppear {
            latencyTestURLDraft = store.latencyTestURL
            store.refreshLaunchAtLoginStatus()
            store.refreshWiFiStatus()
        }
        .onDisappear(perform: commitLatencyTestURL)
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
                    LiquidActionButton(title: store.text(.resetGlassAppearance), symbol: "arrow.counterclockwise",
                                       compact: true) {
                        store.resetGlassAppearance()
                    }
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
                .padding(.horizontal, 9)
                .frame(minHeight: 31)
                .background { LiquidControlWell(radius: 16) }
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
                    LiquidToggle(title: store.text(.launchAtLogin), isOn: store.launchAtLogin) {
                        store.setLaunchAtLogin(!store.launchAtLogin)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)

                Divider().opacity(0.12)

                HStack {
                    Text(store.text(.autoConnectOnLaunch))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                    Spacer()
                    LiquidToggle(title: store.text(.autoConnectOnLaunch), isOn: store.autoConnectOnLaunch) {
                        store.autoConnectOnLaunch.toggle()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)

                Divider().opacity(0.12)

                HStack(alignment: .center, spacing: 18) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.text(.hideDockIconWhenClosed))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                        Text(store.text(.hideDockIconWhenClosedHint))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    LiquidToggle(title: store.text(.hideDockIconWhenClosed), isOn: store.hideDockIconWhenClosed) {
                        store.hideDockIconWhenClosed.toggle()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }
        }
    }

    private var wifiAutomationSettings: some View {
        let accent = store.accent.color(for: colorScheme)
        let palette = GlassPalette(colorScheme: colorScheme, accent: accent)
        return SettingsGroup(title: store.text(.wifiAutomation), symbol: "wifi") {
            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 18) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.text(.wifiAutomationEnable))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                        Text(store.text(.wifiAutomationHint))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    LiquidToggle(title: store.text(.wifiAutomationEnable), isOn: store.wifiAutomationEnabled) {
                        store.setWiFiAutomationEnabled(!store.wifiAutomationEnabled)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)

                Divider().opacity(0.12)

                HStack(alignment: .center, spacing: 18) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.text(.wifiAutomationRestoreMode))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                        Text(store.text(.wifiAutomationRestoreModeHint))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    LiquidToggle(
                        title: store.text(.wifiAutomationRestoreMode),
                        isOn: store.wifiAutomationRestorePreviousMode
                    ) {
                        store.wifiAutomationRestorePreviousMode.toggle()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)

                Divider().opacity(0.12)

                wifiStatusRow(accent: accent, palette: palette)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                Divider().opacity(0.12)

                wifiRuleComposer(palette: palette)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                Divider().opacity(0.12)

                if store.wifiNetworkRules.isEmpty {
                    Text(store.text(.wifiNoRulesHint))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(store.wifiNetworkRules) { rule in
                            wifiRuleRow(rule, accent: accent, palette: palette)
                            if rule.id != store.wifiNetworkRules.last?.id {
                                Divider().opacity(0.10).padding(.leading, 40)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func wifiStatusRow(accent: Color, palette: GlassPalette) -> some View {
        if store.wifiLocationAuthorization.canReadSSID {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: store.currentWiFiSSID != nil ? "wifi" : "wifi.slash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(store.activeWiFiRuleID != nil ? accent : palette.secondaryText)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.text(.wifiCurrentNetwork))
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                    Text(store.currentWiFiSSID ?? store.text(.wifiNotConnected))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(store.currentWiFiSSID != nil ? palette.primaryText : palette.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Button {
                    store.refreshWiFiStatus()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LiquidGlassButtonStyle(radius: 9, pressedScale: 0.92))
                .help(store.text(.refresh))
                .accessibilityLabel(store.text(.refresh))

                if let currentSSID = store.currentWiFiSSID {
                    LiquidActionButton(
                        title: store.text(.wifiUseCurrent),
                        symbol: "plus.circle",
                        tint: accent.opacity(0.24),
                        compact: true
                    ) {
                        wifiSSIDDraft = currentSSID
                        isWiFiSSIDFocused = true
                    }
                }
            }
        } else {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: store.wifiLocationAuthorization.needsSystemSettings ? "location.slash" : "location.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.secondaryText)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.text(.wifiLocationPermissionTitle))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                    Text(store.text(.wifiLocationPermissionHint))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if store.wifiLocationAuthorization.needsSystemSettings {
                    LiquidActionButton(
                        title: store.text(.wifiOpenLocationSettings),
                        symbol: "gear",
                        tint: accent.opacity(0.24),
                        compact: true
                    ) {
                        store.openWiFiLocationSettings()
                    }
                } else {
                    LiquidActionButton(
                        title: store.text(.wifiGrantAccess),
                        symbol: "location",
                        tint: accent.opacity(0.24),
                        compact: true
                    ) {
                        store.requestWiFiLocationAuthorization()
                    }
                }
            }
        }
    }

    private func wifiRuleComposer(palette: GlassPalette) -> some View {
        let canAdd = !WiFiNetworkRule.normalizedSSID(wifiSSIDDraft).isEmpty
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                wifiSSIDField(palette: palette)
                    .frame(minWidth: 200)
                wifiNewRuleModePicker
                LiquidActionButton(title: store.text(.addRule), symbol: "plus", compact: true) {
                    addWiFiRule()
                }
                .disabled(!canAdd)
                .fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .leading, spacing: 10) {
                wifiSSIDField(palette: palette)
                HStack(spacing: 10) {
                    wifiNewRuleModePicker
                    Spacer(minLength: 0)
                    LiquidActionButton(title: store.text(.addRule), symbol: "plus", compact: true) {
                        addWiFiRule()
                    }
                    .disabled(!canAdd)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    private func wifiSSIDField(palette: GlassPalette) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi")
                .font(.system(size: 12))
                .foregroundStyle(palette.tertiaryText)
                .accessibilityHidden(true)
            TextField(store.text(.wifiSSIDPlaceholder), text: $wifiSSIDDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .accessibilityLabel(store.text(.wifiSSIDPlaceholder))
                .focused($isWiFiSSIDFocused)
                .onSubmit(addWiFiRule)
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .modifier(LiquidFieldSurface(radius: 10, focused: isWiFiSSIDFocused))
    }

    private var wifiNewRuleModePicker: some View {
        PillSegment(
            values: OutboundMode.allCases,
            selection: $wifiNewRuleMode,
            compact: true
        ) { store.text($0.titleKey) }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func wifiRuleRow(_ rule: WiFiNetworkRule, accent: Color, palette: GlassPalette) -> some View {
        let isActive = rule.id == store.activeWiFiRuleID
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: "wifi")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isActive ? accent : (rule.isEnabled ? palette.secondaryText : palette.tertiaryText))
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(rule.ssid)
                .font(.system(size: 12, weight: isActive ? .bold : .semibold, design: .rounded))
                .foregroundStyle(rule.isEnabled ? palette.primaryText : palette.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(rule.ssid)
            Spacer(minLength: 8)
            PillSegment(
                values: OutboundMode.allCases,
                selection: Binding(
                    get: { rule.mode },
                    set: { store.updateWiFiRule(id: rule.id, mode: $0) }
                ),
                compact: true
            ) { store.text($0.titleKey) }
            .fixedSize(horizontal: true, vertical: false)
            LiquidToggle(title: rule.ssid, isOn: rule.isEnabled) {
                store.setWiFiRuleEnabled(id: rule.id, isEnabled: !rule.isEnabled)
            }
            Button {
                store.removeWiFiRule(id: rule.id)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(LiquidRowStyle(radius: 8))
            .foregroundStyle(palette.secondaryText)
            .help(store.text(.deleteRule))
            .accessibilityLabel("\(store.text(.deleteRule)) \(rule.ssid)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func addWiFiRule() {
        if store.addWiFiRule(ssid: wifiSSIDDraft, mode: wifiNewRuleMode) {
            wifiSSIDDraft = ""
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
                    LiquidToggle(title: store.text(.reduceMotion), isOn: store.reduceMotion) {
                        store.reduceMotion.toggle()
                    }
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
                            .modifier(LiquidFieldSurface(radius: 10, focused: isLatencyTestURLFocused))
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
                    PillSegment(
                        values: LatencyTestPlan.presetURLs,
                        selection: Binding(
                            get: { latencyTestURLDraft },
                            set: { url in
                                latencyTestURLDraft = url
                                commitLatencyTestURL()
                            }
                        ),
                        compact: true
                    ) { $0.title }
                    .fixedSize()
                    .frame(maxWidth: .infinity, alignment: .trailing)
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
                    LiquidToggle(title: store.text(.unifiedDelay), isOn: store.unifiedDelay) {
                        store.unifiedDelay.toggle()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)

                Divider().opacity(0.12)

                HStack(alignment: .center, spacing: 18) {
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
                    .buttonStyle(LiquidGlassButtonStyle(radius: 10, pressedScale: 0.92))
                    .padding(4)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }
        }
    }

    private var protocolOptimizationSettings: some View {
        SettingsGroup(title: store.text(.protocolOptimizationSection), symbol: "bolt.horizontal") {
            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 18) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.text(.protocolOptimizationToggle))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                        Text(store.text(.protocolOptimizationHint))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    LiquidToggle(
                        title: store.text(.protocolOptimizationToggle),
                        isOn: store.protocolOptimizationEnabled
                    ) {
                        store.protocolOptimizationEnabled.toggle()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)

                Divider().opacity(0.12)

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 18) {
                        hysteriaBandwidthLabel
                        Spacer(minLength: 12)
                        hysteriaBandwidthPicker
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        hysteriaBandwidthLabel
                        hysteriaBandwidthPicker
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Divider().opacity(0.12)

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 18) {
                        corePerformanceLabel
                        Spacer(minLength: 12)
                        corePerformancePicker
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        corePerformanceLabel
                        corePerformancePicker
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Divider().opacity(0.12)

                HStack(alignment: .center, spacing: 18) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.text(.allowInsecureTrojanTitle))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .foregroundStyle(store.allowInsecureTrojan ? Color.orange : Color.primary)
                        Text(store.text(.allowInsecureTrojanHint))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    LiquidToggle(
                        title: store.text(.allowInsecureTrojanTitle),
                        isOn: store.allowInsecureTrojan
                    ) {
                        store.allowInsecureTrojan.toggle()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }
        }
    }

    private var hysteriaBandwidthLabel: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(store.text(.hysteriaBandwidthTitle))
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                if let rateSummary = store.hysteriaBandwidthPreset.rateSummary {
                    Text(rateSummary)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            Text(store.text(.hysteriaBandwidthHint))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hysteriaBandwidthPicker: some View {
        PillSegment(
            values: HysteriaBandwidthPreset.allCases,
            selection: $store.hysteriaBandwidthPreset,
            compact: true
        ) { bandwidthPresetTitle($0) }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var corePerformanceLabel: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(store.text(.corePerformanceTitle))
                .font(.system(size: 12, weight: .bold, design: .rounded))
            Text(store.text(.corePerformanceHint))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var corePerformancePicker: some View {
        PillSegment(
            values: CorePerformanceProfile.allCases,
            selection: $store.corePerformanceProfile,
            compact: true
        ) { performanceProfileTitle($0) }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func bandwidthPresetTitle(_ preset: HysteriaBandwidthPreset) -> String {
        switch preset {
        case .profileDefault:
            store.text(.hysteriaBandwidthProfile)
        case .mobile:
            store.text(.hysteriaBandwidthMobile)
        case .balanced:
            store.text(.hysteriaBandwidthBalanced)
        case .gigabit:
            store.text(.hysteriaBandwidthGigabit)
        }
    }

    private func performanceProfileTitle(_ profile: CorePerformanceProfile) -> String {
        switch profile {
        case .lightweight:
            store.text(.corePerformanceLightweight)
        case .highThroughput:
            store.text(.corePerformanceHighThroughput)
        }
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

                HStack(alignment: .center, spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.text(.automaticUpdates))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                        Text(store.text(.automaticUpdatesHint))
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    LiquidToggle(
                        title: store.text(.automaticUpdates),
                        isOn: store.automaticallyInstallUpdates
                    ) {
                        store.automaticallyInstallUpdates.toggle()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)

                Divider().opacity(0.12)

                HStack(alignment: .center, spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.text(.anonymousTelemetry))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                        Text(store.text(.anonymousTelemetryHint))
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    LiquidToggle(
                        title: store.text(.anonymousTelemetry),
                        isOn: store.anonymousTelemetryEnabled
                    ) {
                        store.anonymousTelemetryEnabled.toggle()
                    }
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
                            Circle().fill(swatch)
                                .overlay {
                                    Circle().strokeBorder(
                                        LinearGradient(colors: [.white.opacity(0.65), .clear, .white.opacity(0.28)],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1
                                    )
                                }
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
                                    isSelected ? palette.primaryText : .clear,
                                    lineWidth: 1.4
                                )
                        }
                        .contentShape(Circle())
                    }
                    .buttonStyle(AccentSwatchButtonStyle())
                    .help(accent.title)
                    .accessibilityLabel(accent.title)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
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

private struct AccentSwatchButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AccentSwatchButtonBody(label: configuration.label, isPressed: configuration.isPressed)
    }
}

private struct AccentSwatchButtonBody<Label: View>: View {
    let label: Label
    let isPressed: Bool
    @State private var isHovering = false
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    var body: some View {
        let scale = LiquidControlMotion.scale(
            isHovering: isHovering, isPressed: isPressed, reduceMotion: reduceMotion,
            hoverScale: 1.055, pressedScale: 0.90
        )
        label
            .scaleEffect(scale)
            .brightness(isHovering && !isPressed ? 0.04 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: isPressed)
            .onHover { isHovering = $0 }
    }
}

private struct SettingsGroup<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let content: Content

    var body: some View {
        GlassCard(radius: 16, padding: 0, interactive: false) {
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
