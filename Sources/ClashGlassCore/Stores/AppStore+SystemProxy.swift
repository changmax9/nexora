import Foundation
import NexoraRuntime

extension AppStore {
    @discardableResult
    public func shutdownForApplicationTermination() -> Bool {
        guard applyProxyOutcome(proxyCoordinator.restoreSynchronously(
            endpoint: proxyEndpoint, coreRunning: coreService.isProcessRunning
        )) else { return false }
        return finishTermination()
    }

    public func prepareForTermination() async -> Bool {
        await runtime.begin()
        defer { runtime.end() }
        guard await restorePreviousSystemProxy() else { return false }
        if coreService.isProcessRunning {
            await coreService.stop(userInitiated: true)
            guard !coreService.isProcessRunning else {
                lastErrorMessage = text(.stopUnconfirmed)
                return false
            }
        }
        return finishTermination()
    }

    private func finishTermination() -> Bool {
        runtimeGeneration += 1
        identityRefreshTask?.cancel()
        primaryNetworkDebounceTask?.cancel()
        primaryNetworkDebounceTask = nil
        wifiAutomationDebounceTask?.cancel()
        wifiAutomationDebounceTask = nil
        websiteComparison.cancel()
        cancelDiagnosticExplanation()
        runtimeMonitorTask?.cancel()
        runtimeMonitorTask = nil
        proxyPrewarmTask?.cancel()
        proxyPrewarmTask = nil
        stopTrafficStream()
        if coreService.isProcessRunning { coreService.stopImmediately() }
        coreStatus = coreService.status
        isStarted = false
        isCoreRunning = false
        telemetry.reset()
        return true
    }

    public func recoverSystemProxyAfterRelaunch() {
        guard !isStarted, !coreService.isProcessRunning else { return }
        _ = applyProxyOutcome(proxyCoordinator.restoreSynchronously(
            endpoint: proxyEndpoint, coreRunning: coreService.isProcessRunning
        ))
        startRuntimeMonitorIfNeeded()
    }

    public func prepareAfterRelaunch() async -> Bool {
        await runtime.begin()
        defer { runtime.end() }
        guard !isStarted, !coreService.isProcessRunning else { return true }
        let ready = await restorePreviousSystemProxy()
        if ready, !managedProfiles.isEmpty {
            try? proxySelectionRepository.retainProfiles(Set(managedProfiles.map(\.id)))
        }
        startRuntimeMonitorIfNeeded()
        return ready
    }

    var canToggleSystemProxy: Bool {
        !isRuntimeTransitioning && (isStarted || proxyReceipt != nil)
    }

    public func toggleSystemProxy(service: String? = nil) async {
        guard canToggleSystemProxy else { return }
        await runtime.begin()
        defer { runtime.end() }
        guard !Task.isCancelled else { return }
        if !isStarted {
            // The only available action after a failed disconnect is recovery.
            await restorePreviousSystemProxy()
            return
        }
        await changeSystemProxy(enabled: !isSystemProxyEnabled, service: service)
    }

    public func currentSystemProxyCommand(service: String, enabled: Bool? = nil) -> SystemProxyCommand {
        if enabled ?? isSystemProxyEnabled {
            return .enable(service: service, host: proxyHost, httpPort: httpPort, socksPort: socksPort)
        }
        return .disable(service: service)
    }

    public func applySystemProxy(enabled: Bool, service: String? = nil) async {
        await runtime.begin()
        defer { runtime.end() }
        guard !Task.isCancelled || !enabled else { return }
        await changeSystemProxy(enabled: enabled, service: service)
    }

    func changeSystemProxy(enabled: Bool, service: String? = nil) async {
        retryProxyMigration = false
        guard enabled else {
            await restorePreviousSystemProxy()
            return
        }
        let result = await proxyCoordinator.run(
            .enable(service: service ?? networkServiceOverride), endpoint: proxyEndpoint,
            coreRunning: coreService.isProcessRunning
        )
        if applyProxyOutcome(result) { lastErrorMessage = nil }
    }

    var proxyEndpoint: SystemProxyCoordinator.Endpoint {
        .init(host: proxyHost, httpPort: httpPort, socksPort: socksPort)
    }

    @discardableResult
    func applyProxyOutcome(_ result: SystemProxyCoordinator.Outcome) -> Bool {
        proxyReceipt = result.receipt
        isSystemProxyEnabled = result.receipt != nil
        runtime.snapshot.cleanupPending = !result.succeeded && result.receipt != nil
        if let message = result.error {
            systemProxyErrorMessage = result.unconfirmedService.map {
                String(format: text(.proxyWriteUnconfirmed), locale: language.locale, $0)
            } ?? message
            startRuntimeMonitorIfNeeded()
        } else if result.changed {
            systemProxyErrorMessage = nil
        }
        return result.succeeded
    }

    @discardableResult
    func restorePreviousSystemProxy() async -> Bool {
        lastProxyRestoreAttempt = .now
        let result = await proxyCoordinator.run(
            .restore, endpoint: proxyEndpoint, coreRunning: coreService.isProcessRunning
        )
        return applyProxyOutcome(result)
    }
}
