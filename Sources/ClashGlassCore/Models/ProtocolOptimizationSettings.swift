import Foundation

public enum HysteriaBandwidthPreset: String, CaseIterable, Codable, Equatable, Identifiable, Sendable {
    case profileDefault
    case mobile
    case balanced
    case gigabit

    public var id: Self { self }

    public var up: String? {
        switch self {
        case .profileDefault:
            nil
        case .mobile:
            "20 Mbps"
        case .balanced:
            "50 Mbps"
        case .gigabit:
            "100 Mbps"
        }
    }

    public var down: String? {
        switch self {
        case .profileDefault:
            nil
        case .mobile:
            "80 Mbps"
        case .balanced:
            "200 Mbps"
        case .gigabit:
            "500 Mbps"
        }
    }

    public var rateSummary: String? {
        switch self {
        case .profileDefault:
            nil
        case .mobile:
            "20 / 80 Mbps"
        case .balanced:
            "50 / 200 Mbps"
        case .gigabit:
            "100 / 500 Mbps"
        }
    }
}

public struct ProtocolOptimizationSettings: Equatable, Sendable {
    public var enabled: Bool
    public var hysteriaBandwidth: HysteriaBandwidthPreset

    public static let standard = ProtocolOptimizationSettings(
        enabled: true,
        hysteriaBandwidth: .profileDefault
    )
    public static let disabled = ProtocolOptimizationSettings(
        enabled: false,
        hysteriaBandwidth: .profileDefault
    )

    public static let tcpKeepAliveIdle = 30
    public static let tcpKeepAliveInterval = 15
    public static let hysteriaUDPMTU = 1200
    public static let hysteriaHopInterval = "30-90"
    public static let hysteriaInitStreamWindow = 4_194_304
    public static let hysteriaMaxStreamWindow = 8_388_608
    public static let hysteriaInitConnWindow = 10_485_760
    public static let hysteriaMaxConnWindow = 16_777_216

    public init(enabled: Bool = true, hysteriaBandwidth: HysteriaBandwidthPreset = .profileDefault) {
        self.enabled = enabled
        self.hysteriaBandwidth = hysteriaBandwidth
    }
}
