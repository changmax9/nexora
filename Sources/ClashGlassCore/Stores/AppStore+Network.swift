import Foundation
import NexoraRuntime

extension AppStore {
    func routeDidChange() {
        identityRouteRevision &+= 1
        invalidateNetworkDiagnosis()
    }

    func scheduleIdentityRefresh() {
        identityRefreshTask?.cancel()
        identityRefreshTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.refreshNetworkIdentity()
        }
    }

    public func refreshNetworkIdentityIfNeeded() async {
        guard !isRefreshingNetworkIdentity,
              lastIdentityAttempt.map({ nowProvider().timeIntervalSince($0) >= 60 }) ?? true else { return }
        await refreshNetworkIdentity()
    }

    struct IdentityRoute: Equatable {
        let runtime: Int
        let revision: Int
        let started: Bool
        let mode: OutboundMode
        let tun: Bool
        let host: String
        let port: Int
    }

    private var identityRoute: IdentityRoute {
        IdentityRoute(runtime: runtimeGeneration, revision: identityRouteRevision, started: isStarted,
                      mode: selectedMode, tun: isTunEnabled, host: proxyHost, port: httpPort)
    }

    public func refreshNetworkIdentity() async {
        _ = await lookupNetworkIdentity()
    }

    private func lookupNetworkIdentity() async -> Bool {
        let route = identityRoute
        lastIdentityAttempt = nowProvider()
        networkIdentityGeneration += 1
        let requestGeneration = networkIdentityGeneration
        isRefreshingNetworkIdentity = true
        defer {
            if requestGeneration == networkIdentityGeneration {
                isRefreshingNetworkIdentity = false
            }
        }
        func isCurrentRequest() -> Bool {
            !Task.isCancelled && requestGeneration == networkIdentityGeneration
                && route == identityRoute
        }
        if let localIP = networkIdentityService.localIPv4Address() {
            intranetIP = localIP
        }
        let directEgressKind: NetworkEgressKind = if await networkIdentityService.hasActiveSystemTunnel() {
            .systemTunnel
        } else {
            .direct
        }
        do {
            let identity: NetworkIdentity
            let resolvedEgress: NetworkEgressKind
            if route.started {
                do {
                    identity = try await networkIdentityService.fetchViaProxy(host: route.host, port: route.port)
                    resolvedEgress = .proxy
                } catch {
                    guard isCurrentRequest() else { return false }
                    // A failed location provider cannot establish that traffic switched to direct.
                    guard lastSuccessfulIdentityRoute != route,
                          error as? NetworkIdentityError != .rateLimited else { throw error }
                    identity = try await networkIdentityService.fetchDirect()
                    resolvedEgress = directEgressKind
                }
            } else {
                identity = try await networkIdentityService.fetchDirect()
                resolvedEgress = directEgressKind
            }
            guard isCurrentRequest() else { return false }
            guard NetworkAddressPolicy.isIPv4(identity.ip) else {
                throw NetworkIdentityError.invalidResponse(
                    "The network identity service returned IPv6."
                )
            }
            lastSuccessfulIdentityRoute = route
            externalIP = identity.ip
            networkCountryCode = identity.countryCode
            networkCountryName = identity.countryName
            networkEgressKind = resolvedEgress
            return true
        } catch {
            guard isCurrentRequest() else { return false }
            guard lastSuccessfulIdentityRoute != route else { return false }
            lastSuccessfulIdentityRoute = nil
            externalIP = "Unavailable"
            networkCountryCode = ""
            networkCountryName = ""
            networkEgressKind = .unavailable
            return false
        }
    }

    public func runNetworkDiagnosis() async {
        guard !isRunningNetworkDiagnosis else { return }
        cancelDiagnosticExplanation()
        diagnostics.isRunningNetworkDiagnosis = true
        defer { diagnostics.isRunningNetworkDiagnosis = false }
        let generation = runtimeGeneration
        let route = identityRoute
        let hasFreshIdentity = await lookupNetworkIdentity()
        guard route == identityRoute, !Task.isCancelled else { return }
        let egress = networkEgressKind
        let revision = diagnostics.networkDiagnosticRevision
        let activeSystemTunnel = await networkIdentityService.hasActiveSystemTunnel()
        let targets = NetworkPortTarget.standard(
            httpPort: httpPort,
            socksPort: socksPort,
            controllerPort: controllerURL.port ?? 9090
        )
        let targetPorts = Array(Set(targets.map(\.port))).sorted()
        let shouldVerifyPrivilegedPorts = coreService.isPrivilegedRunning
        async let portChecks = networkPortProbe(targets)
        async let verifiedPrivilegedPorts: Set<Int> = shouldVerifyPrivilegedPorts
            ? await coreService.verifiedListeningPorts(for: targetPorts)
            : []
        async let dnsChecks = networkDNSProbe(NetworkDNSTarget.standard)
        async let endpointChecks = networkEndpointProbe(NetworkEndpointTarget.standard)
        let probedPorts = await portChecks
        let verifiedPorts = await verifiedPrivilegedPorts
        let dns = await dnsChecks
        let endpoints = await endpointChecks
        guard generation == runtimeGeneration, revision == diagnostics.networkDiagnosticRevision,
              egress == networkEgressKind, !Task.isCancelled else { return }
        let corePID = coreService.processIdentifier
        let ports = NetworkPortProbe.applyingHelperVerification(
            to: probedPorts,
            verifiedPorts: verifiedPorts,
            coreProcessID: corePID
        )
        let snapshot = NetworkDiagnosticSnapshot(
                isStarted: isStarted,
                isSystemProxyEnabled: isSystemProxyEnabled,
                isTunEnabled: isTunEnabled,
                activeSystemTunnel: activeSystemTunnel,
                egressKind: hasFreshIdentity ? egress : .unavailable,
                externalIP: hasFreshIdentity ? externalIP : "Unavailable",
                countryCode: hasFreshIdentity ? networkCountryCode : "",
                countryName: hasFreshIdentity ? networkCountryName : "",
                intranetIP: intranetIP,
                httpPort: httpPort,
                socksPort: socksPort,
                selectedMode: selectedMode,
                selectedProfile: menuBarProfileTitle,
                portChecks: ports,
                dnsChecks: dns,
                endpointChecks: endpoints,
                coreProcessID: corePID
        )
        diagnostics.publish(snapshot, hasSystemProxyError: systemProxyErrorMessage != nil, language: language)
    }

    public func compareWebsite() async {
        guard !websiteComparison.isRunning else { return }
        let revision = diagnostics.networkDiagnosticRevision
        let systemTunnel = await networkIdentityService.hasActiveSystemTunnel()
        guard revision == diagnostics.networkDiagnosticRevision, !Task.isCancelled else { return }
        await websiteComparison.run(context: .init(
            proxy: isCoreRunning || isStarted ? .init(host: proxyHost, port: httpPort) : nil,
            mode: selectedMode, hasSystemTunnel: isTunEnabled || systemTunnel
        ), routeSource: WebsiteRouteSource(controller: apiService) { [coreService] in
            await coreService.recentRoutingOutput()
        })
    }
    public func refreshDiagnosticModelAvailability() { diagnostics.refreshDiagnosticModelAvailability() }
    public func cancelDiagnosticExplanation() { diagnostics.cancelDiagnosticExplanation() }
    public func explainNetworkDiagnosis() async { await diagnostics.explainNetworkDiagnosis(language: language) }

    func invalidateNetworkDiagnosis() {
        websiteComparison.invalidate()
        diagnostics.invalidate()
    }
}
