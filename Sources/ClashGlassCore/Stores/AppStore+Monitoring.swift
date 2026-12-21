import Foundation
import NexoraRuntime

struct RuntimeMonitorCadence: Equatable, Sendable {
    let sleepInterval: Duration
    let checksControllerHealthDirectly: Bool
    let retriesProxyMigrationDirectly: Bool
}

enum RuntimeMonitorPolicy {
    static let visibleInterval: Duration = .milliseconds(500)
    static let hiddenSteadyInterval: Duration = .seconds(10)
    static let hiddenRecoveryInterval: Duration = .seconds(5)

    static let visibleCadence = RuntimeMonitorCadence(
        sleepInterval: visibleInterval,
        checksControllerHealthDirectly: false,
        retriesProxyMigrationDirectly: false
    )

    static func cadence(
        isMainWindowVisible: Bool,
        hasPendingProxyRestore: Bool,
        hasPendingProxyMigration: Bool,
        consecutiveControllerFailures: Int
    ) -> RuntimeMonitorCadence {
        if isMainWindowVisible {
            return visibleCadence
        }
        if hasPendingProxyRestore || hasPendingProxyMigration || consecutiveControllerFailures > 0 {
            return RuntimeMonitorCadence(
                sleepInterval: hiddenRecoveryInterval,
                checksControllerHealthDirectly: true,
                retriesProxyMigrationDirectly: hasPendingProxyMigration
            )
        }
        return RuntimeMonitorCadence(
            sleepInterval: hiddenSteadyInterval,
            checksControllerHealthDirectly: true,
            retriesProxyMigrationDirectly: false
        )
    }
}

extension AppStore {
    public func resumeRuntimeAfterWake() async {
        primaryNetworkDebounceTask?.cancel()
        primaryNetworkDebounceTask = nil
        let didResetSessions = await reconcilePrimaryNetwork(afterWake: true)
        if !didResetSessions, !isRuntimeTransitioning, isCoreRunning || isStarted {
            if needsLiveTrafficStream { startTrafficStream() }
            runtimeTickCount = 9
            await runtimeTick()
        }
        rescheduleRuntimeMonitorIfNeeded()
    }

    /// Coalesces bursts of SCDynamicStore notifications (IPv4/IPv6/DNS churn)
    /// so roaming or wake events trigger at most one network reconciliation.
    public func schedulePrimaryNetworkChange(debounce: Duration = .milliseconds(350)) {
        primaryNetworkDebounceTask?.cancel()
        primaryNetworkDebounceTask = Task { [weak self] in
            do { try await Task.sleep(for: debounce) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.primaryNetworkDebounceTask = nil
            await self.primaryNetworkDidChange()
        }
    }

    public func primaryNetworkDidChange() async {
        guard systemProxyService.primaryNetwork() != lastPrimaryPath else { return }
        _ = await reconcilePrimaryNetwork(afterWake: false)
    }

    @discardableResult
    private func reconcilePrimaryNetwork(afterWake: Bool) async -> Bool {
        await runtime.begin()
        let previousPath = lastPrimaryPath
        let previousConnectedPath = lastConnectedPrimaryPath
        let unavailableDuration = networkUnavailableSince?.duration(to: .now)
        let path = systemProxyService.primaryNetwork()
        let changed = path != previousPath
        if changed {
            lastPrimaryPath = path
            identityRouteRevision += 1
            invalidateNetworkDiagnosis()
        }
        if let path {
            lastConnectedPrimaryPath = path
            networkUnavailableSince = nil
        } else if networkUnavailableSince == nil {
            networkUnavailableSince = .now
        }
        let previousRetryProxyMigration = retryProxyMigration
        if let path, networkServiceOverride == nil, isStarted,
           isSystemProxyEnabled || retryProxyMigration,
           previousSystemProxyServiceID != path.serviceID || retryProxyMigration {
            await changeSystemProxy(enabled: true)
            retryProxyMigration = systemProxyErrorMessage != nil
        }
        // Ignore a brief transient nil flicker (e.g. Wi-Fi roam or DHCP renew) when
        // macOS returns to the same service, IPv4 address, and router within grace.
        let effectivePreviousPath: PrimaryNetworkPath? = if previousPath == nil,
            let previousConnectedPath,
            let unavailableDuration,
            unavailableDuration < transientNetworkDropGrace {
            previousConnectedPath
        } else {
            previousPath
        }
        let shouldResetSessions = isCoreRunning
            && coreService.isProcessRunning
            && PrimaryNetworkPath.requiresCoreSessionReset(
                from: effectivePreviousPath,
                to: path,
                afterWake: afterWake
            )
        if shouldResetSessions {
            await resetCoreSessionsAfterNetworkChange()
        }
        runtime.end()
        if retryProxyMigration != previousRetryProxyMigration {
            rescheduleRuntimeMonitorIfNeeded()
        }
        await applyWiFiAutomationIfNeeded()
        if changed || afterWake { await refreshNetworkIdentity() }
        return shouldResetSessions
    }

    private func resetCoreSessionsAfterNetworkChange() async {
        let desiredMode = confirmedOutboundMode
        let desiredTun = isTunEnabled
        let wasStarted = isStarted
        let previousTransientError = transientErrorMessage
        let previousSelectorNodes = proxyGroups.reduce(into: [String: String]()) { result, group in
            guard group.kind == .selector,
                  let selected = group.nodes.first(where: \.isSelected)?.name else {
                return
            }
            result[group.name] = selected
        }
        let hadTrafficStream = needsLiveTrafficStream
        stopTrafficStream()

        do {
            _ = try await apiService.data(for: .restartCore)
        } catch {
            // Fall back to flushing active connections when a controller does not
            // support in-place restart (e.g., an older core binary or test stub).
            _ = try? await apiService.data(for: .closeAllConnections)
            connections.removeAll()
            if isStarted, hadTrafficStream {
                startTrafficStream()
            }
            return
        }

        // Mihomo replies to POST /restart before execve() tears down its previous
        // listener. Wait briefly so waitForController() observes the fresh process.
        try? await Task.sleep(for: .milliseconds(200))
        guard await waitForController() else {
            if !coreService.isProcessRunning {
                await handleCoreFailure(coreService.status.failureMessage ?? "Mihomo exited unexpectedly.")
            } else {
                // Controller stayed unresponsive after in-place restart; close stale
                // sessions if possible and escalate the next health monitor check.
                _ = try? await apiService.data(for: .closeAllConnections)
                consecutiveControllerFailures = max(consecutiveControllerFailures, 2)
                telemetry.configError = "Mihomo controller did not respond after network change."
                if isStarted, hadTrafficStream {
                    startTrafficStream()
                }
            }
            return
        }

        consecutiveControllerFailures = 0
        connections.removeAll()
        if coreService.isPrivilegedRunning {
            // In-place POST /restart resets Mihomo's fake-ip table; clear stale
            // macOS mDNSResponder entries once the restarted controller is live.
            await coreService.flushTUNDNSCache()
        }

        var selectionsToRestore = previousSelectorNodes
        if let profileID = selectedManagedProfileID,
           let saved = try? proxySelectionRepository.selections(profileID: profileID) {
            for (selector, node) in saved {
                selectionsToRestore[selector] = node
            }
        }

        func applyPostRestartState() async {
            if let data = try? await apiService.data(for: .configs),
               let runtime = try? MihomoAPIDecoder.runtimeConfig(from: data) {
                if runtime.mode != desiredMode,
                   case let .success(effectiveMode) = await requestOutboundModeFromController(desiredMode) {
                    confirmedOutboundMode = effectiveMode
                    if stagedOutboundMode == nil {
                        selectedMode = effectiveMode
                    }
                }
                if wasStarted, !coreService.isPrivilegedRunning, runtime.tunEnabled != desiredTun {
                    _ = await applyTunToController(desiredTun)
                }
            }
            for (selector, node) in selectionsToRestore {
                _ = try? await apiService.data(for: .changeProxy(group: selector, proxy: node))
            }
        }

        func postRestartStateNeedsRetry() async -> Bool {
            if let configData = try? await apiService.data(for: .configs),
               let runtime = try? MihomoAPIDecoder.runtimeConfig(from: configData) {
                if runtime.mode != desiredMode {
                    return true
                }
                if wasStarted, !coreService.isPrivilegedRunning, runtime.tunEnabled != desiredTun {
                    return true
                }
            } else {
                return true
            }
            guard !selectionsToRestore.isEmpty else { return false }
            guard let checkData = try? await apiService.data(for: .proxies),
                  let checkGroups = try? MihomoAPIDecoder.proxyGroups(from: checkData) else {
                return true
            }
            return selectionsToRestore.contains { selector, expectedNode in
                guard let group = checkGroups.first(where: { $0.name == selector }) else { return false }
                return group.nodes.first(where: \.isSelected)?.name != expectedNode
            }
        }

        await applyPostRestartState()
        // If the first restore raced with execve(), confirm mode, TUN, and selections
        // and retry once after the fresh listener comes up.
        if await postRestartStateNeedsRetry() {
            try? await Task.sleep(for: .milliseconds(250))
            if await waitForController() {
                if coreService.isPrivilegedRunning {
                    await coreService.flushTUNDNSCache()
                }
                await applyPostRestartState()
            }
        }

        await refreshRuntimeConfiguration()
        await fetchProxies()
        if isStarted {
            await refreshConnections()
            if needsLiveTrafficStream {
                startTrafficStream()
            }
            scheduleActiveProxyPrewarm()
        }
        if transientErrorMessage == nil, previousTransientError != nil {
            transientErrorMessage = previousTransientError
        }
    }

    func scheduleActiveProxyPrewarm() {
        guard protocolOptimizationEnabled,
              isStarted,
              coreService.isProcessRunning,
              !proxyGroups.isEmpty else {
            return
        }
        proxyPrewarmTask?.cancel()
        let expectedGeneration = runtimeGeneration
        proxyPrewarmTask = Task { @MainActor [weak self] in
            await self?.prewarmActiveProxyAfterRecovery(expectedGeneration: expectedGeneration)
        }
    }

    private func prewarmActiveProxyAfterRecovery(expectedGeneration: Int) async {
        guard protocolOptimizationEnabled,
              isStarted,
              coreService.isProcessRunning,
              runtimeGeneration == expectedGeneration,
              !Task.isCancelled else {
            return
        }
        let groups = selectedProfileProxyGroups
        guard let primaryGroup = MenuBarProxyResolver.resolve(
            groups: groups,
            mode: confirmedOutboundMode,
            preferredName: menuBarPreferredGroupName
        ),
              let leafName = ProxySelectionResolver.selectedLeafNodeName(
                  selectedGroupName: primaryGroup.name,
                  groups: groups
              ) else {
            return
        }
        let builtInTargets: Set<String> = ["DIRECT", "REJECT", "PASS", "COMPATIBLE"]
        guard !builtInTargets.contains(leafName.uppercased()) else { return }
        let leafNode = groups.lazy
            .flatMap(\.nodes)
            .first { $0.name == leafName && !$0.isGroup }
        guard let leafNode else { return }

        let testURL = LatencyTestTargetResolver.testURL(
            nodeName: leafName,
            groups: groups,
            settings: latencyTestSettings
        )
        let timeout = min(latencyTestTimeoutMilliseconds, 3_000)
        let service = apiService
        let rawLatency = await service.proxyDelay(
            proxy: leafName,
            url: testURL,
            timeout: timeout,
            provider: leafNode.providerName
        )
        guard !Task.isCancelled,
              runtimeGeneration == expectedGeneration,
              let validLatency = rawLatency.flatMap(LatencyTestSettings.validMeasuredDelay) else {
            return
        }
        let measuredAt = nowProvider()
        var updated = proxyGroups
        var changed = false
        for groupIndex in updated.indices {
            for nodeIndex in updated[groupIndex].nodes.indices
            where updated[groupIndex].nodes[nodeIndex].name == leafName && !updated[groupIndex].nodes[nodeIndex].isGroup {
                updated[groupIndex].nodes[nodeIndex].latency = validLatency
                updated[groupIndex].nodes[nodeIndex].latencyMeasuredAt = measuredAt
                changed = true
            }
        }
        if changed {
            proxyGroups = updated
        }
    }

    public func refreshRuntimeConfiguration() async {
        _ = await readRuntimeConfiguration()
    }

    func readRuntimeConfiguration() async -> RuntimeConfigSnapshot? {
        let generation = runtimeGeneration
        let revision = runtime.revision
        do {
            let data = try await apiService.data(for: .configs)
            let config = try MihomoAPIDecoder.runtimeConfig(from: data)
            guard !Task.isCancelled, generation == runtimeGeneration, revision == runtime.revision else { return nil }
            if let mixedPort = config.mixedPort {
                if httpPort != mixedPort { httpPort = mixedPort }
                if socksPort != mixedPort { socksPort = mixedPort }
            }
            let nextSelectedMode = stagedOutboundMode ?? config.mode
            if selectedMode != nextSelectedMode { selectedMode = nextSelectedMode }
            if confirmedOutboundMode != config.mode { confirmedOutboundMode = config.mode }
            if runtime.snapshot.tun != config.tunEnabled { runtime.snapshot.tun = config.tunEnabled }
            let nextTunEnabled = stagedTunEnabled ?? config.tunEnabled
            if isTunEnabled != nextTunEnabled { isTunEnabled = nextTunEnabled }
            if telemetry.configError != nil { telemetry.configError = nil }
            return config
        } catch {
            guard !Task.isCancelled, generation == runtimeGeneration, revision == runtime.revision else { return nil }
            let message = error.localizedDescription
            if telemetry.configError != message { telemetry.configError = message }
            return nil
        }
    }

    public func runtimeTick() async {
        await performRuntimeTick(cadence: RuntimeMonitorPolicy.visibleCadence)
    }

    func performRuntimeTick(cadence: RuntimeMonitorCadence) async {
        guard !isRuntimeTickInProgress else { return }
        isRuntimeTickInProgress = true
        defer { isRuntimeTickInProgress = false }
        if !isRuntimeTransitioning, !isStarted, previousSystemProxySnapshot != nil, systemProxyErrorMessage != nil {
            if lastProxyRestoreAttempt.map({ $0.duration(to: .now) >= .seconds(5) }) ?? true {
                await runtime.begin()
                if !isStarted { await restorePreviousSystemProxy() }
                runtime.end()
            }
        }
        guard !isRuntimeTransitioning, isCoreRunning || isStarted else {
            return
        }
        guard coreService.isProcessRunning else {
            await runtime.begin()
            defer { runtime.end() }
            guard !coreService.isProcessRunning else { return }
            await handleCoreFailure(coreService.status.failureMessage ?? "Mihomo exited unexpectedly.")
            return
        }
        let generation = runtimeGeneration
        runtimeTickCount += 1
        if cadence.checksControllerHealthDirectly || runtimeTickCount.isMultiple(of: 10) {
            guard await checkControllerHealth(), generation == runtimeGeneration else { return }
        }
        guard isStarted else { return }
        // A newly attached service can appear before networksetup can read or write it.
        // Retry on the existing monitor even when there is no second path notification.
        if retryProxyMigration,
           cadence.retriesProxyMigrationDirectly || runtimeTickCount.isMultiple(of: 60) {
            await reconcilePrimaryNetwork(afterWake: false)
            guard generation == runtimeGeneration, !isRuntimeTransitioning, isStarted else { return }
        }
        if isMainWindowVisible, selectedSection == .dashboard {
            advanceSpeedGraph()
        }
        if isMainWindowVisible {
            let connectionsCadence: Int? = switch selectedSection {
            case .connections: 4
            case .dashboard: 12
            default: nil
            }
            if let cadence = connectionsCadence, runtimeTickCount.isMultiple(of: cadence) {
                await refreshConnections()
            }
        }
        guard generation == runtimeGeneration, !isRuntimeTransitioning, isStarted else { return }
        if isMainWindowVisible, runtimeTickCount.isMultiple(of: 30) {
            await refreshRuntimeConfiguration()
        }
    }

    var hasPendingProxyRestore: Bool {
        !isStarted && previousSystemProxySnapshot != nil && systemProxyErrorMessage != nil
    }

    var currentRuntimeMonitorCadence: RuntimeMonitorCadence {
        RuntimeMonitorPolicy.cadence(
            isMainWindowVisible: isMainWindowVisible,
            hasPendingProxyRestore: hasPendingProxyRestore,
            hasPendingProxyMigration: isStarted && retryProxyMigration,
            consecutiveControllerFailures: consecutiveControllerFailures
        )
    }

    private var needsRuntimeMonitor: Bool {
        isCoreRunning || isStarted || hasPendingProxyRestore
    }

    func startRuntimeMonitorIfNeeded() {
        guard automaticallyMonitorsRuntime, needsRuntimeMonitor else { return }
        if runtimeMonitorTask != nil {
            guard !isRuntimeTickInProgress else { return }
            runtimeMonitorTask?.cancel()
            runtimeMonitorTask = nil
        }
        runtimeMonitorTask = makeRuntimeMonitorTask()
    }

    func rescheduleRuntimeMonitorIfNeeded() {
        guard !isRuntimeTickInProgress else { return }
        runtimeMonitorTask?.cancel()
        runtimeMonitorTask = nil
        startRuntimeMonitorIfNeeded()
    }

    private func makeRuntimeMonitorTask() -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.needsRuntimeMonitor else {
                    self.runtimeMonitorTask = nil
                    return
                }
                let cadence = self.currentRuntimeMonitorCadence
                do { try await Task.sleep(for: cadence.sleepInterval) }
                catch { return }
                guard !Task.isCancelled else { return }
                guard self.needsRuntimeMonitor else {
                    self.runtimeMonitorTask = nil
                    return
                }
                await self.performRuntimeTick(cadence: cadence)
            }
        }
    }

    private func checkControllerHealth() async -> Bool {
        let generation = runtimeGeneration
        do {
            _ = try await apiService.data(for: .version)
            guard generation == runtimeGeneration, !isRuntimeTransitioning, !Task.isCancelled else { return false }
            consecutiveControllerFailures = 0
            return true
        } catch {
            guard generation == runtimeGeneration, !isRuntimeTransitioning, !Task.isCancelled else { return false }
            consecutiveControllerFailures += 1
            guard consecutiveControllerFailures >= 3 else { return false }
            consecutiveControllerFailures = 0
            // Acquire the transition lock before consuming the 60s recovery budget so
            // a concurrent restart or disconnect cannot burn the cooldown without running.
            await runtime.begin()
            defer { runtime.end() }
            guard generation == runtimeGeneration,
                  isCoreRunning || isStarted,
                  !Task.isCancelled else {
                return false
            }
            // One recovery per minute. Persistent faults release the system proxy
            // instead of trapping the whole machine in an endless restart loop.
            if let lastAutomaticRecovery, lastAutomaticRecovery.duration(to: .now) < .seconds(60) {
                let failure = "Mihomo controller is unresponsive after recovery. The connection was stopped to restore network access."
                guard await stopRuntime(userInitiated: false) else { return false }
                coreStatus = .failed(failure)
                lastErrorMessage = failure
                return false
            }
            lastAutomaticRecovery = .now
            runtime.snapshot.recovering = true
            defer { runtime.snapshot.recovering = false }
            await performRestartCoreDuringTransition()
            return false
        }
    }
}
