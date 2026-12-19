import Foundation

/// The queue owns the receipt and the complete capture/write/verify/compensate sequence.
/// No networksetup process waits on the UI actor. Once a write starts, cancellation
/// must not skip verification or recovery.
final class SystemProxyCoordinator: @unchecked Sendable {
    struct Endpoint: Sendable {
        let host: String
        let httpPort: Int
        let socksPort: Int
    }

    enum Action: Sendable {
        case prepare
        case enable(service: String?)
        case restore
    }

    struct Outcome: Sendable {
        let receipt: SystemProxyRecoveryState?
        let error: String?
        let changed: Bool
        var unconfirmedService: String?
        var succeeded: Bool { error == nil }
    }

    private let queue = DispatchQueue(label: "com.maxchang.Nexora.system-proxy", qos: .userInitiated)
    private let service: SystemProxyService
    private let repository: SystemProxyRecoveryRepository
    private let configURL: URL
    private var receipt: SystemProxyRecoveryState?

    init(service: SystemProxyService, profiles: ManagedProfileRepository) {
        self.service = service
        self.repository = SystemProxyRecoveryRepository(rootURL: profiles.rootURL)
        self.configURL = profiles.runtimeConfigURL
    }

    func run(_ action: Action, endpoint: Endpoint, coreRunning: Bool) async -> Outcome {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.execute(action, endpoint: endpoint, coreRunning: coreRunning))
            }
        }
    }

    // Synchronous compatibility for embedders. AppKit uses the asynchronous entry point.
    func restoreSynchronously(endpoint: Endpoint, coreRunning: Bool) -> Outcome {
        queue.sync { execute(.restore, endpoint: endpoint, coreRunning: coreRunning) }
    }

    private func execute(_ action: Action, endpoint: Endpoint, coreRunning: Bool) -> Outcome {
        dispatchPrecondition(condition: .onQueue(queue))
        do {
            if receipt == nil, let saved = try repository.load() {
                if saved.isOwnedByRunningProcess {
                    if case .restore = action, !coreRunning {
                        return Outcome(receipt: nil, error: nil, changed: false)
                    }
                    throw SystemProxyError.ownedByAnotherInstance
                }
                receipt = saved
            }
            let hadReceipt = receipt != nil
            switch action {
            case .prepare:
                if !coreRunning { try restore(fallback: endpoint) }
            case .restore:
                try restore(fallback: endpoint)
            case .enable(let name):
                try enable(name: name, endpoint: endpoint)
                return Outcome(receipt: receipt, error: nil, changed: true)
            }
            return Outcome(receipt: receipt, error: nil, changed: hadReceipt && receipt == nil)
        } catch let SystemProxyError.activationNotVerified(serviceName) {
            return Outcome(receipt: receipt, error: SystemProxyError.activationNotVerified(serviceName).localizedDescription,
                           changed: false, unconfirmedService: serviceName)
        } catch {
            return Outcome(receipt: receipt, error: error.localizedDescription, changed: false)
        }
    }

    private func enable(name: String?, endpoint: Endpoint) throws {
        let path = name == nil ? service.primaryNetwork() : nil
        guard let name = name ?? path?.name, !name.isEmpty else { throw SystemProxyError.noActiveService }
        if let receipt {
            let same = receipt.serviceID.map { $0 == path?.serviceID } ?? (receipt.service == name)
            if !same { try restore(fallback: endpoint) }
        }
        let original = try receipt?.snapshot ?? service.capture(service: name).removingProxy(
            host: endpoint.host, httpPort: endpoint.httpPort, socksPort: endpoint.socksPort
        )
        let managed = SystemProxySnapshot.enabled(
            host: endpoint.host, httpPort: endpoint.httpPort, socksPort: endpoint.socksPort,
            bypassDomains: original.managedBypassDomains
        )
        let state = SystemProxyRecoveryState.ownedByCurrentProcess(
            service: name, serviceID: path?.serviceID, snapshot: original, managedProxy: managed
        )
        try repository.save(state)
        receipt = state
        do {
            try service.apply(.enable(
                service: name, host: endpoint.host, httpPort: endpoint.httpPort, socksPort: endpoint.socksPort,
                bypassDomains: managed.bypassDomains == original.bypassDomains ? nil : managed.bypassDomains
            ))
            let actual = try service.capture(service: name)
            let domains = Set((actual.bypassDomains ?? []).map { $0.lowercased() })
            guard path == nil || service.primaryNetwork()?.serviceID == path?.serviceID,
                  actual.web.hasSameEffectiveSettings(as: managed.web),
                  actual.secureWeb.hasSameEffectiveSettings(as: managed.secureWeb),
                  actual.socks.hasSameEffectiveSettings(as: managed.socks),
                  (managed.bypassDomains ?? []).allSatisfy({ domains.contains($0.lowercased()) }) else {
                throw SystemProxyError.activationNotVerified(name)
            }
        } catch {
            let failure = error.localizedDescription
            do { try restore(fallback: endpoint) }
            catch {
                throw NSError(domain: "Nexora.SystemProxy", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: failure + "\n" + error.localizedDescription])
            }
            throw error
        }
    }

    private func restore(fallback: Endpoint) throws {
        guard let state = receipt else { return }
        let name: String
        if let id = state.serviceID {
            guard let resolved = service.nameForServiceID(id) else { throw SystemProxyError.noActiveService }
            name = resolved
        } else {
            name = state.service
        }
        let managed: SystemProxySnapshot
        if let saved = state.managedProxy {
            managed = saved
        } else {
            // Receipts from older clients lack the assigned runtime ports.
            let settings = try? MihomoConfigurationInspector.inspect(url: configURL)
            managed = .enabled(host: fallback.host, httpPort: settings?.httpPort ?? fallback.httpPort,
                               socksPort: settings?.socksPort ?? fallback.socksPort)
        }
        try service.restore(
            service: name,
            snapshot: state.snapshot.removingProxy(
                host: managed.web.host, httpPort: managed.web.port, socksPort: managed.socks.port
            ),
            ownedSnapshot: managed
        )
        try repository.clear()
        receipt = nil
    }
}
