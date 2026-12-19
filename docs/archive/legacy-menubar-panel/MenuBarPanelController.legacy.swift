import AppKit
import ClashGlassCore
import Observation
import QuartzCore
import SwiftUI

@MainActor
final class MenuBarPanelController: NSObject, NSMenuDelegate {
    private let store: AppStore
    private let systemAppearanceMonitor: SystemAppearanceMonitor
    private let onOpenMainWindow: @MainActor () -> Void
    private let statusItem: NSStatusItem
    private let panel: MenuBarPanelWindow
    private var hostingView: NSHostingView<MenuBarPanelRootView>?
    private var lifecycle = MenuBarPanelLifecycleState()
    private nonisolated(unsafe) var localMouseMonitor: Any?
    private nonisolated(unsafe) var globalMouseMonitor: Any?
    private var panelRefreshTask: Task<Void, Never>?
    private var lastIconState: MenuBarStatusIconState?
    private var lastTooltip: String?

    private var reducesMotion: Bool {
        AppMotionPolicy.reducesMotion(
            systemPreference: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            appPreference: store.reduceMotion
        )
    }

    init(
        store: AppStore,
        systemAppearanceMonitor: SystemAppearanceMonitor,
        onOpenMainWindow: @escaping @MainActor () -> Void
    ) {
        self.store = store
        self.systemAppearanceMonitor = systemAppearanceMonitor
        self.onOpenMainWindow = onOpenMainWindow
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        panel = MenuBarPanelWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 500),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        super.init()

        panel.contentView = nil
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.animationBehavior = .none
        panel.collectionBehavior = [.transient, .canJoinAllSpaces, .fullScreenAuxiliary]
        panel.alphaValue = 0
        panel.onCancel = { [weak self] in self?.hide() }

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Nexora"
        }

        updateStatusIcon()
        observeStore()
    }

    deinit {
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
        }
    }

    @objc
    private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let action = MenuBarStatusClickAction.resolve(
            isRightClick: event?.type == .rightMouseUp || event?.type == .rightMouseDown,
            hasControlModifier: event?.modifierFlags.contains(.control) == true
        )
        switch action {
        case .togglePanel:
            togglePanel()
        case .showContextMenu:
            showContextMenu()
        }
    }

    @objc
    func togglePanel() {
        if lifecycle.isPresented {
            hide()
        } else {
            show()
        }
    }

    func dismissImmediately() {
        let transition = lifecycle.dismissImmediately()
        if transition.shouldRemoveMonitors {
            removeDismissMonitors()
        }
        panelRefreshTask?.cancel()
        panelRefreshTask = nil
        panel.orderOut(nil)
        panel.alphaValue = 0
        if transition.shouldDetachImmediately {
            detachContent()
        }
    }

    private func show() {
        guard let button = statusItem.button,
              let buttonWindow = button.window else {
            return
        }

        let wasPanelVisible = panel.isVisible
        let transition = lifecycle.beginShow(reducesMotion: reducesMotion)
        if transition.shouldAttachContent {
            attachContent()
        }
        if transition.shouldInstallMonitors {
            installDismissMonitors()
        }

        let statusFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        positionPanel(below: statusFrame)

        if !wasPanelVisible {
            panel.alphaValue = 0
        }
        // Keep the current full-screen Space active while allowing panel keyboard input.
        panel.orderFrontRegardless()
        panel.makeKey()
        // Opening the panel should not begin editing the first text field.
        // Reset this on every presentation, including after a previous search.
        panel.makeFirstResponder(panel)
        refreshPanelSnapshot()

        guard transition.shouldAnimate else {
            panel.alphaValue = 1
            return
        }

        let generation = transition.generation
        NSAnimationContext.runAnimationGroup { context in
            context.duration = MenuBarPanelMotion.fadeInDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().alphaValue = 1
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.lifecycle.shouldCommitShowCompletion(generation: generation) else {
                    return
                }
                self.panel.alphaValue = 1
            }
        }
    }

    private func attachContent() {
        let rootView = MenuBarPanelRootView(
            store: store,
            systemAppearanceMonitor: systemAppearanceMonitor
        )
        let hostingView = NSHostingView(rootView: rootView)
        let size = hostingView.fittingSize
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.wantsLayer = true
        hostingView.layer?.cornerRadius = 22
        hostingView.layer?.cornerCurve = .continuous
        hostingView.layer?.masksToBounds = true
        panel.contentView = hostingView
        panel.setContentSize(size)
        self.hostingView = hostingView
    }

    private func detachContent() {
        panel.makeFirstResponder(nil)
        panel.contentView = nil
        hostingView = nil
    }

    private func refreshPanelSnapshot() {
        panelRefreshTask?.cancel()
        panelRefreshTask = Task { [weak self] in
            guard let self else {
                return
            }
            await self.store.refreshVisibleProxies()
            guard !Task.isCancelled else {
                return
            }
            await self.store.refreshNetworkIdentityIfNeeded()
        }
    }

    private func hide() {
        guard let transition = lifecycle.beginHide(reducesMotion: reducesMotion) else {
            return
        }
        if transition.shouldRemoveMonitors {
            removeDismissMonitors()
        }
        panel.makeFirstResponder(panel)
        panelRefreshTask?.cancel()
        panelRefreshTask = nil

        if transition.shouldDetachImmediately {
            panel.orderOut(nil)
            panel.alphaValue = 0
            detachContent()
            return
        }

        let generation = transition.generation
        NSAnimationContext.runAnimationGroup { context in
            context.duration = MenuBarPanelMotion.fadeOutDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.lifecycle.completeHide(generation: generation) else {
                    return
                }
                self.panel.orderOut(nil)
                self.panel.alphaValue = 0
                self.detachContent()
            }
        }
    }

    private func showContextMenu() {
        dismissImmediately()
        let menu = buildContextMenu()
        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        if statusItem.menu === menu {
            statusItem.menu = nil
        }
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let connectionTitle: String = if store.isRuntimeTransitioning {
            store.text(.updating)
        } else if store.isStarted {
            store.text(.menuDisconnect)
        } else {
            store.text(.menuConnect)
        }
        let connectionItem = NSMenuItem(
            title: connectionTitle,
            action: #selector(contextMenuToggleConnection(_:)),
            keyEquivalent: ""
        )
        connectionItem.target = self
        connectionItem.isEnabled = !store.isRuntimeTransitioning
        connectionItem.image = NSImage(
            systemSymbolName: store.isStarted ? "bolt.slash.fill" : "bolt.fill",
            accessibilityDescription: nil
        )
        menu.addItem(connectionItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem.sectionHeader(title: store.text(.outboundMode)))
        for mode in OutboundMode.allCases {
            let modeItem = NSMenuItem(
                title: store.text(mode.titleKey),
                action: #selector(contextMenuSelectOutboundMode(_:)),
                keyEquivalent: ""
            )
            modeItem.target = self
            modeItem.representedObject = mode.rawValue
            modeItem.state = store.selectedMode == mode ? .on : .off
            menu.addItem(modeItem)
        }

        menu.addItem(.separator())
        let tunItem = NSMenuItem(
            title: store.text(.menuTunMode),
            action: #selector(contextMenuToggleTun(_:)),
            keyEquivalent: ""
        )
        tunItem.target = self
        tunItem.state = store.isTunEnabled ? .on : .off
        tunItem.isEnabled = !store.isRuntimeTransitioning
        menu.addItem(tunItem)

        menu.addItem(.separator())
        let openWindowItem = NSMenuItem(
            title: store.text(.menuOpenMainWindow),
            action: #selector(contextMenuOpenMainWindow(_:)),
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
            action: #selector(contextMenuQuit(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    @objc
    private func contextMenuToggleConnection(_ sender: NSMenuItem) {
        Task { @MainActor [store] in
            await store.toggleRuntime(configPath: store.configPath)
        }
    }

    @objc
    private func contextMenuSelectOutboundMode(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let mode = OutboundMode(rawValue: rawValue) else {
            return
        }
        Task { @MainActor [store] in
            await store.setOutboundMode(mode)
        }
    }

    @objc
    private func contextMenuToggleTun(_ sender: NSMenuItem) {
        let nextValue = !store.isTunEnabled
        Task { @MainActor [store] in
            await store.setTunEnabled(nextValue)
        }
    }

    @objc
    private func contextMenuOpenMainWindow(_ sender: NSMenuItem) {
        onOpenMainWindow()
    }

    @objc
    private func contextMenuQuit(_ sender: NSMenuItem) {
        NSApp.terminate(nil)
    }

    private func positionPanel(below statusFrame: NSRect) {
        let panelSize = panel.frame.size
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(statusFrame) })
            ?? panel.screen
            ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? .zero
        panel.setFrameOrigin(MenuBarPanelPlacement.origin(
            panelSize: panelSize, statusFrame: statusFrame, visibleFrame: visibleFrame
        ))
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self, self.lifecycle.isPresented, self.panel.isVisible else {
                return event
            }
            if self.containsPanelOrStatusButton(NSEvent.mouseLocation)
                || event.window === self.panel || event.window === self.statusItem.button?.window {
                return event
            }
            Task { @MainActor in
                self.hide()
            }
            return event
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            // Status-bar mouse-down can be delivered by the global monitor even
            // though the button action arrives locally on mouse-up. Do not let
            // outside-click dismissal race with that button's toggle action.
            guard let self, self.lifecycle.isPresented,
                  !self.containsPanelOrStatusButton(NSEvent.mouseLocation) else {
                return
            }
            Task { @MainActor in
                self.hide()
            }
        }
    }

    private func removeDismissMonitors() {
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
    }

    private func containsPanelOrStatusButton(_ point: NSPoint) -> Bool {
        guard let button = statusItem.button, let window = button.window else {
            return panel.frame.contains(point)
        }
        let statusFrame = window.convertToScreen(button.convert(button.bounds, to: nil))
        return !MenuBarPanelPlacement.shouldDismiss(
            click: point, panelFrame: panel.frame, statusFrame: statusFrame
        )
    }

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

private final class MenuBarPanelWindow: NSPanel {
    var onCancel: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown,
           let contentView {
            let point = contentView.convert(event.locationInWindow, from: nil)
            var target = contentView.hitTest(point)
            var clickedEditor = false
            while let view = target {
                if view is NSTextField || view is NSTextView {
                    clickedEditor = true
                    break
                }
                target = view.superview
            }
            if !clickedEditor { makeFirstResponder(self) }
        }
        super.sendEvent(event)
    }

    override func resignKey() {
        makeFirstResponder(self)
        super.resignKey()
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }
}

private struct MenuBarPanelRootView: View {
    @Bindable var store: AppStore
    @Bindable var systemAppearanceMonitor: SystemAppearanceMonitor

    var body: some View {
        MenuBarPanelView(store: store)
            .preferredColorScheme(
                store.appearanceMode.resolvedColorScheme(
                    systemColorScheme: systemAppearanceMonitor.colorScheme
                )
            )
            .environment(\.locale, store.language.locale)
    }
}
