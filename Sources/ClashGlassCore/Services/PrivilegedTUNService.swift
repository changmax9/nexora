import Foundation
import NexoraTUNSupport
import ServiceManagement

enum TUNDaemonStatus: Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
}

protocol TUNDaemonManaging: Sendable {
    func status() -> TUNDaemonStatus
    func register() throws
    func unregister() async throws
    @MainActor func openApprovalSettings()
}

struct SystemTUNDaemonManager: TUNDaemonManaging {
    private func daemonService() -> SMAppService {
        SMAppService.daemon(plistName: TUNServiceIdentity.plistName)
    }

    func status() -> TUNDaemonStatus {
        switch daemonService().status {
        case .notRegistered: return .notRegistered
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }

    func register() throws {
        try daemonService().register()
    }

    func unregister() async throws {
        try await daemonService().unregister()
    }

    @MainActor func openApprovalSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

struct TUNHealth: Sendable {
    let running: Bool
    let output: String
}

struct TUNLiveness: Sendable, Equatable {
    let running: Bool
    let processIdentifier: Int32
}

protocol TUNHelperSession: AnyObject, Sendable {
    var onConnectionLost: (@Sendable (String) -> Void)? { get set }
    func start(configuration: Data) async throws
    func stop() async
    func status() async throws -> TUNHealth
    func checkHealth() async throws -> TUNLiveness
    func flushDNSCache() async
    func verifiedListeningPorts(for ports: [Int]) async -> Set<Int>
    func invalidate()
}

extension TUNHelperSession {
    var onConnectionLost: (@Sendable (String) -> Void)? {
        get { nil }
        set {}
    }

    func checkHealth() async throws -> TUNLiveness {
        let result = try await status()
        return TUNLiveness(running: result.running, processIdentifier: 0)
    }

    func flushDNSCache() async {}
    func verifiedListeningPorts(for ports: [Int]) async -> Set<Int> { [] }
}

final class XPCTUNHelperSession: TUNHelperSession, @unchecked Sendable {
    private let connection: NSXPCConnection
    private let stateLock = NSLock()
    private var intentionallyInvalidated = false
    private var hasReportedConnectionLoss = false
    private var pendingConnectionLossMessage: String?
    private var connectionLossHandler: (@Sendable (String) -> Void)?

    var onConnectionLost: (@Sendable (String) -> Void)? {
        get { stateLock.withLock { connectionLossHandler } }
        set {
            let pendingDelivery: ((@Sendable (String) -> Void), String)? = stateLock.withLock {
                connectionLossHandler = newValue
                guard let newValue,
                      !intentionallyInvalidated,
                      !hasReportedConnectionLoss,
                      let pendingMessage = pendingConnectionLossMessage else {
                    return nil
                }
                hasReportedConnectionLoss = true
                pendingConnectionLossMessage = nil
                return (newValue, pendingMessage)
            }
            if let (handler, message) = pendingDelivery {
                handler(message)
            }
        }
    }

    init(connection: NSXPCConnection) {
        self.connection = connection
        connection.interruptionHandler = { [weak self] in
            self?.handleUnexpectedConnectionLoss("The Nexora TUN helper connection was interrupted.")
        }
        connection.invalidationHandler = { [weak self] in
            self?.handleUnexpectedConnectionLoss("The Nexora TUN helper disconnected unexpectedly.")
        }
    }

    private func handleUnexpectedConnectionLoss(_ message: String) {
        let handler: (@Sendable (String) -> Void)? = stateLock.withLock {
            guard !intentionallyInvalidated, !hasReportedConnectionLoss else { return nil }
            guard let connectionLossHandler else {
                if pendingConnectionLossMessage == nil {
                    pendingConnectionLossMessage = message
                }
                return nil
            }
            hasReportedConnectionLoss = true
            pendingConnectionLossMessage = nil
            return connectionLossHandler
        }
        handler?(message)
    }

    func start(configuration: Data) async throws {
        let _: Bool = try await request { proxy, finish in
            proxy.start(configuration: configuration) { message in
                if let message { finish(.failure(TUNServiceError(message))) }
                else { finish(.success(true)) }
            }
        }
    }

    func stop() async {
        let _: Bool? = try? await request { proxy, finish in
            proxy.stop { finish(.success(true)) }
        }
    }

    func status() async throws -> TUNHealth {
        try await request { proxy, finish in
            proxy.status { running, output in
                finish(.success(TUNHealth(running: running, output: output)))
            }
        }
    }

    func checkHealth() async throws -> TUNLiveness {
        try await request { proxy, finish in
            proxy.checkHealth { running, pid in
                finish(.success(TUNLiveness(running: running, processIdentifier: pid)))
            }
        }
    }

    func flushDNSCache() async {
        let _: Bool? = try? await request { proxy, finish in
            proxy.flushDNSCache { finish(.success(true)) }
        }
    }

    func verifiedListeningPorts(for ports: [Int]) async -> Set<Int> {
        let sanitized = TUNListeningPortInspector.sanitizedPorts(ports)
        guard !sanitized.isEmpty else { return [] }
        let payload = TUNListeningPortInspector.encodePorts(sanitized)
        guard let encodedMatches: Data = try? await request(timeout: 3, { proxy, finish in
            proxy.verifiedListeningPorts(for: payload) { matches in
                finish(.success(matches))
            }
        }) else {
            return []
        }
        return Set(TUNListeningPortInspector.decodePorts(encodedMatches)).intersection(sanitized)
    }

    func invalidate() {
        stateLock.withLock {
            intentionallyInvalidated = true
            connectionLossHandler = nil
            pendingConnectionLossMessage = nil
        }
        connection.interruptionHandler = nil
        connection.invalidationHandler = nil
        connection.invalidate()
    }

    private func request<Value: Sendable>(
        timeout timeoutSeconds: TimeInterval = 20,
        _ send: (TUNHelperProtocol, @escaping @Sendable (Result<Value, Error>) -> Void) -> Void
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let reply = TUNReply(continuation)
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable error in
                reply.finish(.failure(error))
            }) as? TUNHelperProtocol else {
                reply.finish(.failure(TUNServiceError("Could not contact the TUN helper.")))
                return
            }
            let timeout = DispatchWorkItem {
                reply.finish(.failure(TUNServiceError("The TUN helper did not respond in time.")))
            }
            reply.attachTimeout(timeout)
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)
            send(proxy) { reply.finish($0) }
        }
    }
}

public enum PrivilegedTUNMonitorPolicy {
    public static let visibleInterval: Duration = .milliseconds(1500)
    public static let hiddenSteadyInterval: Duration = .seconds(12)
    public static let startupResponsiveChecks = 4
    public static let maximumConsecutiveCheckFailures = 3

    public static func interval(
        isMainWindowVisible: Bool,
        consecutiveHealthyChecks: Int,
        visibleInterval: Duration = visibleInterval,
        hiddenSteadyInterval: Duration = hiddenSteadyInterval,
        startupResponsiveChecks: Int = startupResponsiveChecks
    ) -> Duration {
        if isMainWindowVisible || consecutiveHealthyChecks < startupResponsiveChecks {
            return visibleInterval
        }
        return max(visibleInterval, hiddenSteadyInterval)
    }
}

@MainActor
public protocol PrivilegedTUNRuntime: AnyObject {
    var isRunning: Bool { get }
    var processIdentifier: Int? { get }
    var onUnexpectedTermination: ((String) -> Void)? { get set }
    func authorize() throws
    func start(configuration: Data) async throws
    func stop() async
    func flushDNSCache() async
    func verifiedListeningPorts(for ports: [Int]) async -> Set<Int>
    func invalidate()
    func runtimeOutput() async -> String
    func setMainWindowVisible(_ visible: Bool)
}

public extension PrivilegedTUNRuntime {
    var processIdentifier: Int? { nil }
    func flushDNSCache() async {}
    func verifiedListeningPorts(for ports: [Int]) async -> Set<Int> { [] }
    func runtimeOutput() async -> String { "" }
    func setMainWindowVisible(_ visible: Bool) {}
}

@MainActor
public final class PrivilegedTUNService: PrivilegedTUNRuntime {
    static let staleHelperRecoveryMessage =
        "Could not connect to the Nexora TUN helper after an app update. Toggle Nexora off and on in System Settings → General → Login Items & Extensions (or restart your Mac), then turn TUN on again."
    private static let approvalRequiredMessage =
        "Allow Nexora in System Settings → General → Login Items & Extensions, then turn TUN on again. Your current connection has been kept running."

    public private(set) var isRunning = false
    public private(set) var processIdentifier: Int?
    public private(set) var recentOutput = ""
    public var onUnexpectedTermination: ((String) -> Void)?

    private let daemon: any TUNDaemonManaging
    private let requirementProvider: @Sendable () throws -> String
    private let sessionFactory: @MainActor @Sendable (String) -> any TUNHelperSession
    private let retryDelay: Duration
    private let reregisterDelay: Duration
    private let monitorInterval: Duration
    private let hiddenMonitorInterval: Duration
    private let startupResponsiveChecks: Int
    private var session: (any TUNHelperSession)?
    private var monitor: Task<Void, Never>?
    private var isMainWindowVisible = true
    private var consecutiveHealthyChecks = 0
    private var consecutiveHealthCheckFailures = 0
    private var isHealthCheckInProgress = false

    var currentMonitorInterval: Duration {
        PrivilegedTUNMonitorPolicy.interval(
            isMainWindowVisible: isMainWindowVisible,
            consecutiveHealthyChecks: consecutiveHealthyChecks,
            visibleInterval: monitorInterval,
            hiddenSteadyInterval: hiddenMonitorInterval,
            startupResponsiveChecks: startupResponsiveChecks
        )
    }

    public convenience init() {
        self.init(
            daemon: SystemTUNDaemonManager(),
            requirementProvider: { try TUNServiceIdentity.requirement(identifier: TUNServiceIdentity.name) },
            sessionFactory: nil
        )
    }

    convenience init(connection: NSXPCConnection) {
        self.init()
        session = XPCTUNHelperSession(connection: connection)
    }

    init(
        daemon: any TUNDaemonManaging = SystemTUNDaemonManager(),
        requirementProvider: @escaping @Sendable () throws -> String = {
            try TUNServiceIdentity.requirement(identifier: TUNServiceIdentity.name)
        },
        sessionFactory: (@MainActor @Sendable (String) -> any TUNHelperSession)? = nil,
        retryDelay: Duration = .milliseconds(350),
        reregisterDelay: Duration = .milliseconds(400),
        monitorInterval: Duration = PrivilegedTUNMonitorPolicy.visibleInterval,
        hiddenMonitorInterval: Duration = PrivilegedTUNMonitorPolicy.hiddenSteadyInterval,
        startupResponsiveChecks: Int = PrivilegedTUNMonitorPolicy.startupResponsiveChecks
    ) {
        self.daemon = daemon
        self.requirementProvider = requirementProvider
        self.sessionFactory = sessionFactory ?? { requirement in
            let connection = NSXPCConnection(machServiceName: TUNServiceIdentity.name, options: .privileged)
            connection.remoteObjectInterface = NSXPCInterface(with: TUNHelperProtocol.self)
            connection.setCodeSigningRequirement(requirement)
            connection.resume()
            return XPCTUNHelperSession(connection: connection)
        }
        self.retryDelay = retryDelay
        self.reregisterDelay = reregisterDelay
        self.monitorInterval = monitorInterval
        self.hiddenMonitorInterval = hiddenMonitorInterval
        self.startupResponsiveChecks = startupResponsiveChecks
    }

    public func setMainWindowVisible(_ visible: Bool) {
        guard isMainWindowVisible != visible else { return }
        isMainWindowVisible = visible
        guard isRunning, session != nil, !isHealthCheckInProgress else { return }
        monitor?.cancel()
        monitor = makeMonitorTask()
    }

    static func isXPCCommunicationError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain && (
            nsError.code == NSXPCConnectionInterrupted ||
            nsError.code == NSXPCConnectionInvalid
        )
    }

    public func authorize() throws {
        _ = try requirementProvider()
        let initialStatus = daemon.status()
        // A newly embedded daemon can report notFound before its first registration.
        if initialStatus == .notRegistered || initialStatus == .notFound {
            do {
                try daemon.register()
            } catch {
                // Registration may succeed while bootstrap awaits administrator approval.
                guard daemon.status() == .requiresApproval else { throw error }
            }
        }
        switch daemon.status() {
        case .enabled:
            return
        case .requiresApproval:
            daemon.openApprovalSettings()
            throw TUNServiceError(Self.approvalRequiredMessage)
        default:
            throw TUNServiceError("The Nexora TUN helper is unavailable. Reinstall the signed application in Applications and try again.")
        }
    }

    public func start(configuration: Data) async throws {
        try authorize()

        // Stage 1: attempt normal connection. A stale helper exits on contact.
        do {
            try await connectAndStart(configuration: configuration)
            startMonitor()
            return
        } catch {
            guard Self.isXPCCommunicationError(error) else {
                invalidate()
                throw error
            }
        }

        // Stage 2: retry once so launchd can spawn the replacement helper binary.
        invalidate()
        try await Task.sleep(for: retryDelay)
        do {
            try await connectAndStart(configuration: configuration)
            startMonitor()
            return
        } catch {
            guard Self.isXPCCommunicationError(error) else {
                invalidate()
                throw error
            }
        }

        // Stage 3: follow Apple's SMAppService upgrade guidance (unregister -> register)
        // when an older helper process stays stuck rejecting XPC connections.
        invalidate()
        try await refreshDaemonRegistration()
        do {
            try await connectAndStart(configuration: configuration)
            startMonitor()
        } catch {
            invalidate()
            if Self.isXPCCommunicationError(error) {
                throw TUNServiceError(Self.staleHelperRecoveryMessage)
            }
            throw error
        }
    }

    public func runtimeOutput() async -> String {
        guard let session else { return recentOutput }
        if let result = try? await session.status() {
            recentOutput = result.output
        }
        return recentOutput
    }

    public func flushDNSCache() async {
        guard isRunning, let session else { return }
        await session.flushDNSCache()
    }

    public func verifiedListeningPorts(for ports: [Int]) async -> Set<Int> {
        guard isRunning, let session else { return [] }
        return await session.verifiedListeningPorts(for: ports)
    }

    public func stop() async {
        monitor?.cancel()
        monitor = nil
        if let session {
            session.onConnectionLost = nil
            await session.stop()
            guard self.session === session else { return }
            // XPC delivery alone does not prove that this session released the route.
            // Keep the session available for retry while the helper still reports it live.
            let liveness = try? await session.checkHealth()
            guard self.session === session else { return }
            if liveness?.running != false {
                startMonitor()
                return
            }
        }
        invalidate()
    }

    public func invalidate() {
        monitor?.cancel()
        monitor = nil
        isRunning = false
        processIdentifier = nil
        consecutiveHealthyChecks = 0
        consecutiveHealthCheckFailures = 0
        isHealthCheckInProgress = false
        session?.onConnectionLost = nil
        session?.invalidate()
        session = nil
    }

    private func connectAndStart(configuration: Data) async throws {
        let requirement = try requirementProvider()
        let createdSession = sessionFactory(requirement)
        session = createdSession
        do {
            try await createdSession.start(configuration: configuration)
            if let liveness = try? await createdSession.checkHealth(), liveness.running, liveness.processIdentifier > 0 {
                processIdentifier = Int(liveness.processIdentifier)
            } else {
                processIdentifier = nil
            }
        } catch {
            session = nil
            processIdentifier = nil
            createdSession.invalidate()
            throw error
        }
    }

    private func refreshDaemonRegistration() async throws {
        try? await daemon.unregister()
        try await Task.sleep(for: reregisterDelay)
        do {
            try daemon.register()
        } catch {
            let status = daemon.status()
            guard status == .enabled || status == .requiresApproval else {
                throw TUNServiceError(Self.staleHelperRecoveryMessage)
            }
        }
        switch daemon.status() {
        case .enabled:
            return
        case .requiresApproval:
            daemon.openApprovalSettings()
            throw TUNServiceError(Self.approvalRequiredMessage)
        default:
            throw TUNServiceError(Self.staleHelperRecoveryMessage)
        }
    }

    private func startMonitor() {
        isRunning = true
        recentOutput = ""
        consecutiveHealthyChecks = 0
        consecutiveHealthCheckFailures = 0
        isHealthCheckInProgress = false
        monitor?.cancel()
        if let activeSession = session {
            activeSession.onConnectionLost = { [weak self, weak activeSession] message in
                Task { @MainActor [weak self, weak activeSession] in
                    guard let self, let activeSession,
                          self.isRunning, self.session === activeSession else { return }
                    self.handleUnexpectedTermination(message: message)
                }
            }
        }
        monitor = makeMonitorTask()
    }

    private func makeMonitorTask() -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isRunning, let session = self.session else { return }
                let interval = self.currentMonitorInterval
                do { try await Task.sleep(for: interval) } catch { return }
                guard !Task.isCancelled, self.isRunning, self.session === session else { return }
                self.isHealthCheckInProgress = true
                defer { self.isHealthCheckInProgress = false }
                let checkResult: Result<TUNLiveness, Error>
                do {
                    checkResult = .success(try await session.checkHealth())
                } catch {
                    checkResult = .failure(error)
                }
                guard !Task.isCancelled, self.isRunning, self.session === session else { return }
                switch checkResult {
                case let .success(liveness):
                    if liveness.running {
                        self.consecutiveHealthyChecks += 1
                        self.consecutiveHealthCheckFailures = 0
                        self.processIdentifier = liveness.processIdentifier > 0
                            ? Int(liveness.processIdentifier) : nil
                        continue
                    }
                    let output = (try? await session.status().output) ?? self.recentOutput
                    guard !Task.isCancelled, self.isRunning, self.session === session else { return }
                    self.recentOutput = output
                    self.handleUnexpectedTermination(
                        message: output.split(separator: "\n").last.map(String.init)
                            ?? "The TUN runtime exited."
                    )
                    return
                case let .failure(error):
                    if Self.isXPCCommunicationError(error) {
                        self.handleUnexpectedTermination(message: error.localizedDescription)
                        return
                    }
                    self.consecutiveHealthCheckFailures += 1
                    self.consecutiveHealthyChecks = 0
                    if self.consecutiveHealthCheckFailures >= PrivilegedTUNMonitorPolicy.maximumConsecutiveCheckFailures {
                        self.handleUnexpectedTermination(message: error.localizedDescription)
                        return
                    }
                    continue
                }
            }
        }
    }

    private func handleUnexpectedTermination(message: String) {
        guard isRunning else { return }
        let callback = onUnexpectedTermination
        invalidate()
        callback?(message)
    }
}

private final class TUNReply<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var timeoutWorkItem: DispatchWorkItem?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func attachTimeout(_ workItem: DispatchWorkItem) {
        let shouldCancel = lock.withLock { () -> Bool in
            guard continuation != nil else { return true }
            timeoutWorkItem = workItem
            return false
        }
        if shouldCancel {
            workItem.cancel()
        }
    }

    func finish(_ result: Result<Value, Error>) {
        let (pending, timeout) = lock.withLock { () -> (CheckedContinuation<Value, Error>?, DispatchWorkItem?) in
            let continuation = self.continuation
            let workItem = self.timeoutWorkItem
            self.continuation = nil
            self.timeoutWorkItem = nil
            return (continuation, workItem)
        }
        timeout?.cancel()
        pending?.resume(with: result)
    }
}
