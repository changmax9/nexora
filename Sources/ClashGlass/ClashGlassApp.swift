import AppKit
import ClashGlassCore
import Observation
import Sparkle
import SwiftUI
import SystemConfiguration

@main
struct ClashGlassApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var store = AppStore.shared

    var body: some Scene {
        WindowGroup("Nexora", id: "main") {
            ContentView(store: store)
                .preferredColorScheme(
                    store.appearanceMode.resolvedColorScheme(
                        systemColorScheme: appDelegate.systemAppearanceMonitor.colorScheme
                    )
                )
                .environment(\.locale, store.language.locale)
                .task {
                    appDelegate.openMainWindowAction = { [openWindow] in
                        openWindow(id: "main")
                    }
                    appDelegate.store = store
                    if let section = ProcessInfo.processInfo.environment["CLASH_GLASS_SECTION"],
                       let selected = AppSection(rawValue: section) {
                        store.selectedSection = selected
                    }
                }
                .frame(
                    minWidth: CGFloat(MainWindowLayoutMetrics.minimumWidth),
                    minHeight: CGFloat(MainWindowLayoutMetrics.minimumHeight)
                )
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(
            width: CGFloat(MainWindowLayoutMetrics.defaultWidth),
            height: CGFloat(MainWindowLayoutMetrics.defaultHeight)
        )
        .commands {
            CommandGroup(after: .windowArrangement) {
                Button(store.text(.menuQuickAccess)) {
                    appDelegate.toggleQuickAccess()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    let systemAppearanceMonitor = SystemAppearanceMonitor()
    private var terminationPending = false
    private var windowActivationAttempts = 0
    private var isOpeningMainWindow = false
    private var menuBarPanelController: MenuBarPanelController?
    private var updateAccessoryController: NSTitlebarAccessoryViewController?
    private var hasPendingUpdateReminder = false
    private var isManualUpdateProbeInProgress = false
    private var manualProbeResolved = false
    private var pendingScheduledUpdateVersion: String?
    private var pendingAutoInstallVersion: String?
    private var pendingAutoInstallIsCritical = false
    private var pendingImmediateInstallHandler: (() -> Void)?
    private var activeAutoUpdateAttempt: (
        handler: () -> Void,
        version: String?,
        isCritical: Bool,
        armedReconnect: Bool
    )?
    private var isObservingAutoUpdateReadiness = false
    private var networkStore: SCDynamicStore?
    private var wakeObserver: NSObjectProtocol?
    private var automationCatalogObserver: NSObjectProtocol?
    private var windowVisibilityObservers: [NSObjectProtocol] = []
    var openMainWindowAction: (@MainActor () -> Void)?
    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: self,
        userDriverDelegate: self
    )
    var store: AppStore? {
        didSet {
            guard menuBarPanelController == nil, let store else {
                return
            }
            menuBarPanelController = MenuBarPanelController(
                store: store,
                onOpenMainWindow: { [weak self] in
                    self?.openMainWindow()
                }
            )
            store.onCheckForUpdatesRequested = { [weak self] in
                self?.beginManualUpdateCheck()
            }
            store.onInstallUpdateRequested = { [weak self] in
                self?.launchSparkleInteractiveUpdate()
            }
            store.onAutomaticUpdatesPreferenceChanged = { [weak self] enabled in
                self?.syncAutomaticUpdatesPreference(enabled)
            }
            store.onBackgroundUpdateCheckRequested = { [weak self] in
                self?.requestBackgroundUpdateCheck()
            }
            observeDockPolicyPreference()
            let updater = updaterController.updater
            syncAutomaticUpdatesPreference(store.automaticallyInstallUpdates)
            _ = updater
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        store = AppStore.shared
        observePrimaryNetwork()
        NexoraAppShortcuts.updateAppShortcutParameters()
        automationCatalogObserver = NotificationCenter.default.addObserver(
            forName: AutomationProxyNode.catalogDidChange, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in NexoraAppShortcuts.updateAppShortcutParameters() }
        }
        isOpeningMainWindow = true
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        configureWindowsWhenReady()
        observeMainWindowVisibility()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.tryInstallPendingAutoUpdate(onSystemWake: true) {
                    return
                }
                await self.store?.resumeRuntimeAfterWake()
            }
            Task { @MainActor [weak self] in
                await self?.store?.checkForAnnouncement()
                _ = await self?.store?.sendAnonymousTelemetryIfDue()
            }
        }
        // A local installer (via --connect), a silent auto-update relaunch, or the user's
        // auto-connect preference can connect automatically at launch without manual UI action.
        let autoUpdateSnapshot = AutoUpdateReconnectMarker.consumeSnapshotIfValid(in: .standard)
        let shouldAutoConnect = ProcessInfo.processInfo.arguments.contains("--connect")
            || (store?.autoConnectOnLaunch == true && store?.selectedManagedProfile != nil)
        Task { @MainActor [weak self] in
            guard let store = self?.store else { return }
            if await store.prepareAfterRelaunch() {
                if let autoUpdateSnapshot, store.selectedManagedProfile != nil {
                    do {
                        try await store.reconnectAfterAutoUpdate(autoUpdateSnapshot)
                    } catch {
                        store.lastErrorMessage = error.localizedDescription
                    }
                } else if shouldAutoConnect {
                    do {
                        try await store.setConnectionEnabledForAutomation(true)
                    } catch {
                        store.lastErrorMessage = error.localizedDescription
                    }
                }
            }
            _ = await store.sendAnonymousTelemetryIfDue()
        }
    }

    private func observePrimaryNetwork() {
        let callback: SCDynamicStoreCallBack = { _, _, _ in
            Task { @MainActor in AppStore.shared.schedulePrimaryNetworkChange() }
        }
        guard let session = SCDynamicStoreCreate(nil, "Nexora Network" as CFString, callback, nil),
              SCDynamicStoreSetNotificationKeys(session,
                ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] as CFArray,
                ["State:/Network/Service/[^/]+/IPv[46]$", "Setup:/Network/Service/[^/]+$"] as CFArray),
              SCDynamicStoreSetDispatchQueue(session, .main) else { return }
        networkStore = session
        Task { await store?.primaryNetworkDidChange() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store else { return .terminateNow }
        guard !terminationPending else { return .terminateLater }
        terminationPending = true
        Task { @MainActor in
            let ready = await store.prepareForTermination()
            self.terminationPending = false
            if !ready, let attempt = self.activeAutoUpdateAttempt {
                self.activeAutoUpdateAttempt = nil
                if attempt.armedReconnect {
                    UserDefaults.standard.removeObject(forKey: AutoUpdateReconnectMarker.storageKey)
                }
                self.pendingImmediateInstallHandler = attempt.handler
                self.pendingAutoInstallVersion = attempt.version
                self.pendingAutoInstallIsCritical = attempt.isCritical
                self.hasPendingUpdateReminder = true
                self.showUpdateAccessory()
                self.observeAutoUpdateReadiness()
            }
            sender.reply(toApplicationShouldTerminate: ready)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        activeAutoUpdateAttempt = nil
        menuBarPanelController?.dismissImmediately()
        if let networkStore { SCDynamicStoreSetDispatchQueue(networkStore, nil) }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let automationCatalogObserver { NotificationCenter.default.removeObserver(automationCatalogObserver) }
        for observer in windowVisibilityObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowVisibilityObservers.removeAll()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if hasOpenMainAppWindow() || openMainWindowAction != nil {
            openMainWindow()
            return false
        }
        return true
    }

    private func observeDockPolicyPreference() {
        guard let store else { return }
        withObservationTracking {
            _ = store.hideDockIconWhenClosed
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncActivationPolicy()
                self.observeDockPolicyPreference()
            }
        }
    }

    private func observeMainWindowVisibility() {
        guard windowVisibilityObservers.isEmpty else { return }
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.willCloseNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didBecomeKeyNotification,
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification,
        ]
        for name in names {
            let observer = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let closingWindow = name == NSWindow.willCloseNotification
                    ? notification.object as? NSWindow
                    : nil
                let keyWindow = name == NSWindow.didBecomeKeyNotification
                    ? notification.object as? NSWindow
                    : nil
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let keyWindow, self.isMainAppWindow(keyWindow) {
                        self.configureMainWindow(keyWindow)
                        self.isOpeningMainWindow = false
                    }
                    self.syncMainWindowVisibility(excluding: closingWindow)
                }
            }
            windowVisibilityObservers.append(observer)
        }
        syncMainWindowVisibility()
    }

    private func isMainAppWindow(_ window: NSWindow) -> Bool {
        guard window.canBecomeKey, !(window is NSPanel) else { return false }
        if window.toolbar?.identifier == "NexoraWindowChrome" { return true }
        if window.identifier?.rawValue.hasPrefix("main") == true { return true }
        return window.title == "Nexora"
    }

    private func hasOpenMainAppWindow(excluding closingWindow: NSWindow? = nil) -> Bool {
        NSApp.windows.contains { window in
            guard window !== closingWindow else { return false }
            return isMainAppWindow(window) && (window.isVisible || window.isMiniaturized)
        }
    }

    private func syncMainWindowVisibility(excluding closingWindow: NSWindow? = nil) {
        if let closingWindow, updateAccessoryController?.view.window === closingWindow {
            removeUpdateAccessory()
        }
        let hasVisibleMainWindow = !NSApp.isHidden && NSApp.windows.contains { window in
            guard window !== closingWindow else { return false }
            return window.isVisible
                && !window.isMiniaturized
                && window.canBecomeKey
                && !(window is NSPanel)
                && window.occlusionState.contains(.visible)
        }
        store?.setMainWindowVisible(hasVisibleMainWindow)
        syncActivationPolicy(excluding: closingWindow)
    }

    private func syncActivationPolicy(excluding closingWindow: NSWindow? = nil) {
        guard let store else { return }
        let hasOpenWindow = isOpeningMainWindow || NSApp.isHidden || NSApp.windows.contains { window in
            guard window !== closingWindow else { return false }
            return (window.isVisible || window.isMiniaturized)
                && window.canBecomeKey
                && !(window is NSPanel)
        }
        let desiredMode = MenuBarActivationPolicy.desiredMode(
            hideDockIconWhenClosed: store.hideDockIconWhenClosed,
            hasOpenMainWindow: hasOpenWindow
        )
        let targetPolicy: NSApplication.ActivationPolicy = desiredMode == .accessory ? .accessory : .regular
        if NSApp.activationPolicy() != targetPolicy {
            NSApp.setActivationPolicy(targetPolicy)
        }
    }

    func openMainWindow() {
        menuBarPanelController?.dismissImmediately()
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if NSApp.isHidden {
            NSApp.unhide(nil)
        }

        if let existing = NSApp.windows.first(where: {
            isMainAppWindow($0) && ($0.isVisible || $0.isMiniaturized)
        }) {
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            configureMainWindow(existing)
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            existing.orderFrontRegardless()
            syncMainWindowVisibility()
            return
        }

        isOpeningMainWindow = true
        windowActivationAttempts = 0
        openMainWindowAction?()
        NSApp.activate(ignoringOtherApps: true)
        configureWindowsWhenReady()
    }

    func toggleQuickAccess() {
        menuBarPanelController?.togglePanel()
    }

    private func configureMainWindow(_ window: NSWindow) {
        let contentSize = window.contentLayoutRect.size
        window.contentMinSize = NSSize(
            width: CGFloat(MainWindowLayoutMetrics.minimumWidth),
            height: CGFloat(MainWindowLayoutMetrics.minimumHeight)
        )
        if MainWindowLayoutMetrics.needsLaunchExpansion(
            width: Double(contentSize.width),
            height: Double(contentSize.height)
        ) {
            window.setContentSize(NSSize(
                width: CGFloat(MainWindowLayoutMetrics.defaultWidth),
                height: CGFloat(MainWindowLayoutMetrics.defaultHeight)
            ))
            window.center()
        }
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.titleVisibility = .hidden
        // Let AppKit place the traffic lights within a full-height title area.
        if window.toolbar == nil {
            let toolbar = NSToolbar(identifier: "NexoraWindowChrome")
            toolbar.allowsUserCustomization = false
            window.toolbar = toolbar
        }
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.collectionBehavior.insert(.moveToActiveSpace)
        if hasPendingUpdateReminder {
            showUpdateAccessory()
        }
        if ProcessInfo.processInfo.environment["CLASH_GLASS_PREVIEW_UPDATE"] == "1" {
            showUpdateAccessory()
        }
    }

    private func configureWindowsWhenReady() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.isOpeningMainWindow else { return }
            let windows = NSApp.windows.filter {
                self.isMainAppWindow($0) && ($0.isVisible || $0.isMiniaturized)
            }

            guard !windows.isEmpty else {
                windowActivationAttempts += 1
                if windowActivationAttempts < 20 {
                    configureWindowsWhenReady()
                } else {
                    isOpeningMainWindow = false
                    syncMainWindowVisibility()
                }
                return
            }

            isOpeningMainWindow = false
            for window in windows {
                configureMainWindow(window)
                window.orderFrontRegardless()
                window.makeKeyAndOrderFront(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            syncMainWindowVisibility()
        }
    }

    var supportsGentleScheduledUpdateReminders: Bool {
        true
    }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        // A window can host our gentle reminder; otherwise Sparkle must keep
        // the update discoverable while Nexora is only running in the menu bar.
        store == nil || !NSApp.windows.contains { $0.isVisible && $0.canBecomeKey && !($0 is NSPanel) }
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        if UpdateReminderPolicy.shouldShowCapsule(
            standardDriverWillShowUpdate: handleShowingUpdate,
            updateIsNotDownloaded: state.stage == .notDownloaded
        ) {
            pendingScheduledUpdateVersion = update.displayVersionString
            hasPendingUpdateReminder = true
            showUpdateAccessory()
        } else {
            hasPendingUpdateReminder = false
            removeUpdateAccessory()
            if !handleShowingUpdate {
                // Downloaded updates still need Sparkle's ready-to-install UI.
                // A user-initiated check always hands presentation to Sparkle.
                DispatchQueue.main.async { [weak self] in
                    self?.updaterController.checkForUpdates(nil)
                }
            }
        }
    }

    func standardUserDriverWillFinishUpdateSession() {
        pendingScheduledUpdateVersion = nil
        hasPendingUpdateReminder = false
        removeUpdateAccessory()
    }

    private var currentAppVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "Development"
    }

    private var currentAppBuild: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    }

    private func beginManualUpdateCheck() {
        if let pendingVersion = pendingAutoInstallVersion ?? pendingScheduledUpdateVersion {
            store?.finishManualUpdateCheck(.updateAvailable(
                currentVersion: currentAppVersion,
                latestVersion: pendingVersion
            ))
            return
        }
        let updater = updaterController.updater
        if updater.sessionInProgress {
            if updater.canCheckForUpdates {
                store?.cancelManualUpdateCheck()
                updaterController.checkForUpdates(nil)
            } else {
                store?.finishManualUpdateCheck(.failed(
                    message: store?.text(.updateCheckUnavailable) ?? "Update checks are currently unavailable."
                ))
            }
            return
        }
        isManualUpdateProbeInProgress = true
        manualProbeResolved = false
        updater.checkForUpdateInformation()
    }

    private func launchSparkleInteractiveUpdate() {
        if pendingImmediateInstallHandler != nil {
            invokePendingAutoUpdate(reconnectOnRelaunch: store?.isStarted == true)
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.updaterController.checkForUpdates(nil)
        }
    }

    private func syncAutomaticUpdatesPreference(_ enabled: Bool) {
        let updater = updaterController.updater
        guard updater.allowsAutomaticUpdates, updater.automaticallyChecksForUpdates else { return }
        if updater.automaticallyDownloadsUpdates != enabled {
            updater.automaticallyDownloadsUpdates = enabled
        }
    }

    private func requestBackgroundUpdateCheck() {
        let updater = updaterController.updater
        guard updater.automaticallyChecksForUpdates, !updater.sessionInProgress else { return }
        updater.checkForUpdatesInBackground()
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        guard store?.automaticallyInstallUpdates != false else { return false }
        pendingImmediateInstallHandler = immediateInstallHandler
        pendingAutoInstallVersion = item.displayVersionString
        pendingAutoInstallIsCritical = item.isCriticalUpdate
        if tryInstallPendingAutoUpdate(onSystemWake: false) {
            return true
        }
        hasPendingUpdateReminder = true
        showUpdateAccessory()
        observeAutoUpdateReadiness()
        return true
    }

    @discardableResult
    private func tryInstallPendingAutoUpdate(onSystemWake: Bool) -> Bool {
        guard pendingImmediateInstallHandler != nil, let store else { return false }
        guard store.automaticallyInstallUpdates else { return false }
        let decision = AutomaticUpdateInstallPolicy.action(
            isConnected: store.isStarted,
            isRuntimeTransitioning: store.isRuntimeTransitioning,
            isMainWindowVisible: store.isMainWindowVisible,
            isCriticalUpdate: pendingAutoInstallIsCritical,
            onSystemWake: onSystemWake
        )
        switch decision {
        case let .installImmediately(reconnectOnRelaunch):
            invokePendingAutoUpdate(reconnectOnRelaunch: reconnectOnRelaunch)
            return true
        case .deferUntilIdleOrWake:
            return false
        }
    }

    private func invokePendingAutoUpdate(reconnectOnRelaunch: Bool) {
        guard let handler = pendingImmediateInstallHandler else { return }
        let version = pendingAutoInstallVersion
        let isCritical = pendingAutoInstallIsCritical
        pendingImmediateInstallHandler = nil
        pendingAutoInstallVersion = nil
        pendingAutoInstallIsCritical = false
        isObservingAutoUpdateReadiness = false
        hasPendingUpdateReminder = false
        removeUpdateAccessory()
        activeAutoUpdateAttempt = (
            handler: handler,
            version: version,
            isCritical: isCritical,
            armedReconnect: reconnectOnRelaunch
        )
        if reconnectOnRelaunch {
            AutoUpdateReconnectMarker.arm(
                in: .standard,
                tunEnabled: store?.isTunEnabled == true,
                systemProxyEnabled: store?.isSystemProxyEnabled ?? true,
                mode: store?.selectedMode ?? .rule
            )
        }
        handler()
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        guard activeAutoUpdateAttempt == nil,
              store?.isStarted == true,
              UserDefaults.standard.data(forKey: AutoUpdateReconnectMarker.storageKey) == nil else {
            return
        }
        AutoUpdateReconnectMarker.arm(
            in: .standard,
            tunEnabled: store?.isTunEnabled == true,
            systemProxyEnabled: store?.isSystemProxyEnabled ?? true,
            mode: store?.selectedMode ?? .rule
        )
    }

    private func observeAutoUpdateReadiness() {
        guard !isObservingAutoUpdateReadiness, pendingImmediateInstallHandler != nil, let store else { return }
        isObservingAutoUpdateReadiness = true
        withObservationTracking {
            _ = store.isStarted
            _ = store.isRuntimeTransitioning
            _ = store.isMainWindowVisible
            _ = store.automaticallyInstallUpdates
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isObservingAutoUpdateReadiness = false
                if !self.tryInstallPendingAutoUpdate(onSystemWake: false) {
                    self.observeAutoUpdateReadiness()
                }
            }
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        guard isManualUpdateProbeInProgress else { return }
        manualProbeResolved = true
        isManualUpdateProbeInProgress = false
        store?.finishManualUpdateCheck(.updateAvailable(
            currentVersion: currentAppVersion,
            latestVersion: item.displayVersionString
        ))
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        guard isManualUpdateProbeInProgress else { return }
        manualProbeResolved = true
        isManualUpdateProbeInProgress = false
        let nsError = error as NSError
        let reason = (nsError.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)
            .flatMap { SPUNoUpdateFoundReason(rawValue: OSStatus($0.int32Value)) }
        switch reason {
        case .onLatestVersion, .onNewerThanLatestVersion:
            store?.finishManualUpdateCheck(.upToDate(currentVersion: currentAppVersion))
        case .systemIsTooOld, .systemIsTooNew, .hardwareDoesNotSupportARM64:
            store?.finishManualUpdateCheck(.failed(message: error.localizedDescription))
        case .unknown, .none:
            if let latestItem = nsError.userInfo[SPULatestAppcastItemFoundKey] as? SUAppcastItem,
               let currentBuild = currentAppBuild,
               SUStandardVersionComparator.default.compareVersion(
                   currentBuild,
                   toVersion: latestItem.versionString
               ) == .orderedAscending {
                store?.finishManualUpdateCheck(.updateAvailable(
                    currentVersion: currentAppVersion,
                    latestVersion: latestItem.displayVersionString
                ))
            } else {
                store?.finishManualUpdateCheck(.upToDate(currentVersion: currentAppVersion))
            }
        @unknown default:
            store?.finishManualUpdateCheck(.upToDate(currentVersion: currentAppVersion))
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        guard isManualUpdateProbeInProgress, !manualProbeResolved else { return }
        manualProbeResolved = true
        isManualUpdateProbeInProgress = false
        if let error {
            let nsError = error as NSError
            if nsError.domain == SUSparkleErrorDomain && nsError.code == Int(SUError.noUpdateError.rawValue) {
                store?.finishManualUpdateCheck(.upToDate(currentVersion: currentAppVersion))
            } else {
                store?.finishManualUpdateCheck(.failed(message: error.localizedDescription))
            }
        } else {
            store?.finishManualUpdateCheck(.upToDate(currentVersion: currentAppVersion))
        }
    }

    private func showUpdateAccessory() {
        guard updateAccessoryController == nil, let store else {
            return
        }
        guard let window = NSApp.windows.first(where: {
            $0.isVisible && $0.canBecomeKey && !($0 is NSPanel)
        }) else {
            return
        }

        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .left
        let hostingView = NSHostingView(
            rootView: UpdateTitlebarCapsule(store: store) { [weak self] in
                self?.launchSparkleInteractiveUpdate()
            }
        )
        hostingView.frame.size = hostingView.fittingSize
        accessory.view = hostingView
        window.addTitlebarAccessoryViewController(accessory)
        updateAccessoryController = accessory
    }

    private func removeUpdateAccessory() {
        guard let updateAccessoryController else {
            return
        }
        if let window = updateAccessoryController.view.window,
           let index = window.titlebarAccessoryViewControllers.firstIndex(
               where: { $0 === updateAccessoryController }
           ) {
            window.removeTitlebarAccessoryViewController(at: index)
        } else {
            updateAccessoryController.view.removeFromSuperview()
        }
        self.updateAccessoryController = nil
    }
}

private struct UpdateTitlebarCapsule: View {
    @Bindable var store: AppStore
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                Text(store.text(.update))
            }
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .padding(.horizontal, 11)
            .frame(height: 25)
        }
        .buttonStyle(LiquidGlassButtonStyle(radius: 12.5))
        .environment(\.clashGlassReduceMotion, reduceMotion)
        .padding(.leading, 4)
        .padding(.vertical, 3)
        .help(store.text(.update))
    }

    private var reduceMotion: Bool {
        AppMotionPolicy.reducesMotion(
            systemPreference: accessibilityReduceMotion,
            appPreference: store.reduceMotion
        )
    }
}
