import NexoraRuntime
import Observation

/// All lifecycle writes are serialized across MainActor suspension points.
/// Read-only requests use a revision and never take ownership of a transition.
@Observable @MainActor
final class RuntimeCoordinator {
    var snapshot = RuntimeSnapshot()
    private(set) var isTransitioning = false
    private(set) var revision = 0
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var pendingMode: OutboundMode?
    @ObservationIgnored var isApplyingMode = false

    /// Establish the startup barrier synchronously, before launch events or App Intents arrive.
    func prepareForLaunch(_ load: @escaping @MainActor () async -> Void) {
        precondition(!isTransitioning)
        isTransitioning = true
        Task { @MainActor in
            defer { end() }
            await load()
        }
    }

    func begin() async {
        if isTransitioning {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            isTransitioning = true
        }
        revision &+= 1
    }

    func end() {
        revision &+= 1
        if waiters.isEmpty {
            isTransitioning = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
