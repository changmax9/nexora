import Foundation
import NexoraRuntime

extension AppStore {
    /// Siri uses explicit desired states and the same transition queue as the UI.
    public func setConnectionEnabledForAutomation(_ enabled: Bool) async throws {
        do {
            await runtime.begin()
            defer { runtime.end() }
            try Task.checkCancellation()
            transientErrorMessage = nil
            if enabled {
                if !isStarted || !coreService.isProcessRunning {
                    guard await startRuntime(configPath: configPath) else {
                        throw automationFailure("Nexora could not connect.")
                    }
                }
                if !isSystemProxyEnabled, !isTunEnabled {
                    await changeSystemProxy(enabled: true)
                }
                guard isStarted, coreService.isProcessRunning, systemProxyErrorMessage == nil else {
                    throw automationFailure("Nexora could not connect.")
                }
            } else {
                if isStarted {
                    await stopRuntime(userInitiated: true)
                    guard !isStarted else { throw automationFailure("The system proxy could not be restored.") }
                } else if isCoreRunning {
                    guard await stopControllerOnly(userInitiated: true) else {
                        throw automationFailure("The system proxy could not be restored.")
                    }
                }
                guard await restorePreviousSystemProxy() else {
                    throw automationFailure("The system proxy could not be restored.")
                }
            }
        }
        if enabled {
            await applyWiFiAutomationIfNeeded()
        }
    }

    public func setTUNEnabledForAutomation(_ enabled: Bool) async throws {
        await runtime.begin()
        defer { runtime.end() }
        try Task.checkCancellation()
        transientErrorMessage = nil
        await setTunDuringTransition(enabled)
        guard isTunEnabled == enabled, transientErrorMessage == nil,
              systemProxyErrorMessage == nil else {
            throw automationFailure("Nexora could not change TUN mode.")
        }
    }

    /// Parameter resolution is read-only: it never launches a core, enables
    /// proxy settings, or requests TUN privileges just to populate Siri's list.
    public func automationProxyNodes() async throws -> [AutomationProxyNode] {
        await runtime.begin()
        defer { runtime.end() }
        try Task.checkCancellation()
        if isCoreRunning, coreService.isProcessRunning {
            await fetchProxies()
        }
        if !selectedProfileProxyGroups.isEmpty { return currentAutomationProxyNodes() }
        guard let profileID = selectedManagedProfileID?.uuidString,
              let data = try? Data(contentsOf: automationCatalogURL),
              let nodes = try? JSONDecoder().decode([AutomationProxyNode].self, from: data) else { return [] }
        return nodes.filter { $0.profileID == profileID }
    }

    public func selectProxyForAutomation(id: String) async throws {
        await runtime.begin()
        defer { runtime.end() }
        try Task.checkCancellation()
        // Check before launching anything: an old shortcut must not alter a
        // newly selected profile, even if it happens to contain the same name.
        let knownNodes: [AutomationProxyNode]
        if !selectedProfileProxyGroups.isEmpty {
            knownNodes = currentAutomationProxyNodes()
        } else if let data = try? Data(contentsOf: automationCatalogURL),
                  let nodes = try? JSONDecoder().decode([AutomationProxyNode].self, from: data) {
            knownNodes = nodes.filter { $0.profileID == selectedManagedProfileID?.uuidString }
        } else { knownNodes = [] }
        guard knownNodes.contains(where: { $0.id == id }) else { throw AutomationControlError.nodeUnavailable }
        if !isStarted, stagedTunEnabled ?? isTunEnabled {
            throw AutomationControlError.operationFailed(
                "Connect Nexora before selecting a node while TUN is enabled."
            )
        }
        transientErrorMessage = nil
        guard await ensureControllerAvailable(configPath: configPath) else {
            throw automationFailure("Nexora could not load the selected profile.")
        }
        await fetchProxies()
        guard let node = currentAutomationProxyNodes().first(where: { $0.id == id }) else {
            throw AutomationControlError.nodeUnavailable
        }
        try await selectProxyDuringTransition(groupName: node.groupName, nodeName: node.name).get()
    }

    func automationFailure(_ fallback: String) -> AutomationControlError {
        .operationFailed(lastErrorMessage ?? fallback)
    }

    private var automationCatalogURL: URL {
        profileRepository.rootURL.appendingPathComponent("automation-nodes.json")
    }

    private func currentAutomationProxyNodes() -> [AutomationProxyNode] {
        guard let profileID = selectedManagedProfileID?.uuidString else { return [] }
        let groups = MenuBarProxyResolver.selectors(in: selectedProfileProxyGroups)
        var nodes: [AutomationProxyNode] = []
        for group in groups {
            for node in group.nodes where !node.isGroup {
                nodes.append(AutomationProxyNode(profileID: profileID, groupName: group.name, name: node.name))
            }
        }
        return nodes.sorted { lhs, rhs in
            lhs.name == rhs.name ? lhs.groupName < rhs.groupName : lhs.name < rhs.name
        }
    }

    func saveAutomationProxyCatalog() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(currentAutomationProxyNodes()) else { return }
        guard (try? Data(contentsOf: automationCatalogURL)) != data else { return }
        do {
            try PrivateFileStorage.writePrivateData(data, to: automationCatalogURL)
            NotificationCenter.default.post(name: AutomationProxyNode.catalogDidChange, object: nil)
        } catch {
            // A read-only/full disk must not break an otherwise working proxy.
        }
    }
}
