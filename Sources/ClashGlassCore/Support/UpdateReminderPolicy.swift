import Foundation
import NexoraRuntime

public enum ManualUpdateCheckResult: Equatable, Sendable {
    case updateAvailable(currentVersion: String, latestVersion: String)
    case upToDate(currentVersion: String)
    case failed(message: String)
}

public enum UpdateReminderPolicy {
    public static func shouldShowCapsule(
        standardDriverWillShowUpdate: Bool,
        updateIsNotDownloaded: Bool
    ) -> Bool {
        !standardDriverWillShowUpdate && updateIsNotDownloaded
    }
}

public enum AutomaticUpdateInstallAction: Equatable, Sendable {
    case installImmediately(reconnectOnRelaunch: Bool)
    case deferUntilIdleOrWake
}

public enum AutomaticUpdateInstallPolicy {
    /// Decides when a Sparkle update that has already been downloaded and signature-verified
    /// can be applied silently without disrupting an active user session or live VPN traffic.
    public static func action(
        isConnected: Bool,
        isRuntimeTransitioning: Bool,
        isMainWindowVisible: Bool,
        isCriticalUpdate: Bool,
        onSystemWake: Bool = false
    ) -> AutomaticUpdateInstallAction {
        guard !isRuntimeTransitioning else {
            return .deferUntilIdleOrWake
        }
        if !isConnected {
            if !isMainWindowVisible || isCriticalUpdate || onSystemWake {
                return .installImmediately(reconnectOnRelaunch: false)
            }
            return .deferUntilIdleOrWake
        }
        // On system wake, macOS has already suspended sockets; applying the staged update now
        // and reconnecting automatically on relaunch avoids dropping an active foreground session.
        if onSystemWake {
            return .installImmediately(reconnectOnRelaunch: true)
        }
        return .deferUntilIdleOrWake
    }
}

/// One-shot, short-lived launch snapshot used to restore Nexora's active connection
/// (including outbound mode, TUN state, and system proxy state) right after a silent
/// background update relaunches the app.
public struct AutoUpdateReconnectSnapshot: Codable, Equatable, Sendable {
    public let deadline: TimeInterval
    public let tunEnabled: Bool
    public let systemProxyEnabled: Bool
    public let modeRawValue: String

    public var mode: OutboundMode {
        OutboundMode(rawValue: modeRawValue) ?? .rule
    }

    public init(
        deadline: TimeInterval,
        tunEnabled: Bool,
        systemProxyEnabled: Bool,
        mode: OutboundMode
    ) {
        self.deadline = deadline
        self.tunEnabled = tunEnabled
        self.systemProxyEnabled = systemProxyEnabled
        self.modeRawValue = mode.rawValue
    }
}

public enum AutoUpdateReconnectMarker {
    public static let storageKey = "nexora.reconnectAfterAutoUpdateSnapshot"
    public static let defaultTTL: TimeInterval = 180

    public static func arm(
        in defaults: UserDefaults,
        tunEnabled: Bool = false,
        systemProxyEnabled: Bool = true,
        mode: OutboundMode = .rule,
        now: Date = Date(),
        ttl: TimeInterval = defaultTTL
    ) {
        let snapshot = AutoUpdateReconnectSnapshot(
            deadline: now.addingTimeInterval(ttl).timeIntervalSince1970,
            tunEnabled: tunEnabled,
            systemProxyEnabled: systemProxyEnabled,
            mode: mode
        )
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: storageKey)
        }
    }

    public static func consumeSnapshotIfValid(
        in defaults: UserDefaults,
        now: Date = Date()
    ) -> AutoUpdateReconnectSnapshot? {
        defer { defaults.removeObject(forKey: storageKey) }
        guard let data = defaults.data(forKey: storageKey),
              let snapshot = try? JSONDecoder().decode(AutoUpdateReconnectSnapshot.self, from: data),
              snapshot.deadline > 0,
              now.timeIntervalSince1970 <= snapshot.deadline else {
            return nil
        }
        return snapshot
    }

    public static func consumeIfValid(
        in defaults: UserDefaults,
        now: Date = Date()
    ) -> Bool {
        consumeSnapshotIfValid(in: defaults, now: now) != nil
    }
}
