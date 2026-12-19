import Foundation
import NexoraRuntime

extension AppStore {
    public func setMainWindowVisible(_ visible: Bool) {
        guard isMainWindowVisible != visible else { return }
        isMainWindowVisible = visible
        coreService.setMainWindowVisible(visible)
        updateLiveTelemetryForPresentation()
        rescheduleRuntimeMonitorIfNeeded()
    }

    var needsLiveTrafficStream: Bool {
        isStarted && isMainWindowVisible && selectedSection == .dashboard
    }

    func updateLiveTelemetryForPresentation() {
        if needsLiveTrafficStream {
            if trafficStreamTask == nil {
                startTrafficStream()
            }
        } else {
            stopTrafficStream()
        }
        guard isStarted, isMainWindowVisible else { return }
        if selectedSection == .connections || selectedSection == .dashboard {
            Task { [weak self] in
                await self?.refreshConnections()
            }
        }
    }

    func closeConnection(_ connection: ConnectionEntry) async {
        guard let remoteID = connection.remoteID else {
            return
        }
        let generation = runtimeGeneration
        do {
            _ = try await apiService.data(for: .closeConnection(id: remoteID))
            guard generation == runtimeGeneration else { return }
            telemetry.connectionRequest &+= 1
            connections.removeAll { $0.remoteID == remoteID }
            lastErrorMessage = nil
        } catch {
            guard generation == runtimeGeneration, !Task.isCancelled else { return }
            lastErrorMessage = error.localizedDescription
        }
    }

    public func closeAllConnections() async {
        let generation = runtimeGeneration
        do {
            _ = try await apiService.data(for: .closeAllConnections)
            guard generation == runtimeGeneration else { return }
            telemetry.connectionRequest &+= 1
            connections.removeAll()
            lastErrorMessage = nil
        } catch {
            guard generation == runtimeGeneration, !Task.isCancelled else { return }
            lastErrorMessage = error.localizedDescription
        }
        await refreshConnections()
    }

    public func refreshConnections() async {
        guard isStarted else { return }
        let generation = runtimeGeneration
        let route = identityRouteRevision
        telemetry.connectionRequest &+= 1
        let request = telemetry.connectionRequest
        func isCurrent() -> Bool {
            !Task.isCancelled && generation == runtimeGeneration && isStarted
                && route == identityRouteRevision && request == telemetry.connectionRequest
        }
        do {
            let data = try await apiService.data(for: .connections)
            let snapshot = try await TelemetryStore.decodeConnections(data)
            guard isCurrent() else { return }
            telemetry.apply(snapshot)
        } catch {
            guard isCurrent() else { return }
            telemetry.connectionsError = error.localizedDescription
        }
    }

    public func applyConnectionsResponse(_ data: Data) {
        do { telemetry.apply(try MihomoAPIDecoder.connectionsSnapshot(from: data)) }
        catch { telemetry.connectionsError = error.localizedDescription }
    }

    public func applyTrafficResponse(_ data: Data) {
        telemetry.applyTrafficResponse(data, appendSample: true)
    }

    func applyLiveTrafficResponse(_ data: Data) {
        telemetry.applyTrafficResponse(data, appendSample: false)
    }

    func advanceSpeedGraph() { telemetry.advanceSpeedGraph() }
    func startTrafficStream() {
        stopTrafficStream()
        let service = apiService
        let generation = runtimeGeneration
        trafficStreamTask = Task { [weak self] in
            var retryMilliseconds = 350
            while !Task.isCancelled, self?.needsLiveTrafficStream == true {
                do {
                    for try await data in service.lineDataStream(for: .traffic) {
                        guard !Task.isCancelled, let self, self.needsLiveTrafficStream,
                              generation == self.runtimeGeneration else {
                            return
                        }
                        self.applyLiveTrafficResponse(data)
                        retryMilliseconds = 350
                    }
                } catch {
                    guard !Task.isCancelled else {
                        return
                    }
                }
                // An empty successful response also needs backoff, or EOF creates a tight loop.
                guard !Task.isCancelled, self?.needsLiveTrafficStream == true,
                      self?.runtimeGeneration == generation else { return }
                do { try await Task.sleep(for: .milliseconds(retryMilliseconds)) }
                catch { return }
                retryMilliseconds = min(retryMilliseconds * 2, 5_000)
            }
        }
    }

    func stopTrafficStream() {
        trafficStreamTask?.cancel()
        trafficStreamTask = nil
    }
}
