import Darwin
import Foundation
import Synchronization
import Testing
@testable import ClashGlassCore

@Suite(.serialized)
@MainActor
struct RuntimeLifecycleRegressionTests {
    @Test func failedMigrationRetriesOnTheSameNetworkWithoutAnotherPathEvent() async throws {
        let wifi = PrimaryNetworkPath(serviceID: "a", name: "Wireless", addresses: [], routers: [])
        let ethernet = PrimaryNetworkPath(serviceID: "b", name: "USB Ethernet", addresses: [], routers: [])
        let path = Mutex(wifi)
        let ethernetReads = Mutex(0)
        let previous = RuntimeLifecycleFixture.previousProxy
        var proxy = SystemProxyService(capture: { service in
            if service == ethernet.name {
                let count = ethernetReads.withLock { reads in
                    reads += 1
                    return reads
                }
                if count == 1 { throw SystemProxyError.noActiveService }
            }
            return previous
        }, apply: { _ in })
        proxy.primaryNetwork = { path.withLock { $0 } }
        proxy.nameForServiceID = { $0 == wifi.serviceID ? wifi.name : ethernet.name }
        let fixture = try await RuntimeLifecycleFixture.make(systemProxy: proxy)
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        path.withLock { $0 = ethernet }
        await fixture.store.primaryNetworkDidChange()
        #expect(fixture.store.systemProxyErrorMessage != nil)
        #expect(!fixture.store.isSystemProxyEnabled)
        for _ in 0..<59 { await fixture.store.runtimeTick() }
        #expect(ethernetReads.withLock { $0 } == 1)
        await fixture.store.runtimeTick()
        #expect(ethernetReads.withLock { $0 } == 2)
        #expect(fixture.store.systemProxyErrorMessage == nil)
        #expect(fixture.store.isSystemProxyEnabled)
        for _ in 0..<60 { await fixture.store.runtimeTick() }
        #expect(ethernetReads.withLock { $0 } == 2)
        #expect(fixture.controller.state.withLock { $0.restartRequestCount } == 1)
    }

    @Test func switchingWiFiSubnetsResetsCoreSessionsAndRestoresModeAndProxySelection() async throws {
        let campus = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["172.16.1.247"], routers: ["172.16.0.3"]
        )
        let hotspot = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["172.20.10.14"], routers: ["172.20.10.1"]
        )
        let hotspotDualStack = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["172.20.10.14", "2409:891f:9044:e965::10"],
            routers: ["172.20.10.1", "fe80::1"]
        )
        let path = Mutex<PrimaryNetworkPath?>(campus)
        let proxyApplies = Mutex(0)
        let previous = RuntimeLifecycleFixture.previousProxy
        var proxy = SystemProxyService(capture: { _ in previous }, apply: { _ in
            proxyApplies.withLock { $0 += 1 }
        })
        proxy.primaryNetwork = { path.withLock { $0 } }
        proxy.nameForServiceID = { _ in "Wi-Fi" }
        let fixture = try await RuntimeLifecycleFixture.make(systemProxy: proxy)
        defer { fixture.cleanup() }
        fixture.controller.state.withLock { $0.selectedProxy = "Alpha" }

        try await fixture.startVPN()
        let initialProxyApplies = proxyApplies.withLock { $0 }
        await fixture.store.setOutboundMode(.global)
        await fixture.store.selectProxyRemote(groupName: "Routes", nodeName: "Beta")
        #expect(fixture.store.selectedMode == .global)
        #expect(fixture.controller.state.withLock { $0.selectedProxy } == "Beta")

        // Same-interface Wi-Fi -> Hotspot change resets core sessions once and restores state.
        fixture.controller.state.withLock { $0.versionFailuresAfterRestart = 1 }
        path.withLock { $0 = hotspot }
        await fixture.store.primaryNetworkDidChange()

        #expect(fixture.controller.state.withLock { $0.restartRequestCount } == 1)
        #expect(fixture.store.isStarted)
        #expect(fixture.store.selectedMode == .global)
        #expect(fixture.controller.state.withLock { $0.modeByProcess.values.contains("global") })
        #expect(fixture.controller.state.withLock { $0.selectedProxy } == "Beta")
        #expect(proxyApplies.withLock { $0 } == initialProxyApplies)
        #expect(fixture.store.lastErrorMessage == nil)

        // Subsequent IPv6 SLAAC/privacy arrival on the same hotspot must not trigger another restart.
        path.withLock { $0 = hotspotDualStack }
        await fixture.store.primaryNetworkDidChange()
        #expect(fixture.controller.state.withLock { $0.restartRequestCount } == 1)
    }

    @Test func offlineTransitionWaitsUntilReconnectBeforeResettingCoreSessions() async throws {
        let campus = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["172.16.1.247"], routers: ["172.16.0.3"]
        )
        let hotspot = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["172.20.10.14"], routers: ["172.20.10.1"]
        )
        let path = Mutex<PrimaryNetworkPath?>(campus)
        let previous = RuntimeLifecycleFixture.previousProxy
        var proxy = SystemProxyService(capture: { _ in previous }, apply: { _ in })
        proxy.primaryNetwork = { path.withLock { $0 } }
        proxy.nameForServiceID = { _ in "Wi-Fi" }
        let fixture = try await RuntimeLifecycleFixture.make(systemProxy: proxy)
        defer { fixture.cleanup() }
        try await fixture.startVPN()

        path.withLock { $0 = nil }
        await fixture.store.primaryNetworkDidChange()
        #expect(fixture.controller.state.withLock { $0.restartRequestCount } == 0)

        path.withLock { $0 = hotspot }
        await fixture.store.primaryNetworkDidChange()
        #expect(fixture.controller.state.withLock { $0.restartRequestCount } == 1)
    }

    @Test func wakeFromSleepResetsCoreSessionsAndRestoresModeAndSelection() async throws {
        let wifi = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["172.20.10.14"], routers: ["172.20.10.1"]
        )
        let previous = RuntimeLifecycleFixture.previousProxy
        var proxy = SystemProxyService(capture: { _ in previous }, apply: { _ in })
        proxy.primaryNetwork = { wifi }
        proxy.nameForServiceID = { _ in "Wi-Fi" }
        let fixture = try await RuntimeLifecycleFixture.make(systemProxy: proxy)
        defer { fixture.cleanup() }
        fixture.controller.state.withLock { $0.selectedProxy = "Alpha" }

        try await fixture.startVPN()
        await fixture.store.setOutboundMode(.global)
        await fixture.store.selectProxyRemote(groupName: "Routes", nodeName: "Beta")

        await fixture.store.resumeRuntimeAfterWake()

        #expect(fixture.controller.state.withLock { $0.restartRequestCount } == 1)
        #expect(fixture.store.selectedMode == .global)
        #expect(fixture.controller.state.withLock { $0.selectedProxy } == "Beta")
    }

    @Test func failedCoreRestartOnNetworkChangeFallsBackToClosingConnections() async throws {
        let campus = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["172.16.1.247"], routers: ["172.16.0.3"]
        )
        let hotspot = PrimaryNetworkPath(
            serviceID: "wifi-1", name: "Wi-Fi",
            addresses: ["172.20.10.14"], routers: ["172.20.10.1"]
        )
        let path = Mutex<PrimaryNetworkPath?>(campus)
        let previous = RuntimeLifecycleFixture.previousProxy
        var proxy = SystemProxyService(capture: { _ in previous }, apply: { _ in })
        proxy.primaryNetwork = { path.withLock { $0 } }
        proxy.nameForServiceID = { _ in "Wi-Fi" }
        let fixture = try await RuntimeLifecycleFixture.make(systemProxy: proxy)
        defer { fixture.cleanup() }
        fixture.controller.state.withLock { $0.rejectRestart = true }

        try await fixture.startVPN()
        path.withLock { $0 = hotspot }
        await fixture.store.primaryNetworkDidChange()

        #expect(fixture.controller.state.withLock { $0.restartRequestCount } == 1)
        #expect(fixture.controller.state.withLock { $0.closeAllConnectionsRequestCount } == 1)
        #expect(fixture.store.isStarted)
        #expect(fixture.core.isProcessRunning)
        #expect(fixture.store.lastErrorMessage == nil)
    }

    @Test func primaryNetworkSessionResetPolicyHandlesIPv6OnlyAndDualStackTransitions() {
        let v6A = PrimaryNetworkPath(serviceID: "wifi", name: "Wi-Fi", addresses: ["2001:db8::1"], routers: ["fe80::1"])
        let v6B = PrimaryNetworkPath(serviceID: "wifi", name: "Wi-Fi", addresses: ["2001:db8::2"], routers: ["fe80::1"])
        #expect(PrimaryNetworkPath.requiresCoreSessionReset(from: v6A, to: v6B, afterWake: false))
        #expect(!PrimaryNetworkPath.requiresCoreSessionReset(from: v6A, to: nil, afterWake: true))
        #expect(PrimaryNetworkPath.requiresCoreSessionReset(from: v6A, to: v6A, afterWake: true))
        #expect(!PrimaryNetworkPath.requiresCoreSessionReset(from: v6A, to: v6A, afterWake: false))
    }

    @Test func monitorSleepsAfterDisconnectAndResumesOnReconnect() async throws {
        let fixture = try await RuntimeLifecycleFixture.make(automaticallyMonitorsRuntime: true)
        defer { fixture.cleanup() }
        #expect(!fixture.store.isRuntimeMonitorScheduled)
        try await fixture.startVPN()
        #expect(fixture.store.isRuntimeMonitorScheduled)
        await fixture.store.toggleRuntime(configPath: fixture.store.configPath)
        let deadline = ContinuousClock.now + .seconds(3)
        while fixture.store.isRuntimeMonitorScheduled, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(!fixture.store.isRuntimeMonitorScheduled)
        try await fixture.startVPN()
        #expect(fixture.store.isRuntimeMonitorScheduled)
    }

    @Test func steadyRuntimeTicksDoNotRequestAnotherPublicIdentity() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        // A fresh identity lookup would run the fixture's direct lookup and replace this value.
        fixture.store.externalIP = "203.0.113.99"
        for _ in 0..<40 { await fixture.store.runtimeTick() }
        #expect(fixture.store.externalIP == "203.0.113.99")
        #expect(fixture.store.isStarted)
    }

    @Test func failedDisconnectPreservesTheCoreUntilProxyRestorationCanBeRetried() async throws {
        let fixture = try await RuntimeLifecycleFixture.make(restoreFailuresRemaining: 1)
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        let pid = try fixture.corePID()

        await fixture.store.toggleRuntime(configPath: fixture.store.configPath)

        #expect(fixture.store.isStarted)
        #expect(fixture.store.isSystemProxyEnabled)
        #expect(fixture.core.isProcessRunning)
        #expect(try fixture.corePID() == pid)
        #expect(fixture.store.systemProxyErrorMessage != nil)

        await fixture.store.toggleRuntime(configPath: fixture.store.configPath)

        #expect(!fixture.store.isStarted)
        #expect(!fixture.core.isProcessRunning)
        #expect(!fixture.store.isSystemProxyEnabled)
        #expect(fixture.store.systemProxyErrorMessage == nil)
    }

    @Test func unverifiedProxyRestorationKeepsTheCoreAlive() async throws {
        let fixture = try await RuntimeLifecycleFixture.make(ignoresProxyRestore: true)
        defer { fixture.cleanup() }
        try await fixture.startVPN()

        await fixture.store.toggleRuntime(configPath: fixture.store.configPath)

        #expect(fixture.store.isStarted)
        #expect(fixture.core.isProcessRunning)
        #expect(fixture.store.isSystemProxyEnabled)
        #expect(fixture.store.systemProxyErrorMessage?.contains("were not restored") == true)
    }

    @Test func quitIsCancelledWhenSystemProxyRestorationFails() async throws {
        let fixture = try await RuntimeLifecycleFixture.make(restoreFailuresRemaining: 1)
        defer { fixture.cleanup() }
        try await fixture.startVPN()

        #expect(!fixture.store.shutdownForApplicationTermination())
        #expect(fixture.core.isProcessRunning)
        #expect(fixture.store.isStarted)
        #expect(fixture.store.systemProxyErrorMessage != nil)

        #expect(fixture.store.shutdownForApplicationTermination())
        #expect(!fixture.core.isProcessRunning)
        #expect(!fixture.store.isStarted)
    }

    @Test func automationDisconnectReportsCleanupFailureAndKeepsTheConnection() async throws {
        let fixture = try await RuntimeLifecycleFixture.make(restoreFailuresRemaining: 1)
        defer { fixture.cleanup() }
        try await fixture.startVPN()

        await #expect(throws: AutomationControlError.self) {
            try await fixture.store.setConnectionEnabledForAutomation(false)
        }

        #expect(fixture.store.isStarted)
        #expect(fixture.core.isProcessRunning)
        #expect(fixture.store.systemProxyErrorMessage != nil)
    }

    @Test func automationConnectionRequestsAreIdempotent() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }

        try await fixture.store.setConnectionEnabledForAutomation(true)
        let pid = try fixture.corePID()
        let commandsAfterStart = fixture.proxyCommands
        try await fixture.store.setConnectionEnabledForAutomation(true)

        #expect(try fixture.corePID() == pid)
        #expect(try fixture.validationCount() == 1)
        #expect(fixture.proxyCommands == commandsAfterStart)
        #expect(fixture.store.isStarted)

        try await fixture.store.setConnectionEnabledForAutomation(false)
        let commandsAfterStop = fixture.proxyCommands
        try await fixture.store.setConnectionEnabledForAutomation(false)

        #expect(!fixture.store.isStarted)
        #expect(!fixture.core.isProcessRunning)
        #expect(!fixture.store.isSystemProxyEnabled)
        #expect(fixture.proxyCommands == commandsAfterStop)
    }

    @Test func automationConnectRestoresProxyWhenTheRunningRuntimeHasNoTrafficRoute() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        let pid = try fixture.corePID()
        await fixture.store.applySystemProxy(enabled: false)
        try #require(fixture.store.isStarted)
        try #require(!fixture.store.isSystemProxyEnabled)
        try #require(!fixture.store.isTunEnabled)

        try await fixture.store.setConnectionEnabledForAutomation(true)

        #expect(fixture.store.isStarted)
        #expect(fixture.store.isSystemProxyEnabled)
        #expect(try fixture.corePID() == pid)
        #expect(try fixture.validationCount() == 1)
        #expect(fixture.proxyCommands.count == 3)
        #expect(fixture.proxyCommands.last == .enable(
            service: "Wi-Fi", host: "127.0.0.1", httpPort: 41790, socksPort: 41790
        ))
    }

    @Test func automationQueuedConnectionRequestsDoNotLoseTheFinalDisconnect() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try Data().write(to: fixture.directory.appendingPathComponent("delay-start"))
        let first = Task { try await fixture.store.setConnectionEnabledForAutomation(true) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !fixture.store.isRuntimeTransitioning, ContinuousClock.now < deadline {
            await Task.yield()
        }
        try #require(fixture.store.isRuntimeTransitioning)
        var secondHasStarted = false
        let second = Task {
            secondHasStarted = true
            try await fixture.store.setConnectionEnabledForAutomation(true)
        }
        while !secondHasStarted { await Task.yield() }
        let disconnect = Task { try await fixture.store.setConnectionEnabledForAutomation(false) }
        try await first.value
        try await second.value
        try await disconnect.value

        #expect(try fixture.validationCount() == 1)
        #expect(!fixture.store.isStarted)
        #expect(!fixture.core.isProcessRunning)
        #expect(!fixture.store.isRuntimeTransitioning)
        #expect(fixture.proxyCommands.count == 2)
        #expect(fixture.proxyCommands.last == .restore(service: "Wi-Fi", snapshot: RuntimeLifecycleFixture.previousProxy))
    }

    @Test func automationConnectionFailureThrowsInsteadOfReportingSuccess() async throws {
        let fixture = try await RuntimeLifecycleFixture.make(captureFails: true)
        defer { fixture.cleanup() }
        do {
            try await fixture.store.setConnectionEnabledForAutomation(true)
            Issue.record("A failed system proxy capture must fail the automation action.")
        } catch {
            #expect(error.localizedDescription.contains("fixture: proxy capture unavailable"))
        }
        #expect(!fixture.store.isStarted)
        #expect(!fixture.core.isProcessRunning)
        #expect(fixture.proxyCommands.isEmpty)
    }

    @Test func automationTUNApprovalFailureKeepsTheExistingConnection() async throws {
        let helper = FakePrivilegedTUNRuntime()
        let fixture = try await RuntimeLifecycleFixture.make(privilegedTUN: helper)
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        let pid = try fixture.corePID()
        helper.rejectAuthorization = true

        do {
            try await fixture.store.setTUNEnabledForAutomation(true)
            Issue.record("Denied TUN authorization must fail the automation action.")
        } catch {
            #expect(error.localizedDescription.contains("approval required"))
        }
        #expect(fixture.store.isStarted)
        #expect(!fixture.store.isTunEnabled)
        #expect(try fixture.corePID() == pid)
        #expect(helper.startCount == 0)
    }

    @Test func automationTUNWhileDisconnectedOnlyStagesTheNextStartSetting() async throws {
        let helper = FakePrivilegedTUNRuntime()
        helper.rejectAuthorization = true
        let fixture = try await RuntimeLifecycleFixture.make(privilegedTUN: helper)
        defer { fixture.cleanup() }

        try await fixture.store.setTUNEnabledForAutomation(true)
        #expect(fixture.store.isTunEnabled)
        #expect(fixture.store.stagedTunEnabled == true)
        #expect(!fixture.store.isStarted)
        #expect(!fixture.core.isProcessRunning)
        #expect(helper.startCount == 0)
        #expect(fixture.proxyCommands.isEmpty)

        try await fixture.store.setTUNEnabledForAutomation(false)
        #expect(!fixture.store.isTunEnabled)
        #expect(fixture.store.stagedTunEnabled == false)
    }

    @Test func automationDisablingTUNStopsAControllerOnlyPrivilegedCore() async throws {
        let helper = FakePrivilegedTUNRuntime()
        let fixture = try await RuntimeLifecycleFixture.make(privilegedTUN: helper)
        defer { fixture.cleanup() }
        try await fixture.store.setTUNEnabledForAutomation(true)
        try await fixture.startController()
        try #require(!fixture.store.isStarted)
        try #require(fixture.core.isPrivilegedRunning)
        try #require(helper.isRunning)
        let proxyCommands = fixture.proxyCommands

        try await fixture.store.setTUNEnabledForAutomation(false)

        #expect(!fixture.core.isPrivilegedRunning)
        #expect(!fixture.core.isProcessRunning)
        #expect(!helper.isRunning)
        #expect(!fixture.store.isCoreRunning)
        #expect(!fixture.store.isStarted)
        #expect(!fixture.store.isTunEnabled)
        #expect(fixture.store.stagedTunEnabled == false)
        #expect(fixture.proxyCommands == proxyCommands)
    }

    @Test func automationNodeQueryDoesNotLaunchOrAuthorizeAStoppedRuntime() async throws {
        let helper = FakePrivilegedTUNRuntime()
        helper.rejectAuthorization = true
        let fixture = try await RuntimeLifecycleFixture.make(privilegedTUN: helper)
        defer { fixture.cleanup() }
        fixture.store.isTunEnabled = true

        _ = try await fixture.store.automationProxyNodes()

        #expect(!fixture.store.isStarted)
        #expect(!fixture.core.isProcessRunning)
        #expect(helper.startCount == 0)
        #expect(fixture.proxyCommands.isEmpty)
    }

    @Test func automationNodeQueriesRejectIdentifiersFromAnotherProfile() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        fixture.controller.state.withLock { $0.usesProfileProxySnapshots = true }
        try await fixture.startController()
        let nodes = try await fixture.store.automationProxyNodes()
        let original = try #require(nodes.first { $0.name == "A Node" })
        #expect(!fixture.store.isStarted)
        #expect(fixture.proxyCommands.isEmpty)

        await fixture.store.selectManagedProfile(fixture.profileB.id)
        let replacement = try await fixture.store.automationProxyNodes()
        #expect(replacement.contains { $0.name == "B Node" })
        #expect(!replacement.contains { $0.id == original.id })
        let pid = try fixture.corePID()
        do {
            try await fixture.store.selectProxyForAutomation(id: original.id)
            Issue.record("A node identifier from a different profile must be rejected.")
        } catch {
            #expect(!error.localizedDescription.isEmpty)
        }
        #expect(try fixture.corePID() == pid)
        #expect(fixture.store.selectedManagedProfileID == fixture.profileB.id)
        #expect(!fixture.store.isStarted)
        #expect(fixture.proxyCommands.isEmpty)
    }

    @Test func automationNodeSelectionChangesTheControllerWithoutEnablingVPN() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        fixture.controller.state.withLock { $0.selectedProxy = "Alpha" }
        try await fixture.startController()
        let nodes = try await fixture.store.automationProxyNodes()
        let beta = try #require(nodes.first { $0.name == "Beta" })

        try await fixture.store.selectProxyForAutomation(id: beta.id)

        #expect(fixture.controller.state.withLock { $0.selectedProxy } == "Beta")
        #expect(fixture.store.menuBarSelectedNodeName == "Beta")
        #expect(!fixture.store.isStarted)
        #expect(fixture.proxyCommands.isEmpty)
    }

    @Test func automationNodeSelectionRejectsAnUnappliedSuccessfulControllerResponse() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        fixture.controller.state.withLock { $0.selectedProxy = "Alpha" }
        try await fixture.startController()
        let nodes = try await fixture.store.automationProxyNodes()
        let beta = try #require(nodes.first { $0.name == "Beta" })
        fixture.controller.state.withLock { $0.ignoreProxySelection = true }

        do {
            try await fixture.store.selectProxyForAutomation(id: beta.id)
            Issue.record("HTTP 204 without applying the selected node must fail the automation action.")
        } catch {
            #expect(!error.localizedDescription.isEmpty)
        }

        #expect(fixture.controller.state.withLock { $0.selectedProxy } == "Alpha")
        #expect(fixture.store.menuBarSelectedNodeName == "Alpha")
        #expect(!fixture.store.isStarted)
        #expect(fixture.proxyCommands.isEmpty)
    }

    @Test func automationNodeSelectionCannotActivateAStagedTUNConnection() async throws {
        let helper = FakePrivilegedTUNRuntime()
        let fixture = try await RuntimeLifecycleFixture.make(privilegedTUN: helper)
        defer { fixture.cleanup() }
        fixture.controller.state.withLock { $0.selectedProxy = "Alpha" }
        try await fixture.startController()
        let nodes = try await fixture.store.automationProxyNodes()
        let beta = try #require(nodes.first { $0.name == "Beta" })
        let pid = try fixture.corePID()
        try await fixture.store.setTUNEnabledForAutomation(true)
        try #require(fixture.store.stagedTunEnabled == true)
        let proxyCommands = fixture.proxyCommands

        do {
            try await fixture.store.selectProxyForAutomation(id: beta.id)
            Issue.record("Changing a node must not start the staged privileged TUN connection.")
        } catch {
            #expect(!error.localizedDescription.isEmpty)
        }

        #expect(try fixture.corePID() == pid)
        #expect(!fixture.core.isPrivilegedRunning)
        #expect(helper.startCount == 0)
        #expect(fixture.store.isTunEnabled)
        #expect(fixture.store.stagedTunEnabled == true)
        #expect(!fixture.store.isStarted)
        #expect(!fixture.store.isSystemProxyEnabled)
        #expect(fixture.proxyCommands == proxyCommands)
        #expect(fixture.controller.state.withLock { $0.selectedProxy } == "Alpha")
    }

    @Test func automationNodeCatalogSurvivesRelaunchWithoutStartingTheCore() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        fixture.controller.state.withLock { $0.selectedProxy = "Alpha" }
        try await fixture.startController()
        let original = try await fixture.store.automationProxyNodes()
        try #require(!original.isEmpty)
        await fixture.store.shutdownRuntime()
        let commandsBeforeQuery = fixture.proxyCommands
        let relaunched = AppStore(
            coreService: MihomoCoreService(coreBinaryURL: nil, privilegedTUN: nil),
            profileRepository: fixture.repository,
            userDefaults: fixture.defaults,
            automaticallyMonitorsRuntime: false
        )
        defer { relaunched.shutdownForApplicationTermination() }

        let restored = try await relaunched.automationProxyNodes()

        #expect(restored == original)
        #expect(!relaunched.isCoreRunning)
        #expect(!relaunched.isStarted)
        #expect(fixture.proxyCommands == commandsBeforeQuery)
    }

    @Test func transientControllerFailureDoesNotRestartAWorkingRuntime() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        let pid = try fixture.corePID()
        fixture.controller.state.withLock { $0.versionFailuresRemaining = 1 }
        for _ in 0..<20 { await fixture.store.runtimeTick() }
        #expect(try fixture.corePID() == pid)
        #expect(fixture.store.isStarted)
    }

    @Test func unresponsiveControllerRecoversOnceThenReleasesProxyOnRepeatedFailure() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        await fixture.store.setOutboundMode(.global)
        let pid = try fixture.corePID()
        fixture.controller.state.withLock { $0.versionFailuresRemaining = 3 }
        for _ in 0..<30 { await fixture.store.runtimeTick() }
        #expect(try fixture.corePID() != pid)
        #expect(fixture.store.isStarted)
        #expect(fixture.store.selectedMode == .global)
        #expect(fixture.store.isSystemProxyEnabled)

        fixture.controller.state.withLock { $0.versionFailuresRemaining = 3 }
        for _ in 0..<30 { await fixture.store.runtimeTick() }
        #expect(!fixture.core.isProcessRunning)
        #expect(!fixture.store.isStarted)
        #expect(!fixture.store.isSystemProxyEnabled)
        #expect(fixture.store.lastErrorMessage?.contains("unresponsive after recovery") == true)
        #expect(fixture.proxyCommands.last == .restore(service: "Wi-Fi", snapshot: RuntimeLifecycleFixture.previousProxy))
    }

    @Test func failedProxySnapshotCaptureStopsTheNewRuntimeAndPreservesTheError() async throws {
        let fixture = try await RuntimeLifecycleFixture.make(captureFails: true)
        defer { fixture.cleanup() }

        await fixture.store.toggleRuntime(configPath: fixture.store.configPath)

        #expect(!fixture.core.isProcessRunning)
        #expect(!fixture.store.isStarted)
        #expect(!fixture.store.isCoreRunning)
        #expect(!fixture.store.isSystemProxyEnabled)
        #expect(fixture.proxyCommands.isEmpty)
        #expect(fixture.store.lastErrorMessage == "fixture: proxy capture unavailable")
        #expect(!fixture.store.isRuntimeTransitioning)
    }

    @Test func endedTrafficStreamsWaitBeforeReconnecting() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        fixture.controller.state.withLock { $0.endsTrafficStream = true }
        try await fixture.startVPN()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while fixture.controller.state.withLock({ $0.trafficRequestTimes.count }) < 2,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let times = fixture.controller.state.withLock { $0.trafficRequestTimes }
        try #require(times.count == 2)
        #expect(times[0].duration(to: times[1]) >= .milliseconds(300))
    }

    @Test func cancelledLatencyTestsDoNotFinishOrReportAFailure() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startController()
        fixture.prepareDelayedLatencyTests()
        let measurement = Task { await fixture.store.delayTestAll() }
        try await fixture.waitForLatencyRequest()
        measurement.cancel()
        await measurement.value
        #expect(!fixture.store.isLatencyTesting)
        #expect(fixture.store.latencyTestProgress.completed == 0)
        #expect(fixture.store.lastErrorMessage == nil)
    }

    @Test func profileChangesStopRemainingLatencyBatches() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startController()
        fixture.prepareDelayedLatencyTests()
        let measurement = Task { await fixture.store.delayTestAll() }
        try await fixture.waitForLatencyRequest()
        await fixture.store.selectManagedProfile(fixture.profileB.id)
        await measurement.value
        #expect(fixture.store.selectedManagedProfileID == fixture.profileB.id)
        #expect(fixture.controller.state.withLock { $0.delayRequestCount } <= LatencyTestPlan.maximumConcurrentFallbackTests)
        #expect(!fixture.store.isLatencyTesting)
        #expect(fixture.store.lastErrorMessage == nil)
    }

    @Test func subscriptionUpdatePreservesConnectionSettingsAndSkipsAnUnchangedRestart() async throws {
        let fixture = try await RuntimeLifecycleFixture.make(subscriptionURL: URL(string: "https://profiles.example.test/subscribe"))
        defer { fixture.cleanup() }
        let session = profileDownloadSession()
        defer { session.invalidateAndCancel() }
        let downloader = ManagedProfileDownloader(session: session)
        try await fixture.startVPN()
        await fixture.store.setOutboundMode(.global)
        await fixture.store.setTunEnabled(true)
        await fixture.store.applySystemProxy(enabled: false)
        let previousPID = try fixture.corePID()
        #expect(await fixture.store.updateManagedProfileSubscription(fixture.profileA.id, downloader: downloader))
        #expect(fixture.store.isStarted && fixture.store.isTunEnabled && !fixture.store.isSystemProxyEnabled)
        #expect(fixture.store.selectedMode == .global && fixture.controller.tunEnabled())
        let updatedPID = try fixture.corePID()
        #expect(previousPID != updatedPID)
        #expect(await fixture.store.updateManagedProfileSubscription(fixture.profileA.id, downloader: downloader))
        #expect(try fixture.corePID() == updatedPID)
    }

    @Test func failedSubscriptionActivationReconnectsUsingTheOriginalYAML() async throws {
        let fixture = try await RuntimeLifecycleFixture.make(subscriptionURL: URL(string: "https://profiles.example.test/subscribe"))
        defer { fixture.cleanup() }
        let session = profileDownloadSession()
        defer { session.invalidateAndCancel() }
        try await fixture.startVPN()
        let original = try Data(contentsOf: fixture.profileA.managedConfigURL)
        fixture.controller.state.withLock { $0.rejectTunAtPort = 7890 }
        #expect(!(await fixture.store.updateManagedProfileSubscription(
            fixture.profileA.id, downloader: ManagedProfileDownloader(session: session)
        )))
        #expect(fixture.store.lastErrorMessage?.contains("TUN rejected") == true)
        #expect(fixture.store.isStarted && fixture.store.isSystemProxyEnabled)
        #expect(fixture.store.httpPort == 41790)
        #expect(try Data(contentsOf: fixture.profileA.managedConfigURL) == original)
    }

    @Test func controllerOnlySubscriptionUpdateKeepsStagedTUNForNextConnect() async throws {
        let helper = FakePrivilegedTUNRuntime()
        let fixture = try await RuntimeLifecycleFixture.make(
            subscriptionURL: URL(string: "https://profiles.example.test/subscribe"), privilegedTUN: helper
        )
        defer { fixture.cleanup() }
        let session = profileDownloadSession()
        defer { session.invalidateAndCancel() }
        try await fixture.startController()
        await fixture.store.setTunEnabled(true)
        #expect(await fixture.store.updateManagedProfileSubscription(
            fixture.profileA.id, downloader: ManagedProfileDownloader(session: session)
        ))
        #expect(!fixture.store.isStarted && fixture.store.isCoreRunning)
        #expect(fixture.store.stagedTunEnabled == true && !fixture.core.isPrivilegedRunning)
        #expect(helper.startCount == 0 && fixture.proxyCommands.isEmpty)
    }

    @Test func switchingProfilesReplacesOnlyTheirProxySnapshotWithoutEnablingVPN() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        fixture.controller.state.withLock { $0.usesProfileProxySnapshots = true }
        try await fixture.startController()
        #expect(fixture.store.selectedProfileProxyGroups.map(\.name) == ["A Routes"])
        #expect(fixture.store.selectedProfileProxyGroups.flatMap(\.nodes).map(\.name) == ["A Node"])

        await fixture.store.selectManagedProfile(fixture.profileB.id)

        #expect(fixture.store.selectedProfileProxyGroups.map(\.name) == ["B Routes"])
        #expect(fixture.store.selectedProfileProxyGroups.flatMap(\.nodes).map(\.name) == ["B Node"])
        #expect(!fixture.store.isStarted)
        #expect(fixture.proxyCommands.isEmpty)
        try fixture.expectRuntimeMatchesSelectedProfile(mode: .direct, port: 42790)

        // A response that completes after selection changed cannot restore the old profile's nodes.
        fixture.store.applyProxyResponse(Data(#"{"proxies":{"Old Routes":{"type":"Selector","all":["Old Node"]}}}"#.utf8), profileID: fixture.profileA.id)
        #expect(fixture.store.selectedProfileProxyGroups.map(\.name) == ["B Routes"])

        await fixture.store.selectManagedProfile(fixture.profileA.id)
        #expect(fixture.store.selectedProfileProxyGroups.map(\.name) == ["A Routes"])
        #expect(!fixture.store.isStarted)
        #expect(fixture.proxyCommands.isEmpty)
    }

    @Test func coldProfileSelectionLoadsOnlyTheSelectedProfilesNodesOnRefresh() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        fixture.controller.state.withLock { $0.usesProfileProxySnapshots = true }
        await fixture.store.selectManagedProfile(fixture.profileB.id)
        #expect(fixture.store.selectedProfileProxyGroups.isEmpty)
        #expect(!fixture.core.isProcessRunning)

        await fixture.store.refreshProxies()

        #expect(fixture.store.selectedProfileProxyGroups.map(\.name) == ["B Routes"])
        #expect(fixture.store.selectedProfileProxyGroups.flatMap(\.nodes).map(\.name) == ["B Node"])
        #expect(!fixture.store.isStarted)
        #expect(fixture.proxyCommands.isEmpty)
    }

    @Test func deniedTUNApprovalKeepsExistingConnection() async throws {
        let helper = FakePrivilegedTUNRuntime()
        let fixture = try await RuntimeLifecycleFixture.make(privilegedTUN: helper)
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        let pid = try fixture.corePID()
        helper.rejectAuthorization = true
        await fixture.store.setTunEnabled(true)
        #expect(fixture.store.isStarted)
        #expect(!fixture.store.isTunEnabled)
        #expect(try fixture.corePID() == pid)
        #expect(helper.startCount == 0)
        #expect(fixture.store.lastErrorMessage?.contains("approval required") == true)
    }

    @Test func failedPrivilegedStartRestoresOrdinaryProxy() async throws {
        let helper = FakePrivilegedTUNRuntime()
        let fixture = try await RuntimeLifecycleFixture.make(privilegedTUN: helper)
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        helper.rejectStart = true
        await fixture.store.setTunEnabled(true)
        #expect(helper.startCount == 1)
        #expect(fixture.store.isStarted)
        #expect(!fixture.store.isTunEnabled)
        #expect(fixture.core.isProcessRunning)
        #expect(fixture.store.lastErrorMessage?.contains("privileged launch rejected") == true)
    }

    @Test func disablingTUNReturnsToUnprivilegedCore() async throws {
        let helper = FakePrivilegedTUNRuntime()
        let fixture = try await RuntimeLifecycleFixture.make(privilegedTUN: helper)
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        await fixture.store.setTunEnabled(true)
        #expect(fixture.store.isStarted)
        #expect(fixture.core.isPrivilegedRunning)
        #expect(fixture.store.isTunEnabled)
        await fixture.store.setTunEnabled(false)
        #expect(fixture.store.isStarted)
        #expect(!fixture.core.isPrivilegedRunning)
        #expect(!fixture.store.isTunEnabled)
        #expect(!helper.isRunning)
    }

    @Test func switchingProfilesWhileConnectedPreservesPrivilegedTUNAndSystemProxyState() async throws {
        let helper = FakePrivilegedTUNRuntime()
        let fixture = try await RuntimeLifecycleFixture.make(privilegedTUN: helper)
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        await fixture.store.setTunEnabled(true)
        #expect(fixture.store.isStarted)
        #expect(fixture.store.isTunEnabled)
        #expect(fixture.core.isPrivilegedRunning)
        #expect(helper.startCount == 1)

        await fixture.store.selectManagedProfile(fixture.profileB.id)

        #expect(fixture.store.selectedManagedProfileID == fixture.profileB.id)
        #expect(fixture.store.isStarted)
        #expect(fixture.store.isTunEnabled)
        #expect(fixture.core.isPrivilegedRunning)
        #expect(fixture.store.isSystemProxyEnabled)
        #expect(helper.startCount == 2)
        #expect(fixture.store.lastErrorMessage == nil)

        // Switching while running TUN-only (system proxy off) keeps both choices intact.
        await fixture.store.applySystemProxy(enabled: false)
        #expect(!fixture.store.isSystemProxyEnabled)
        await fixture.store.selectManagedProfile(fixture.profileA.id)

        #expect(fixture.store.selectedManagedProfileID == fixture.profileA.id)
        #expect(fixture.store.isStarted)
        #expect(fixture.store.isTunEnabled)
        #expect(fixture.core.isPrivilegedRunning)
        #expect(!fixture.store.isSystemProxyEnabled)
        #expect(helper.startCount == 3)
        #expect(fixture.store.lastErrorMessage == nil)
    }

    @Test func outboundModeSurvivesPauseAndUnexpectedExit() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        await fixture.store.setOutboundMode(.global)
        #expect(fixture.store.selectedMode == .global)
        await fixture.store.toggleRuntime(configPath: fixture.store.configPath)
        try await fixture.startVPN()
        #expect(fixture.store.selectedMode == .global)

        #expect(Darwin.kill(try fixture.corePID(), SIGKILL) == 0)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while fixture.store.isCoreRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await fixture.startVPN()
        #expect(fixture.store.selectedMode == .global)
    }

    @Test func acceptedNodeChangeSurvivesFailureToCloseOldConnections() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        fixture.controller.state.withLock {
            $0.selectedProxy = "Alpha"
            $0.rejectCloseConnections = true
        }
        try await fixture.startController()
        await fixture.store.selectProxyRemote(groupName: "Routes", nodeName: "Beta")
        #expect(fixture.controller.state.withLock { $0.selectedProxy } == "Beta")
        #expect(fixture.store.menuBarSelectedNodeName == "Beta")
        #expect(fixture.store.lastErrorMessage?.contains("Close rejected") == true)
    }

    @Test func importingWhileConnectedAppliesTheSelectedProfile() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        let previousPID = try fixture.corePID()

        await fixture.store.importManagedProfile(from: fixture.sourceB)

        #expect(fixture.store.selectedProfile == "B")
        #expect(fixture.store.selectedManagedProfileID != fixture.profileA.id)
        try fixture.expectRuntimeMatchesSelectedProfile(mode: .direct, port: 42790)
        #expect(try fixture.corePID() != previousPID)
        #expect(fixture.store.isStarted)
        #expect(fixture.store.lastErrorMessage == nil)
        #expect(fixture.proxyCommands.last == .enable(
            service: "Wi-Fi", host: "127.0.0.1", httpPort: 42790, socksPort: 42790
        ))
    }

    @Test func deletingCurrentProfileSwitchesTheRunningCoreToItsReplacement() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        let previousPID = try fixture.corePID()

        await fixture.store.removeManagedProfile(fixture.profileA.id)

        #expect(fixture.store.selectedManagedProfileID == fixture.profileB.id)
        #expect(!FileManager.default.fileExists(atPath: fixture.profileA.managedConfigURL.path))
        #expect(try fixture.corePID() != previousPID)
        try fixture.expectRuntimeMatchesSelectedProfile(mode: .direct, port: 42790)
        #expect(fixture.store.isStarted)
        #expect(fixture.store.lastErrorMessage == nil)
    }

    @Test func deletingAnInactiveProfileKeepsAllocatedRuntimePorts() async throws {
        let fixture = try await RuntimeLifecycleFixture.make(occupyPreferredPorts: true)
        defer { fixture.cleanup() }
        try await fixture.startController()
        let previousPID = try fixture.corePID()
        let previousConfig = try Data(contentsOf: fixture.repository.runtimeConfigURL)
        let previousController = fixture.store.controllerURL
        #expect(fixture.store.httpPort == 41791)

        await fixture.store.removeManagedProfile(fixture.profileB.id)

        #expect(fixture.store.selectedManagedProfileID == fixture.profileA.id)
        #expect(fixture.store.httpPort == 41791)
        #expect(fixture.store.controllerURL == previousController)
        #expect(try fixture.corePID() == previousPID)
        #expect(try Data(contentsOf: fixture.repository.runtimeConfigURL) == previousConfig)
        #expect(!fixture.store.isStarted)
    }

    @Test func deletingTheLastProfileStopsAndRemovesItsRuntimeConfiguration() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        await fixture.store.removeManagedProfile(fixture.profileB.id)
        try await fixture.startVPN()

        await fixture.store.removeManagedProfile(fixture.profileA.id)

        #expect(fixture.store.managedProfiles.isEmpty)
        #expect(fixture.store.selectedManagedProfileID == nil)
        #expect(!fixture.store.isStarted)
        #expect(!fixture.core.isProcessRunning)
        #expect(!fixture.store.isSystemProxyEnabled)
        #expect(!FileManager.default.fileExists(atPath: fixture.repository.runtimeConfigURL.path))
        #expect(fixture.proxyCommands.last == .restore(
            service: "Wi-Fi", snapshot: RuntimeLifecycleFixture.previousProxy
        ))
        await fixture.store.refreshProxies()
        #expect(!fixture.core.isProcessRunning)
        #expect(fixture.store.lastErrorMessage != nil)
    }

    @Test func failedProfileSwitchPreservesTheStartupError() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        try fixture.rejectStartup()

        await fixture.store.selectManagedProfile(fixture.profileB.id)

        #expect(!fixture.store.isStarted)
        #expect(!fixture.core.isProcessRunning)
        #expect(!fixture.store.isSystemProxyEnabled)
        #expect(fixture.store.coreStatus.failureMessage == "fixture: selected profile cannot start")
        #expect(fixture.store.lastErrorMessage == "fixture: selected profile cannot start")
        #expect(!fixture.store.isRuntimeTransitioning)
    }

    @Test func rejectedRoutingAdditionKeepsTheCurrentConnectionAndSavedRules() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        fixture.store.connections = [ConnectionEntry(
            remoteID: "existing-connection", host: "example.net", rule: "MATCH",
            chain: "DIRECT", traffic: .init(uploadBytes: 1_000, downloadBytes: 2_000)
        )]
        let previousPID = try fixture.corePID()
        let previousConfig = try Data(contentsOf: fixture.repository.runtimeConfigURL)
        let previousController = fixture.store.controllerURL
        let previousConnections = fixture.store.connections
        let previousCommands = fixture.proxyCommands
        let previousValidationCount = try fixture.validationCount()
        let rules = RoutingOverrideRepository(rootURL: fixture.repository.rootURL)
        let previousRules = try rules.overrides(profileID: fixture.profileA.id)
        try fixture.rejectStartup()

        await fixture.store.addRoutingOverride(input: "example.com", policy: .direct)

        #expect(fixture.store.isStarted)
        #expect(fixture.store.isCoreRunning)
        #expect(fixture.store.isSystemProxyEnabled)
        #expect(try fixture.corePID() == previousPID)
        #expect(try Data(contentsOf: fixture.repository.runtimeConfigURL) == previousConfig)
        #expect(fixture.store.controllerURL == previousController)
        #expect(fixture.store.connections == previousConnections)
        #expect(fixture.proxyCommands == previousCommands)
        #expect(fixture.store.routingOverrides == previousRules)
        #expect(try rules.overrides(profileID: fixture.profileA.id) == previousRules)
        #expect(try fixture.validationCount() == previousValidationCount + 1)
        #expect(fixture.store.lastErrorMessage == "fixture: selected profile cannot start")
        #expect(!fixture.store.isRuntimeTransitioning)
    }

    @Test func rejectedRoutingRemovalKeepsTheRunningControllerAndSavedRule() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        await fixture.store.addRoutingOverride(input: "example.com", policy: .direct)
        try #require(fixture.store.lastErrorMessage == nil)
        try await fixture.startController()
        let previousPID = try fixture.corePID()
        let previousConfig = try Data(contentsOf: fixture.repository.runtimeConfigURL)
        let previousRules = fixture.store.routingOverrides
        let rules = RoutingOverrideRepository(rootURL: fixture.repository.rootURL)
        let previousValidationCount = try fixture.validationCount()
        try fixture.rejectStartup()

        await fixture.store.removeRoutingOverride(domain: "example.com")

        #expect(fixture.store.isCoreRunning)
        #expect(!fixture.store.isStarted)
        #expect(try fixture.corePID() == previousPID)
        #expect(try Data(contentsOf: fixture.repository.runtimeConfigURL) == previousConfig)
        #expect(fixture.store.routingOverrides == previousRules)
        #expect(try rules.overrides(profileID: fixture.profileA.id) == previousRules)
        #expect(try fixture.validationCount() == previousValidationCount + 1)
        #expect(fixture.proxyCommands.isEmpty)
        #expect(fixture.store.lastErrorMessage == "fixture: selected profile cannot start")
        #expect(!fixture.store.isRuntimeTransitioning)
    }

    @Test func failedReplacementDoesNotDeleteTheOriginalProfile() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startController()
        try fixture.rejectStartup()

        await fixture.store.removeManagedProfile(fixture.profileA.id)

        #expect(FileManager.default.fileExists(atPath: fixture.profileA.managedConfigURL.path))
        #expect(fixture.store.managedProfiles.count == 2)
        #expect(fixture.store.lastErrorMessage == "fixture: selected profile cannot start")
        #expect(!fixture.store.isStarted)
    }

    @Test func concurrentImportsAreQueuedWithoutDroppingFiles() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        let first = Task { await fixture.store.importManagedProfile(from: fixture.sourceB) }
        let second = Task { await fixture.store.importManagedProfile(from: fixture.sourceB) }
        await first.value
        await second.value

        #expect(fixture.store.managedProfiles.count == 4)
        #expect(try fixture.repository.loadProfiles().count == 4)
        #expect(!fixture.store.isRuntimeTransitioning)
        #expect(fixture.store.lastErrorMessage == nil)
    }

    @Test func tunChoiceSurvivesControllerPreparationAndAppliesOnVPNStart() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        await fixture.store.setTunEnabled(true)

        try await fixture.startController()
        await fixture.store.refreshRuntimeConfiguration()

        #expect(fixture.store.isTunEnabled)
        #expect(fixture.store.stagedTunEnabled == true)
        #expect(!fixture.controller.tunEnabled())
        try await fixture.startVPN()
        #expect(fixture.store.isTunEnabled)
        #expect(fixture.store.stagedTunEnabled == nil)
        #expect(fixture.controller.tunEnabled())
        #expect(fixture.controller.tunPatches() == [true])
        #expect(try MihomoConfigurationInspector.inspect(url: fixture.profileA.managedConfigURL).tunEnabled == false)
    }

    @Test func controllerOnlyTunChoiceIsPreservedUntilVPNStarts() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startController()

        await fixture.store.setTunEnabled(true)
        await fixture.store.refreshRuntimeConfiguration()

        #expect(fixture.store.isTunEnabled)
        #expect(fixture.store.stagedTunEnabled == true)
        #expect(fixture.controller.tunPatches().isEmpty)
        try await fixture.startVPN()
        #expect(fixture.controller.tunEnabled())
        #expect(fixture.store.stagedTunEnabled == nil)
    }

    @Test func activeTunFailureRestoresTheConfirmedChoice() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        fixture.controller.state.withLock { $0.rejectTun = true }

        await fixture.store.setTunEnabled(true)

        #expect(!fixture.store.isTunEnabled)
        #expect(!fixture.controller.tunEnabled())
        #expect(fixture.store.lastErrorMessage != nil)
        #expect(!fixture.store.isRuntimeTransitioning)
    }

    @Test func unconfirmedTunChangePreventsVPNActivationAndCanBeRetried() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        await fixture.store.setTunEnabled(true)
        fixture.controller.state.withLock { $0.ignoreTun = true }

        await fixture.store.toggleRuntime(configPath: fixture.store.configPath)

        #expect(!fixture.store.isStarted)
        #expect(fixture.store.stagedTunEnabled == true)
        #expect(fixture.store.lastErrorMessage == "Mihomo did not enable TUN.")
        #expect(fixture.proxyCommands.isEmpty)

        fixture.controller.state.withLock { $0.ignoreTun = false }
        try await fixture.startVPN()
        #expect(fixture.controller.tunEnabled())
        #expect(fixture.store.lastErrorMessage == nil)
    }

    @Test func tunChoiceSurvivesPauseAndCoreRestart() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        await fixture.store.setTunEnabled(true)
        try await fixture.startVPN()
        await fixture.store.toggleRuntime(configPath: fixture.store.configPath)
        #expect(!fixture.store.isStarted)

        try await fixture.startVPN()
        #expect(fixture.controller.tunEnabled())
        let previousPID = try fixture.corePID()
        await fixture.store.restartCore()

        #expect(fixture.store.isStarted)
        #expect(fixture.store.isTunEnabled)
        #expect(fixture.controller.tunEnabled())
        #expect(try fixture.corePID() != previousPID)
        #expect(fixture.store.lastErrorMessage == nil)
        #expect(!fixture.store.isRuntimeTransitioning)
    }

    @Test func controllerExitUpdatesStatusWithoutAWindowTick() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startController()

        #expect(Darwin.kill(try fixture.corePID(), SIGKILL) == 0)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while fixture.store.isCoreRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(!fixture.core.isProcessRunning)
        #expect(!fixture.store.isCoreRunning)
        #expect(fixture.store.coreStatus.failureMessage != nil)
        #expect(fixture.store.lastErrorMessage != nil)
    }

    @Test func runtimeTickDetectsAStoppedControllerWhileVPNIsOff() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startController()
        fixture.core.stopImmediately()

        await fixture.store.runtimeTick()

        #expect(!fixture.store.isCoreRunning)
        #expect(!fixture.store.isStarted)
        #expect(fixture.store.coreStatus.failureMessage != nil)
    }

    @Test func rapidStartClicksDoNotRepeatAFailedStartup() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try fixture.rejectStartup()

        let first = Task { await fixture.store.toggleRuntime(configPath: fixture.store.configPath) }
        let second = Task { await fixture.store.toggleRuntime(configPath: fixture.store.configPath) }
        await first.value
        await second.value

        #expect(try fixture.validationCount() == 1)
        #expect(!fixture.store.isRuntimeTransitioning)
        #expect(fixture.store.lastErrorMessage == "fixture: selected profile cannot start")
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("reject"))
        try await fixture.startVPN()
        #expect(try fixture.validationCount() == 2)
    }

    @Test func backgroundRefreshAndStartShareOneControllerLaunch() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        let start = Task { await fixture.store.toggleRuntime(configPath: fixture.store.configPath) }
        let refresh = Task { await fixture.store.refreshProxies() }
        await start.value
        await refresh.value

        #expect(fixture.store.isStarted)
        #expect(fixture.core.isProcessRunning)
        #expect(try fixture.validationCount() == 1)
        #expect(!fixture.store.isRuntimeTransitioning)
    }

    @Test func hiddenWindowAndNonConnectionTabsPauseBackgroundTelemetryPolling() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        #expect(fixture.store.isTrafficStreamActive)

        // Hiding the main window stops the live traffic stream and skips /connections & /configs polls,
        // while keeping periodic /version health checks intact.
        fixture.store.setMainWindowVisible(false)
        #expect(!fixture.store.isTrafficStreamActive)
        fixture.controller.state.withLock {
            $0.connectionsRequestCount = 0
            $0.configsGetRequestCount = 0
            $0.versionRequestCount = 0
        }
        for _ in 0..<20 { await fixture.store.runtimeTick() }
        let hiddenCounts = fixture.controller.state.withLock {
            ($0.connectionsRequestCount, $0.configsGetRequestCount, $0.versionRequestCount)
        }
        #expect(hiddenCounts.0 == 0)
        #expect(hiddenCounts.1 == 0)
        #expect(hiddenCounts.2 == 2)

        // Restoring visibility on a non-dashboard/non-connections tab keeps traffic stream & /connections paused.
        fixture.store.selectedSection = .proxies
        fixture.store.setMainWindowVisible(true)
        #expect(!fixture.store.isTrafficStreamActive)
        fixture.controller.state.withLock { $0.connectionsRequestCount = 0 }
        for _ in 0..<12 { await fixture.store.runtimeTick() }
        #expect(fixture.controller.state.withLock { $0.connectionsRequestCount } == 0)

        // Switching to Connections polls /connections every 4 ticks.
        fixture.store.selectedSection = .connections
        fixture.controller.state.withLock { $0.connectionsRequestCount = 0 }
        for _ in 0..<4 { await fixture.store.runtimeTick() }
        #expect(fixture.controller.state.withLock { $0.connectionsRequestCount } >= 1)

        // Switching back to Dashboard resumes the live traffic stream.
        fixture.store.selectedSection = .dashboard
        #expect(fixture.store.isTrafficStreamActive)
    }

    @Test func restartCoreTunToggleAndRoutingUpdatesPreserveDisabledSystemProxy() async throws {
        let helper = FakePrivilegedTUNRuntime()
        let fixture = try await RuntimeLifecycleFixture.make(privilegedTUN: helper)
        defer { fixture.cleanup() }
        try await fixture.startVPN()
        await fixture.store.setTunEnabled(true)
        await fixture.store.applySystemProxy(enabled: false)
        try #require(fixture.store.isStarted)
        try #require(fixture.store.isTunEnabled)
        try #require(!fixture.store.isSystemProxyEnabled)

        await fixture.store.restartCore()
        #expect(fixture.store.isStarted)
        #expect(fixture.store.isTunEnabled)
        #expect(!fixture.store.isSystemProxyEnabled)

        await fixture.store.addRoutingOverride(input: "example.org", policy: .direct)
        #expect(fixture.store.lastErrorMessage == nil)
        #expect(fixture.store.isStarted)
        #expect(fixture.store.isTunEnabled)
        #expect(!fixture.store.isSystemProxyEnabled)

        await fixture.store.setTunEnabled(false)
        #expect(fixture.store.isStarted)
        #expect(!fixture.store.isTunEnabled)
        #expect(!fixture.store.isSystemProxyEnabled)

        await fixture.store.setTunEnabled(true)
        #expect(fixture.store.isStarted)
        #expect(fixture.store.isTunEnabled)
        #expect(!fixture.store.isSystemProxyEnabled)
    }

    @Test func routingOverrideHotReloadsWithoutRestartingNonTUNCore() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        fixture.controller.state.withLock { $0.supportsHotReload = true }
        try await fixture.startVPN()
        await fixture.store.setOutboundMode(.global)
        let previousPID = try fixture.corePID()

        await fixture.store.addRoutingOverride(input: "example.org", policy: .direct)

        #expect(fixture.store.lastErrorMessage == nil)
        #expect(fixture.controller.state.withLock { $0.reloadConfigRequestCount } == 1)
        #expect(try fixture.corePID() == previousPID)
        #expect(fixture.store.isStarted)
        #expect(fixture.store.selectedMode == .global)
        let runtimeYAML = try String(contentsOf: fixture.repository.runtimeConfigURL, encoding: .utf8)
        #expect(runtimeYAML.contains("DOMAIN-SUFFIX,example.org,DIRECT"))
    }

    @Test func selectingProxyPreservesDirectConnectionsAndClosesOnlyAffectedProxyConnections() async throws {
        let fixture = try await RuntimeLifecycleFixture.make()
        defer { fixture.cleanup() }
        fixture.controller.state.withLock {
            $0.selectedProxy = "Alpha"
            $0.activeConnectionsData = Data(#"""
            {"connections":[
              {"id":"direct-1","metadata":{"host":"bilibili.com","destinationPort":"443"},"upload":100,"download":200,"chains":["DIRECT"],"rule":"GEOSITE","rulePayload":"cn"},
              {"id":"proxy-1","metadata":{"host":"google.com","destinationPort":"443"},"upload":300,"download":400,"chains":["Routes","Alpha"],"rule":"MATCH"}
            ],"uploadTotal":400,"downloadTotal":600}
            """#.utf8)
        }
        try await fixture.startVPN()

        await fixture.store.selectProxyRemote(groupName: "Routes", nodeName: "Beta")

        #expect(fixture.store.lastErrorMessage == nil)
        #expect(fixture.controller.state.withLock { $0.closeAllConnectionsRequestCount } == 0)
        #expect(fixture.controller.state.withLock { $0.closedConnectionIDs } == ["proxy-1"])
    }

    @Test func startupAndUnifiedDelaySettingsPersistAndUseLaunchAtLoginManager() async throws {
        let manager = FakeLaunchAtLoginManager()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("startup-prefs-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "nexora.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            profileRepository: ManagedProfileRepository(rootURL: directory),
            launchAtLoginManager: manager,
            userDefaults: defaults,
            automaticallyMonitorsRuntime: false
        )
        #expect(!store.launchAtLogin)
        #expect(!store.autoConnectOnLaunch)
        #expect(!store.unifiedDelay)

        store.setLaunchAtLogin(true)
        store.autoConnectOnLaunch = true
        store.unifiedDelay = true

        #expect(store.launchAtLogin)
        #expect(manager.isEnabled)
        #expect(defaults.bool(forKey: "autoConnectOnLaunch"))
        #expect(defaults.bool(forKey: "unifiedDelay"))

        try manager.setEnabled(false)
        store.refreshLaunchAtLoginStatus()
        #expect(!store.launchAtLogin)
    }
}

private final class FakeLaunchAtLoginManager: LaunchAtLoginManaging, @unchecked Sendable {
    private let state = Mutex(false)
    var isEnabled: Bool { state.withLock { $0 } }
    func setEnabled(_ enabled: Bool) throws { state.withLock { $0 = enabled } }
}

@MainActor
private struct RuntimeLifecycleFixture {
    let directory: URL
    let repository: ManagedProfileRepository
    let profileA: ManagedProfile
    let profileB: ManagedProfile
    let sourceB: URL
    let store: AppStore
    let core: MihomoCoreService
    let controller: RuntimeControllerFixture
    let session: URLSession
    let defaults: UserDefaults
    let identifier: String

    var proxyCommands: [SystemProxyCommand] {
        controller.state.withLock { $0.proxyCommands }
    }

    static let previousProxy = SystemProxySnapshot(
        web: .init(enabled: false, host: "previous-proxy", port: 8888),
        secureWeb: .init(enabled: false, host: "previous-proxy", port: 8888),
        socks: .init(enabled: false, host: "previous-proxy", port: 8888)
    )

    static func make(
        subscriptionURL: URL? = nil,
        occupyPreferredPorts: Bool = false,
        privilegedTUN: (any PrivilegedTUNRuntime)? = nil,
        captureFails: Bool = false,
        restoreFailuresRemaining: Int = 0,
        ignoresProxyRestore: Bool = false,
        automaticallyMonitorsRuntime: Bool = false,
        systemProxy: SystemProxyService? = nil
    ) async throws -> RuntimeLifecycleFixture {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(identifier)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = directory.appendingPathComponent("fake-mihomo")
        try """
        #!/bin/sh
        fixture_dir="$(dirname "$0")"
        if [ "$1" = "-t" ]; then
          echo attempt >> "$fixture_dir/validations"
          if [ -f "$fixture_dir/delay-start" ]; then
            /bin/sleep 0.2
          fi
          if [ -f "$fixture_dir/reject" ]; then
            /bin/sleep 0.2
            echo 'fixture: selected profile cannot start' >&2
            exit 1
          fi
          exit 0
        fi
        exec /bin/sleep 60
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let fakeCurl = directory.appendingPathComponent("fake-curl")
        try """
        #!/bin/sh
        echo '{"success":true,"ip":"192.0.2.10","country_code":"US","country":"Fixture"}'
        """.write(to: fakeCurl, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCurl.path)
        try Data("fixture".utf8).write(to: directory.appendingPathComponent("geoip.dat"))
        try Data("fixture".utf8).write(to: directory.appendingPathComponent("geosite.dat"))
        let sourceA = directory.appendingPathComponent("A.yaml")
        let sourceB = directory.appendingPathComponent("B.yaml")
        try yaml(mode: "rule", port: 41790, controller: 41990)
            .write(to: sourceA, atomically: true, encoding: .utf8)
        try yaml(mode: "direct", port: 42790, controller: 42990)
            .write(to: sourceB, atomically: true, encoding: .utf8)
        let repository = ManagedProfileRepository(rootURL: directory.appendingPathComponent("Managed"))
        let profileA = try await repository.importProfile(from: sourceA, subscriptionURL: subscriptionURL) { _ in .success }
        let profileB = try await repository.importProfile(from: sourceB) { _ in .success }
        try repository.select(profileA.id)
        let controller = RuntimeControllerFixture(runtimeURL: repository.runtimeConfigURL)
        if let helper = privilegedTUN as? FakePrivilegedTUNRuntime {
            helper.onRunningChange = { running in controller.state.withLock { $0.privilegedRunning = running } }
        }
        RuntimeLifecycleURLProtocol.fixtures.withLock { $0[identifier] = controller }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RuntimeLifecycleURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Nexora-Test-Fixture": identifier]
        let session = URLSession(configuration: configuration)
        let core = MihomoCoreService(coreBinaryURL: executable, privilegedTUN: privilegedTUN)
        let defaults = try #require(UserDefaults(suiteName: identifier))
        let previousProxy = previousProxy
        let currentProxy = Mutex(previousProxy)
        let restoreFailures = Mutex(restoreFailuresRemaining)
        let store = AppStore(
            coreService: core,
            apiService: MihomoAPIService(
                requestBuilder: MihomoAPIRequest(baseURL: URL(string: "http://127.0.0.1:41990")!),
                session: session
            ),
            systemProxyService: systemProxy ?? SystemProxyService(
                capture: { _ in
                    if captureFails {
                        throw NSError(
                            domain: "NexoraRuntimeLifecycleFixture", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "fixture: proxy capture unavailable"]
                        )
                    }
                    return currentProxy.withLock { $0 }
                },
                apply: { command in
                    controller.state.withLock { $0.proxyCommands.append(command) }
                    if command.continuesAfterFailure {
                        if restoreFailures.withLock({ remaining in
                            guard remaining > 0 else { return false }
                            remaining -= 1
                            return true
                        }) {
                            throw SystemProxyError.commandFailed(["fixture: restore failed"])
                        }
                        if !ignoresProxyRestore { currentProxy.withLock { $0 = previousProxy } }
                    } else {
                        let web = command.steps[0].arguments
                        let socks = command.steps[2].arguments
                        currentProxy.withLock {
                            $0 = SystemProxySnapshot(
                                web: .init(enabled: true, host: web[2], port: Int(web[3])!),
                                secureWeb: .init(enabled: true, host: web[2], port: Int(web[3])!),
                                socks: .init(enabled: true, host: socks[2], port: Int(socks[3])!)
                            )
                        }
                    }
                }
            ),
            profileRepository: repository,
            runtimeConfigurationPreparer: RuntimeConfigurationPreparer(
                geoDataSourceURL: directory,
                portAllocator: RuntimePortAllocator(
                    isTCPPortAvailable: { _, port in
                        !occupyPreferredPorts || ![41790, 41990, 42790, 42990].contains(port)
                    },
                    isUDPPortAvailable: { _, _ in true }
                )
            ),
            networkIdentityService: NetworkIdentityService(
                ipv4Endpoint: URL(string: "fixture-only://identity")!,
                directFetcher: DirectNetworkIdentityFetcher(executableURL: fakeCurl),
                systemTunnelDetector: { false }
            ),
            userDefaults: defaults,
            automaticallyMonitorsRuntime: automaticallyMonitorsRuntime
        )
        if systemProxy == nil { store.networkService = "Wi-Fi" }
        return RuntimeLifecycleFixture(
            directory: directory, repository: repository, profileA: profileA, profileB: profileB,
            sourceB: sourceB, store: store, core: core, controller: controller,
            session: session, defaults: defaults, identifier: identifier
        )
    }

    static func yaml(mode: String, port: Int, controller: Int) -> String {
        """
        mixed-port: \(port)
        external-controller: 127.0.0.1:\(controller)
        mode: \(mode)
        tun:
          enable: false
        proxies: []
        proxy-groups: []
        rules:
          - MATCH,DIRECT
        """
    }

    func startController() async throws {
        await store.refreshProxies()
        try #require(core.isProcessRunning)
        try #require(store.isCoreRunning)
        try #require(!store.isStarted)
        try #require(store.lastErrorMessage == nil)
    }

    func prepareDelayedLatencyTests() {
        controller.state.withLock { $0.latencyResponseDelay = 0.3 }
        store.proxyGroups = [ProxyGroup(
            name: "Routes", policy: "Selector", kind: .selector,
            nodes: (0..<40).map {
                ProxyNode(name: "Node \($0)", region: "Proxy", latency: nil, isSelected: $0 == 0)
            }
        )]
    }

    func waitForLatencyRequest() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while controller.state.withLock({ $0.delayRequestCount }) == 0,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(controller.state.withLock { $0.delayRequestCount } > 0)
    }

    func startVPN() async throws {
        await store.toggleRuntime(configPath: store.configPath)
        try #require(store.isStarted, "\(store.lastErrorMessage ?? "VPN did not start")")
        try #require(store.isSystemProxyEnabled)
        try #require(core.isProcessRunning)
        try #require(store.lastErrorMessage == nil)
    }

    func corePID() throws -> pid_t {
        let pidFile = repository.runtimeDirectoryURL.appendingPathComponent("mihomo.pid")
        let pid = try String(contentsOf: pidFile, encoding: .utf8).split(separator: "\n").first
        return try #require(pid.flatMap { pid_t($0) })
    }

    func validationCount() throws -> Int {
        try String(contentsOf: directory.appendingPathComponent("validations"), encoding: .utf8)
            .split(separator: "\n").count
    }

    func rejectStartup() throws {
        try Data().write(to: directory.appendingPathComponent("reject"))
    }

    func expectRuntimeMatchesSelectedProfile(mode: OutboundMode, port: Int) throws {
        let runtime = try MihomoConfigurationInspector.inspect(url: repository.runtimeConfigURL)
        #expect(runtime.mode == mode)
        #expect(runtime.httpPort == port)
        #expect(store.selectedMode == mode)
        #expect(store.httpPort == port)
        #expect(store.controllerURL.port == runtime.controllerPort)
        #expect(core.isProcessRunning)
    }

    func cleanup() {
        store.shutdownForApplicationTermination()
        core.stopImmediately()
        session.invalidateAndCancel()
        _ = RuntimeLifecycleURLProtocol.fixtures.withLock { $0.removeValue(forKey: identifier) }
        defaults.removePersistentDomain(forName: identifier)
        try? FileManager.default.removeItem(at: directory)
    }
}

private final class RuntimeControllerFixture: Sendable {
    struct State: Sendable {
        var versionFailuresRemaining = 0
        var versionFailuresAfterRestart = 0
        var versionRequestCount = 0
        var configsGetRequestCount = 0
        var connectionsRequestCount = 0
        var closeAllConnectionsRequestCount = 0
        var closedConnectionIDs: [String] = []
        var activeConnectionsData: Data?
        var reloadConfigRequestCount = 0
        var supportsHotReload = false
        var restartRequestCount = 0
        var rejectRestart = false
        var endsTrafficStream = false
        var trafficRequestTimes: [ContinuousClock.Instant] = []
        var delayRequestCount = 0
        var latencyResponseDelay: TimeInterval = 0
        var privilegedRunning = false
        var proxyCommands: [SystemProxyCommand] = []
        var tunByProcess: [String: Bool] = [:]
        var modeByProcess: [String: String] = [:]
        var tunRequests: [Bool] = []
        var rejectTunAtPort: Int?
        var rejectTun = false
        var ignoreTun = false
        var selectedProxy: String?
        var ignoreProxySelection = false
        var rejectCloseConnections = false
        var usesProfileProxySnapshots = false
    }

    let state = Mutex(State())
    let runtimeURL: URL

    init(runtimeURL: URL) {
        self.runtimeURL = runtimeURL
    }

    private var processKey: String {
        if state.withLock({ $0.privilegedRunning }) { return "privileged-session" }
        return (try? String(
            contentsOf: runtimeURL.deletingLastPathComponent().appendingPathComponent("mihomo.pid"),
            encoding: .utf8
        )) ?? "stopped"
    }

    func tunEnabled() -> Bool {
        let key = processKey
        return state.withLock { $0.tunByProcess[key] }
            ?? (try? MihomoConfigurationInspector.inspect(url: runtimeURL).tunEnabled) ?? false
    }

    func tunPatches() -> [Bool] {
        state.withLock { $0.tunRequests }
    }

    private func jsonBody(_ request: URLRequest) throws -> [String: Any] {
        let body: Data
        if let data = request.httpBody {
            body = data
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            body = data
        } else {
            body = Data("{}".utf8)
        }
        return try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:]
    }

    func response(for request: URLRequest) throws -> (Int, Data) {
        let key = processKey
        let config = try MihomoConfigurationInspector.inspect(url: runtimeURL)
        guard request.url?.port == config.controllerPort, key != "stopped" else {
            return (503, Data(#"{"message":"Controller unavailable"}"#.utf8))
        }
        let path = request.url?.path
        if path == "/version", state.withLock({ state in
            guard state.versionFailuresRemaining > 0 else { return false }
            state.versionFailuresRemaining -= 1
            return true
        }) {
            return (503, Data(#"{"message":"Fixture controller unresponsive"}"#.utf8))
        }
        if request.httpMethod == "PUT", path == "/proxies/Routes" {
            let node = try jsonBody(request)["name"] as? String
            state.withLock {
                if !$0.ignoreProxySelection { $0.selectedProxy = node }
            }
            return (204, Data())
        }
        if request.httpMethod == "DELETE", path == "/connections" {
            let rejected = state.withLock { state in
                state.closeAllConnectionsRequestCount += 1
                return state.rejectCloseConnections
            }
            return rejected
                ? (500, Data(#"{"message":"Close rejected"}"#.utf8))
                : (204, Data())
        }
        if request.httpMethod == "DELETE", let path, path.hasPrefix("/connections/") {
            let id = String(path.dropFirst("/connections/".count))
            let rejected = state.withLock { state in
                state.closedConnectionIDs.append(id)
                return state.rejectCloseConnections
            }
            return rejected
                ? (500, Data(#"{"message":"Close rejected"}"#.utf8))
                : (204, Data())
        }
        if request.httpMethod == "PUT", path == "/configs" {
            let supports = state.withLock { state -> Bool in
                state.reloadConfigRequestCount += 1
                if state.supportsHotReload {
                    state.modeByProcess.removeValue(forKey: key)
                    return true
                }
                return false
            }
            return supports
                ? (204, Data())
                : (405, Data(#"{"message":"Not supported"}"#.utf8))
        }
        if request.httpMethod == "POST", path == "/restart" {
            let rejected = state.withLock { state in
                state.restartRequestCount += 1
                if state.rejectRestart { return true }
                // Mirror Mihomo's in-place restart: runtime-only patches revert to config defaults.
                state.modeByProcess.removeValue(forKey: key)
                state.tunByProcess.removeValue(forKey: key)
                if state.selectedProxy != nil {
                    state.selectedProxy = "Alpha"
                }
                if state.versionFailuresAfterRestart > 0 {
                    state.versionFailuresRemaining += state.versionFailuresAfterRestart
                    state.versionFailuresAfterRestart = 0
                }
                return false
            }
            return rejected
                ? (500, Data(#"{"message":"Restart rejected"}"#.utf8))
                : (200, Data(#"{"status":"ok"}"#.utf8))
        }
        if request.httpMethod == "PATCH", path == "/configs" {
            let values = try jsonBody(request)
            let tun = (values["tun"] as? [String: Any])?["enable"] as? Bool
            let mode = values["mode"] as? String
            let rejected = state.withLock { state in
                if let tun {
                    state.tunRequests.append(tun)
                    if state.rejectTun || state.rejectTunAtPort == config.httpPort { return true }
                    if !state.ignoreTun { state.tunByProcess[key] = tun }
                }
                if let mode { state.modeByProcess[key] = mode }
                return false
            }
            return rejected
                ? (500, Data(#"{"message":"TUN rejected"}"#.utf8))
                : (204, Data())
        }
        let body: [String: Any]
        switch path {
        case "/version":
            state.withLock { $0.versionRequestCount += 1 }
            body = ["version": "fixture"]
        case "/configs":
            state.withLock { $0.configsGetRequestCount += 1 }
            body = [
                "mode": state.withLock { $0.modeByProcess[key] } ?? config.mode.rawValue,
                "mixed-port": config.httpPort,
                "tun": ["enable": tunEnabled()]
            ]
        case "/proxies":
            if state.withLock({ $0.usesProfileProxySnapshots }) {
                let profile = config.mode == .direct ? "B" : "A"
                body = ["proxies": [
                    "\(profile) Routes": ["type": "Selector", "now": "\(profile) Node", "all": ["\(profile) Node"]],
                    "\(profile) Node": ["type": "Shadowsocks"]
                ]]
            } else if let selected = state.withLock({ $0.selectedProxy }) {
                body = ["proxies": [
                    "Routes": ["type": "Selector", "now": selected, "all": ["Alpha", "Beta"]],
                    "Alpha": ["type": "Shadowsocks"], "Beta": ["type": "Shadowsocks"]
                ]]
            } else {
                body = ["proxies": [:]]
            }
        case "/connections":
            let customData = state.withLock { state -> Data? in
                state.connectionsRequestCount += 1
                return state.activeConnectionsData
            }
            if let customData {
                return (200, customData)
            }
            body = ["connections": [], "uploadTotal": 0, "downloadTotal": 0]
        default:
            body = [:]
        }
        return (200, try JSONSerialization.data(withJSONObject: body))
    }
}

private final class RuntimeLifecycleURLProtocol: URLProtocol, @unchecked Sendable {
    static let fixtures = Mutex<[String: RuntimeControllerFixture]>([:])
    private let stopped = Mutex(false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let identifier = request.value(forHTTPHeaderField: "X-Nexora-Test-Fixture") ?? ""
            guard let fixture = Self.fixtures.withLock({ $0[identifier] }),
                  let url = request.url else { throw URLError(.resourceUnavailable) }
            let delay = fixture.state.withLock { state in
                if url.path == "/traffic", state.trafficRequestTimes.count < 2 {
                    state.trafficRequestTimes.append(.now)
                }
                if url.path.hasSuffix("/delay") {
                    state.delayRequestCount += 1
                    return state.latencyResponseDelay
                }
                return 0
            }
            let (status, data) = try fixture.response(for: request)
            let endsTrafficStream = fixture.state.withLock { $0.endsTrafficStream }
            if delay > 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                    self.deliver(url: url, status: status, data: data, endsTrafficStream: endsTrafficStream)
                }
            } else {
                deliver(url: url, status: status, data: data, endsTrafficStream: endsTrafficStream)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func deliver(url: URL, status: Int, data: Data, endsTrafficStream: Bool) {
        guard !stopped.withLock({ $0 }) else { return }
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Leave the traffic stream open until the owning test cancels its session.
        if url.path == "/traffic" {
            if endsTrafficStream { client?.urlProtocolDidFinishLoading(self) }
            return
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { stopped.withLock { $0 = true } }
}
