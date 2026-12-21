import Foundation
import NexoraRuntime

extension AppStore {
    public func importManagedProfile(from sourceURL: URL) async {
        do {
            _ = try await importManagedProfileFile(from: sourceURL)
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    @discardableResult
    public func importManagedProfile(
        fromRemoteURL sourceURL: URL,
        downloader: ManagedProfileDownloader = ManagedProfileDownloader()
    ) async throws -> Bool {
        let download = try await downloader.download(from: sourceURL)
        try Task.checkCancellation()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try PrivateFileStorage.ensurePrivateDirectory(at: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("config.yaml")
        try await configuration.write(download.data, to: fileURL)
        return try await importManagedProfileFile(
            from: fileURL, name: download.name,
            subscriptionURL: sourceURL, trafficUsage: download.trafficUsage
        )
    }

    private func importManagedProfileFile(
        from sourceURL: URL, name: String? = nil,
        subscriptionURL: URL? = nil, trafficUsage: ProfileTrafficUsage? = nil
    ) async throws -> Bool {
        await runtime.begin()
        defer { runtime.end() }
        try Task.checkCancellation()
        let profile = try await profileRepository.importProfile(
            from: sourceURL, name: name,
            subscriptionURL: subscriptionURL, trafficUsage: trafficUsage
        ) { stagedURL in
            await self.validateProfileConfiguration(at: stagedURL)
        }
        let activated = await activateManagedProfile(profile)
        profileValidationStates[profile.id] = .valid()
        await refreshInsecureTrojanProfileFlags()
        return activated
    }

    public func refreshManagedProfileTrafficUsage(
        ifStale: Bool = false,
        downloader: ManagedProfileDownloader = ManagedProfileDownloader()
    ) async {
        await subscriptions.refresh(profiles: managedProfiles, ifStale: ifStale,
                                    downloader: downloader, now: nowProvider) { [weak self] id, usage in
            guard let self, let index = self.managedProfiles.firstIndex(where: { $0.id == id }) else { return }
            try self.profileRepository.updateTrafficUsage(usage, for: id)
            self.managedProfiles[index].trafficUsage = usage
        }
    }

    @discardableResult
    public func updateManagedProfileSubscription(
        _ id: ManagedProfile.ID,
        downloader: ManagedProfileDownloader = ManagedProfileDownloader()
    ) async -> Bool {
        guard subscriptions.begin([id]) else { return false }
        defer { subscriptions.end([id]) }
        return await updateSubscription(id, downloader: downloader)
    }

    private func updateSubscription(_ id: ManagedProfile.ID, downloader: ManagedProfileDownloader) async -> Bool {
        guard let sourceURL = managedProfiles.first(where: { $0.id == id })?.subscriptionURL else { return false }
        do {
            let download = try await downloader.download(from: sourceURL)
            try Task.checkCancellation()
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try PrivateFileStorage.ensurePrivateDirectory(at: directory)
            defer { try? FileManager.default.removeItem(at: directory) }
            let fileURL = directory.appendingPathComponent("config.yaml")
            try await configuration.write(download.data, to: fileURL)

            await runtime.begin()
            defer { runtime.end() }
            try Task.checkCancellation()

            guard let current = managedProfiles.first(where: { $0.id == id }) else {
                throw ManagedProfileError.profileNotFound
            }
            if case let .failure(message) = await validateProfileConfiguration(at: fileURL) {
                throw ManagedProfileError.validationFailed(message)
            }
            let source = try await configuration.source(fileURL)
            try Task.checkCancellation()

            let changed = !(await configuration.contentsEqual(fileURL, current.managedConfigURL))
            let isCurrent = id == selectedManagedProfileID
            let reloadCore = isCurrent && changed && (isCoreRunning || coreService.isProcessRunning)
            func saveDownload() throws {
                try profileRepository.saveSubscriptionUpdate(
                    id, data: download.data, configurationChanged: changed, trafficUsage: download.trafficUsage
                )
            }

            if reloadCore {
                if !routingOverrides.isEmpty || coreService.isPrivilegedRunning || isTunEnabled {
                    try await validateRoutingChanges(routingOverrides, sourceURL: fileURL)
                }
                try await replaceRunningSubscription(current, candidate: fileURL, source: source, commit: saveDownload)
            } else {
                try saveDownload()
            }
            reloadManagedProfiles()
            if isCurrent && changed {
                reloadRoutingOverrides()
                profileStaticRoutingTargets = source.targets
                if !reloadCore {
                    proxyGroups = []
                    applySource(source)
                }
            }
            if source.settings.hasInsecureTrojanSkipCertVerify {
                insecureTrojanProfileIDs.insert(id)
            } else {
                insecureTrojanProfileIDs.remove(id)
            }
            profileValidationStates[id] = .valid()
            if download.trafficUsage != nil {
                subscriptions.recordSuccess(id, at: nowProvider())
            }
            lastErrorMessage = nil
            return true
        } catch is CancellationError {
            return false
        } catch let error as ManagedProfileDownloadError {
            lastErrorMessage = error.message(language: language)
            return false
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    public func updateAllManagedProfileSubscriptions(
        downloader: ManagedProfileDownloader = ManagedProfileDownloader()
    ) async {
        guard updatingSubscriptionProfileIDs.isEmpty else { return }
        let profiles = managedProfiles.filter { $0.subscriptionURL != nil }
        let ids = Set(profiles.map(\.id))
        guard subscriptions.begin(ids) else { return }
        defer { subscriptions.end(ids) }

        var failures: [String] = []
        for profile in profiles {
            guard !Task.isCancelled else { return }
            transientErrorMessage = nil
            if !(await updateSubscription(profile.id, downloader: downloader)), let message = transientErrorMessage {
                failures.append("\(profile.name): \(message)")
            }
        }
        if !failures.isEmpty { lastErrorMessage = failures.joined(separator: "\n") }
    }

    private func replaceRunningSubscription(
        _ current: ManagedProfile, candidate: URL, source: ConfigurationService.Source, commit: () throws -> Void
    ) async throws {
        let wasStarted = isStarted
        let mode = selectedMode
        let tun = isTunEnabled
        let systemProxy = isSystemProxyEnabled

        // In non-TUN mode when listener ports are unchanged, hot-reload via PUT /configs?force=true
        // so active connections are not dropped unnecessarily.
        let canTryHotReload = !coreService.isPrivilegedRunning
            && !runtime.snapshot.tun
            && !(wasStarted && tun)
            && isCoreRunning
            && coreService.isProcessRunning
            && source.settings.httpPort == httpPort
            && source.settings.socksPort == socksPort
        if canTryHotReload {
            let reloaded = try await tryHotReloadSubscription(
                candidate: candidate,
                activeMode: mode,
                wasStarted: wasStarted,
                commit: commit
            )
            if reloaded {
                return
            }
        }

        func stop() async -> Bool {
            if isStarted { return await stopRuntime(userInitiated: true, refreshIdentity: false) }
            return await stopControllerOnly(userInitiated: true)
        }

        func start(from source: URL) async -> Bool {
            transientErrorMessage = nil
            stagedOutboundMode = mode
            if wasStarted {
                stagedTunEnabled = tun
            }
            proxyGroups = []
            connections = []
            if wasStarted {
                return await startRuntime(configPath: configPath, sourceURL: source, useSystemProxy: systemProxy)
            }
            // A TUN preference staged for the next connection must not elevate a controller-only reload.
            guard await ensureControllerAvailable(configPath: configPath, sourceURL: source),
                  await applyOutboundModeToController(mode) else { return false }
            await fetchProxies()
            return transientErrorMessage == nil
        }

        guard await stop() else { throw ManagedProfileError.validationFailed(lastErrorMessage ?? text(.invalid)) }
        do {
            // The original file stays in place until the candidate has a working controller.
            guard await start(from: candidate) else {
                throw ManagedProfileError.validationFailed(lastErrorMessage ?? text(.invalid))
            }
            try Task.checkCancellation()
            try commit()
        } catch {
            // Rollback runs to completion even when the originating view disappeared.
            let recovered = await Task { @MainActor in
                guard await stop() else { return false }
                return await start(from: current.managedConfigURL)
            }.value
            guard recovered else {
                let messages = [error.localizedDescription, lastErrorMessage].compactMap { $0 }
                throw ManagedProfileError.validationFailed(messages.joined(separator: "\n"))
            }
            throw error
        }
    }

    public func selectManagedProfile(_ id: ManagedProfile.ID) async {
        await runtime.begin()
        defer { runtime.end() }
        guard !Task.isCancelled else { return }
        guard let profile = managedProfiles.first(where: { $0.id == id }) else {
            lastErrorMessage = ManagedProfileError.profileNotFound.localizedDescription
            return
        }
        _ = await activateManagedProfile(profile)
    }

    public func removeManagedProfile(_ id: ManagedProfile.ID) async {
        await runtime.begin()
        defer { runtime.end() }
        guard !Task.isCancelled else { return }
        do {
            if id == selectedManagedProfileID {
                if let replacement = managedProfiles.first(where: { $0.id != id }) {
                    guard await activateManagedProfile(replacement) else { return }
                } else if isStarted {
                    guard await stopRuntime(userInitiated: true) else { return }
                } else {
                    guard await stopControllerOnly(userInitiated: true) else { return }
                }
            }
            try profileRepository.remove(id)
            try? routingOverrideRepository.removeProfile(id)
            try? proxySelectionRepository.removeProfile(id)
            profileValidationStates.removeValue(forKey: id)
            insecureTrojanProfileIDs.remove(id)
            subscriptions.remove(id)
            reloadManagedProfiles()
            reloadRoutingOverrides()
            if selectedManagedProfile == nil {
                stagedOutboundMode = nil
                stagedTunEnabled = nil
                selectedMode = .rule
                confirmedOutboundMode = .rule
                isTunEnabled = false
                proxyGroups = []
                connections = []
                if FileManager.default.fileExists(atPath: profileRepository.runtimeConfigURL.path) {
                    try FileManager.default.removeItem(at: profileRepository.runtimeConfigURL)
                }
            }
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func renameManagedProfile(_ id: ManagedProfile.ID, to name: String) {
        do {
            try profileRepository.rename(id, to: name)
            reloadManagedProfiles()
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func validateManagedProfile(_ id: ManagedProfile.ID) async {
        guard let profile = managedProfiles.first(where: { $0.id == id }) else {
            lastErrorMessage = ManagedProfileError.profileNotFound.localizedDescription
            return
        }
        profileValidationStates[id] = .checking
        switch await validateProfileConfiguration(at: profile.managedConfigURL) {
        case .success:
            profileValidationStates[id] = .valid()
            lastErrorMessage = nil
        case let .failure(message):
            profileValidationStates[id] = .invalid(message)
            lastErrorMessage = message
        }
    }

    public func validateAllManagedProfiles() async {
        guard !isValidatingProfiles else { return }
        isValidatingProfiles = true
        defer { isValidatingProfiles = false }
        var firstFailure: String?
        for profile in managedProfiles {
            guard !Task.isCancelled else { return }
            profileValidationStates[profile.id] = .checking
            switch await validateProfileConfiguration(at: profile.managedConfigURL) {
            case .success:
                profileValidationStates[profile.id] = .valid()
            case let .failure(message):
                profileValidationStates[profile.id] = .invalid(message)
                if firstFailure == nil {
                    firstFailure = "\(profile.name): \(message)"
                }
            }
        }
        lastErrorMessage = firstFailure
    }

    private func validateProfileConfiguration(at sourceURL: URL) async -> ConfigValidationResult {
        do {
            guard let compatibleYAML = try await configuration.compatibleYAML(sourceURL) else {
                return await coreService.validateConfig(path: sourceURL.path)
            }
            // Validate compatibility edits without changing the imported source.
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("NexoraValidation-\(UUID().uuidString)", isDirectory: true)
            try PrivateFileStorage.ensurePrivateDirectory(at: directory)
            defer { try? FileManager.default.removeItem(at: directory) }
            let validationURL = directory.appendingPathComponent("config.yaml")
            try PrivateFileStorage.writePrivateString(compatibleYAML, to: validationURL)
            // Keep the existing validation home/working-directory behavior (no -d).
            return await coreService.validateConfig(path: validationURL.path)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    private func activateManagedProfile(_ profile: ManagedProfile) async -> Bool {
        guard profile.id != selectedManagedProfileID else { return true }
        let previous = selectedManagedProfile
        let saved = runtimeSnapshot
        let oldGroups = proxyGroups
        let preferredGroup = menuBarPreferredGroupName
        let source: ConfigurationService.Source
        let rules: [RoutingOverride]
        do {
            source = try await configuration.source(profile.managedConfigURL)
            rules = try routingOverrideRepository.overrides(profileID: profile.id)
            try await validateRoutingChanges(rules, sourceURL: profile.managedConfigURL)
            try Task.checkCancellation()
        } catch {
            reloadManagedProfiles()
            lastErrorMessage = error.localizedDescription
            return false
        }

        guard await suspendSession() else { return false }
        do {
            // An imported profile is already in the registry, but selection remains provisional.
            managedProfiles = try registeredProfiles()
            selectedManagedProfileID = profile.id
            selectedProfile = profile.name
            reloadRoutingOverrides()
            routingOverrides = rules
            proxyGroups = []
            menuBarPreferredGroupName = nil
            stagedOutboundMode = nil
            stagedTunEnabled = saved.connected ? saved.desiredTUN : saved.stagedTUN
            runtimeGeneration += 1
            applySource(source)
            lastErrorMessage = nil
            guard await resumeSession(saved, preserveMode: false) else {
                throw ManagedProfileError.validationFailed(lastErrorMessage ?? "Profile activation failed.")
            }
            try Task.checkCancellation()
            try profileRepository.select(profile.id)
            return true
        } catch {
            let failure = error.localizedDescription
            let recovered = await Task { @MainActor in
                guard await self.suspendSession() else { return false }
                self.reloadManagedProfiles()
                self.reloadRoutingOverrides()
                self.proxyGroups = oldGroups
                self.menuBarPreferredGroupName = preferredGroup
                self.stagedOutboundMode = saved.stagedMode
                self.stagedTunEnabled = saved.stagedTUN
                if let previous {
                    do { self.applySource(try await self.configuration.source(previous.managedConfigURL)) }
                    catch {
                        self.lastErrorMessage = error.localizedDescription
                        return false
                    }
                }
                return await self.resumeSession(saved, preserveMode: true)
            }.value
            lastErrorMessage = recovered ? failure : rollbackFailure(failure, lastErrorMessage)
            return false
        }
    }

    func rollbackFailure(_ failure: String, _ detail: String?) -> String {
        [failure, text(.configurationRollbackFailed), detail].compactMap { $0 }.joined(separator: "\n")
    }

    func suspendSession() async -> Bool {
        if isStarted { return await stopRuntime(userInitiated: true, refreshIdentity: false) }
        if isCoreRunning || coreService.isProcessRunning { return await stopControllerOnly(userInitiated: true) }
        return true
    }

    func resumeSession(_ saved: RuntimeSnapshot, preserveMode: Bool) async -> Bool {
        guard saved.controller != .none || saved.connected else { return true }
        if preserveMode {
            stagedOutboundMode = saved.stagedMode ?? saved.confirmedMode
            stagedTunEnabled = saved.connected ? saved.desiredTUN : saved.stagedTUN
        }
        if saved.connected {
            return await startRuntime(configPath: configPath, useSystemProxy: saved.systemProxy)
        }
        guard await ensureControllerAvailable(configPath: configPath) else { return false }
        if preserveMode, confirmedOutboundMode != saved.confirmedMode,
           !(await applyOutboundModeToController(saved.confirmedMode)) { return false }
        await fetchProxies()
        return coreService.isProcessRunning
    }

    private func registeredProfiles() throws -> [ManagedProfile] {
        let previous = Dictionary(managedProfiles.compactMap { profile in
            profile.trafficUsage.map { (profile.id, $0) }
        }, uniquingKeysWith: { _, new in new })
        return try profileRepository.registeredProfiles().map { saved in
            var profile = saved
            if profile.trafficUsage == nil { profile.trafficUsage = previous[profile.id] }
            return profile
        }
    }

    func loadLegacyQuotas() async {
        let quotas = await configuration.legacyQuotas(managedProfiles)
        for index in managedProfiles.indices where managedProfiles[index].trafficUsage == nil {
            if let usage = quotas[managedProfiles[index].id] { managedProfiles[index].trafficUsage = usage }
        }
    }

    func refreshInsecureTrojanProfileFlags() async {
        let flagged = await configuration.insecureTrojanProfileIDs(managedProfiles)
        let managedIDs = Set(managedProfiles.map(\.id))
        insecureTrojanProfileIDs = flagged.intersection(managedIDs)
    }

    func reloadManagedProfiles() {
        do {
            managedProfiles = try registeredProfiles()
            selectedManagedProfileID = try profileRepository.selectedProfileID()
            let managedProfileIDs = Set(managedProfiles.map(\.id))
            profileValidationStates = profileValidationStates.filter {
                managedProfileIDs.contains($0.key)
            }
            insecureTrojanProfileIDs = insecureTrojanProfileIDs.filter {
                managedProfileIDs.contains($0)
            }
            if let selectedManagedProfile {
                selectedProfile = selectedManagedProfile.name
            } else {
                selectedProfile = "No Profile"
            }
        } catch {
            managedProfiles = []
            selectedManagedProfileID = nil
            lastErrorMessage = error.localizedDescription
        }
    }

    func reloadRoutingOverrides() {
        guard let profileID = selectedManagedProfileID else {
            routingOverrides = []
            profileStaticRoutingTargets = []
            return
        }
        do {
            routingOverrides = try routingOverrideRepository.overrides(profileID: profileID)
        } catch {
            routingOverrides = []
            lastErrorMessage = error.localizedDescription
        }
    }
}
