import Foundation
import NexoraRuntime

extension AppStore {
    public func refreshWiFiStatus() {
        ensureWiFiAuthorizationObserver()
        let status = wifiService.authorizationStatus
        wifiLocationAuthorization = status
        currentWiFiSSID = status.canReadSSID ? WiFiRuleEvaluator.normalizedSSID(wifiService.currentSSID()) : nil
    }

    public func requestWiFiLocationAuthorization() {
        ensureWiFiAuthorizationObserver()
        wifiService.requestAuthorization()
        refreshWiFiStatus()
    }

    public func openWiFiLocationSettings() {
        ensureWiFiAuthorizationObserver()
        wifiService.openLocationSettings()
    }

    public func setWiFiAutomationEnabled(_ enabled: Bool) {
        guard wifiAutomationEnabled != enabled else { return }
        wifiAutomationEnabled = enabled
        if enabled {
            if wifiService.authorizationStatus == .notDetermined {
                wifiService.requestAuthorization()
            }
            refreshWiFiStatus()
            Task { @MainActor [weak self] in
                await self?.applyWiFiAutomationIfNeeded()
            }
        }
    }

    @discardableResult
    public func addWiFiRule(ssid: String, mode: OutboundMode) -> Bool {
        let normalized = WiFiNetworkRule.normalizedSSID(ssid)
        guard !normalized.isEmpty else { return false }
        let key = normalized.lowercased()
        if let index = wifiNetworkRules.firstIndex(where: { $0.normalizedMatchKey == key }) {
            wifiNetworkRules[index].ssid = normalized
            wifiNetworkRules[index].mode = mode
            wifiNetworkRules[index].isEnabled = true
        } else {
            wifiNetworkRules.append(WiFiNetworkRule(ssid: normalized, mode: mode, isEnabled: true))
        }
        persistWiFiRules()
        if wifiAutomationEnabled, isStarted {
            Task { @MainActor [weak self] in
                await self?.applyWiFiAutomationIfNeeded()
            }
        }
        return true
    }

    public func updateWiFiRule(id: WiFiNetworkRule.ID, mode: OutboundMode) {
        guard let index = wifiNetworkRules.firstIndex(where: { $0.id == id }) else { return }
        guard wifiNetworkRules[index].mode != mode else { return }
        wifiNetworkRules[index].mode = mode
        persistWiFiRules()
        if wifiAutomationEnabled, isStarted {
            Task { @MainActor [weak self] in
                await self?.applyWiFiAutomationIfNeeded()
            }
        }
    }

    public func setWiFiRuleEnabled(id: WiFiNetworkRule.ID, isEnabled: Bool) {
        guard let index = wifiNetworkRules.firstIndex(where: { $0.id == id }) else { return }
        guard wifiNetworkRules[index].isEnabled != isEnabled else { return }
        wifiNetworkRules[index].isEnabled = isEnabled
        persistWiFiRules()
        if wifiAutomationEnabled, isStarted {
            Task { @MainActor [weak self] in
                await self?.applyWiFiAutomationIfNeeded()
            }
        }
    }

    public func removeWiFiRule(id: WiFiNetworkRule.ID) {
        let previousCount = wifiNetworkRules.count
        wifiNetworkRules.removeAll { $0.id == id }
        guard wifiNetworkRules.count != previousCount else { return }
        persistWiFiRules()
        if wifiAutomationEnabled, isStarted {
            Task { @MainActor [weak self] in
                await self?.applyWiFiAutomationIfNeeded()
            }
        }
    }

    public func applyWiFiAutomationIfNeeded() async {
        guard wifiAutomationEnabled else {
            clearWiFiAutomationSession()
            return
        }
        ensureWiFiAuthorizationObserver()
        let status = wifiService.authorizationStatus
        wifiLocationAuthorization = status
        let ssid: String?
        if status.canReadSSID {
            ssid = WiFiRuleEvaluator.normalizedSSID(await wifiService.fetchCurrentSSID())
        } else {
            ssid = nil
        }
        currentWiFiSSID = ssid
        guard !Task.isCancelled, wifiAutomationEnabled, isStarted else { return }
        guard wifiLocationAuthorization.canReadSSID else { return }

        if let matchedRule = WiFiRuleEvaluator.matchingRule(for: ssid, in: wifiNetworkRules) {
            let matchKey = matchedRule.normalizedMatchKey
            let enteringNewSSID = activeWiFiRuleSSID != matchKey
            if enteringNewSSID {
                wifiUserOverrodeModeForCurrentSSID = false
                if wifiPreRuleOutboundMode == nil {
                    wifiPreRuleOutboundMode = confirmedOutboundMode
                }
                activeWiFiRuleSSID = matchKey
            } else if wifiUserOverrodeModeForCurrentSSID {
                activeWiFiRuleID = matchedRule.id
                return
            }

            activeWiFiRuleID = matchedRule.id
            if confirmedOutboundMode != matchedRule.mode || selectedMode != matchedRule.mode {
                await setOutboundMode(matchedRule.mode, userInitiated: false)
            }
            return
        }

        // Left a matched SSID (to an unmatched Wi-Fi or wired/nil network).
        guard activeWiFiRuleSSID != nil else { return }
        let modeToRestore = wifiPreRuleOutboundMode
        let wasManuallyOverridden = wifiUserOverrodeModeForCurrentSSID
        clearWiFiAutomationSession()

        if wifiAutomationRestorePreviousMode,
           !wasManuallyOverridden,
           let modeToRestore,
           confirmedOutboundMode != modeToRestore || selectedMode != modeToRestore {
            await setOutboundMode(modeToRestore, userInitiated: false)
        }
    }

    func startWiFiMonitoringIfEnabled() {
        ensureWiFiAuthorizationObserver()
        guard wifiAutomationEnabled else {
            wifiAutomationDebounceTask?.cancel()
            wifiAutomationDebounceTask = nil
            wifiService.stopMonitoring()
            return
        }
        wifiService.startMonitoring { [weak self] in
            self?.scheduleWiFiAutomationReconcile()
        }
    }

    func scheduleWiFiAutomationReconcile() {
        wifiAutomationDebounceTask?.cancel()
        let delay = wifiChangeDebounce
        wifiAutomationDebounceTask = Task { @MainActor [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) }
                catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            self.wifiAutomationDebounceTask = nil
            await self.applyWiFiAutomationIfNeeded()
        }
    }

    private func ensureWiFiAuthorizationObserver() {
        wifiService.setAuthorizationObserver { [weak self] status in
            self?.handleWiFiAuthorizationChange(status)
        }
    }

    func handleManualOutboundModeChange() {
        guard activeWiFiRuleSSID != nil else { return }
        wifiUserOverrodeModeForCurrentSSID = true
        wifiPreRuleOutboundMode = nil
    }

    func clearWiFiAutomationSession() {
        activeWiFiRuleID = nil
        activeWiFiRuleSSID = nil
        wifiPreRuleOutboundMode = nil
        wifiUserOverrodeModeForCurrentSSID = false
    }

    private func handleWiFiAuthorizationChange(_ status: WiFiLocationAuthorization) {
        wifiLocationAuthorization = status
        currentWiFiSSID = status.canReadSSID ? WiFiRuleEvaluator.normalizedSSID(wifiService.currentSSID()) : nil
        if wifiAutomationEnabled, status.canReadSSID, isStarted {
            Task { @MainActor [weak self] in
                await self?.applyWiFiAutomationIfNeeded()
            }
        }
    }

    private func persistWiFiRules() {
        guard let data = try? JSONEncoder().encode(wifiNetworkRules) else { return }
        userDefaults.set(data, forKey: "wifiNetworkRules")
    }
}
