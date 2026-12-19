import AppKit
import ClashGlassCore
import Observation

@MainActor
final class MenuBarPanelController: NSObject, NSMenuDelegate {
    private let store: AppStore
    private let onOpenMainWindow: @MainActor () -> Void
    private let statusItem: NSStatusItem
    private let menu: NSMenu
    private nonisolated(unsafe) var menuRefreshTask: Task<Void, Never>?
    private var lastIconState: MenuBarStatusIconState?
    private var lastTooltip: String?

    init(
        store: AppStore,
        onOpenMainWindow: @escaping @MainActor () -> Void
    ) {
        self.store = store
        self.onOpenMainWindow = onOpenMainWindow
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu = NSMenu()

        super.init()

        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu

        if let button = statusItem.button {
            button.toolTip = "Nexora"
        }

        updateStatusIcon()
        observeStore()
    }

    deinit {
        menuRefreshTask?.cancel()
    }

    @objc
    func togglePanel() {
        statusItem.button?.performClick(nil)
    }

    func dismissImmediately() {
        menuRefreshTask?.cancel()
        menuRefreshTask = nil
        menu.cancelTracking()
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        rebuildMenu(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        guard store.isCoreRunning, !store.isRuntimeTransitioning else { return }
        menuRefreshTask?.cancel()
        menuRefreshTask = Task { [weak self] in
            guard let self else { return }
            await self.store.refreshVisibleProxies()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        menuRefreshTask?.cancel()
        menuRefreshTask = nil
    }

    // MARK: - Native Menu Construction

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let model = MenuBarNativeMenuModel.build(store: store)

        let statusItemEntry = NSMenuItem(title: model.statusTitle, action: nil, keyEquivalent: "")
        statusItemEntry.isEnabled = false
        statusItemEntry.subtitle = model.profileSubtitle
        menu.addItem(statusItemEntry)

        let connectionItem = NSMenuItem(
            title: model.connectionTitle,
            action: #selector(menuToggleConnection(_:)),
            keyEquivalent: ""
        )
        connectionItem.target = self
        connectionItem.isEnabled = model.isConnectionEnabled
        connectionItem.image = NSImage(
            systemSymbolName: model.isStarted ? "bolt.slash.fill" : "bolt.fill",
            accessibilityDescription: nil
        )
        menu.addItem(connectionItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem.sectionHeader(title: store.text(.outboundMode)))
        for mode in OutboundMode.allCases {
            let modeItem = NSMenuItem(
                title: store.text(mode.titleKey),
                action: #selector(menuSelectOutboundMode(_:)),
                keyEquivalent: ""
            )
            modeItem.target = self
            modeItem.representedObject = mode.rawValue
            modeItem.state = model.selectedMode == mode ? .on : .off
            menu.addItem(modeItem)
        }

        menu.addItem(.separator())
        let tunItem = NSMenuItem(
            title: store.text(.menuTunMode),
            action: #selector(menuToggleTun(_:)),
            keyEquivalent: ""
        )
        tunItem.target = self
        tunItem.state = model.isTunEnabled ? .on : .off
        tunItem.isEnabled = model.isTunControlEnabled
        menu.addItem(tunItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem.sectionHeader(title: store.text(.menuNodes)))

        if model.proxyGroups.isEmpty {
            if let hint = model.emptyNodesHint {
                let emptyItem = NSMenuItem(title: hint, action: nil, keyEquivalent: "")
                emptyItem.isEnabled = false
                menu.addItem(emptyItem)
            }
        } else {
            for group in model.proxyGroups {
                let groupItem = NSMenuItem(title: group.name, action: nil, keyEquivalent: "")
                groupItem.subtitle = group.selectedNodeDisplay
                groupItem.isEnabled = true

                let submenu = NSMenu(title: group.name)
                submenu.autoenablesItems = false
                for node in group.nodes {
                    let nodeItem = NSMenuItem(
                        title: node.displayTitle,
                        action: group.isSelectable ? #selector(menuSelectProxyNode(_:)) : nil,
                        keyEquivalent: ""
                    )
                    nodeItem.target = group.isSelectable ? self : nil
                    nodeItem.state = node.isSelected ? .on : .off
                    nodeItem.isEnabled = group.isSelectable && !store.isRuntimeTransitioning
                    if group.isSelectable {
                        nodeItem.representedObject = ProxyNodeSelectionPayload(
                            groupName: group.name,
                            nodeName: node.name
                        )
                    }
                    submenu.addItem(nodeItem)
                }
                groupItem.submenu = submenu
                menu.addItem(groupItem)
            }

            if model.showsDelayTest {
                let delayItem = NSMenuItem(
                    title: model.delayTestTitle,
                    action: #selector(menuRunDelayTest(_:)),
                    keyEquivalent: ""
                )
                delayItem.target = self
                delayItem.isEnabled = model.isDelayTestEnabled
                delayItem.image = NSImage(
                    systemSymbolName: "speedometer",
                    accessibilityDescription: nil
                )
                menu.addItem(delayItem)
            }
        }

        menu.addItem(.separator())
        let openWindowItem = NSMenuItem(
            title: store.text(.menuOpenMainWindow),
            action: #selector(menuOpenMainWindow(_:)),
            keyEquivalent: ""
        )
        openWindowItem.target = self
        openWindowItem.image = NSImage(
            systemSymbolName: "macwindow",
            accessibilityDescription: nil
        )
        menu.addItem(openWindowItem)

        let quitItem = NSMenuItem(
            title: store.text(.menuQuitNexora),
            action: #selector(menuQuit(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Actions

    @objc
    private func menuToggleConnection(_ sender: NSMenuItem) {
        Task { @MainActor [store] in
            await store.toggleRuntime(configPath: store.configPath)
        }
    }

    @objc
    private func menuSelectOutboundMode(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let mode = OutboundMode(rawValue: rawValue) else {
            return
        }
        Task { @MainActor [store] in
            await store.setOutboundMode(mode)
        }
    }

    @objc
    private func menuToggleTun(_ sender: NSMenuItem) {
        let nextValue = !store.isTunEnabled
        Task { @MainActor [store] in
            await store.setTunEnabled(nextValue)
        }
    }

    @objc
    private func menuSelectProxyNode(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? ProxyNodeSelectionPayload else {
            return
        }
        Task { @MainActor [store] in
            await store.selectProxyRemote(groupName: payload.groupName, nodeName: payload.nodeName)
        }
    }

    @objc
    private func menuRunDelayTest(_ sender: NSMenuItem) {
        Task { @MainActor [store] in
            await store.refreshProxiesAndLatency()
        }
    }

    @objc
    private func menuOpenMainWindow(_ sender: NSMenuItem) {
        onOpenMainWindow()
    }

    @objc
    private func menuQuit(_ sender: NSMenuItem) {
        NSApp.terminate(nil)
    }

    // MARK: - Status Icon Observation

    private func observeStore() {
        withObservationTracking {
            _ = store.runtimeSnapshot
            _ = store.systemProxyErrorMessage
            _ = store.language
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else {
                    return
                }
                self.updateStatusIcon()
                self.observeStore()
            }
        }
    }

    private func updateStatusIcon() {
        let state = store.menuBarStatusIconState
        let tooltip = statusTooltip(for: state)
        if state != lastIconState {
            statusItem.button?.image = NexoraStatusIcon.image(state: state)
            lastIconState = state
        }
        if tooltip != lastTooltip {
            statusItem.button?.toolTip = tooltip
            statusItem.button?.setAccessibilityLabel(tooltip)
            lastTooltip = tooltip
        }
    }

    private func statusTooltip(for state: MenuBarStatusIconState) -> String {
        switch state {
        case .stopped:
            if store.runtimeSnapshot.phase == .connecting {
                return "Nexora · \(store.text(.updating))"
            }
            return "Nexora · \(store.text(.stopped))"
        case .connected:
            return "Nexora · \(store.text(.connected))"
        case .tunActive:
            return "Nexora · \(store.text(.connected)) · TUN"
        case .attention:
            switch store.runtimeSnapshot.phase {
            case .recovering:
                return "Nexora · \(store.text(.menuRecovering))"
            case .cleanupPending:
                return "Nexora · \(store.text(.proxyRestorePending))"
            default:
                return "Nexora · \(store.text(.menuAttention))"
            }
        }
    }
}

private final class ProxyNodeSelectionPayload: NSObject {
    let groupName: String
    let nodeName: String

    init(groupName: String, nodeName: String) {
        self.groupName = groupName
        self.nodeName = nodeName
    }
}
