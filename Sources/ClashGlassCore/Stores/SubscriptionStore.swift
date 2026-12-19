import Foundation
import Observation

/// Quota reads are independent of configuration activation. Older requests cannot
/// overwrite a newer subscription download or resurrect a removed profile.
@MainActor @Observable
final class SubscriptionStore {
    private(set) var refreshing = false
    private(set) var updating: Set<UUID> = []
    private(set) var failures: Set<UUID> = []
    @ObservationIgnored private var lastQuotaCheck: [UUID: Date] = [:]
    @ObservationIgnored private var removed: Set<UUID> = []

    func begin(_ ids: Set<UUID>) -> Bool {
        guard updating.isDisjoint(with: ids) else { return false }
        updating.formUnion(ids)
        return true
    }

    func end(_ ids: Set<UUID>) { updating.subtract(ids) }

    func recordSuccess(_ id: UUID, at date: Date) {
        failures.remove(id)
        lastQuotaCheck[id] = date
    }

    func remove(_ id: UUID) {
        if refreshing { removed.insert(id) }
        failures.remove(id)
        lastQuotaCheck.removeValue(forKey: id)
    }

    func refresh(profiles: [ManagedProfile], ifStale: Bool, downloader: ManagedProfileDownloader,
                 now: () -> Date, save: (UUID, ProfileTrafficUsage) throws -> Void) async {
        guard !refreshing else { return }
        refreshing = true
        defer {
            refreshing = false
            removed.removeAll()
        }
        for profile in profiles {
            guard !Task.isCancelled else { return }
            guard let url = profile.subscriptionURL else { continue }
            let cachedQuota = profile.trafficUsage
            let previousCheck = lastQuotaCheck[profile.id]
            let lastCheck = previousCheck ?? (cachedQuota?.source == .subscription ? cachedQuota?.updatedAt : nil)
            if ifStale, let lastCheck, (0..<900).contains(now().timeIntervalSince(lastCheck)) { continue }
            do {
                let usage = try await downloader.trafficUsage(from: url)
                try Task.checkCancellation()
                guard lastQuotaCheck[profile.id] == previousCheck, !removed.contains(profile.id) else { continue }
                guard let usage else {
                    failures.insert(profile.id)
                    lastQuotaCheck[profile.id] = now()
                    continue
                }
                try save(profile.id, usage)
                recordSuccess(profile.id, at: now())
            } catch is CancellationError {
                return
            } catch {
                // Keep the last provider snapshot when offline or when a profile was deleted.
                guard !Task.isCancelled else { return }
                if lastQuotaCheck[profile.id] == previousCheck, !removed.contains(profile.id) {
                    lastQuotaCheck[profile.id] = now()
                    failures.insert(profile.id)
                }
            }
        }
    }
}
