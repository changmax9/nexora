import Foundation
import Observation

@Observable @MainActor
final class AnnouncementStore {
    private(set) var activeAnnouncement: Announcement?
    private(set) var latestAnnouncement: Announcement?
    private let nowProvider: @Sendable () -> Date
    private let announcementService: AnnouncementService
    private let announcementDismissalStore: AnnouncementDismissalStore
    private let appVersionProvider: @Sendable () -> String?
    @ObservationIgnored private var lastSuccessfulAnnouncementFetch: Date?
    @ObservationIgnored private var isFetchingAnnouncement = false
    @ObservationIgnored private var fetchedAnnouncement: Announcement?
    @ObservationIgnored private var announcementBoundaryTask: Task<Void, Never>?
    private let announcementRefreshCooldown: TimeInterval = 1800

    init(service: AnnouncementService, defaults: UserDefaults, appVersionProvider: @escaping @Sendable () -> String?,
         nowProvider: @escaping @Sendable () -> Date) {
        announcementService = service
        announcementDismissalStore = AnnouncementDismissalStore(userDefaults: defaults)
        self.appVersionProvider = appVersionProvider
        self.nowProvider = nowProvider
    }

    deinit { announcementBoundaryTask?.cancel() }

    func checkForAnnouncement(force: Bool = false) async {
        guard !isFetchingAnnouncement else { return }
        let now = nowProvider()
        if !force,
           let lastFetch = lastSuccessfulAnnouncementFetch,
           now.timeIntervalSince(lastFetch) < announcementRefreshCooldown {
            updateAnnouncementPresentation(at: now)
            return
        }
        isFetchingAnnouncement = true
        defer { isFetchingAnnouncement = false }
        do {
            fetchedAnnouncement = try await announcementService.fetchLatestAnnouncement()
            lastSuccessfulAnnouncementFetch = nowProvider()
        } catch {
            // Offline, the last successful response still follows its local display window.
        }
        updateAnnouncementPresentation(at: nowProvider())
    }

    private func updateAnnouncementPresentation(at now: Date) {
        announcementBoundaryTask?.cancel()
        announcementBoundaryTask = nil
        if let item = fetchedAnnouncement, item.isActive(at: now, appVersion: appVersionProvider()) {
            latestAnnouncement = item
            if activeAnnouncement?.id == item.id || announcementDismissalStore.shouldPresent(item, at: now) {
                activeAnnouncement = item
            } else {
                activeAnnouncement = nil
            }
        } else {
            latestAnnouncement = nil
            activeAnnouncement = nil
        }

        let nextBoundary = [fetchedAnnouncement?.startsAt, fetchedAnnouncement?.expiresAt]
            .compactMap { $0 }.filter { $0 > now }.min()
        if let nextBoundary {
            announcementBoundaryTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(nextBoundary.timeIntervalSince(now)))
                } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.updateAnnouncementPresentation(at: self.nowProvider())
            }
        }
    }

    func dismissActiveAnnouncement() {
        guard let announcement = activeAnnouncement else { return }
        announcementDismissalStore.markDismissed(announcement, at: nowProvider())
        activeAnnouncement = nil
    }

    func reopenLatestAnnouncement() {
        guard let latest = latestAnnouncement,
              latest.isActive(at: nowProvider(), appVersion: appVersionProvider()) else {
            return
        }
        activeAnnouncement = latest
    }
}
