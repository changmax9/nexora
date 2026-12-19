import AppKit
import SwiftUI
import Testing
@testable import ClashGlassCore

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["NEXORA_PRESENTATION_TESTS"] == "1"))
func connectionsPageRefreshesSearchAndGroupingInAnIsolatedWindow() async throws {
    _ = NSApplication.shared
    let name = "NexoraUI-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: name))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    defer {
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: root)
    }
    let store = AppStore(coreService: MihomoCoreService(coreBinaryURL: nil, privilegedTUN: nil),
                         profileRepository: ManagedProfileRepository(rootURL: root), userDefaults: defaults,
                         automaticallyMonitorsRuntime: false)
    store.language = .english
    store.selectedSection = .connections
    store.connections = ["one.example", "two.example"].map { host in
        ConnectionEntry(remoteID: host, host: host, rule: "MATCH", chain: "DIRECT",
                        traffic: .init(uploadBytes: 1, downloadBytes: 2), application: .named("Sample"))
    }
    let list = ConnectionListStore()
    let view = ConnectionsView(store: store, list: list).defaultAppStorage(defaults)
    let host = NSHostingView(rootView: view)
    let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 1060, height: 700),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFront(nil)
    defer { window.close() }

    func waitForRows(_ count: Int, grouped: Bool = false) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if let (request, rows) = list.published, request.query == list.query,
               request.grouped == grouped, rows.entries.count == count { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("Connections page did not present \(count) rows for the current query and grouping")
    }
    try await waitForRows(2)
    list.query = "one"
    try await waitForRows(1)
    window.setContentSize(NSSize(width: 900, height: 600))
    list.query = "missing"
    try await waitForRows(0)
    list.query = ""
    try await waitForRows(2)
    window.setContentSize(NSSize(width: 860, height: 580))
    defaults.set("applications", forKey: "connectionListGrouping")
    try await waitForRows(2, grouped: true)
    #expect(list.published?.1.groups.first?.connections.count == 2)
    store.telemetry.reset()
    try await waitForRows(0, grouped: true)
    #expect(!store.isCoreRunning && !store.isSystemProxyEnabled)
}
