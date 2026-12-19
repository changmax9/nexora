import Foundation
import NexoraRuntime

extension AppStore {
    public func selectProxy(groupName: String, nodeName: String) {
        guard let groupIndex = proxyGroups.firstIndex(where: { $0.name == groupName }) else {
            return
        }
        for nodeIndex in proxyGroups[groupIndex].nodes.indices {
            proxyGroups[groupIndex].nodes[nodeIndex].isSelected = proxyGroups[groupIndex].nodes[nodeIndex].name == nodeName
        }
    }

    public func selectProxyRemote(groupName: String, nodeName: String) async {
        await runtime.begin()
        defer { runtime.end() }
        await selectProxyDuringTransition(groupName: groupName, nodeName: nodeName)
    }

    @discardableResult
    func selectProxyDuringTransition(groupName: String, nodeName: String) async -> Result<Void, Error> {
        guard await ensureControllerAvailable(configPath: configPath) else {
            return .failure(automationFailure("Nexora could not load the selected profile."))
        }
        let targetGroups = ProxySelectionResolver.targetGroups(
            selectedGroupName: groupName,
            nodeName: nodeName,
            groups: proxyGroups
        )
        guard !targetGroups.isEmpty else {
            lastErrorMessage = "This automatic group cannot be manually locked without a parent selector."
            return .failure(automationFailure("This node cannot be selected manually."))
        }
        let previous = Dictionary(uniqueKeysWithValues: targetGroups.compactMap { target -> (String, String)? in
            guard let node = proxyGroups.first(where: { $0.name == target })?.nodes.first(where: \.isSelected)
            else { return nil }
            return (target, node.name)
        })
        var accepted = [String]()
        var committed = false
        do {
            for targetGroup in targetGroups {
                _ = try await apiService.data(
                    for: .changeProxy(group: targetGroup, proxy: nodeName)
                )
                accepted.append(targetGroup)
            }
            let service = apiService
            async let providerData = try? service.data(for: .proxyProviders)
            let confirmation = try await service.data(for: .proxies)
            let confirmedGroups = try await Self.decodeGroups(confirmation, providerData: providerData)
            guard targetGroups.allSatisfy({ target in
                confirmedGroups.first(where: { $0.name == target })?
                    .nodes.first(where: \.isSelected)?.name == nodeName
            }) else {
                throw AutomationControlError.operationFailed("Mihomo did not apply the requested node selection.")
            }
            try Task.checkCancellation()
            if let profileID = selectedManagedProfileID {
                let selections = Dictionary(uniqueKeysWithValues: targetGroups.map { ($0, nodeName) })
                try proxySelectionRepository.save(selections, profileID: profileID)
            }
            committed = true
            routeDidChange()
            publishGroups(confirmedGroups)
            try await closeAffectedConnections(for: targetGroups)
            lastErrorMessage = nil
            if isStarted { scheduleIdentityRefresh() }
            return .success(())
        } catch {
            let failure = error.localizedDescription
            // If one selector or the disk write fails, compensate only our uncommitted writes.
            // A failure closing old connections must leave a committed choice intact.
            let changed = accepted
            let rollbackError = await Task { @MainActor in
                var detail: String?
                if !committed, !changed.isEmpty {
                    self.routeDidChange()
                    do {
                        try await self.restoreChangedSelectors(changed, previous: previous, attempted: nodeName)
                    } catch {
                        detail = error.localizedDescription
                    }
                }
                await self.fetchProxies()
                return detail
            }.value
            lastErrorMessage = rollbackError.map { rollbackFailure(failure, $0) } ?? failure
            if isStarted { scheduleIdentityRefresh() }
            return .failure(error)
        }
    }

    private func restoreChangedSelectors(_ changed: [String], previous: [String: String], attempted: String) async throws {
        let groups = try await Self.decodeGroups(apiService.data(for: .proxies))
        var restored = [String: String]()
        for selector in changed.reversed() {
            let actual = groups.first(where: { $0.name == selector })?.nodes.first(where: \.isSelected)?.name
            guard actual == attempted, let old = previous[selector], old != attempted else { continue }
            _ = try await apiService.data(for: .changeProxy(group: selector, proxy: old))
            restored[selector] = old
        }
        guard !restored.isEmpty else { return }
        let confirmed = try await Self.decodeGroups(apiService.data(for: .proxies))
        guard restored.allSatisfy({ selector, expected in
            confirmed.first(where: { $0.name == selector })?.nodes.first(where: \.isSelected)?.name == expected
        }) else { throw AutomationControlError.operationFailed(text(.selectorRollbackUnconfirmed)) }
    }

    private func closeAffectedConnections(for targetGroups: [String]) async throws {
        let plan: ProxyConnectionClosePlan
        if let data = try? await apiService.data(for: .connections),
           let snapshot = try? await TelemetryStore.decodeConnections(data) {
            plan = ProxyConnectionClosePlan.plan(entries: snapshot.entries, targetGroups: targetGroups)
        } else {
            plan = .closeAll
        }
        switch plan {
        case .none:
            return
        case .closeAll:
            _ = try await apiService.data(for: .closeAllConnections)
        case let .closeSpecific(ids):
            let service = apiService
            let maxConcurrency = 8
            var firstError: Error?
            for batchStart in stride(from: 0, to: ids.count, by: maxConcurrency) {
                let batch = ids[batchStart..<min(batchStart + maxConcurrency, ids.count)]
                await withTaskGroup(of: Error?.self) { group in
                    for id in batch {
                        group.addTask {
                            do {
                                _ = try await service.data(for: .closeConnection(id: id))
                                return nil
                            } catch {
                                return error
                            }
                        }
                    }
                    for await error in group {
                        if let error, firstError == nil {
                            firstError = error
                        }
                    }
                }
            }
            if let firstError {
                throw firstError
            }
        }
    }

    nonisolated private static func latencyPlan(
        groups: [ProxyGroup], settings: LatencyTestSettings
    ) async -> LatencyTestBatchPlan {
        LatencyTestPlanner.plan(groups: groups, settings: settings)
    }

    public func delayTestAll() async {
        guard !isLatencyTesting, !Task.isCancelled else {
            return
        }
        isLatencyTesting = true
        defer { isLatencyTesting = false }
        await runtime.begin()
        let controllerAvailable = await ensureControllerAvailable(configPath: configPath)
        runtime.end()
        guard controllerAvailable, !Task.isCancelled else {
            return
        }
        let generation = runtimeGeneration
        let routeRevision = identityRouteRevision
        let settings = latencyTestSettings
        let plan = await Self.latencyPlan(groups: proxyGroups, settings: settings)
        guard !Task.isCancelled, generation == runtimeGeneration, routeRevision == identityRouteRevision else { return }
        let service = apiService
        let plannedNames = plan.nodeNames
        guard !plannedNames.isEmpty else {
            lastErrorMessage = "No concrete proxy nodes are available for latency testing."
            return
        }
        latencyTestProgress = LatencyTestProgress(completed: 0, total: plannedNames.count)
        var initial = proxyGroups
        for groupIndex in initial.indices {
            for nodeIndex in initial[groupIndex].nodes.indices
            where plannedNames.contains(initial[groupIndex].nodes[nodeIndex].name) {
                initial[groupIndex].nodes[nodeIndex].latency = nil
            }
        }
        proxyGroups = initial

        var successfulNodeNames = Set<String>()
        var completedNodeNames = Set<String>()
        var fallbackTestsByName = Dictionary(
            uniqueKeysWithValues: plan.fallbackTests.map { ($0.proxyName, $0) }
        )
        func isCurrentTest() -> Bool {
            !Task.isCancelled && generation == runtimeGeneration && routeRevision == identityRouteRevision
        }
        func publish(
            delays: [String: Int],
            completed names: Set<String>
        ) {
            guard isCurrentTest() else { return }
            completedNodeNames.formUnion(names)
            latencyTestProgress = LatencyTestProgress(
                completed: completedNodeNames.count,
                total: plannedNames.count
            )
            successfulNodeNames.formUnion(delays.keys)
            if !delays.isEmpty {
                let measuredAt = nowProvider()
                var updatedGroups = proxyGroups
                for groupIndex in updatedGroups.indices {
                    for nodeIndex in updatedGroups[groupIndex].nodes.indices {
                        let nodeName = updatedGroups[groupIndex].nodes[nodeIndex].name
                        if let latency = delays[nodeName] {
                            updatedGroups[groupIndex].nodes[nodeIndex].latency = latency
                            updatedGroups[groupIndex].nodes[nodeIndex].latencyMeasuredAt = measuredAt
                        }
                    }
                }
                proxyGroups = updatedGroups
            }
        }

        for batchStart in stride(
            from: 0,
            to: plan.groupTests.count,
            by: LatencyTestPlan.maximumConcurrentGroupTests
        ) {
            guard isCurrentTest() else { return }
            let batchEnd = min(
                batchStart + LatencyTestPlan.maximumConcurrentGroupTests,
                plan.groupTests.count
            )
            let batch = plan.groupTests[batchStart..<batchEnd]
            await withTaskGroup(of: (LatencyGroupTest, [String: Int]).self) { taskGroup in
                for test in batch {
                    taskGroup.addTask {
                        let delays = (try? await service.groupDelays(
                            group: test.groupName,
                            url: test.url,
                            timeout: settings.timeoutMilliseconds
                        )) ?? [:]
                        return (test, delays)
                    }
                }
                for await (test, delays) in taskGroup {
                    guard isCurrentTest() else {
                        taskGroup.cancelAll()
                        break
                    }
                    let validDelays = delays.filter { nodeName, delay in
                        test.nodeNames.contains(nodeName)
                            && LatencyTestSettings.validMeasuredDelay(delay) != nil
                    }
                    let measuredNodeNames = Set(validDelays.keys)
                    publish(delays: validDelays, completed: measuredNodeNames)
                    for fallback in test.fallbackTests(excluding: measuredNodeNames) {
                        fallbackTestsByName[fallback.proxyName] = fallback
                    }
                }
            }
        }

        let fallbackTests = fallbackTestsByName.values
            .filter { !successfulNodeNames.contains($0.proxyName) }
            .sorted { $0.proxyName < $1.proxyName }
        for batchStart in stride(
            from: 0,
            to: fallbackTests.count,
            by: LatencyTestPlan.maximumConcurrentFallbackTests
        ) {
            guard isCurrentTest() else { return }
            let batchEnd = min(
                batchStart + LatencyTestPlan.maximumConcurrentFallbackTests,
                fallbackTests.count
            )
            let batch = fallbackTests[batchStart..<batchEnd]
            await withTaskGroup(of: (String, Int?).self) { taskGroup in
                for test in batch {
                    taskGroup.addTask {
                        let latency = await service.proxyDelay(
                            proxy: test.proxyName,
                            url: test.url,
                            timeout: settings.timeoutMilliseconds,
                            provider: test.providerName
                        )
                        return (test.proxyName, latency)
                    }
                }
                var completed = Set<String>()
                var measured = [String: Int]()
                for await (nodeName, latency) in taskGroup {
                    guard isCurrentTest() else {
                        taskGroup.cancelAll()
                        return
                    }
                    completed.insert(nodeName)
                    measured[nodeName] = latency
                }
                publish(delays: measured, completed: completed)
            }
        }
        guard isCurrentTest() else { return }
        lastErrorMessage = !successfulNodeNames.isEmpty
            ? nil
            : "No proxy returned a successful delay measurement."
    }

    public func delayTestNode(groupName: String, nodeName: String) async {
        guard !nodeName.isEmpty,
              !testingLatencyNodeNames.contains(nodeName),
              !Task.isCancelled else {
            return
        }
        guard let node = proxyGroups
            .first(where: { $0.name == groupName })?
            .nodes.first(where: { $0.name == nodeName }),
              !node.isGroup else {
            return
        }
        testingLatencyNodeNames.insert(nodeName)
        defer { testingLatencyNodeNames.remove(nodeName) }

        if !coreService.isProcessRunning {
            await runtime.begin()
            let controllerAvailable = await ensureControllerAvailable(configPath: configPath)
            runtime.end()
            guard controllerAvailable, !Task.isCancelled else { return }
        }

        let generation = runtimeGeneration
        let routeRevision = identityRouteRevision
        let settings = latencyTestSettings
        let testURL = LatencyTestTargetResolver.testURL(
            nodeName: nodeName,
            groups: proxyGroups,
            settings: settings
        )
        let providerName = node.providerName ?? proxyGroups.lazy
            .flatMap(\.nodes)
            .first(where: { $0.name == nodeName && $0.providerName != nil })?
            .providerName
        let service = apiService

        var cleared = proxyGroups
        for groupIndex in cleared.indices {
            for nodeIndex in cleared[groupIndex].nodes.indices
            where cleared[groupIndex].nodes[nodeIndex].name == nodeName {
                cleared[groupIndex].nodes[nodeIndex].latency = nil
            }
        }
        proxyGroups = cleared

        let rawLatency = await service.proxyDelay(
            proxy: nodeName,
            url: testURL,
            timeout: settings.timeoutMilliseconds,
            provider: providerName
        )
        guard !Task.isCancelled,
              generation == runtimeGeneration,
              routeRevision == identityRouteRevision else {
            return
        }
        guard let validLatency = rawLatency.flatMap(LatencyTestSettings.validMeasuredDelay) else {
            return
        }
        let measuredAt = nowProvider()
        var updated = proxyGroups
        for groupIndex in updated.indices {
            for nodeIndex in updated[groupIndex].nodes.indices
            where updated[groupIndex].nodes[nodeIndex].name == nodeName {
                updated[groupIndex].nodes[nodeIndex].latency = validLatency
                updated[groupIndex].nodes[nodeIndex].latencyMeasuredAt = measuredAt
            }
        }
        proxyGroups = updated
    }

    /// Menu presentation is read-only, even for a cold or stalled controller.
    public func refreshVisibleProxies() async {
        guard !Task.isCancelled, !isRuntimeTransitioning, coreService.isProcessRunning else { return }
        await fetchProxies()
    }

    public func refreshProxies() async {
        guard !Task.isCancelled else { return }
        if coreService.isProcessRunning {
            await refreshVisibleProxies()
            return
        }
        guard !isStarted, !isCoreRunning else { return }
        await runtime.begin()
        defer { runtime.end() }
        guard !Task.isCancelled, await ensureControllerAvailable(configPath: configPath) else { return }
        await fetchProxies()
    }

    nonisolated private static func decodeGroups(_ data: Data, providerData: Data? = nil) async throws -> [ProxyGroup] {
        try Task.checkCancellation()
        return try MihomoAPIDecoder.proxyGroups(from: data, providerData: providerData)
    }

    func fetchProxies() async {
        let generation = runtimeGeneration
        let revision = runtime.revision
        telemetry.proxyRequest &+= 1
        let request = telemetry.proxyRequest
        let profileID = selectedManagedProfileID
        let service = apiService
        do {
            async let providerData = try? service.data(for: .proxyProviders)
            let data = try await service.data(for: .proxies)
            let groups = try await Self.decodeGroups(data, providerData: providerData)
            guard !Task.isCancelled, generation == runtimeGeneration, profileID == selectedManagedProfileID,
                  revision == runtime.revision, request == telemetry.proxyRequest else { return }
            publishGroups(groups)
        } catch {
            guard !Task.isCancelled, generation == runtimeGeneration, profileID == selectedManagedProfileID,
                  revision == runtime.revision, request == telemetry.proxyRequest else { return }
            telemetry.proxyError = error.localizedDescription
        }
    }

    public func refreshProxiesAndLatency() async {
        transientErrorMessage = nil
        await refreshProxies()
        guard !Task.isCancelled, transientErrorMessage == nil, telemetry.proxyError == nil, !proxyGroups.isEmpty else {
            return
        }
        await delayTestAll()
    }

    public func applyProxyResponse(_ data: Data) {
        applyProxyResponse(data, profileID: selectedManagedProfileID)
    }

    func applyProxyResponse(_ data: Data, providerData: Data? = nil, profileID: ManagedProfile.ID?) {
        guard profileID == selectedManagedProfileID else { return }
        do {
            publishGroups(try MihomoAPIDecoder.proxyGroups(from: data, providerData: providerData))
        } catch {
            telemetry.proxyError = error.localizedDescription
        }
    }

    private func publishGroups(_ decoded: [ProxyGroup]) {
        var groups = decoded
        let measuredLatencies = Dictionary(
            selectedProfileProxyGroups
                .flatMap(\.nodes)
                .compactMap { node in
                    node.latency.map { (node.name, (delay: $0, measuredAt: node.latencyMeasuredAt)) }
                },
            uniquingKeysWith: { current, _ in current }
        )
        for groupIndex in groups.indices {
            for nodeIndex in groups[groupIndex].nodes.indices {
                let node = groups[groupIndex].nodes[nodeIndex]
                if let cached = measuredLatencies[node.name] {
                    let hasNewerHistory: Bool = if let freshDate = node.latencyMeasuredAt, node.latency != nil {
                        cached.measuredAt.map { freshDate > $0 } ?? true
                    } else {
                        false
                    }
                    if !hasNewerHistory {
                        groups[groupIndex].nodes[nodeIndex].latency = cached.delay
                        groups[groupIndex].nodes[nodeIndex].latencyMeasuredAt = cached.measuredAt
                    }
                }
            }
        }
        proxyGroups = groups
        saveAutomationProxyCatalog()
        telemetry.proxyError = nil
    }

    func restoreSavedProxySelections() async {
        guard let profileID = selectedManagedProfileID,
              let selections = try? proxySelectionRepository.selections(profileID: profileID) else {
            return
        }
        for (selector, node) in selections {
            _ = try? await apiService.data(for: .changeProxy(group: selector, proxy: node))
        }
    }
}
