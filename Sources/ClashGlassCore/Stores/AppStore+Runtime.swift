import Foundation
import NexoraRuntime

extension AppStore {
    public func toggleRuntime(configPath: String) async {
        guard !isRuntimeTransitioning else { return }
        let connected: Bool
        await runtime.begin()
        if isStarted {
            await stopRuntime(userInitiated: true)
            connected = false
        } else {
            // A new user-initiated connection always verifies the system proxy.
            // Restarts within the session pass the existing choice explicitly.
            connected = await startRuntime(configPath: configPath)
        }
        runtime.end()
        if connected {
            await applyWiFiAutomationIfNeeded()
        }
    }

    func startRuntime(configPath: String, sourceURL: URL? = nil, useSystemProxy: Bool = true) async -> Bool {
        guard !Task.isCancelled else { return false }
        runtime.snapshot.connecting = true
        defer { runtime.snapshot.connecting = false }
        runtimeGeneration += 1
        let requestedMode = stagedOutboundMode
        let requestedTun = stagedTunEnabled
        guard await ensureControllerAvailable(configPath: configPath, sourceURL: sourceURL, connecting: true) else {
            return false
        }
        func abortStart() async -> Bool {
            let message = lastErrorMessage
            let stopped = await stopControllerOnly(userInitiated: false)
            if stopped, let message, !Task.isCancelled { coreStatus = .failed(message) }
            stagedOutboundMode = requestedMode
            stagedTunEnabled = requestedTun
            lastErrorMessage = message
            return false
        }
        if let requestedMode, !(await applyOutboundModeToController(requestedMode)) {
            return await abortStart()
        }
        if let requestedTun, !(await applyTunToController(requestedTun)) {
            return await abortStart()
        }
        guard !Task.isCancelled else { return await abortStart() }
        guard coreService.isProcessRunning else {
            await handleCoreFailure(coreService.status.failureMessage ?? "Mihomo exited unexpectedly.")
            return false
        }

        isCoreRunning = true
        runtimeTickCount = 0
        // A preview process can be alive while its controller has stopped answering.
        // Verify the actual route before directing macOS traffic to the listener.
        let expectedTUN = requestedTun ?? isTunEnabled
        let expectedPort = httpPort
        guard let config = await readRuntimeConfiguration(),
              config.mixedPort == nil || config.mixedPort == expectedPort,
              config.tunEnabled == expectedTUN, requestedMode == nil || config.mode == requestedMode else {
            lastErrorMessage = telemetry.configError ?? text(.configurationUnconfirmed)
            return await abortStart()
        }
        await fetchProxies()
        guard !Task.isCancelled else { return await abortStart() }
        guard coreService.isProcessRunning else {
            await handleCoreFailure(coreService.status.failureMessage ?? "Mihomo exited unexpectedly.")
            return false
        }
        if useSystemProxy { await changeSystemProxy(enabled: true) }
        guard isSystemProxyEnabled == useSystemProxy, (!useSystemProxy || systemProxyErrorMessage == nil) else {
            let failure = lastErrorMessage ?? "Could not apply system proxy settings."
            await stopRuntime(userInitiated: false)
            lastErrorMessage = failure
            return false
        }
        guard coreService.isProcessRunning, !Task.isCancelled else { return await abortStart() }
        isStarted = true
        if needsLiveTrafficStream { startTrafficStream() }
        await refreshConnections()
        scheduleIdentityRefresh()
        Task { [weak self] in
            _ = await self?.sendAnonymousTelemetryIfDue()
        }
        return isStarted && coreService.isProcessRunning
    }

    public func reconnectAfterAutoUpdate(_ snapshot: AutoUpdateReconnectSnapshot) async throws {
        await runtime.begin()
        let started: Bool
        do {
            try Task.checkCancellation()
            transientErrorMessage = nil
            stagedOutboundMode = snapshot.mode
            stagedTunEnabled = snapshot.tunEnabled
            started = await startRuntime(configPath: configPath, useSystemProxy: snapshot.systemProxyEnabled)
        } catch {
            runtime.end()
            throw error
        }
        runtime.end()
        guard started else {
            throw AutomationControlError.operationFailed(lastErrorMessage ?? "Nexora could not reconnect after update.")
        }
        await applyWiFiAutomationIfNeeded()
    }

    public func shutdownRuntime() async {
        await runtime.begin()
        defer { runtime.end() }
        if isStarted {
            await stopRuntime(userInitiated: true)
        } else if isCoreRunning {
            await stopControllerOnly(userInitiated: true)
        }
    }

    public func restartCore() async {
        guard !isRuntimeTransitioning else { return }
        await runtime.begin()
        defer { runtime.end() }
        await performRestartCoreDuringTransition()
    }

    func performRestartCoreDuringTransition() async {
        let intent = CoreRestartIntent.resolve(
            isStarted: isStarted,
            isCoreRunning: isCoreRunning
        )
        let activeMode = selectedMode

        switch intent {
        case .startController:
            guard await ensureControllerAvailable(configPath: configPath) else {
                return
            }
            if confirmedOutboundMode != activeMode {
                guard await applyOutboundModeToController(activeMode) else { return }
            }
            await fetchProxies()
        case .restartController:
            guard await stopControllerOnly(userInitiated: true) else { return }
            guard await ensureControllerAvailable(configPath: configPath) else {
                return
            }
            if confirmedOutboundMode != activeMode {
                guard await applyOutboundModeToController(activeMode) else { return }
            }
            await fetchProxies()
        case .restartActiveRuntime:
            let wasSystemProxyEnabled = isSystemProxyEnabled
            stagedOutboundMode = activeMode
            guard await stopRuntime(userInitiated: true, refreshIdentity: false) else { return }
            _ = await startRuntime(configPath: configPath, useSystemProxy: wasSystemProxyEnabled)
        }
    }

    public func setOutboundMode(_ mode: OutboundMode) async {
        await setOutboundMode(mode, userInitiated: true)
    }

    func setOutboundMode(_ mode: OutboundMode, userInitiated: Bool) async {
        guard !Task.isCancelled else { return }
        if userInitiated {
            handleManualOutboundModeChange()
        }
        selectedMode = mode
        runtime.pendingMode = mode
        guard !runtime.isApplyingMode else { return }
        runtime.isApplyingMode = true
        await runtime.begin()
        await applyPendingModes()
        runtime.isApplyingMode = false
        runtime.end()
    }

    private func applyPendingModes() async {
        guard isCoreRunning else {
            if let mode = runtime.pendingMode {
                stagedOutboundMode = mode
                selectedMode = mode
                runtime.pendingMode = nil
                lastErrorMessage = nil
            }
            return
        }
        stagedOutboundMode = nil
        let originalMode = confirmedOutboundMode
        while let requestedMode = runtime.pendingMode {
            runtime.pendingMode = nil
            switch await requestOutboundModeFromController(requestedMode) {
            case let .success(effectiveMode):
                confirmedOutboundMode = effectiveMode
                if runtime.pendingMode == nil {
                    selectedMode = effectiveMode
                    lastErrorMessage = nil
                }
            case let .failure(error):
                if runtime.pendingMode == nil {
                    selectedMode = confirmedOutboundMode
                    lastErrorMessage = error.localizedDescription
                }
            }
        }
        if originalMode != confirmedOutboundMode {
            routeDidChange()
            if isStarted { scheduleIdentityRefresh() }
        }
    }

    public func setTunEnabled(_ enabled: Bool) async {
        guard !isRuntimeTransitioning else { return }
        await runtime.begin()
        defer { runtime.end() }
        guard !Task.isCancelled else { return }
        await setTunDuringTransition(enabled)
    }

    func setTunDuringTransition(_ enabled: Bool) async {
        if !enabled, !isStarted, coreService.isPrivilegedRunning {
            guard await stopControllerOnly(userInitiated: true), !coreService.isPrivilegedRunning else {
                lastErrorMessage = lastErrorMessage ?? text(.stopUnconfirmed)
                return
            }
        }
        let previousValue = isTunEnabled
        let wasSystemProxyEnabled = isSystemProxyEnabled
        if isStarted, coreService.supportsPrivilegedTUN, enabled != previousValue {
            if enabled {
                do { try coreService.authorizeTUN() }
                catch { lastErrorMessage = error.localizedDescription; return }
            }
            guard await stopRuntime(userInitiated: true, refreshIdentity: false) else { return }
            stagedTunEnabled = enabled
            isTunEnabled = enabled
            if !(await startRuntime(configPath: configPath, useSystemProxy: wasSystemProxyEnabled)) {
                let failure = lastErrorMessage ?? "TUN could not start."
                guard await stopControllerOnly(userInitiated: true) else { return }
                stagedTunEnabled = previousValue
                isTunEnabled = previousValue
                let recovered = await Task { @MainActor in
                    await self.startRuntime(configPath: self.configPath, useSystemProxy: wasSystemProxyEnabled)
                }.value
                lastErrorMessage = recovered ? failure : rollbackFailure(failure, lastErrorMessage)
            }
            return
        }
        isTunEnabled = enabled
        guard isStarted else {
            stagedTunEnabled = enabled
            lastErrorMessage = nil
            return
        }
        if !(await applyTunToController(enabled)) {
            isTunEnabled = previousValue
        } else if previousValue != isTunEnabled {
            scheduleIdentityRefresh()
        }
    }

    func handleCoreFailure(_ message: String) async {
        runtimeGeneration += 1
        clearWiFiAutomationSession()
        if isCoreRunning || isStarted {
            stagedOutboundMode = stagedOutboundMode ?? confirmedOutboundMode
        }
        if isStarted {
            stagedTunEnabled = isTunEnabled
        }
        stopTrafficStream()
        proxyPrewarmTask?.cancel()
        proxyPrewarmTask = nil
        isStarted = false
        isCoreRunning = false
        coreStatus = .failed(message)
        runtimeTickCount = 0
        telemetry.reset()
        await restorePreviousSystemProxy()
        lastErrorMessage = message
    }

    func applyOutboundModeToController(_ mode: OutboundMode) async -> Bool {
        switch await requestOutboundModeFromController(mode) {
        case let .success(effectiveMode):
            selectedMode = effectiveMode
            confirmedOutboundMode = effectiveMode
            stagedOutboundMode = nil
            lastErrorMessage = nil
            return true
        case let .failure(error):
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    func requestOutboundModeFromController(
        _ mode: OutboundMode
    ) async -> Result<OutboundMode, Error> {
        do {
            _ = try await apiService.data(
                for: .updateConfigs(mode: mode, tunEnabled: nil)
            )
            let data = try await apiService.data(for: .configs)
            let config = try MihomoAPIDecoder.runtimeConfig(from: data)
            guard config.mode == mode else {
                return .failure(OutboundModeRuntimeError.modeMismatch(
                    requested: mode,
                    effective: config.mode
                ))
            }
            return .success(config.mode)
        } catch {
            return .failure(error)
        }
    }

    func applyTunToController(_ enabled: Bool) async -> Bool {
        do {
            _ = try await apiService.data(for: .updateConfigs(mode: nil, tunEnabled: enabled))
            let data = try await apiService.data(for: .configs)
            let config = try MihomoAPIDecoder.runtimeConfig(from: data)
            guard config.tunEnabled == enabled else {
                if enabled, let detail = await coreService.tunStartupFailure() {
                    throw NSError(domain: "Nexora.TUN", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
                }
                throw TunRuntimeError.settingNotApplied(enabled)
            }
            runtime.snapshot.tun = config.tunEnabled
            isTunEnabled = config.tunEnabled
            stagedTunEnabled = nil
            lastErrorMessage = nil
            return true
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    func applySource(_ source: ConfigurationService.Source) {
        profileStaticRoutingTargets = source.targets
        applySourceSettings(source.settings)
    }

    func applySourceSettings(_ settings: MihomoConfigurationSettings) {
        do {
            allowsConnectionProcessLookup = settings.allowsProcessLookup
            httpPort = settings.httpPort
            socksPort = settings.socksPort
            selectedMode = stagedOutboundMode ?? settings.mode
            confirmedOutboundMode = settings.mode
            isTunEnabled = stagedTunEnabled ?? settings.tunEnabled
            var controllerComponents = URLComponents()
            controllerComponents.scheme = "http"
            let normalizedHost = settings.controllerHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let safeHost = ["127.0.0.1", "::1", "localhost"].contains(normalizedHost)
                ? normalizedHost
                : "127.0.0.1"
            controllerComponents.host = safeHost.contains(":")
                ? "[\(safeHost)]" : safeHost
            controllerComponents.port = settings.controllerPort
            guard let configurationControllerURL = controllerComponents.url else {
                throw ManagedProfileError.validationFailed("Invalid controller address in the selected configuration.")
            }
            controllerURL = configurationControllerURL
            controllerSecret = nil
            apiService = MihomoAPIService(
                requestBuilder: MihomoAPIRequest(baseURL: controllerURL, secret: controllerSecret),
                session: apiService.session
            )
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func applyPreparedRuntimeConfiguration(_ candidate: ConfigurationService.Candidate) {
        let prepared = candidate.prepared
        configPath = prepared.configURL.path
        httpPort = prepared.mixedPort
        socksPort = prepared.mixedPort
        currentDNSListenPort = prepared.dnsListenPort
        controllerURL = prepared.controllerURL
        controllerSecret = prepared.controllerSecret
        apiService = MihomoAPIService(
            requestBuilder: MihomoAPIRequest(baseURL: controllerURL, secret: controllerSecret),
            session: apiService.session
        )
        let settings = candidate.settings
        allowsConnectionProcessLookup = settings.allowsProcessLookup
        selectedMode = stagedOutboundMode ?? settings.mode
        confirmedOutboundMode = settings.mode
        isTunEnabled = stagedTunEnabled ?? settings.tunEnabled
    }

    @discardableResult
    func ensureControllerAvailable(
        configPath: String, sourceURL: URL? = nil, connecting: Bool = false
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        if !connecting {
            if coreService.isProcessRunning { return true }
            guard !isStarted, !isCoreRunning else { return false }
            if isTunEnabled { stagedTunEnabled = true }
        }
        let readiness = await proxyCoordinator.run(
            .prepare, endpoint: proxyEndpoint, coreRunning: coreService.isProcessRunning
        )
        guard applyProxyOutcome(readiness), !Task.isCancelled else { return false }
        let wantsPrivilegedTUN = runtime.snapshot.needsPrivilegedController(
            connecting: connecting, supportsTUN: coreService.supportsPrivilegedTUN
        )
        if wantsPrivilegedTUN, !coreService.isPrivilegedRunning {
            do { try coreService.authorizeTUN() }
            catch { lastErrorMessage = error.localizedDescription; return false }
        }
        if coreService.isProcessRunning, coreService.isPrivilegedRunning == wantsPrivilegedTUN {
            coreService.markRunning()
            coreStatus = coreService.status
            isCoreRunning = true
            startRuntimeMonitorIfNeeded()
            return true
        }

        if coreService.isProcessRunning {
            guard await stopControllerOnly(userInitiated: false) else { return false }
        }

        runtimeGeneration += 1

        let preparedRuntime: ConfigurationService.Candidate
        do {
            preparedRuntime = try await configuration.prepare(
                sourceURL: sourceURL ?? selectedManagedProfile?.managedConfigURL ?? URL(fileURLWithPath: configPath),
                runtimeDirectoryURL: profileRepository.runtimeDirectoryURL,
                routingOverrides: routingOverrides,
                privilegedTUN: wantsPrivilegedTUN,
                disableTUN: !connecting || stagedTunEnabled == false,
                unifiedDelay: unifiedDelay,
                protocolOptimization: protocolOptimizationSettings,
                performanceProfile: corePerformanceProfile,
                allowInsecureTrojan: allowInsecureTrojan
            )
            try Task.checkCancellation()
            applyPreparedRuntimeConfiguration(preparedRuntime)
        } catch is CancellationError {
            return false
        } catch {
            await handleCoreFailure(error.localizedDescription)
            return false
        }

        await coreService.start(
            configPath: self.configPath,
            runtimeDirectoryURL: profileRepository.runtimeDirectoryURL,
            useTUN: wantsPrivilegedTUN,
            privilegedConfigurationData: preparedRuntime.prepared.privilegedConfigurationData,
            performanceProfile: corePerformanceProfile,
            allowInsecureTrojan: allowInsecureTrojan
        )
        coreStatus = coreService.status
        guard coreStatus == .starting else {
            if Task.isCancelled { return false }
            lastErrorMessage = coreStatus.failureMessage ?? "Mihomo could not start."
            isCoreRunning = false
            return false
        }

        guard await waitForController() else {
            let failure = coreService.status.failureMessage
                ?? coreService.recentOutput
                    .split(whereSeparator: \.isNewline)
                    .last
                    .map(String.init)
                ?? "Mihomo controller did not become ready at \(controllerURL.absoluteString)."
            guard await restorePreviousSystemProxy() else { return false }
            await coreService.stop(userInitiated: false)
            if Task.isCancelled {
                isCoreRunning = false
                coreStatus = .stopped
                return false
            }
            coreStatus = .failed(failure)
            isStarted = false
            isCoreRunning = false
            lastErrorMessage = failure
            return false
        }

        coreService.markRunning()
        coreStatus = coreService.status
        isCoreRunning = true
        isStarted = false
        runtime.snapshot.tun = preparedRuntime.settings.tunEnabled
        consecutiveControllerFailures = 0
        if wantsPrivilegedTUN {
            // Flush macOS DNS caches once the privileged TUN controller is verified live
            // so stale fake-IPs are cleared without racing helper startup.
            await coreService.flushTUNDNSCache()
        }
        startRuntimeMonitorIfNeeded()
        await restoreSavedProxySelections()
        guard coreService.isProcessRunning else {
            await handleCoreFailure(coreService.status.failureMessage ?? "Mihomo exited unexpectedly.")
            return false
        }
        lastErrorMessage = nil
        return true
    }

    @discardableResult
    func stopRuntime(userInitiated: Bool, refreshIdentity: Bool = true) async -> Bool {
        let mode = stagedOutboundMode ?? confirmedOutboundMode
        let tun = isTunEnabled
        guard await stopControllerOnly(userInitiated: userInitiated) else { return false }
        clearWiFiAutomationSession()
        stagedOutboundMode = mode
        stagedTunEnabled = tun
        if refreshIdentity { scheduleIdentityRefresh() }
        return true
    }

    @discardableResult
    func stopControllerOnly(userInitiated: Bool) async -> Bool {
        guard await restorePreviousSystemProxy() else { return false }
        runtimeGeneration += 1
        proxyPrewarmTask?.cancel()
        proxyPrewarmTask = nil
        stopTrafficStream()
        await coreService.stop(userInitiated: userInitiated)
        guard !coreService.isProcessRunning else {
            lastErrorMessage = text(.stopUnconfirmed)
            coreStatus = .running
            if needsLiveTrafficStream { startTrafficStream() }
            return false
        }
        coreStatus = coreService.status
        isStarted = false
        isCoreRunning = false
        runtimeTickCount = 0
        telemetry.reset()
        return true
    }

    func waitForController() async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline, !Task.isCancelled {
            guard coreService.isProcessRunning else {
                coreStatus = coreService.status
                return false
            }
            if (try? await apiService.data(for: .version)) != nil {
                return true
            }
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return false }
        }
        return false
    }
}

enum OutboundModeRuntimeError: Error, LocalizedError {
    case modeMismatch(requested: OutboundMode, effective: OutboundMode)

    var errorDescription: String? {
        switch self {
        case let .modeMismatch(requested, effective):
            "Mihomo kept \(effective.title) mode instead of \(requested.title)."
        }
    }
}

private enum TunRuntimeError: Error, LocalizedError {
    case settingNotApplied(Bool)

    var errorDescription: String? {
        switch self {
        case let .settingNotApplied(enabled):
            "Mihomo did not \(enabled ? "enable" : "disable") TUN."
        }
    }
}
