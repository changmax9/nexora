import AppKit
import CoreLocation
import CoreWLAN
import Foundation
import NexoraRuntime

public struct WiFiNetworkRule: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var ssid: String
    public var mode: OutboundMode
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        ssid: String,
        mode: OutboundMode = .direct,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.ssid = Self.normalizedSSID(ssid)
        self.mode = mode
        self.isEnabled = isEnabled
    }

    public static func normalizedSSID(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var normalizedMatchKey: String {
        Self.normalizedSSID(ssid).lowercased()
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case ssid
        case mode
        case isEnabled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        ssid = Self.normalizedSSID(try container.decode(String.self, forKey: .ssid))
        let rawMode = try container.decode(String.self, forKey: .mode)
        mode = OutboundMode(rawValue: rawMode) ?? .rule
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(ssid, forKey: .ssid)
        try container.encode(mode.rawValue, forKey: .mode)
        try container.encode(isEnabled, forKey: .isEnabled)
    }
}

public enum WiFiRuleEvaluator {
    public static func normalizedSSID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = WiFiNetworkRule.normalizedSSID(raw)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func matchingRule(
        for ssid: String?,
        in rules: [WiFiNetworkRule]
    ) -> WiFiNetworkRule? {
        guard let normalized = normalizedSSID(ssid)?.lowercased() else {
            return nil
        }
        return rules.first { rule in
            guard rule.isEnabled else { return false }
            let key = rule.normalizedMatchKey
            return !key.isEmpty && key == normalized
        }
    }

    public static func targetMode(
        for ssid: String?,
        in rules: [WiFiNetworkRule]
    ) -> OutboundMode? {
        matchingRule(for: ssid, in: rules)?.mode
    }
}

public enum WiFiLocationAuthorization: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted

    public var canReadSSID: Bool {
        self == .authorized
    }

    public var needsSystemSettings: Bool {
        self == .denied || self == .restricted
    }

    static func from(_ status: CLAuthorizationStatus) -> Self {
        switch status {
        case .notDetermined:
            return .notDetermined
        case .authorizedAlways:
            return .authorized
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        @unknown default:
            return .notDetermined
        }
    }
}

@MainActor
public protocol WiFiSSIDProviding: AnyObject {
    var authorizationStatus: WiFiLocationAuthorization { get }
    func currentSSID() -> String?
    func fetchCurrentSSID() async -> String?
    func requestAuthorization()
    func openLocationSettings()
    func setAuthorizationObserver(_ handler: (@MainActor (WiFiLocationAuthorization) -> Void)?)
    func startMonitoring(onSSIDChange: @escaping @MainActor () -> Void)
    func stopMonitoring()
}

public extension WiFiSSIDProviding {
    func fetchCurrentSSID() async -> String? {
        currentSSID()
    }
}

@MainActor
public final class SystemWiFiAutomationService: NSObject, WiFiSSIDProviding, CWEventDelegate, CLLocationManagerDelegate {
    private var locationManager: CLLocationManager?
    private nonisolated(unsafe) var isMonitoringEvents = false
    private var onSSIDChange: (@MainActor () -> Void)?
    private var onAuthorizationChange: (@MainActor (WiFiLocationAuthorization) -> Void)?

    public override init() {
        super.init()
    }

    deinit {
        if isMonitoringEvents {
            let client = CWWiFiClient.shared()
            try? client.stopMonitoringEvent(with: .ssidDidChange)
            try? client.stopMonitoringEvent(with: .linkDidChange)
            if (client.delegate as AnyObject?) === self {
                client.delegate = nil
            }
        }
    }

    public var authorizationStatus: WiFiLocationAuthorization {
        WiFiLocationAuthorization.from(ensureLocationManager().authorizationStatus)
    }

    public func currentSSID() -> String? {
        guard authorizationStatus.canReadSSID else { return nil }
        return WiFiRuleEvaluator.normalizedSSID(CWWiFiClient.shared().interface()?.ssid())
    }

    public func fetchCurrentSSID() async -> String? {
        guard authorizationStatus.canReadSSID else { return nil }
        return await Task.detached(priority: .utility) {
            WiFiRuleEvaluator.normalizedSSID(CWWiFiClient.shared().interface()?.ssid())
        }.value
    }

    public func requestAuthorization() {
        let manager = ensureLocationManager()
        let status = WiFiLocationAuthorization.from(manager.authorizationStatus)
        guard status == .notDetermined else {
            onAuthorizationChange?(status)
            return
        }
        manager.requestWhenInUseAuthorization()
    }

    public func openLocationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    public func setAuthorizationObserver(_ handler: (@MainActor (WiFiLocationAuthorization) -> Void)?) {
        onAuthorizationChange = handler
    }

    public func startMonitoring(onSSIDChange: @escaping @MainActor () -> Void) {
        self.onSSIDChange = onSSIDChange
        _ = ensureLocationManager()
        guard !isMonitoringEvents else { return }
        let client = CWWiFiClient.shared()
        client.delegate = self
        try? client.startMonitoringEvent(with: .ssidDidChange)
        try? client.startMonitoringEvent(with: .linkDidChange)
        isMonitoringEvents = true
    }

    public func stopMonitoring() {
        onSSIDChange = nil
        guard isMonitoringEvents else { return }
        let client = CWWiFiClient.shared()
        try? client.stopMonitoringEvent(with: .ssidDidChange)
        try? client.stopMonitoringEvent(with: .linkDidChange)
        if (client.delegate as AnyObject?) === self {
            client.delegate = nil
        }
        isMonitoringEvents = false
    }

    private func ensureLocationManager() -> CLLocationManager {
        if let locationManager {
            return locationManager
        }
        let manager = CLLocationManager()
        manager.delegate = self
        locationManager = manager
        return manager
    }

    private func notifySSIDChange() {
        onSSIDChange?()
    }

    private func notifyAuthorizationChange(_ status: WiFiLocationAuthorization) {
        onAuthorizationChange?(status)
    }

    nonisolated public func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        Task { @MainActor [weak self] in
            self?.notifySSIDChange()
        }
    }

    nonisolated public func linkDidChangeForWiFiInterface(withName interfaceName: String) {
        Task { @MainActor [weak self] in
            self?.notifySSIDChange()
        }
    }

    nonisolated public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = WiFiLocationAuthorization.from(manager.authorizationStatus)
        Task { @MainActor [weak self] in
            self?.notifyAuthorizationChange(status)
        }
    }
}
