public enum OutboundMode: String, CaseIterable, Identifiable, Sendable {
    case rule
    case global
    case direct

    public var id: Self { self }
}

public enum CoreRuntimeStatus: Equatable, Sendable {
    case stopped
    case starting
    case running
    case missingCoreBinary
    case failed(String)

    public var failureMessage: String? {
        switch self {
        case .missingCoreBinary:
            "Mihomo core is missing."
        case let .failed(message):
            message
        default:
            nil
        }
    }
}

package enum CoreRestartIntent: Equatable, Sendable {
    case startController
    case restartController
    case restartActiveRuntime

    package static func resolve(isStarted: Bool, isCoreRunning: Bool) -> Self {
        if isStarted {
            return .restartActiveRuntime
        }
        return isCoreRunning ? .restartController : .startController
    }
}

/// A preview never owns the system route. The desired settings survive a stopped session.
public struct RuntimeSnapshot: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case stopped, controllerOnly, connecting, connected, recovering, cleanupPending, failed
    }

    public enum Controller: Equatable, Sendable {
        case none, ordinary, privileged
    }

    public package(set) var controller: Controller = .none
    public package(set) var status: CoreRuntimeStatus = .stopped
    public package(set) var connected = false
    public package(set) var systemProxy = false
    public package(set) var tun = false
    public package(set) var desiredTUN = false
    public package(set) var confirmedMode: OutboundMode = .rule
    public package(set) var desiredMode: OutboundMode = .rule
    public package(set) var stagedMode: OutboundMode?
    public package(set) var stagedTUN: Bool?
    public package(set) var sessionID = 0
    package var connecting = false
    package var recovering = false
    package var cleanupPending = false

    package init() {}

    public var phase: Phase {
        if cleanupPending { return .cleanupPending }
        if recovering { return .recovering }
        if connecting || status == .starting { return .connecting }
        if connected { return .connected }
        if controller != .none { return .controllerOnly }
        return status.failureMessage == nil ? .stopped : .failed
    }

    package mutating func didStop() {
        connected = false
        controller = .none
        tun = false
    }

    package func needsPrivilegedController(connecting: Bool, supportsTUN: Bool) -> Bool {
        connecting && supportsTUN && (stagedTUN ?? desiredTUN)
    }
}
