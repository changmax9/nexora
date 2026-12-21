import Foundation
import NexoraRuntime

extension AppStore {
    func addRoutingOverride(
        input: String,
        policy: RoutingPolicy,
        proxyName: String? = nil
    ) async {
        await runtime.begin()
        defer { runtime.end() }
        guard let profileID = selectedManagedProfileID else {
            lastErrorMessage = "Select a managed profile before adding routing rules."
            return
        }
        do {
            let domain = try RoutingInputNormalizer.domain(from: input)
            let normalizedProxyName: String?
            switch policy {
            case .vpn:
                normalizedProxyName = nil
                if let profile = selectedManagedProfile,
                   !(try await configuration.hasVPNTarget(profile.managedConfigURL)) {
                    throw RuntimeConfigurationError.missingVPNPolicyGroup
                }
            case .customNode:
                let trimmed = proxyName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !trimmed.isEmpty else {
                    throw RoutingInputError.missingProxyNode
                }
                normalizedProxyName = trimmed
            case .direct:
                normalizedProxyName = nil
            }
            let candidateOverrides = routingOverrides.filter { $0.domain != domain }
                + [RoutingOverride(domain: domain, policy: policy, proxyName: normalizedProxyName)]
            try await commitRoutingChanges(candidateOverrides, profileID: profileID)
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func removeRoutingOverride(domain: String) async {
        await runtime.begin()
        defer { runtime.end() }
        guard let profileID = selectedManagedProfileID else {
            return
        }
        do {
            try await commitRoutingChanges(routingOverrides.filter { $0.domain != domain }, profileID: profileID)
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func validateRoutingChanges(_ overrides: [RoutingOverride], sourceURL: URL? = nil) async throws {
        guard (isCoreRunning || coreService.isProcessRunning), let profile = selectedManagedProfile else { return }
        let stagingURL = profileRepository.rootURL
            .appendingPathComponent(".routing-preview-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingURL) }
        let prepared = try await configuration.prepare(
            sourceURL: sourceURL ?? profile.managedConfigURL,
            runtimeDirectoryURL: stagingURL,
            routingOverrides: overrides,
            privilegedTUN: coreService.isPrivilegedRunning,
            disableTUN: !isStarted || !isTunEnabled,
            unifiedDelay: unifiedDelay,
            protocolOptimization: protocolOptimizationSettings,
            performanceProfile: corePerformanceProfile,
            allowInsecureTrojan: allowInsecureTrojan
        )
        try Task.checkCancellation()
        if case let .failure(message) = await coreService.validateConfig(
            path: prepared.prepared.configURL.path, runtimeDirectoryURL: stagingURL
        ) {
            throw ManagedProfileError.validationFailed(message)
        }
        try Task.checkCancellation()
    }

    private func commitRoutingChanges(_ candidate: [RoutingOverride], profileID: UUID) async throws {
        let rules = candidate.sorted { $0.domain < $1.domain }
        guard rules != routingOverrides else { return }
        try await validateRoutingChanges(rules)
        try Task.checkCancellation()
        let saved = runtimeSnapshot
        let previous = routingOverrides
        var replaced = false
        var reloaded = false
        do {
            if isCoreRunning {
                reloaded = try await tryHotReloadRoutingChanges(
                    rules, activeMode: saved.confirmedMode, wasStarted: saved.connected
                )
                if !reloaded {
                    guard await suspendSession() else {
                        throw RoutingRuntimeError.restartFailed(lastErrorMessage ?? "Could not stop the previous controller.")
                    }
                    replaced = true
                    routingOverrides = rules
                    guard await resumeSession(saved, preserveMode: true) else {
                        throw RoutingRuntimeError.restartFailed(lastErrorMessage ?? "The controller could not load these rules.")
                    }
                    try await verifyActiveRules(count: max(previous.count, rules.count))
                }
            }
            try Task.checkCancellation()
            try routingOverrideRepository.replace(rules, profileID: profileID)
            routingOverrides = rules
            routeDidChange()
            if isStarted { scheduleIdentityRefresh() }
        } catch {
            routingOverrides = previous
            if replaced || reloaded {
                let restored = await Task { @MainActor in
                    guard await self.suspendSession() else { return false }
                    return await self.resumeSession(saved, preserveMode: true)
                }.value
                guard restored else {
                    throw RoutingRuntimeError.restartFailed(rollbackFailure(error.localizedDescription, lastErrorMessage))
                }
            }
            throw error
        }
    }

    private func verifyActiveRules(count: Int) async throws {
        let response = try await apiService.data(for: .rules)
        do {
            try await configuration.verifyRules(response, configURL: profileRepository.runtimeConfigURL, prefixCount: count)
        } catch is ConfigurationService.RuleMismatch {
            throw RoutingRuntimeError.restartFailed(text(.routingUnconfirmed))
        }
    }

    func tryHotReloadSubscription(
        candidate: URL,
        activeMode: OutboundMode,
        wasStarted: Bool,
        commit: () throws -> Void
    ) async throws -> Bool {
        guard !coreService.isPrivilegedRunning,
              !runtime.snapshot.tun,
              coreService.isProcessRunning,
              let controllerPort = controllerURL.port else {
            return false
        }
        let runtimeConfigURL = profileRepository.runtimeConfigURL
        let previousConfigData = try await configuration.savedBytes(runtimeConfigURL)
        var reloadRequested = false
        var reloadAcknowledged = false
        do {
            let prepared = try await configuration.prepareForHotReload(
                sourceURL: candidate,
                runtimeDirectoryURL: profileRepository.runtimeDirectoryURL,
                routingOverrides: routingOverrides,
                mixedPort: httpPort,
                controllerPort: controllerPort,
                dnsListenPort: currentDNSListenPort,
                controllerSecret: controllerSecret,
                unifiedDelay: unifiedDelay,
                protocolOptimization: protocolOptimizationSettings
            )
            reloadRequested = true
            let reloaded = try await apiService.reloadConfig(path: prepared.prepared.configURL.path, force: true)
            guard reloaded else {
                try await configuration.write(previousConfigData, to: runtimeConfigURL)
                return false
            }
            reloadAcknowledged = true
            if !routingOverrides.isEmpty {
                try await verifyActiveRules(count: routingOverrides.count)
            }
            let live = try await apiService.data(for: .configs)
            let mode = try MihomoAPIDecoder.runtimeConfig(from: live).mode
            if mode != activeMode {
                _ = try await requestOutboundModeFromController(activeMode).get()
            }
            try Task.checkCancellation()
            try commit()
            applyPreparedRuntimeConfiguration(prepared)
            confirmedOutboundMode = activeMode
            selectedMode = activeMode
            await restoreSavedProxySelections()
            await fetchProxies()
            if wasStarted { await refreshConnections() }
            routeDidChange()
            if wasStarted { scheduleIdentityRefresh() }
            return true
        } catch {
            let failure = error
            if !reloadRequested {
                try? await configuration.write(previousConfigData, to: runtimeConfigURL)
                throw failure
            }
            if !reloadAcknowledged, case let MihomoAPIError.httpStatus(status, _) = error,
               status == 405 || status == 404 {
                try await configuration.write(previousConfigData, to: runtimeConfigURL)
                try Task.checkCancellation()
                return false
            }
            let result = await Task { @MainActor in
                try await self.configuration.restore(previousConfigData, mode: activeMode, at: runtimeConfigURL)
                guard try await self.apiService.reloadConfig(path: runtimeConfigURL.path, force: true) else {
                    throw ManagedProfileError.validationFailed("Mihomo rejected the previous configuration.")
                }
                if !self.routingOverrides.isEmpty {
                    try await self.verifyActiveRules(count: self.routingOverrides.count)
                }
                let data = try await self.apiService.data(for: .configs)
                let actual = try MihomoAPIDecoder.runtimeConfig(from: data)
                guard actual.mode == activeMode else {
                    throw OutboundModeRuntimeError.modeMismatch(requested: activeMode, effective: actual.mode)
                }
                self.confirmedOutboundMode = activeMode
                self.selectedMode = activeMode
                await self.restoreSavedProxySelections()
                await self.fetchProxies()
                self.routeDidChange()
            }.result
            if case let .failure(rollback) = result {
                let saved = runtimeSnapshot
                let recovered = await Task { @MainActor in
                    guard await self.suspendSession() else { return false }
                    return await self.resumeSession(saved, preserveMode: true)
                }.value
                if !recovered {
                    let detail = [rollback.localizedDescription, lastErrorMessage].compactMap { $0 }.joined(separator: "\n")
                    throw ManagedProfileError.validationFailed(rollbackFailure(failure.localizedDescription, detail))
                }
            }
            throw failure
        }
    }

    private func tryHotReloadRoutingChanges(
        _ rules: [RoutingOverride], activeMode: OutboundMode, wasStarted: Bool
    ) async throws -> Bool {
        guard !coreService.isPrivilegedRunning,
              !runtime.snapshot.tun,
              coreService.isProcessRunning,
              let controllerPort = controllerURL.port,
              let sourceURL = selectedManagedProfile?.managedConfigURL else {
            return false
        }
        let runtimeConfigURL = profileRepository.runtimeConfigURL
        let previousConfigData = try await configuration.savedBytes(runtimeConfigURL)
        var reloadRequested = false
        var reloadAcknowledged = false
        let checkCount = max(rules.count, routingOverrides.count)
        do {
            let candidate = try await configuration.prepareForHotReload(
                sourceURL: sourceURL,
                runtimeDirectoryURL: profileRepository.runtimeDirectoryURL,
                routingOverrides: rules,
                mixedPort: httpPort,
                controllerPort: controllerPort,
                dnsListenPort: currentDNSListenPort,
                controllerSecret: controllerSecret,
                unifiedDelay: unifiedDelay,
                protocolOptimization: protocolOptimizationSettings
            )
            reloadRequested = true
            let reloaded = try await apiService.reloadConfig(path: candidate.prepared.configURL.path, force: true)
            guard reloaded else {
                try await configuration.write(previousConfigData, to: runtimeConfigURL)
                return false
            }
            reloadAcknowledged = true
            try await verifyActiveRules(count: checkCount)
            let live = try await apiService.data(for: .configs)
            let mode = try MihomoAPIDecoder.runtimeConfig(from: live).mode
            if mode != activeMode {
                _ = try await requestOutboundModeFromController(activeMode).get()
            }
            applyPreparedRuntimeConfiguration(candidate)
            confirmedOutboundMode = activeMode
            selectedMode = activeMode
            await restoreSavedProxySelections()
            await fetchProxies()
            if wasStarted { await refreshConnections() }
            return true
        } catch {
            let failure = error
            if !reloadRequested {
                try await configuration.write(previousConfigData, to: runtimeConfigURL)
                throw failure
            }
            if !reloadAcknowledged, case let MihomoAPIError.httpStatus(status, _) = error,
               status == 405 || status == 404 {
                try await configuration.write(previousConfigData, to: runtimeConfigURL)
                try Task.checkCancellation()
                return false
            }

            // A lost PUT response can still mean the core loaded the candidate.
            // Roll back the live state even when cancellation interrupted the request.
            let result = await Task { @MainActor in
                try await self.configuration.restore(previousConfigData, mode: activeMode, at: runtimeConfigURL)
                guard try await self.apiService.reloadConfig(path: runtimeConfigURL.path, force: true) else {
                    throw RoutingRuntimeError.restartFailed("Mihomo rejected the previous rules.")
                }
                try await self.verifyActiveRules(count: checkCount)
                let data = try await self.apiService.data(for: .configs)
                let actual = try MihomoAPIDecoder.runtimeConfig(from: data)
                guard actual.mode == activeMode else {
                    throw OutboundModeRuntimeError.modeMismatch(requested: activeMode, effective: actual.mode)
                }
                self.confirmedOutboundMode = activeMode
                self.selectedMode = activeMode
                await self.restoreSavedProxySelections()
                await self.fetchProxies()
                self.routeDidChange()
            }.result
            if case let .failure(rollback) = result {
                let saved = runtimeSnapshot
                let recovered = await Task { @MainActor in
                    guard await self.suspendSession() else { return false }
                    return await self.resumeSession(saved, preserveMode: true)
                }.value
                if !recovered {
                    let detail = [rollback.localizedDescription, lastErrorMessage].compactMap { $0 }.joined(separator: "\n")
                    throw RoutingRuntimeError.restartFailed(rollbackFailure(failure.localizedDescription, detail))
                }
            }
            throw failure
        }
    }
}
