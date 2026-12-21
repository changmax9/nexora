import Foundation
import NexoraRuntime
import NexoraTUNSupport
import Observation
import SwiftUI

@Observable
@MainActor
public final class AppStore {
    public static let shared = AppStore(loadProfilesInBackground: true)
    public let websiteComparison: WebsiteComparisonStore
    let userDefaults: UserDefaults
    let wifiService: any WiFiSSIDProviding
    let coreService: MihomoCoreService
    var apiService: MihomoAPIService
    let systemProxyService: SystemProxyService
    let proxyCoordinator: SystemProxyCoordinator
    let profileRepository: ManagedProfileRepository
    let configuration: ConfigurationService
    let networkIdentityService: NetworkIdentityService
    let networkPortProbe: @Sendable ([NetworkPortTarget]) async -> [NetworkPortCheck]
    let networkDNSProbe: @Sendable ([NetworkDNSTarget]) async -> [NetworkDNSCheck]
    let networkEndpointProbe: @Sendable ([NetworkEndpointTarget]) async -> [NetworkEndpointCheck]
    let diagnostics: DiagnosticsStore
    let proxySelectionRepository: ProxySelectionRepository
    let routingOverrideRepository: RoutingOverrideRepository
    let announcements: AnnouncementStore
    let anonymousTelemetryService: AnonymousTelemetryService
    let appVersionProvider: @Sendable () -> String?
    let nowProvider: @Sendable () -> Date
    private let launchAtLoginManager: any LaunchAtLoginManaging
    var proxyReceipt: SystemProxyRecoveryState?
    var previousSystemProxySnapshot: SystemProxySnapshot? { proxyReceipt?.snapshot }
    var previousSystemProxyServiceID: String? { proxyReceipt?.serviceID }
    var lastPrimaryPath: PrimaryNetworkPath?
    var lastConnectedPrimaryPath: PrimaryNetworkPath?
    var networkUnavailableSince: ContinuousClock.Instant?
    @ObservationIgnored var primaryNetworkDebounceTask: Task<Void, Never>?
    @ObservationIgnored var wifiAutomationDebounceTask: Task<Void, Never>?
    var transientNetworkDropGrace: Duration = .seconds(3)
    var wifiChangeDebounce: Duration = .milliseconds(400)
    var retryProxyMigration = false
    @ObservationIgnored var runtimeTickCount = 0
    @ObservationIgnored var runtimeMonitorTask: Task<Void, Never>?
    var isRuntimeMonitorScheduled: Bool { runtimeMonitorTask != nil }
    let automaticallyMonitorsRuntime: Bool
    @ObservationIgnored var isRuntimeTickInProgress = false
    var consecutiveControllerFailures = 0
    var lastAutomaticRecovery: ContinuousClock.Instant?
    var lastProxyRestoreAttempt: ContinuousClock.Instant?
    var trafficStreamTask: Task<Void, Never>?
    let telemetry = TelemetryStore()
    let runtime = RuntimeCoordinator()
    public var runtimeSnapshot: RuntimeSnapshot { runtime.snapshot }
    var confirmedOutboundMode: OutboundMode {
        get { runtime.snapshot.confirmedMode }
        set { runtime.snapshot.confirmedMode = newValue }
    }
    var runtimeGeneration: Int {
        get { runtime.snapshot.sessionID }
        set {
            runtime.snapshot.sessionID = newValue
            invalidateNetworkDiagnosis()
        }
    }
    @ObservationIgnored var identityRefreshTask: Task<Void, Never>?
    @ObservationIgnored var lastIdentityAttempt: Date?
    @ObservationIgnored var identityRouteRevision = 0
    @ObservationIgnored var lastSuccessfulIdentityRoute: IdentityRoute?
    var networkIdentityGeneration = 0
    var isRefreshingNetworkIdentity = false
    public var isRuntimeTransitioning: Bool { runtime.isTransitioning }
    public var selectedSection: AppSection = .dashboard {
        didSet {
            guard oldValue != selectedSection else { return }
            updateLiveTelemetryForPresentation()
        }
    }
    public internal(set) var isMainWindowVisible = true
    var isTrafficStreamActive: Bool { trafficStreamTask != nil }
    public internal(set) var isCoreRunning: Bool {
        get { runtime.snapshot.controller != .none }
        set {
            if newValue {
                runtime.snapshot.controller = coreService.isPrivilegedRunning ? .privileged : .ordinary
            } else {
                runtime.snapshot.didStop()
            }
            invalidateNetworkDiagnosis()
        }
    }
    public internal(set) var isStarted: Bool {
        get { runtime.snapshot.connected }
        set {
            guard newValue != isStarted else { return }
            runtime.snapshot.connected = newValue
            invalidateNetworkDiagnosis()
        }
    }
    public internal(set) var coreStatus: CoreRuntimeStatus {
        get { runtime.snapshot.status }
        set { runtime.snapshot.status = newValue }
    }
    public internal(set) var isSystemProxyEnabled: Bool {
        get { runtime.snapshot.systemProxy }
        set {
            guard newValue != isSystemProxyEnabled else { return }
            runtime.snapshot.systemProxy = newValue
            invalidateNetworkDiagnosis()
        }
    }
    public internal(set) var isTunEnabled: Bool {
        get { runtime.snapshot.desiredTUN }
        set {
            guard newValue != isTunEnabled else { return }
            runtime.snapshot.desiredTUN = newValue
            invalidateNetworkDiagnosis()
        }
    }
    public var proxyHost = "127.0.0.1" { didSet { if oldValue != proxyHost { invalidateNetworkDiagnosis() } } }
    var networkServiceOverride: String?
    public var networkService: String {
        get { networkServiceOverride ?? systemProxyService.primaryNetwork()?.name ?? "" }
        set { networkServiceOverride = newValue }
    }
    public var appearanceMode: AppAppearance = .system {
        didSet {
            userDefaults.set(appearanceMode.rawValue, forKey: "appearanceMode")
        }
    }
    public var accent: NexoraAccent = .terracotta {
        didSet {
            userDefaults.set(accent.rawValue, forKey: "accent")
        }
    }
    public var language: AppLanguage = .system {
        didSet {
            userDefaults.set(language.rawValue, forKey: "language")
            if oldValue != language { diagnostics.changeLanguage(language) }
        }
    }
    public var reduceMotion = false {
        didSet {
            userDefaults.set(reduceMotion, forKey: "reduceMotion")
        }
    }
    private var blurStrengthStorage = GlassAppearance.defaultBlurStrength
    public var blurStrength: Double {
        get { blurStrengthStorage }
        set {
            blurStrengthStorage = GlassAppearance.normalized(newValue)
            userDefaults.set(blurStrengthStorage, forKey: "glassBlurStrength")
        }
    }

    public var glassAppearance: GlassAppearance {
        GlassAppearance(blurStrength: blurStrength)
    }

    public func resetGlassAppearance() {
        blurStrength = GlassAppearance.defaultBlurStrength
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try launchAtLoginManager.setEnabled(enabled)
            launchAtLogin = launchAtLoginManager.isEnabled
            if enabled, !launchAtLogin, launchAtLoginManager.requiresApproval {
                lastErrorMessage = "Allow Nexora in System Settings → General → Login Items & Extensions to launch at login."
            } else {
                lastErrorMessage = nil
            }
        } catch {
            launchAtLogin = launchAtLoginManager.isEnabled
            lastErrorMessage = error.localizedDescription
        }
    }

    public func refreshLaunchAtLoginStatus() {
        launchAtLogin = launchAtLoginManager.isEnabled
    }

    private var latencyTestURLStorage = LatencyTestPlan.defaultTestURL
    public var latencyTestURL: String {
        get { latencyTestURLStorage }
        set {
            latencyTestURLStorage = LatencyTestSettings.normalizedTestURL(newValue)
            userDefaults.set(latencyTestURLStorage, forKey: "latencyTestURL")
        }
    }
    private var latencyTestTimeoutMillisecondsStorage = LatencyTestPlan.defaultTimeoutMilliseconds
    public var latencyTestTimeoutMilliseconds: Int {
        get { latencyTestTimeoutMillisecondsStorage }
        set {
            latencyTestTimeoutMillisecondsStorage = LatencyTestSettings
                .normalizedTimeoutMilliseconds(newValue)
            userDefaults.set(latencyTestTimeoutMillisecondsStorage, forKey: "latencyTestTimeoutMilliseconds")
        }
    }
    public var unifiedDelay = false {
        didSet {
            userDefaults.set(unifiedDelay, forKey: "unifiedDelay")
        }
    }
    public var protocolOptimizationEnabled = true {
        didSet {
            userDefaults.set(protocolOptimizationEnabled, forKey: "protocolOptimizationEnabled")
        }
    }
    public var hysteriaBandwidthPreset: HysteriaBandwidthPreset = .profileDefault {
        didSet {
            userDefaults.set(hysteriaBandwidthPreset.rawValue, forKey: "hysteriaBandwidthPreset")
        }
    }
    public var corePerformanceProfile: CorePerformanceProfile = .lightweight {
        didSet {
            userDefaults.set(corePerformanceProfile.rawValue, forKey: "corePerformanceProfile")
        }
    }
    public var allowInsecureTrojan = false {
        didSet {
            userDefaults.set(allowInsecureTrojan, forKey: "allowInsecureTrojan")
        }
    }
    public internal(set) var insecureTrojanProfileIDs: Set<ManagedProfile.ID> = []
    var protocolOptimizationSettings: ProtocolOptimizationSettings {
        ProtocolOptimizationSettings(
            enabled: protocolOptimizationEnabled,
            hysteriaBandwidth: hysteriaBandwidthPreset
        )
    }
    @ObservationIgnored var proxyPrewarmTask: Task<Void, Never>?
    public var autoConnectOnLaunch = false {
        didSet {
            userDefaults.set(autoConnectOnLaunch, forKey: "autoConnectOnLaunch")
        }
    }
    public var hideDockIconWhenClosed = false {
        didSet {
            userDefaults.set(hideDockIconWhenClosed, forKey: "hideDockIconWhenClosed")
        }
    }
    public var automaticallyInstallUpdates = true {
        didSet {
            userDefaults.set(automaticallyInstallUpdates, forKey: "automaticallyInstallUpdates")
            if oldValue != automaticallyInstallUpdates {
                onAutomaticUpdatesPreferenceChanged?(automaticallyInstallUpdates)
            }
        }
    }
    public var anonymousTelemetryEnabled = true {
        didSet {
            userDefaults.set(anonymousTelemetryEnabled, forKey: "anonymousTelemetryEnabled")
        }
    }
    public var wifiAutomationEnabled = false {
        didSet {
            userDefaults.set(wifiAutomationEnabled, forKey: "wifiAutomationEnabled")
            if oldValue != wifiAutomationEnabled {
                if wifiAutomationEnabled {
                    startWiFiMonitoringIfEnabled()
                } else {
                    wifiAutomationDebounceTask?.cancel()
                    wifiAutomationDebounceTask = nil
                    wifiService.stopMonitoring()
                    clearWiFiAutomationSession()
                }
            }
        }
    }
    public var wifiAutomationRestorePreviousMode = true {
        didSet {
            userDefaults.set(wifiAutomationRestorePreviousMode, forKey: "wifiAutomationRestorePreviousMode")
        }
    }
    public internal(set) var wifiNetworkRules: [WiFiNetworkRule] = []
    public internal(set) var currentWiFiSSID: String?
    public internal(set) var wifiLocationAuthorization: WiFiLocationAuthorization = .notDetermined
    public internal(set) var activeWiFiRuleID: WiFiNetworkRule.ID?
    var activeWiFiRuleSSID: String?
    var wifiPreRuleOutboundMode: OutboundMode?
    var wifiUserOverrodeModeForCurrentSSID = false
    public private(set) var launchAtLogin = false
    var currentDNSListenPort: Int?
    public var httpPort = 7890 { didSet { if oldValue != httpPort { invalidateNetworkDiagnosis() } } }
    public var socksPort = 7891 { didSet { if oldValue != socksPort { invalidateNetworkDiagnosis() } } }
    public internal(set) var selectedMode: OutboundMode {
        get { runtime.snapshot.desiredMode }
        set {
            guard newValue != selectedMode else { return }
            runtime.snapshot.desiredMode = newValue
            invalidateNetworkDiagnosis()
        }
    }
    public internal(set) var stagedOutboundMode: OutboundMode? {
        get { runtime.snapshot.stagedMode }
        set { runtime.snapshot.stagedMode = newValue }
    }
    public internal(set) var stagedTunEnabled: Bool? {
        get { runtime.snapshot.stagedTUN }
        set { runtime.snapshot.stagedTUN = newValue }
    }
    public var selectedProfile = "No Profile"
    public var configPath = "\(NSHomeDirectory())/.config/clash/config.yaml"
    public internal(set) var managedProfiles: [ManagedProfile] = []
    let subscriptions = SubscriptionStore()
    public var isRefreshingProfileTrafficUsage: Bool { subscriptions.refreshing }
    public var updatingSubscriptionProfileIDs: Set<ManagedProfile.ID> { subscriptions.updating }
    public var profileTrafficRefreshFailures: Set<ManagedProfile.ID> { subscriptions.failures }
    public internal(set) var selectedManagedProfileID: ManagedProfile.ID?
    var routingOverrides: [RoutingOverride] = []
    var profileStaticRoutingTargets: [RoutingProxyTarget] = []

    var availableRoutingProxyTargets: [RoutingProxyTarget] {
        RoutingProxyTargetCatalog.mergedTargets(
            staticTargets: profileStaticRoutingTargets,
            liveGroups: selectedProfileProxyGroups
        )
    }
    public internal(set) var controllerURL = URL(string: "http://127.0.0.1:9090")!
    public internal(set) var controllerSecret: String?
    public var externalIP = "Detecting..." { didSet { if oldValue != externalIP { invalidateNetworkDiagnosis() } } }
    public var networkCountryCode = ""
    public var networkCountryName = ""
    public var networkEgressKind: NetworkEgressKind = .detecting {
        didSet {
            if networkEgressKind != oldValue { invalidateNetworkDiagnosis() }
        }
    }
    public var networkDiagnosticReport: NetworkDiagnosticReport { diagnostics.networkDiagnosticReport }
    public var networkDiagnosticReportDate: Date? { diagnostics.networkDiagnosticReportDate }
    public var diagnosticExplanation: DiagnosticExplanation? { diagnostics.diagnosticExplanation }
    public var diagnosticExplanationDate: Date? { diagnostics.diagnosticExplanationDate }
    public var isDiagnosticExplanationStale: Bool { diagnostics.isDiagnosticExplanationStale }
    public var diagnosticModelAvailability: DiagnosticModelAvailability { diagnostics.diagnosticModelAvailability }
    public var isExplainingDiagnosis: Bool { diagnostics.isExplainingDiagnosis }
    public var diagnosticExplanationDidFallback: Bool { diagnostics.diagnosticExplanationDidFallback }
    public var isRunningNetworkDiagnosis: Bool { diagnostics.isRunningNetworkDiagnosis }
    public var networkPortChecks: [NetworkPortCheck] { diagnostics.networkPortChecks }
    public var networkDNSChecks: [NetworkDNSCheck] { diagnostics.networkDNSChecks }
    public var networkEndpointChecks: [NetworkEndpointCheck] { diagnostics.networkEndpointChecks }
    public var intranetIP = "Detecting..."
    public var uploadSpeedText: String { telemetry.uploadSpeedText }
    public var downloadSpeedText: String { telemetry.downloadSpeedText }
    public var uploadTotalText: String { telemetry.uploadTotalText }
    public var downloadTotalText: String { telemetry.downloadTotalText }
    public var uploadTrafficUnit: String { telemetry.uploadTrafficUnit }
    public var downloadTrafficUnit: String { telemetry.downloadTrafficUnit }
    var trafficUsageTotals: TrafficUsageTotals { telemetry.trafficUsageTotals }
    @ObservationIgnored public var onCheckForUpdatesRequested: (@MainActor () -> Void)?
    @ObservationIgnored public var onInstallUpdateRequested: (@MainActor () -> Void)?
    @ObservationIgnored public var onAutomaticUpdatesPreferenceChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var onBackgroundUpdateCheckRequested: (@MainActor () -> Void)?
    @ObservationIgnored private var lastTriggeredUpdateAnnouncementID: String?
    public private(set) var isCheckingForUpdates = false
    public var manualUpdateCheckResult: ManualUpdateCheckResult?
    public var activeAnnouncement: Announcement? { announcements.activeAnnouncement }
    public var latestAnnouncement: Announcement? { announcements.latestAnnouncement }

    public func checkForAnnouncement(force: Bool = false) async {
        await announcements.checkForAnnouncement(force: force)
        if let latest = announcements.latestAnnouncement,
           latest.kind == .update,
           latest.id != lastTriggeredUpdateAnnouncementID {
            lastTriggeredUpdateAnnouncementID = latest.id
            onBackgroundUpdateCheckRequested?()
        }
    }

    public func dismissActiveAnnouncement() { announcements.dismissActiveAnnouncement() }
    public func reopenLatestAnnouncement() { announcements.reopenLatestAnnouncement() }

    @discardableResult
    public func sendAnonymousTelemetryIfDue() async -> Bool {
        let lastDay = userDefaults.string(forKey: AnonymousTelemetryService.lastSentDayStorageKey)
        guard let sentDay = await anonymousTelemetryService.sendDailyPingIfNeeded(
            enabled: anonymousTelemetryEnabled,
            appVersion: appVersionProvider(),
            tunEnabled: isTunEnabled,
            lastSentUTCDay: lastDay,
            now: nowProvider()
        ) else {
            return false
        }
        userDefaults.set(sentDay, forKey: AnonymousTelemetryService.lastSentDayStorageKey)
        return true
    }
    // Proxy cleanup failures must survive successful traffic/config responses.
    public internal(set) var systemProxyErrorMessage: String? {
        didSet {
            if systemProxyErrorMessage != oldValue {
                acknowledgedSystemProxyError = nil
                invalidateNetworkDiagnosis()
            }
        }
    }
    private var acknowledgedSystemProxyError: String?
    var transientErrorMessage: String?
    public var lastErrorMessage: String? {
        get { systemProxyErrorMessage ?? transientErrorMessage ?? telemetry.error }
        set {
            if transientErrorMessage != newValue {
                transientErrorMessage = newValue
            }
        }
    }
    public var errorAlertMessage: String? {
        if let systemProxyErrorMessage, systemProxyErrorMessage != acknowledgedSystemProxyError {
            return systemProxyErrorMessage
        }
        return transientErrorMessage ?? telemetry.error
    }

    public func dismissErrorAlert() {
        if previousSystemProxySnapshot == nil {
            systemProxyErrorMessage = nil
        }
        acknowledgedSystemProxyError = systemProxyErrorMessage
        transientErrorMessage = nil
        telemetry.clearErrors()
    }

    public func requestManualUpdateCheck() {
        guard !isCheckingForUpdates else { return }
        manualUpdateCheckResult = nil
        guard let onCheckForUpdatesRequested else {
            manualUpdateCheckResult = .failed(message: text(.updateCheckUnavailable))
            return
        }
        isCheckingForUpdates = true
        onCheckForUpdatesRequested()
    }

    public func finishManualUpdateCheck(_ result: ManualUpdateCheckResult) {
        isCheckingForUpdates = false
        manualUpdateCheckResult = result
    }

    public func cancelManualUpdateCheck() {
        isCheckingForUpdates = false
    }

    public func dismissManualUpdateCheckResult() {
        manualUpdateCheckResult = nil
    }

    public func proceedWithSparkleUpdate() {
        manualUpdateCheckResult = nil
        onInstallUpdateRequested?()
    }

    deinit {
        identityRefreshTask?.cancel()
        primaryNetworkDebounceTask?.cancel()
        wifiAutomationDebounceTask?.cancel()
        runtimeMonitorTask?.cancel()
        proxyPrewarmTask?.cancel()
    }

    public internal(set) var profileValidationStates: [ManagedProfile.ID: ProfileValidationState] = [:]
    public internal(set) var isValidatingProfiles = false
    var isLatencyTesting = false
    var testingLatencyNodeNames: Set<String> = []
    var latencyTestProgress = LatencyTestProgress(completed: 0, total: 0)
    public var speedSamples: [Double] { telemetry.speedSamples }

    var proxyGroups: [ProxyGroup] = [] {
        didSet { proxySnapshotProfileID = selectedManagedProfileID }
    }
    private var proxySnapshotProfileID: ManagedProfile.ID?
    var selectedProfileProxyGroups: [ProxyGroup] {
        proxySnapshotProfileID == selectedManagedProfileID ? proxyGroups : []
    }
    var menuBarPreferredGroupName: String?
    var allowsConnectionProcessLookup = true
    var connections: [ConnectionEntry] {
        get { telemetry.connections }
        set { telemetry.connections = newValue }
    }

    public init(
        coreService: MihomoCoreService = MihomoCoreService(),
        apiService: MihomoAPIService = MihomoAPIService(
            requestBuilder: MihomoAPIRequest(baseURL: URL(string: "http://127.0.0.1:9090")!)
        ),
        systemProxyService: SystemProxyService = SystemProxyService(),
        profileRepository: ManagedProfileRepository = ManagedProfileRepository(),
        runtimeConfigurationPreparer: RuntimeConfigurationPreparer = RuntimeConfigurationPreparer(),
        networkIdentityService: NetworkIdentityService = NetworkIdentityService(),
        networkPortProbe: @escaping @Sendable ([NetworkPortTarget]) async -> [NetworkPortCheck] = NetworkPortProbe.check,
        networkDNSProbe: @escaping @Sendable ([NetworkDNSTarget]) async -> [NetworkDNSCheck] = NetworkDNSProbe.resolve,
        networkEndpointProbe: @escaping @Sendable ([NetworkEndpointTarget]) async -> [NetworkEndpointCheck] = NetworkEndpointProbe.check,
        diagnosticExplanationService: DiagnosticExplanationService = DiagnosticExplanationService(),
        websiteComparisonService: WebsiteComparisonService = WebsiteComparisonService(),
        proxySelectionRepository: ProxySelectionRepository? = nil,
        announcementService: AnnouncementService = AnnouncementService(),
        anonymousTelemetryService: AnonymousTelemetryService = AnonymousTelemetryService(),
        appVersionProvider: @escaping @Sendable () -> String? = {
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        },
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        launchAtLoginManager: any LaunchAtLoginManaging = SystemLaunchAtLoginManager(),
        wifiService: (any WiFiSSIDProviding)? = nil,
        userDefaults: UserDefaults = .standard,
        automaticallyMonitorsRuntime: Bool = true,
        loadProfilesInBackground: Bool = false
    ) {
        self.automaticallyMonitorsRuntime = automaticallyMonitorsRuntime
        self.userDefaults = userDefaults
        self.launchAtLoginManager = launchAtLoginManager
        self.wifiService = wifiService ?? SystemWiFiAutomationService()
        self.coreService = coreService
        self.apiService = apiService
        self.systemProxyService = systemProxyService
        let initialPrimaryPath = systemProxyService.primaryNetwork()
        lastPrimaryPath = initialPrimaryPath
        lastConnectedPrimaryPath = initialPrimaryPath
        proxyCoordinator = SystemProxyCoordinator(service: systemProxyService, profiles: profileRepository)
        self.profileRepository = profileRepository
        configuration = ConfigurationService(runtimeConfigurationPreparer)
        self.networkIdentityService = networkIdentityService
        self.networkPortProbe = networkPortProbe
        self.networkDNSProbe = networkDNSProbe
        self.networkEndpointProbe = networkEndpointProbe
        diagnostics = DiagnosticsStore(service: diagnosticExplanationService)
        websiteComparison = WebsiteComparisonStore(service: websiteComparisonService)
        self.proxySelectionRepository = proxySelectionRepository
            ?? ProxySelectionRepository(rootURL: profileRepository.rootURL)
        announcements = AnnouncementStore(service: announcementService, defaults: userDefaults,
                                          appVersionProvider: appVersionProvider, nowProvider: nowProvider)
        self.anonymousTelemetryService = anonymousTelemetryService
        self.appVersionProvider = appVersionProvider
        self.nowProvider = nowProvider
        routingOverrideRepository = RoutingOverrideRepository(rootURL: profileRepository.rootURL)
        appearanceMode = AppAppearance(
            rawValue: userDefaults.string(forKey: "appearanceMode") ?? ""
        ) ?? .system
        accent = NexoraAccent(
            rawValue: userDefaults.string(forKey: "accent") ?? ""
        ) ?? .terracotta
        language = AppLanguage(
            rawValue: userDefaults.string(forKey: "language") ?? ""
        ) ?? .system
        reduceMotion = userDefaults.bool(forKey: "reduceMotion")
        if let value = userDefaults.object(forKey: "glassBlurStrength") as? Double {
            blurStrengthStorage = GlassAppearance.normalized(value)
        }
        latencyTestURLStorage = LatencyTestSettings.normalizedTestURL(
            userDefaults.string(forKey: "latencyTestURL") ?? LatencyTestPlan.defaultTestURL
        )
        if userDefaults.object(forKey: "latencyTestTimeoutMilliseconds") != nil {
            latencyTestTimeoutMillisecondsStorage = LatencyTestSettings.normalizedTimeoutMilliseconds(
                userDefaults.integer(forKey: "latencyTestTimeoutMilliseconds")
            )
        }
        unifiedDelay = userDefaults.bool(forKey: "unifiedDelay")
        if userDefaults.object(forKey: "protocolOptimizationEnabled") != nil {
            protocolOptimizationEnabled = userDefaults.bool(forKey: "protocolOptimizationEnabled")
        }
        hysteriaBandwidthPreset = HysteriaBandwidthPreset(
            rawValue: userDefaults.string(forKey: "hysteriaBandwidthPreset") ?? ""
        ) ?? .profileDefault
        corePerformanceProfile = CorePerformanceProfile(
            rawValue: userDefaults.string(forKey: "corePerformanceProfile") ?? ""
        ) ?? .lightweight
        allowInsecureTrojan = userDefaults.bool(forKey: "allowInsecureTrojan")
        autoConnectOnLaunch = userDefaults.bool(forKey: "autoConnectOnLaunch")
        hideDockIconWhenClosed = userDefaults.bool(forKey: "hideDockIconWhenClosed")
        if userDefaults.object(forKey: "automaticallyInstallUpdates") != nil {
            _automaticallyInstallUpdates = userDefaults.bool(forKey: "automaticallyInstallUpdates")
        }
        if userDefaults.object(forKey: "anonymousTelemetryEnabled") != nil {
            _anonymousTelemetryEnabled = userDefaults.bool(forKey: "anonymousTelemetryEnabled")
        }
        _wifiAutomationEnabled = userDefaults.bool(forKey: "wifiAutomationEnabled")
        if userDefaults.object(forKey: "wifiAutomationRestorePreviousMode") != nil {
            _wifiAutomationRestorePreviousMode = userDefaults.bool(forKey: "wifiAutomationRestorePreviousMode")
        }
        if let rulesData = userDefaults.data(forKey: "wifiNetworkRules"),
           let decodedRules = try? JSONDecoder().decode([WiFiNetworkRule].self, from: rulesData) {
            wifiNetworkRules = decodedRules
        }
        launchAtLogin = launchAtLoginManager.isEnabled
        controllerURL = apiService.requestBuilder.baseURL
        controllerSecret = apiService.requestBuilder.secret
        configPath = profileRepository.runtimeConfigURL.path
        reloadManagedProfiles()
        reloadRoutingOverrides()
        if let profile = selectedManagedProfile {
            if loadProfilesInBackground {
                runtime.prepareForLaunch { [weak self] in
                    guard let self else { return }
                    do {
                        let source = try await self.configuration.source(profile.managedConfigURL)
                        self.applySource(source)
                    } catch {
                        self.lastErrorMessage = error.localizedDescription
                    }
                    await self.loadLegacyQuotas()
                    await self.refreshInsecureTrojanProfileFlags()
                }
            } else {
                // Preserve immediate inspection for callers constructing a standalone store.
                do {
                    let source = try ConfigurationService.Source(profile.managedConfigURL)
                    applySource(source)
                    if source.settings.hasInsecureTrojanSkipCertVerify {
                        insecureTrojanProfileIDs.insert(profile.id)
                    }
                }
                catch { lastErrorMessage = error.localizedDescription }
            }
        }
        coreService.onUnexpectedTermination = { [weak self] message in
            guard let self else { return }
            let generation = self.runtimeGeneration
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runtime.begin()
                defer { self.runtime.end() }
                guard self.runtimeGeneration == generation, !self.coreService.isProcessRunning else { return }
                await self.handleCoreFailure(message)
            }
        }
        if wifiAutomationEnabled {
            startWiFiMonitoringIfEnabled()
        }
    }

    public var selectedManagedProfile: ManagedProfile? {
        guard let selectedManagedProfileID else {
            return nil
        }
        return managedProfiles.first { $0.id == selectedManagedProfileID }
    }

    public func text(_ key: AppString) -> String {
        language.text(key)
    }

    public var menuBarProfileTitle: String {
        selectedManagedProfile?.name ?? selectedProfile
    }

    var menuBarHeaderTitle: String {
        menuBarSelectedNodeName ?? menuBarProfileTitle
    }

    var latencyTestSettings: LatencyTestSettings {
        LatencyTestSettings(
            testURL: latencyTestURL,
            timeoutMilliseconds: latencyTestTimeoutMilliseconds
        )
    }

    var menuBarSelector: ProxyGroup? {
        MenuBarProxyResolver.resolve(
            groups: proxyGroups,
            mode: selectedMode,
            preferredName: menuBarPreferredGroupName
        )
    }

    var menuBarProxyNodes: [ProxyNode] {
        menuBarSelector?.nodes ?? []
    }

    var menuBarSelectedNodeName: String? {
        guard let selector = menuBarSelector else { return nil }
        return ProxySelectionResolver.selectedLeafNodeName(
            selectedGroupName: selector.name,
            groups: proxyGroups
        )
    }

    public var managedProfilesFolderURL: URL {
        profileRepository.rootURL.appendingPathComponent("Profiles", isDirectory: true)
    }

    public var menuBarStatusIconState: MenuBarStatusIconState {
        MenuBarStatusIconState.resolve(
            snapshot: runtimeSnapshot,
            hasSystemProxyError: systemProxyErrorMessage != nil
        )
    }

    public func validationState(for id: ManagedProfile.ID) -> ProfileValidationState {
        profileValidationStates[id] ?? .notValidated
    }
}

public enum AppDockActivationMode: Equatable, Sendable {
    case regular
    case accessory
}

public enum MenuBarActivationPolicy {
    public static func desiredMode(
        hideDockIconWhenClosed: Bool,
        hasOpenMainWindow: Bool
    ) -> AppDockActivationMode {
        (hideDockIconWhenClosed && !hasOpenMainWindow) ? .accessory : .regular
    }
}

public enum MenuBarStatusIconState: Equatable, Hashable, Sendable {
    case stopped
    case connected
    case tunActive
    case attention

    public static func resolve(
        snapshot: RuntimeSnapshot,
        hasSystemProxyError: Bool
    ) -> Self {
        if hasSystemProxyError {
            return .attention
        }
        switch snapshot.phase {
        case .failed, .recovering, .cleanupPending:
            return .attention
        case .connected:
            return snapshot.tun ? .tunActive : .connected
        case .stopped, .controllerOnly, .connecting:
            return .stopped
        }
    }
}

public struct MenuBarProxyMenuNode: Equatable, Sendable {
    public let name: String
    public let displayTitle: String
    public let latency: Int?
    public let isSelected: Bool
    public let isGroup: Bool

    public init(name: String, latency: Int?, isSelected: Bool, isGroup: Bool) {
        self.name = name
        self.latency = latency
        self.isSelected = isSelected
        self.isGroup = isGroup
        if !isGroup, let latency {
            displayTitle = "\(name)  (\(latency) ms)"
        } else {
            displayTitle = name
        }
    }
}

public struct MenuBarProxyMenuGroup: Equatable, Sendable {
    public let name: String
    public let selectedNodeDisplay: String?
    public let isSelectable: Bool
    public let nodes: [MenuBarProxyMenuNode]

    public init(
        name: String,
        selectedNodeDisplay: String?,
        isSelectable: Bool,
        nodes: [MenuBarProxyMenuNode]
    ) {
        self.name = name
        self.selectedNodeDisplay = selectedNodeDisplay
        self.isSelectable = isSelectable
        self.nodes = nodes
    }
}

public struct MenuBarNativeMenuModel: Equatable, Sendable {
    public let statusTitle: String
    public let profileSubtitle: String?
    public let connectionTitle: String
    public let isConnectionEnabled: Bool
    public let isStarted: Bool
    public let selectedMode: OutboundMode
    public let isTunEnabled: Bool
    public let isTunControlEnabled: Bool
    public let proxyGroups: [MenuBarProxyMenuGroup]
    public let emptyNodesHint: String?
    public let showsDelayTest: Bool
    public let delayTestTitle: String
    public let isDelayTestEnabled: Bool

    @MainActor
    public static func build(store: AppStore) -> Self {
        let iconState = store.menuBarStatusIconState
        let statusTitle: String = if store.isRuntimeTransitioning {
            store.text(.updating)
        } else {
            switch iconState {
            case .attention:
                switch store.runtimeSnapshot.phase {
                case .recovering: store.text(.menuRecovering)
                case .cleanupPending: store.text(.proxyRestorePending)
                default: store.text(.menuAttention)
                }
            case .tunActive:
                "\(store.text(.connected)) · \(store.text(store.selectedMode.titleKey)) · TUN"
            case .connected:
                "\(store.text(.connected)) · \(store.text(store.selectedMode.titleKey))"
            case .stopped:
                store.text(.stopped)
            }
        }

        let connectionTitle: String = if store.isRuntimeTransitioning {
            store.text(.updating)
        } else if store.isStarted {
            store.text(.menuDisconnect)
        } else {
            store.text(.menuConnect)
        }

        let groups = proxyMenuGroups(
            from: store.selectedProfileProxyGroups,
            mode: store.selectedMode
        )

        let emptyNodesHint: String? = if groups.isEmpty {
            store.isStarted || store.isCoreRunning
                ? store.text(.noProxyNodes)
                : store.text(.menuConnectToSelectNodes)
        } else {
            nil
        }

        let showsDelayTest = (store.isStarted || store.isCoreRunning) && !groups.isEmpty
        let delayTestTitle: String = if store.isLatencyTesting {
            "\(store.text(.checking)) \(store.latencyTestProgress.completed)/\(store.latencyTestProgress.total)"
        } else {
            store.text(.delayTest)
        }

        return Self(
            statusTitle: statusTitle,
            profileSubtitle: store.selectedManagedProfile?.name,
            connectionTitle: connectionTitle,
            isConnectionEnabled: !store.isRuntimeTransitioning,
            isStarted: store.isStarted,
            selectedMode: store.selectedMode,
            isTunEnabled: store.isTunEnabled,
            isTunControlEnabled: !store.isRuntimeTransitioning,
            proxyGroups: groups,
            emptyNodesHint: emptyNodesHint,
            showsDelayTest: showsDelayTest,
            delayTestTitle: delayTestTitle,
            isDelayTestEnabled: showsDelayTest && !store.isLatencyTesting && !store.isRuntimeTransitioning
        )
    }

    static func proxyMenuGroups(
        from groups: [ProxyGroup],
        mode: OutboundMode
    ) -> [MenuBarProxyMenuGroup] {
        let nonEmpty = groups.filter { !$0.nodes.isEmpty }
        guard !nonEmpty.isEmpty else { return [] }

        let allSelectors = MenuBarProxyResolver.selectors(in: nonEmpty)
        let orderedGroups: [ProxyGroup]
        let isSelectableSection: Bool

        if !allSelectors.isEmpty {
            isSelectableSection = true
            let nonGlobal = allSelectors.filter { $0.name != "GLOBAL" }
            let global = allSelectors.first { $0.name == "GLOBAL" }

            var visible: [ProxyGroup]
            if mode == .global {
                visible = (global.map { [$0] } ?? []) + nonGlobal
            } else {
                visible = nonGlobal.isEmpty ? allSelectors : nonGlobal
            }

            if let primary = MenuBarProxyResolver.resolve(groups: nonEmpty, mode: mode),
               let index = visible.firstIndex(where: { $0.name == primary.name }),
               index > 0 {
                let entry = visible.remove(at: index)
                visible.insert(entry, at: 0)
            }
            orderedGroups = visible
        } else {
            isSelectableSection = false
            orderedGroups = nonEmpty
        }

        var leafLatencyByName: [String: Int] = [:]
        for group in nonEmpty {
            for node in group.nodes where !node.isGroup {
                if let latency = node.latency, leafLatencyByName[node.name] == nil {
                    leafLatencyByName[node.name] = latency
                }
            }
        }

        return orderedGroups.map { group in
            let selectedDisplay = selectedNodeSummary(
                for: group,
                allGroups: nonEmpty,
                leafLatencyByName: leafLatencyByName
            )
            let nodes = group.nodes.map { node in
                MenuBarProxyMenuNode(
                    name: node.name,
                    latency: node.latency,
                    isSelected: node.isSelected,
                    isGroup: node.isGroup
                )
            }
            return MenuBarProxyMenuGroup(
                name: group.name,
                selectedNodeDisplay: selectedDisplay,
                isSelectable: isSelectableSection,
                nodes: nodes
            )
        }
    }

    private static func selectedNodeSummary(
        for group: ProxyGroup,
        allGroups: [ProxyGroup],
        leafLatencyByName: [String: Int]
    ) -> String? {
        guard let direct = group.nodes.first(where: \.isSelected) else { return nil }
        let leafName = ProxySelectionResolver.selectedLeafNodeName(
            selectedGroupName: group.name,
            groups: allGroups
        )
        let base: String = if direct.isGroup, let leafName, leafName != direct.name {
            "\(direct.name) → \(leafName)"
        } else {
            leafName ?? direct.name
        }
        let resolvedLatency = direct.isGroup
            ? leafName.flatMap { leafLatencyByName[$0] }
            : (direct.latency ?? leafLatencyByName[direct.name])
        if let resolvedLatency {
            return "\(base) · \(resolvedLatency) ms"
        }
        return base
    }
}
