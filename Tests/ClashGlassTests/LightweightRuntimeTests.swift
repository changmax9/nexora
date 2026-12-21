import Foundation
import NexoraTUNSupport
import Observation
import Synchronization
import Testing
@testable import ClashGlassCore

@Suite(.serialized)
struct LightweightRuntimeTests {
    @Test func ordinaryMihomoEnvironmentInjectsGoMemoryTuningAndPreservesOtherVariables() {
        let base = [
            "PATH": "/usr/local/bin:/usr/bin:/bin",
            "HOME": "/Users/fixture",
            "CUSTOM_TOKEN": "keep-me",
            "GOMEMLIMIT": "512MiB",
            "GOGC": "200",
        ]

        let env = MihomoRuntimeEnvironment.ordinaryEnvironment(base: base)

        #expect(env["GOMEMLIMIT"] == "128MiB")
        #expect(env["GOGC"] == "50")
        #expect(env["PATH"] == "/usr/local/bin:/usr/bin:/bin")
        #expect(env["HOME"] == "/Users/fixture")
        #expect(env["CUSTOM_TOKEN"] == "keep-me")
    }

    @Test func privilegedMihomoEnvironmentIsMinimalHardenedAndDoesNotLeakParentEnvironment() throws {
        let homePath = "/var/run/nexora-tun-fixture"
        let env = MihomoRuntimeEnvironment.privilegedEnvironment(homeDirectoryPath: homePath)

        #expect(Set(env.keys) == Set(["PATH", "HOME", "GOMEMLIMIT", "GOGC"]))
        #expect(env["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(env["HOME"] == homePath)
        #expect(env["GOMEMLIMIT"] == MihomoRuntimeEnvironment.goMemoryLimit)
        #expect(env["GOGC"] == MihomoRuntimeEnvironment.goGC)

        // Ensure the standalone privileged TUN helper target stays aligned with
        // MihomoRuntimeEnvironment and never inherits arbitrary parent env vars.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let helperSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/NexoraTUNHelper/main.swift"),
            encoding: .utf8
        )
        #expect(helperSource.contains("static let goMemoryLimit = \"\(MihomoRuntimeEnvironment.goMemoryLimit)\""))
        #expect(helperSource.contains("static let goGC = \"\(MihomoRuntimeEnvironment.goGC)\""))
        #expect(helperSource.contains("allowInsecureTrojan: directives.allowInsecureTrojan"))
        #expect(!helperSource.contains("ProcessInfo.processInfo.environment"))
    }

    @Test func highThroughputProfileRaisesGoMemoryLimitsAndStripsMarkerAtBoundary() throws {
        let ordinary = MihomoRuntimeEnvironment.ordinaryEnvironment(
            base: ["PATH": "/usr/bin:/bin", "HOME": "/Users/fixture"],
            profile: .highThroughput
        )
        #expect(ordinary["GOMEMLIMIT"] == "256MiB")
        #expect(ordinary["GOGC"] == "100")

        let privileged = MihomoRuntimeEnvironment.privilegedEnvironment(
            homeDirectoryPath: "/var/run/nexora-tun-fixture",
            profile: .highThroughput
        )
        #expect(Set(privileged.keys) == Set(["PATH", "HOME", "GOMEMLIMIT", "GOGC"]))
        #expect(privileged["GOMEMLIMIT"] == "256MiB")
        #expect(privileged["GOGC"] == "100")

        let baseYAML = """
        external-controller: '127.0.0.1:9090'
        secret: '0123456789abcdef0123456789abcdef'
        mixed-port: 7890
        rules:
          - MATCH,DIRECT
        """
        let embedded = TUNConfiguration.embeddingPerformanceProfile(.highThroughput, in: baseYAML)
        #expect(embedded.hasPrefix(TUNConfiguration.highThroughputDirective))
        #expect(TUNConfiguration.requestedPerformanceProfile(in: Data(embedded.utf8)) == .highThroughput)
        #expect(TUNConfiguration.requestedPerformanceProfile(in: Data(baseYAML.utf8)) == .lightweight)
        #expect(TUNConfiguration.requestedPerformanceProfile(
            in: Data("# nexora-performance: arbitrary\n\(baseYAML)".utf8)
        ) == .lightweight)

        let validated = try TUNConfiguration.validateAtBoundary(Data(embedded.utf8))
        let validatedText = String(decoding: validated, as: UTF8.self)
        #expect(!validatedText.contains("nexora-performance"))
        #expect(TUNConfiguration.requestedPerformanceProfile(in: validated) == .lightweight)

        // Opt-in insecure Trojan directive stays strictly gated and strips inherited env when off.
        let stripped = MihomoRuntimeEnvironment.ordinaryEnvironment(
            base: ["PATH": "/usr/bin:/bin", "NEXORA_ALLOW_INSECURE_TROJAN": "1"],
            profile: .lightweight,
            allowInsecureTrojan: false
        )
        #expect(stripped["NEXORA_ALLOW_INSECURE_TROJAN"] == nil)

        let allowedOrdinary = MihomoRuntimeEnvironment.ordinaryEnvironment(
            base: ["PATH": "/usr/bin:/bin"],
            profile: .highThroughput,
            allowInsecureTrojan: true
        )
        #expect(allowedOrdinary["NEXORA_ALLOW_INSECURE_TROJAN"] == "1")
        #expect(allowedOrdinary["GOMEMLIMIT"] == "256MiB")

        let allowedPrivileged = MihomoRuntimeEnvironment.privilegedEnvironment(
            homeDirectoryPath: "/var/run/nexora-tun-fixture",
            profile: .highThroughput,
            allowInsecureTrojan: true
        )
        #expect(Set(allowedPrivileged.keys) == Set(["PATH", "HOME", "GOMEMLIMIT", "GOGC", "NEXORA_ALLOW_INSECURE_TROJAN"]))
        #expect(allowedPrivileged["NEXORA_ALLOW_INSECURE_TROJAN"] == "1")

        let combined = TUNConfiguration.embeddingDirectives(
            performanceProfile: .highThroughput,
            allowInsecureTrojan: true,
            in: baseYAML
        )
        let parsed = TUNConfiguration.parseDirectives(in: Data(combined.utf8))
        #expect(parsed.performanceProfile == .highThroughput)
        #expect(parsed.allowInsecureTrojan)
        let reversed = TUNConfiguration.insecureTrojanDirective + TUNConfiguration.highThroughputDirective + baseYAML
        #expect(TUNConfiguration.parseDirectives(in: Data(reversed.utf8)) == (.highThroughput, true))
        let validatedCombined = try TUNConfiguration.validateAtBoundary(Data(combined.utf8))
        #expect(!String(decoding: validatedCombined, as: UTF8.self).contains("nexora-allow-insecure-trojan"))
        #expect(!TUNConfiguration.requestedAllowInsecureTrojan(in: validatedCombined))
    }

    @MainActor
    @Test func ordinaryCoreLaunchPassesCalibratedGoMemoryEnvironmentToChildProcess() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NexoraMihomoEnv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let configURL = directory.appendingPathComponent("config.yaml")
        try "rules: [MATCH,DIRECT]\n".write(to: configURL, atomically: true, encoding: .utf8)

        let envCaptureURL = directory.appendingPathComponent("captured-env.txt")
        let executableURL = directory.appendingPathComponent("fake-mihomo")
        try """
        #!/bin/sh
        if [ "$1" = "-t" ]; then
          exit 0
        fi
        printf 'ARGS=%s\\nGOMEMLIMIT=%s\\nGOGC=%s\\n' "$1" "$GOMEMLIMIT" "$GOGC" > "\(envCaptureURL.path)"
        trap 'exit 0' TERM
        while :; do /bin/sleep 0.02; done
        """.write(to: executableURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)

        let core = MihomoCoreService(coreBinaryURL: executableURL, privilegedTUN: nil)
        defer { core.stopImmediately() }

        await core.start(configPath: configURL.path, runtimeDirectoryURL: directory)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: envCaptureURL.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await core.stop(userInitiated: true)

        let captured = try String(contentsOf: envCaptureURL, encoding: .utf8)
        #expect(captured.contains("ARGS=-m"))
        #expect(captured.contains("GOMEMLIMIT=\(MihomoRuntimeEnvironment.goMemoryLimit)"))
        #expect(captured.contains("GOGC=\(MihomoRuntimeEnvironment.goGC)"))
    }

    @Test func monitorCadencePolicyCoversVisibleHiddenAndPendingRecoveryStates() {
        let visibleHealthy = RuntimeMonitorPolicy.cadence(
            isMainWindowVisible: true,
            hasPendingProxyRestore: false,
            hasPendingProxyMigration: false,
            consecutiveControllerFailures: 0
        )
        #expect(visibleHealthy == RuntimeMonitorCadence(
            sleepInterval: .milliseconds(500),
            checksControllerHealthDirectly: false,
            retriesProxyMigrationDirectly: false
        ))

        let visiblePending = RuntimeMonitorPolicy.cadence(
            isMainWindowVisible: true,
            hasPendingProxyRestore: true,
            hasPendingProxyMigration: true,
            consecutiveControllerFailures: 2
        )
        #expect(visiblePending == visibleHealthy)

        let hiddenSteady = RuntimeMonitorPolicy.cadence(
            isMainWindowVisible: false,
            hasPendingProxyRestore: false,
            hasPendingProxyMigration: false,
            consecutiveControllerFailures: 0
        )
        #expect(hiddenSteady == RuntimeMonitorCadence(
            sleepInterval: .seconds(10),
            checksControllerHealthDirectly: true,
            retriesProxyMigrationDirectly: false
        ))

        let hiddenRestore = RuntimeMonitorPolicy.cadence(
            isMainWindowVisible: false,
            hasPendingProxyRestore: true,
            hasPendingProxyMigration: false,
            consecutiveControllerFailures: 0
        )
        #expect(hiddenRestore == RuntimeMonitorCadence(
            sleepInterval: .seconds(5),
            checksControllerHealthDirectly: true,
            retriesProxyMigrationDirectly: false
        ))

        let hiddenMigration = RuntimeMonitorPolicy.cadence(
            isMainWindowVisible: false,
            hasPendingProxyRestore: false,
            hasPendingProxyMigration: true,
            consecutiveControllerFailures: 0
        )
        #expect(hiddenMigration == RuntimeMonitorCadence(
            sleepInterval: .seconds(5),
            checksControllerHealthDirectly: true,
            retriesProxyMigrationDirectly: true
        ))

        let hiddenDegraded = RuntimeMonitorPolicy.cadence(
            isMainWindowVisible: false,
            hasPendingProxyRestore: false,
            hasPendingProxyMigration: false,
            consecutiveControllerFailures: 1
        )
        #expect(hiddenDegraded == RuntimeMonitorCadence(
            sleepInterval: .seconds(5),
            checksControllerHealthDirectly: true,
            retriesProxyMigrationDirectly: false
        ))
    }

    @MainActor
    @Test func hiddenMonitorSkipsIntermediateWakeupsAndWakesImmediatelyWhenWindowBecomesVisible() async throws {
        let fixture = try await LightweightMonitorFixture.make(automaticallyMonitorsRuntime: true)
        defer { fixture.cleanup() }

        try await fixture.startVPN()
        #expect(fixture.store.isRuntimeMonitorScheduled)

        fixture.store.setMainWindowVisible(false)
        fixture.store.runtimeTickCount = 0
        #expect(fixture.store.currentRuntimeMonitorCadence.sleepInterval == .seconds(10))

        // Previously the hidden monitor woke every 1000ms. Over 1.2s it must stay asleep.
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(fixture.store.runtimeTickCount == 0)

        // Restoring visibility must immediately cancel the 10s sleep and resume 500ms ticks.
        fixture.store.setMainWindowVisible(true)
        #expect(fixture.store.currentRuntimeMonitorCadence.sleepInterval == .milliseconds(500))

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while fixture.store.runtimeTickCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(fixture.store.runtimeTickCount >= 1)
    }

    @MainActor
    @Test func hiddenWakeDirectlyChecksHealthTriggersRecoveryAfterThreeFailuresAndRespectsCooldown() async throws {
        let fixture = try await LightweightMonitorFixture.make(automaticallyMonitorsRuntime: false)
        defer { fixture.cleanup() }

        try await fixture.startVPN()
        fixture.store.setMainWindowVisible(false)
        let originalPID = try fixture.corePID()

        // A single hidden wake checks /version directly without spinning 10 empty ticks.
        fixture.controller.state.withLock { $0.versionRequestCount = 0 }
        await fixture.store.performRuntimeTick(cadence: fixture.store.currentRuntimeMonitorCadence)
        #expect(fixture.controller.state.withLock { $0.versionRequestCount } == 1)
        #expect(fixture.store.consecutiveControllerFailures == 0)
        #expect(fixture.store.currentRuntimeMonitorCadence.sleepInterval == .seconds(10))

        // First two failures tighten hidden cadence to 5s without restarting early.
        fixture.controller.state.withLock { $0.versionFailuresRemaining = 3 }
        await fixture.store.performRuntimeTick(cadence: fixture.store.currentRuntimeMonitorCadence)
        #expect(fixture.store.consecutiveControllerFailures == 1)
        #expect(fixture.store.currentRuntimeMonitorCadence.sleepInterval == .seconds(5))
        #expect(try fixture.corePID() == originalPID)

        await fixture.store.performRuntimeTick(cadence: fixture.store.currentRuntimeMonitorCadence)
        #expect(fixture.store.consecutiveControllerFailures == 2)
        #expect(try fixture.corePID() == originalPID)

        // Third consecutive failure recovers once and returns to calm 10s hidden cadence.
        await fixture.store.performRuntimeTick(cadence: fixture.store.currentRuntimeMonitorCadence)
        #expect(try fixture.corePID() != originalPID)
        #expect(fixture.store.isStarted)
        #expect(fixture.store.isSystemProxyEnabled)
        #expect(fixture.store.consecutiveControllerFailures == 0)
        #expect(fixture.store.currentRuntimeMonitorCadence.sleepInterval == .seconds(10))

        // Three more failures inside the 60s recovery cooldown stop runtime and release proxy.
        fixture.controller.state.withLock { $0.versionFailuresRemaining = 3 }
        for _ in 0..<3 {
            await fixture.store.performRuntimeTick(cadence: fixture.store.currentRuntimeMonitorCadence)
        }
        #expect(!fixture.core.isProcessRunning)
        #expect(!fixture.store.isStarted)
        #expect(!fixture.store.isSystemProxyEnabled)
        #expect(fixture.store.lastErrorMessage?.contains("unresponsive after recovery") == true)
    }

    @MainActor
    @Test func hiddenWakeRetriesPendingProxyMigrationAndPendingProxyRestore() async throws {
        let wifi = PrimaryNetworkPath(serviceID: "wifi-1", name: "Wi-Fi", addresses: ["192.0.2.10"], routers: ["192.0.2.1"])
        let ethernet = PrimaryNetworkPath(serviceID: "eth-1", name: "USB Ethernet", addresses: ["198.51.100.10"], routers: ["198.51.100.1"])
        let currentPath = Mutex(wifi)
        let ethernetCaptureAttempts = Mutex(0)
        let restoreFailuresRemaining = Mutex(0)
        let simulated = SimulatedProxySettings(LightweightMonitorFixture.previousProxy)

        var proxyService = SystemProxyService(
            capture: { service in
                if service == ethernet.name {
                    let attempt = ethernetCaptureAttempts.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    if attempt == 1 {
                        throw SystemProxyError.noActiveService
                    }
                }
                return simulated.snapshot
            },
            apply: { command in
                if command.continuesAfterFailure {
                    let shouldFail = restoreFailuresRemaining.withLock { remaining -> Bool in
                        guard remaining > 0 else { return false }
                        remaining -= 1
                        return true
                    }
                    if shouldFail {
                        throw SystemProxyError.commandFailed(["fixture: temporary restore failure"])
                    }
                }
                simulated.apply(command)
            }
        )
        proxyService.primaryNetwork = { currentPath.withLock { $0 } }
        proxyService.nameForServiceID = { $0 == wifi.serviceID ? wifi.name : ethernet.name }

        let fixture = try await LightweightMonitorFixture.make(
            automaticallyMonitorsRuntime: false,
            systemProxy: proxyService
        )
        defer { fixture.cleanup() }

        try await fixture.startVPN()
        fixture.store.setMainWindowVisible(false)

        // Failed migration switches hidden cadence to urgent 5s retry and succeeds on hidden wake.
        currentPath.withLock { $0 = ethernet }
        await fixture.store.primaryNetworkDidChange()
        #expect(fixture.store.retryProxyMigration)
        #expect(fixture.store.currentRuntimeMonitorCadence == RuntimeMonitorCadence(
            sleepInterval: .seconds(5),
            checksControllerHealthDirectly: true,
            retriesProxyMigrationDirectly: true
        ))

        await fixture.store.performRuntimeTick(cadence: fixture.store.currentRuntimeMonitorCadence)
        #expect(!fixture.store.retryProxyMigration)
        #expect(fixture.store.systemProxyErrorMessage == nil)
        #expect(fixture.store.isSystemProxyEnabled)
        #expect(fixture.store.currentRuntimeMonitorCadence == RuntimeMonitorCadence(
            sleepInterval: .seconds(10),
            checksControllerHealthDirectly: true,
            retriesProxyMigrationDirectly: false
        ))

        // Failed proxy restore after crash retains urgent 5s restore-retry cadence until resolved.
        restoreFailuresRemaining.withLock { $0 = 1 }
        fixture.core.stopImmediately()
        await fixture.store.performRuntimeTick(cadence: fixture.store.currentRuntimeMonitorCadence)
        #expect(!fixture.store.isStarted)
        #expect(fixture.store.hasPendingProxyRestore)
        #expect(fixture.store.currentRuntimeMonitorCadence.sleepInterval == .seconds(5))

        // Once the 5s restore throttle has elapsed, the next hidden wake finishes restoring proxy.
        fixture.store.lastProxyRestoreAttempt = ContinuousClock.now - .seconds(6)
        await fixture.store.performRuntimeTick(cadence: fixture.store.currentRuntimeMonitorCadence)
        #expect(!fixture.store.hasPendingProxyRestore)
        #expect(fixture.store.systemProxyErrorMessage == nil)
        #expect(!fixture.store.isSystemProxyEnabled)
    }

    @Test func coreOutputSinkRotatesBoundedLogsAndPreservesUTF8TailCap() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NexoraLogRotation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let logURL = directory.appendingPathComponent("mihomo.log")
        let previousURL = logURL.appendingPathExtension("previous")
        let sink = CoreOutputSink(logURL: logURL, maximumFileBytes: 4_096)

        // Emit >128 KiB of multi-byte UTF-8 lines so both the 64 KiB memory ring and
        // the 4 KiB file budget roll over multiple times.
        let repeatedChunk = Data(String(repeating: "日志 π: proxy connection active\n", count: 250).utf8)
        for _ in 0..<18 {
            sink.append(repeatedChunk)
        }
        let finalLine = Data("level=error msg=\"rotated log tail preserved\"\n".utf8)
        sink.append(finalLine)
        sink.finish()

        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(Set(files) == Set(["mihomo.log", "mihomo.log.previous"]))

        let activeData = try Data(contentsOf: logURL)
        let previousData = try Data(contentsOf: previousURL)
        #expect(activeData.count <= 4_096)
        #expect(previousData.count <= 4_096)
        #expect(String(decoding: activeData, as: UTF8.self).contains("rotated log tail preserved"))

        let activePermissions = (try FileManager.default.attributesOfItem(atPath: logURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(activePermissions == 0o600)

        #expect(sink.text.utf8.count <= 65_539)
        #expect(sink.text.contains("日志 π:"))
        #expect(sink.lastMeaningfulLine == "rotated log tail preserved")

        // Removing the backing directory mid-stream must degrade cleanly without hanging
        // while keeping the in-memory tail functional.
        let fragileDir = directory.appendingPathComponent("fragile", isDirectory: true)
        try FileManager.default.createDirectory(at: fragileDir, withIntermediateDirectories: true)
        let fragileLog = fragileDir.appendingPathComponent("mihomo.log")
        let fragileSink = CoreOutputSink(logURL: fragileLog, maximumFileBytes: 64)
        fragileSink.append(Data(repeating: 65, count: 64))
        try FileManager.default.removeItem(at: fragileDir)
        fragileSink.append(Data("level=info msg=\"memory tail still alive\"\n".utf8))
        fragileSink.finish()
        #expect(fragileSink.lastMeaningfulLine == "memory tail still alive")
    }

    @Test func networkEndpointProbeInvalidatesTransientURLSessionAndDisablesCaches() async throws {
        let probeSession = NetworkEndpointProbe.makeProbeSession()
        defer { probeSession.invalidateAndCancel() }
        #expect(probeSession.configuration.urlCache == nil)
        #expect(probeSession.configuration.httpCookieStorage == nil)
        #expect(!probeSession.configuration.httpShouldSetCookies)
        #expect(probeSession.configuration.urlCredentialStorage == nil)
        #expect(probeSession.configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(probeSession.configuration.timeoutIntervalForRequest == 4)
        #expect(probeSession.configuration.timeoutIntervalForResource == 5)

        let createdForEmpty = Mutex(0)
        let emptyResults = await NetworkEndpointProbe.check(targets: []) {
            createdForEmpty.withLock { $0 += 1 }
            return NetworkEndpointProbe.makeProbeSession()
        }
        #expect(emptyResults.isEmpty)
        #expect(createdForEmpty.withLock { $0 } == 0)

        let delegate = SessionInvalidationTracker()
        let targets = [
            NetworkEndpointTarget(name: "alpha", url: URL(string: "https://probe-alpha.invalid/")!),
            NetworkEndpointTarget(name: "beta", url: URL(string: "https://probe-beta.invalid/")!),
        ]

        let results = await NetworkEndpointProbe.check(targets: targets) {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.protocolClasses = [ProbeOKURLProtocol.self]
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        }

        #expect(results.map(\.name) == ["alpha", "beta"])
        #expect(results.allSatisfy { $0.isReachable && $0.statusCode == 200 })

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !delegate.didInvalidate, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(delegate.didInvalidate)
    }

    @Test func announcementServiceReusesSharedDefaultURLSessionAcrossInstances() {
        let first = AnnouncementService(feedURLs: [], localOverridePath: nil)
        let second = AnnouncementService(feedURLs: [], localOverridePath: nil)
        #expect(first.session === second.session)
        #expect(first.session === AnnouncementService.defaultSession())
        #expect(first.session.configuration.urlCache == nil)
        #expect(first.session.configuration.httpCookieStorage == nil)
    }

    @Test func privilegedTUNMonitorPolicyCoversStartupVisibleAndSteadyHiddenStates() {
        #expect(
            PrivilegedTUNMonitorPolicy.interval(isMainWindowVisible: true, consecutiveHealthyChecks: 0)
                == .milliseconds(1500)
        )
        #expect(
            PrivilegedTUNMonitorPolicy.interval(isMainWindowVisible: true, consecutiveHealthyChecks: 10)
                == .milliseconds(1500)
        )
        for startupChecks in 0..<PrivilegedTUNMonitorPolicy.startupResponsiveChecks {
            #expect(
                PrivilegedTUNMonitorPolicy.interval(
                    isMainWindowVisible: false,
                    consecutiveHealthyChecks: startupChecks
                ) == .milliseconds(1500)
            )
        }
        #expect(
            PrivilegedTUNMonitorPolicy.interval(
                isMainWindowVisible: false,
                consecutiveHealthyChecks: PrivilegedTUNMonitorPolicy.startupResponsiveChecks
            ) == .seconds(12)
        )
        #expect(
            PrivilegedTUNMonitorPolicy.interval(
                isMainWindowVisible: false,
                consecutiveHealthyChecks: 20,
                visibleInterval: .seconds(30),
                hiddenSteadyInterval: .seconds(12)
            ) == .seconds(30)
        )
    }

    @MainActor
    @Test func privilegedTUNServiceBacksOffHiddenPollingAndWakesImmediatelyWhenVisible() async throws {
        let session = LightweightStubTUNHelperSession()
        let service = PrivilegedTUNService(
            daemon: LightweightEnabledTUNDaemon(),
            requirementProvider: { "anchor apple generic" },
            sessionFactory: { _ in session },
            retryDelay: .milliseconds(5),
            reregisterDelay: .milliseconds(5),
            monitorInterval: .milliseconds(25),
            hiddenMonitorInterval: .seconds(10),
            startupResponsiveChecks: 2
        )
        let core = MihomoCoreService(coreBinaryURL: nil, privilegedTUN: service)
        defer { service.invalidate() }

        // Forward hidden visibility before launch; startup must stay responsive for 2 checks,
        // then back off cleanly to the 10s steady hidden cadence.
        core.setMainWindowVisible(false)
        try await service.start(configuration: Data("ok".utf8))
        #expect(service.currentMonitorInterval == .milliseconds(25))

        let startupDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while service.currentMonitorInterval != .seconds(10), ContinuousClock.now < startupDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(service.currentMonitorInterval == .seconds(10))

        let steadyCount = session.checkHealthCount
        #expect(steadyCount >= 3) // 1 initial check in connectAndStart + 2 startup monitor polls.
        try await Task.sleep(for: .milliseconds(220))
        #expect(session.checkHealthCount == steadyCount)

        // Making the main window visible must immediately cancel the 10s sleep and resume 25ms polling.
        core.setMainWindowVisible(true)
        #expect(service.currentMonitorInterval == .milliseconds(25))

        let wakeDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while session.checkHealthCount == steadyCount, ContinuousClock.now < wakeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.checkHealthCount > steadyCount)
    }

    @MainActor
    @Test func privilegedTUNServiceDetectsInstantXPCConnectionLossWhileHiddenMonitorSleeps() async throws {
        let session = LightweightStubTUNHelperSession()
        let service = PrivilegedTUNService(
            daemon: LightweightEnabledTUNDaemon(),
            requirementProvider: { "anchor apple generic" },
            sessionFactory: { _ in session },
            retryDelay: .milliseconds(5),
            reregisterDelay: .milliseconds(5),
            monitorInterval: .milliseconds(50),
            hiddenMonitorInterval: .seconds(60),
            startupResponsiveChecks: 0
        )
        defer { service.invalidate() }

        var terminationMessages: [String] = []
        service.onUnexpectedTermination = { message in
            terminationMessages.append(message)
        }

        service.setMainWindowVisible(false)
        try await service.start(configuration: Data("ok".utf8))
        #expect(service.isRunning)
        #expect(service.currentMonitorInterval == .seconds(60))

        // Trigger unexpected XPC loss while the monitor loop is sleeping for 60s.
        session.simulateConnectionLoss("The Nexora TUN helper disconnected unexpectedly.")
        session.simulateConnectionLoss("Duplicate disconnect should be ignored.")

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while service.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(!service.isRunning)
        #expect(service.processIdentifier == nil)
        #expect(session.invalidateCount == 1)
        #expect(terminationMessages == ["The Nexora TUN helper disconnected unexpectedly."])

        // Verify intentional XPCTUNHelperSession.invalidate() never fires onConnectionLost.
        let xpcConnection = NSXPCConnection(machServiceName: "com.maxchang.Nexora.Tests.Unused.\(UUID().uuidString)")
        let xpcSession = XPCTUNHelperSession(connection: xpcConnection)
        let unexpectedLossFired = Mutex(false)
        xpcSession.onConnectionLost = { _ in
            unexpectedLossFired.withLock { $0 = true }
        }
        xpcConnection.resume()
        xpcSession.invalidate()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!unexpectedLossFired.withLock { $0 })
    }

    @Test func tileGlassLayerPlanMountsOnlyActiveBackdropLayers() {
        #expect(TileGlassLayerPlan.resolve(blurStrength: 1.0) == TileGlassLayerPlan(
            rendersClearLayer: false,
            rendersRegularLayer: true,
            regularOpacity: 1.0
        ))
        #expect(TileGlassLayerPlan.resolve(blurStrength: 0.0) == TileGlassLayerPlan(
            rendersClearLayer: true,
            rendersRegularLayer: false,
            regularOpacity: 0.0
        ))
        #expect(TileGlassLayerPlan.resolve(blurStrength: 0.45) == TileGlassLayerPlan(
            rendersClearLayer: true,
            rendersRegularLayer: true,
            regularOpacity: 0.45
        ))
        #expect(TileGlassLayerPlan.resolve(blurStrength: 2.0).rendersClearLayer == false)
        #expect(TileGlassLayerPlan.resolve(blurStrength: -1.0).rendersRegularLayer == false)
        #expect(TileGlassLayerPlan.resolve(blurStrength: .nan).rendersRegularLayer == false)
    }

    @MainActor
    @Test func steadyTelemetryAndConfigRefreshesDoNotInvalidateRootErrorObservation() async throws {
        let fixture = try await LightweightMonitorFixture.make(automaticallyMonitorsRuntime: false)
        defer { fixture.cleanup() }
        try await fixture.startVPN()

        let sampleSnapshot = ConnectionsSnapshot(entries: [], uploadTotal: 1_024, downloadTotal: 4_096)
        fixture.store.telemetry.apply(sampleSnapshot)
        await fixture.store.refreshRuntimeConfiguration()

        // Track the exact root property ContentView.body reads (`errorAlertMessage`).
        let invalidations = Mutex(0)
        withObservationTracking {
            _ = fixture.store.errorAlertMessage
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }

        // Steady traffic ticks, identical connection snapshots, and unchanged 15s /configs polls
        // must not fire spurious @Observable invalidations.
        fixture.store.applyLiveTrafficResponse(Data(#"{"up":1200,"down":8400}"#.utf8))
        fixture.store.applyLiveTrafficResponse(Data(#"{"up":2400,"down":9600}"#.utf8))
        fixture.store.telemetry.apply(sampleSnapshot)
        await fixture.store.refreshRuntimeConfiguration()
        #expect(invalidations.withLock { $0 } == 0)

        // A genuine telemetry error must still notify observers immediately.
        fixture.store.applyLiveTrafficResponse(Data("not-json".utf8))
        #expect(invalidations.withLock { $0 } == 1)
        #expect(fixture.store.errorAlertMessage != nil)
    }
}

@MainActor
private final class LightweightMonitorFixture {
    static let previousProxy = SystemProxySnapshot(
        web: .init(enabled: false, host: "previous-proxy", port: 8888),
        secureWeb: .init(enabled: false, host: "previous-proxy", port: 8888),
        socks: .init(enabled: false, host: "previous-proxy", port: 8888)
    )

    let directory: URL
    let defaultsIdentifier: String
    let defaults: UserDefaults
    let session: URLSession
    let core: MihomoCoreService
    let store: AppStore
    let controller: LightweightMockController

    private init(
        directory: URL,
        defaultsIdentifier: String,
        defaults: UserDefaults,
        session: URLSession,
        core: MihomoCoreService,
        store: AppStore,
        controller: LightweightMockController
    ) {
        self.directory = directory
        self.defaultsIdentifier = defaultsIdentifier
        self.defaults = defaults
        self.session = session
        self.core = core
        self.store = store
        self.controller = controller
    }

    static func make(
        automaticallyMonitorsRuntime: Bool,
        systemProxy: SystemProxyService? = nil
    ) async throws -> LightweightMonitorFixture {
        let identifier = "NexoraLightMonitor-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(identifier, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let geoDataURL = directory.appendingPathComponent("GeoData", isDirectory: true)
        try FileManager.default.createDirectory(at: geoDataURL, withIntermediateDirectories: true)
        try Data("geoip".utf8).write(to: geoDataURL.appendingPathComponent("geoip.dat"))
        try Data("geosite".utf8).write(to: geoDataURL.appendingPathComponent("geosite.dat"))

        let sourceURL = directory.appendingPathComponent("source.yaml")
        try """
        mixed-port: 43790
        external-controller: 127.0.0.1:43990
        mode: rule
        proxies: []
        proxy-groups:
          - name: GLOBAL
            type: select
            proxies: [DIRECT]
        rules:
          - MATCH,DIRECT
        """.write(to: sourceURL, atomically: true, encoding: .utf8)

        let executableURL = directory.appendingPathComponent("fake-mihomo")
        try """
        #!/bin/sh
        if [ "$1" = "-t" ]; then
          exit 0
        fi
        trap 'exit 0' TERM
        while :; do /bin/sleep 0.02; done
        """.write(to: executableURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)

        let defaults = try #require(UserDefaults(suiteName: identifier))
        let controller = LightweightMockController()
        LightweightMockURLProtocol.register(controller)

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [LightweightMockURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)

        let simulated = SimulatedProxySettings(previousProxy)
        let resolvedProxyService: SystemProxyService
        if let systemProxy {
            resolvedProxyService = systemProxy
        } else {
            var service = SystemProxyService(
                capture: { _ in simulated.snapshot },
                apply: { simulated.apply($0) }
            )
            let wifi = PrimaryNetworkPath(serviceID: "wifi-1", name: "Wi-Fi", addresses: ["192.0.2.10"], routers: ["192.0.2.1"])
            service.primaryNetwork = { wifi }
            service.nameForServiceID = { _ in wifi.name }
            resolvedProxyService = service
        }

        let core = MihomoCoreService(coreBinaryURL: executableURL, privilegedTUN: nil)
        let repository = ManagedProfileRepository(rootURL: directory.appendingPathComponent("Managed", isDirectory: true))
        let fakeCurlURL = directory.appendingPathComponent("fake-curl")
        try """
        #!/bin/sh
        printf '{"success":true,"ip":"198.51.100.42","country_code":"US","country":"United States"}'
        """.write(to: fakeCurlURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCurlURL.path)

        let store = AppStore(
            coreService: core,
            apiService: MihomoAPIService(
                requestBuilder: MihomoAPIRequest(baseURL: URL(string: "http://127.0.0.1:43990")!),
                session: session
            ),
            systemProxyService: resolvedProxyService,
            profileRepository: repository,
            runtimeConfigurationPreparer: RuntimeConfigurationPreparer(
                geoDataSourceURL: geoDataURL,
                portAllocator: RuntimePortAllocator(
                    isTCPPortAvailable: { _, _ in true },
                    isUDPPortAvailable: { _, _ in true }
                )
            ),
            networkIdentityService: NetworkIdentityService(
                ipv4Endpoint: URL(string: "fixture-only://identity")!,
                directFetcher: DirectNetworkIdentityFetcher(executableURL: fakeCurlURL),
                systemTunnelDetector: { false }
            ),
            networkPortProbe: { _ in [] },
            networkDNSProbe: { _ in [] },
            networkEndpointProbe: { _ in [] },
            announcementService: AnnouncementService(feedURLs: [], localOverridePath: nil),
            launchAtLoginManager: LightweightLaunchAtLoginStub(),
            userDefaults: defaults,
            automaticallyMonitorsRuntime: automaticallyMonitorsRuntime
        )
        store.configPath = sourceURL.path

        return LightweightMonitorFixture(
            directory: directory,
            defaultsIdentifier: identifier,
            defaults: defaults,
            session: session,
            core: core,
            store: store,
            controller: controller
        )
    }

    func startVPN() async throws {
        await store.toggleRuntime(configPath: store.configPath)
        try #require(store.isStarted, "Expected VPN to start. Last error: \(store.lastErrorMessage ?? "<none>")")
    }

    func corePID() throws -> Int {
        try #require(core.processIdentifier)
    }

    func cleanup() {
        _ = store.shutdownForApplicationTermination()
        session.invalidateAndCancel()
        LightweightMockURLProtocol.clear()
        defaults.removePersistentDomain(forName: defaultsIdentifier)
        try? FileManager.default.removeItem(at: directory)
    }
}

private final class LightweightMockController: Sendable {
    struct State: Sendable {
        var versionRequestCount = 0
        var versionFailuresRemaining = 0
        var mode = "rule"
        var mixedPort = 43790
        var tunEnabled = false
    }

    let state = Mutex(State())

    func handle(_ request: URLRequest) -> (Int, Data) {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"

        switch (method, path) {
        case ("GET", "/version"):
            let shouldFail = state.withLock { current -> Bool in
                current.versionRequestCount += 1
                if current.versionFailuresRemaining > 0 {
                    current.versionFailuresRemaining -= 1
                    return true
                }
                return false
            }
            return shouldFail
                ? (503, Data("fixture: controller busy".utf8))
                : (200, Data(#"{"version":"fixture"}"#.utf8))

        case ("GET", "/configs"):
            let snapshot = state.withLock { ($0.mixedPort, $0.mode, $0.tunEnabled) }
            let json = #"{"mixed-port":\#(snapshot.0),"mode":"\#(snapshot.1)","tun":{"enable":\#(snapshot.2)}}"#
            return (200, Data(json.utf8))

        case ("PATCH", "/configs"):
            if let body = request.httpBody,
               let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                state.withLock { current in
                    if let mode = object["mode"] as? String {
                        current.mode = mode
                    }
                    if let tun = object["tun"] as? [String: Any], let enabled = tun["enable"] as? Bool {
                        current.tunEnabled = enabled
                    }
                }
            }
            return (204, Data())

        case ("GET", "/proxies"):
            return (200, Data(#"{"proxies":{"GLOBAL":{"type":"Selector","now":"DIRECT","all":["DIRECT"]}}}"#.utf8))

        case ("GET", "/connections"):
            return (200, Data(#"{"downloadTotal":0,"uploadTotal":0,"connections":[]}"#.utf8))

        case ("GET", "/traffic"):
            return (200, Data("{\"up\":0,\"down\":0}\n".utf8))

        case ("POST", "/restart"), ("DELETE", "/connections"):
            return (204, Data())

        default:
            return (200, Data("{}".utf8))
        }
    }
}

private final class LightweightMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let activeController = Mutex<LightweightMockController?>(nil)

    static func register(_ controller: LightweightMockController) {
        activeController.withLock { $0 = controller }
    }

    static func clear() {
        activeController.withLock { $0 = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard let controller = Self.activeController.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let (status, data) = controller.handle(request)
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct LightweightLaunchAtLoginStub: LaunchAtLoginManaging {
    var isEnabled: Bool { false }
    var requiresApproval: Bool { false }
    func setEnabled(_ enabled: Bool) throws {}
}

private final class SessionInvalidationTracker: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let invalidated = Mutex(false)
    var didInvalidate: Bool { invalidated.withLock { $0 } }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        invalidated.withLock { $0 = true }
    }
}

private final class ProbeOKURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("ok".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct LightweightEnabledTUNDaemon: TUNDaemonManaging {
    func status() -> TUNDaemonStatus { .enabled }
    func register() throws {}
    func unregister() async throws {}
    @MainActor func openApprovalSettings() {}
}

private final class LightweightStubTUNHelperSession: TUNHelperSession, @unchecked Sendable {
    private let lock = NSLock()
    private var connectionLossHandler: (@Sendable (String) -> Void)?
    private var checkHealthCalls = 0
    private var invalidateCalls = 0

    var onConnectionLost: (@Sendable (String) -> Void)? {
        get { lock.withLock { connectionLossHandler } }
        set { lock.withLock { connectionLossHandler = newValue } }
    }

    var checkHealthCount: Int { lock.withLock { checkHealthCalls } }
    var invalidateCount: Int { lock.withLock { invalidateCalls } }

    func start(configuration: Data) async throws {}
    func stop() async {}
    func status() async throws -> TUNHealth { TUNHealth(running: true, output: "") }

    func checkHealth() async throws -> TUNLiveness {
        lock.withLock { checkHealthCalls += 1 }
        return TUNLiveness(running: true, processIdentifier: 7331)
    }

    func invalidate() {
        lock.withLock {
            invalidateCalls += 1
            connectionLossHandler = nil
        }
    }

    func simulateConnectionLoss(_ message: String) {
        let handler = lock.withLock { connectionLossHandler }
        handler?(message)
    }
}
