import Darwin
import Foundation
import NexoraTUNSupport
import Security

// All process ownership is confined to this queue. There is no arbitrary command,
// executable path, destination path, or PID operation in the XPC interface.
final class Runtime: @unchecked Sendable {
    static let goMemoryLimit = "128MiB"
    static let goGC = "50"
    static let privilegedPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    // Keep the privileged child environment minimal and deterministic: never inherit
    // arbitrary environment variables from the daemon's parent process.
    static func childEnvironment(
        homeDirectoryPath: String,
        profile: CorePerformanceProfile = .lightweight,
        allowInsecureTrojan: Bool = false
    ) -> [String: String] {
        var environment = [
            "PATH": privilegedPath,
            "HOME": homeDirectoryPath,
            "GOMEMLIMIT": profile.goMemoryLimit,
            "GOGC": profile.goGC,
        ]
        if allowInsecureTrojan {
            environment["NEXORA_ALLOW_INSECURE_TROJAN"] = "1"
        }
        return environment
    }

    let queue = DispatchQueue(label: "com.maxchang.Nexora.TUNHelper.runtime")
    private let teamIdentifier: String
    private let executableSnapshot: TUNExecutableSnapshot
    private let bundleContentsURL: URL
    private let launchDate = Date()
    private var activeSessions = Set<UUID>()
    private var idleExitWorkItem: DispatchWorkItem?
    private var owner: UUID?
    private var process: Process?
    private var directory: URL?
    private var pipe: Pipe?
    private var output = Data()

    init(
        teamIdentifier: String,
        executableSnapshot: TUNExecutableSnapshot,
        bundleContentsURL: URL
    ) {
        self.teamIdentifier = teamIdentifier
        self.executableSnapshot = executableSnapshot
        self.bundleContentsURL = bundleContentsURL
    }

    var clientRequirement: String? {
        try? TUNServiceIdentity.requirement(
            identifier: "com.maxchang.Nexora",
            teamIdentifier: teamIdentifier
        )
    }

    func acceptSession(_ id: UUID) -> Bool {
        queue.sync {
            let matchesDisk = executableSnapshot.matchesCurrentOnDisk()
            let active = process?.isRunning == true
            if TUNHelperLifecyclePolicy.shouldRejectAndExitOnIncomingConnection(
                binaryMatchesOnDisk: matchesDisk,
                hasActiveProcess: active
            ) {
                queue.asyncAfter(deadline: .now() + .milliseconds(20)) {
                    exit(0)
                }
                return false
            }
            idleExitWorkItem?.cancel()
            idleExitWorkItem = nil
            activeSessions.insert(id)
            return true
        }
    }

    func endSession(_ id: UUID) {
        queue.async { [self] in
            stop(owner: id)
            activeSessions.remove(id)
            scheduleIdleExitIfNeeded()
        }
    }

    func scheduleIdleExitIfNeeded() {
        guard activeSessions.isEmpty, process?.isRunning != true else { return }
        idleExitWorkItem?.cancel()
        let delay = TUNHelperLifecyclePolicy.idleExitDelay(
            binaryMatchesOnDisk: executableSnapshot.matchesCurrentOnDisk(),
            uptimeSeconds: Date().timeIntervalSince(launchDate)
        )
        let workItem = DispatchWorkItem { [self] in
            guard activeSessions.isEmpty, process?.isRunning != true else { return }
            exit(0)
        }
        idleExitWorkItem = workItem
        queue.asyncAfter(deadline: .now() + max(delay, 0.02), execute: workItem)
    }

    func start(owner: UUID, data: Data) throws {
        guard self.owner == nil || self.owner == owner else {
            throw TUNServiceError("Another Nexora session already owns TUN.")
        }
        let hadRunningProcess = process != nil
        stop(owner: owner, flushDNS: false)
        if !executableSnapshot.matchesCurrentOnDisk() {
            if hadRunningProcess { Self.flushSystemDNSCache() }
            exit(0)
        }
        let directives = TUNConfiguration.parseDirectives(in: data)
        let normalized: Data
        do {
            normalized = try TUNConfiguration.validateAtBoundary(data)
        } catch {
            if hadRunningProcess { Self.flushSystemDNSCache() }
            throw error
        }
        let directory = URL(fileURLWithPath: "/var/run/nexora-tun-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            if hadRunningProcess { Self.flushSystemDNSCache() }
            throw error
        }
        do {
            let resourcesDir = bundleContentsURL.appendingPathComponent("Resources", isDirectory: true)
            try Self.requireRealDirectory(resourcesDir)
            let sourceCore = resourcesDir.appendingPathComponent("mihomo")
            let core = directory.appendingPathComponent("mihomo")
            try Self.copyRegularFile(from: sourceCore, to: core, permissions: 0o700)

            var staticCode: SecStaticCode?
            var requirement: SecRequirement?
            let expected = try TUNServiceIdentity.requirement(
                identifier: "com.maxchang.Nexora.mihomo",
                teamIdentifier: teamIdentifier
            )
            guard SecRequirementCreateWithString(expected as CFString, [], &requirement) == errSecSuccess,
                  SecStaticCodeCreateWithPath(core as CFURL, [], &staticCode) == errSecSuccess,
                  let staticCode, SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else {
                throw TUNServiceError("The bundled Mihomo signature does not match Nexora.")
            }

            let config = directory.appendingPathComponent("config.yaml")
            try normalized.write(to: config, options: .atomic)
            Darwin.chmod(config.path, 0o600)
            let geo = resourcesDir.appendingPathComponent("GeoData", isDirectory: true)
            if Self.entryExists(at: geo) {
                try Self.requireRealDirectory(geo)
                for name in ["geoip.dat", "geosite.dat", "country.mmdb", "geoip.metadb", "ASN.mmdb"] {
                    let source = geo.appendingPathComponent(name)
                    try Self.copyRegularFileIfPresent(from: source, to: directory.appendingPathComponent(name), permissions: 0o600)
                }
            }
            let child = Process()
            let pipe = Pipe()
            child.executableURL = core
            child.arguments = ["-m", "-d", directory.path, "-f", config.path]
            child.environment = Self.childEnvironment(
                homeDirectoryPath: directory.path,
                profile: directives.performanceProfile,
                allowInsecureTrojan: directives.allowInsecureTrojan
            )
            child.standardOutput = pipe
            child.standardError = pipe
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard !chunk.isEmpty else { handle.readabilityHandler = nil; return }
                self?.queue.async { [weak self] in
                    guard let self else { return }
                    self.output.append(chunk)
                    if self.output.count > 65_536 {
                        self.output = Data(self.output.suffix(65_536))
                    }
                }
            }
            try child.run()
            self.owner = owner
            self.directory = directory
            self.pipe = pipe
            self.process = child
            self.output = Data()
            // Flush macOS DNS caches once Mihomo's TUN DNS hijacker is listening so
            // stale fake-IPs from an earlier TUN session are refreshed immediately.
            queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self, weak child] in
                guard let self, let child, self.process === child, child.isRunning else { return }
                Self.flushSystemDNSCache()
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            if hadRunningProcess { Self.flushSystemDNSCache() }
            throw error
        }
    }

    func stop(owner: UUID? = nil, flushDNS: Bool = true) {
        guard owner == nil || owner == self.owner else { return }
        let hadProcess = process != nil
        if let process, process.isRunning {
            process.terminate()
            let deadline = Date().addingTimeInterval(2)
            while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
        }
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
        process = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
        self.owner = nil
        if hadProcess && flushDNS {
            Self.flushSystemDNSCache()
        }
    }

    private static func flushSystemDNSCache() {
        DispatchQueue.global(qos: .utility).async {
            for (executable, arguments) in [
                ("/usr/bin/dscacheutil", ["-flushcache"]),
                ("/usr/bin/killall", ["-HUP", "mDNSResponder"]),
            ] {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: executable)
                task.arguments = arguments
                task.standardOutput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
                try? task.run()
                task.waitUntilExit()
            }
        }
    }

    private static func entryExists(at url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    private static func requireRealDirectory(_ url: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw TUNServiceError("Expected a real directory for \(url.lastPathComponent).")
        }
    }

    private static func copyRegularFileIfPresent(from source: URL, to destination: URL, permissions: mode_t) throws {
        do {
            try copyRegularFile(from: source, to: destination, permissions: permissions, allowMissing: true)
        } catch {
            throw error
        }
    }

    private static func copyRegularFile(from source: URL, to destination: URL, permissions: mode_t, allowMissing: Bool = false) throws {
        let sourceFD = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW)
        if sourceFD < 0 {
            if allowMissing && errno == ENOENT { return }
            throw TUNServiceError("Could not open \(source.lastPathComponent) safely.")
        }
        defer { Darwin.close(sourceFD) }

        var st = stat()
        guard fstat(sourceFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw TUNServiceError("Expected a regular file for \(source.lastPathComponent).")
        }

        // On APFS same-volume launches, create an independent root-owned copy-on-write
        // clone without following symlinks or copying source ownership/ACLs. Fall back
        // to explicit byte-by-byte copying across filesystems or unsupported volumes.
        if tryCloneRegularFile(sourceFD: sourceFD, to: destination, permissions: permissions) {
            return
        }

        let destFD = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, permissions)
        guard destFD >= 0 else {
            throw TUNServiceError("Could not create private \(destination.lastPathComponent) copy.")
        }
        var closedDest = false
        defer { if !closedDest { Darwin.close(destFD) } }

        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let readCount = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(sourceFD, raw.baseAddress, raw.count)
            }
            if readCount < 0 {
                if errno == EINTR { continue }
                throw TUNServiceError("Failed reading \(source.lastPathComponent).")
            }
            if readCount == 0 { break }
            var written = 0
            while written < readCount {
                let n = buffer.withUnsafeBytes { raw in
                    Darwin.write(destFD, raw.baseAddress!.advanced(by: written), readCount - written)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw TUNServiceError("Failed writing \(destination.lastPathComponent).")
                }
                written += n
            }
        }
        _ = fchmod(destFD, permissions)
        Darwin.close(destFD)
        closedDest = true
    }

    private static func tryCloneRegularFile(sourceFD: Int32, to destination: URL, permissions: mode_t) -> Bool {
        let parentPath = destination.deletingLastPathComponent().path
        let dirFD = Darwin.open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else { return false }
        defer { Darwin.close(dirFD) }

        let flags = UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY)
        guard fclonefileat(sourceFD, dirFD, destination.lastPathComponent, flags) == 0 else {
            return false
        }
        let clonedFD = Darwin.open(destination.path, O_RDONLY | O_NOFOLLOW)
        guard clonedFD >= 0 else {
            _ = Darwin.unlink(destination.path)
            return false
        }
        defer { Darwin.close(clonedFD) }
        var clonedStat = stat()
        guard fstat(clonedFD, &clonedStat) == 0,
              (clonedStat.st_mode & S_IFMT) == S_IFREG,
              fchmod(clonedFD, permissions) == 0 else {
            _ = Darwin.unlink(destination.path)
            return false
        }
        return true
    }

    func status(owner: UUID) -> (Bool, String) {
        guard self.owner == owner else { return (false, "TUN session is not running.") }
        return (process?.isRunning == true, String(decoding: output, as: UTF8.self))
    }

    func health(owner: UUID) -> (Bool, Int32) {
        guard self.owner == owner, let process, process.isRunning else { return (false, 0) }
        return (true, process.processIdentifier)
    }

    func flushDNSCache(owner: UUID) {
        guard self.owner == owner, process?.isRunning == true else { return }
        Self.flushSystemDNSCache()
    }

    func verifiedListeningPorts(owner: UUID, encodedPorts: Data) -> Data {
        guard self.owner == owner, let process, process.isRunning else { return Data() }
        let requested = TUNListeningPortInspector.decodePorts(encodedPorts)
        let verified = TUNListeningPortInspector.listeningTCPPorts(
            pid: process.processIdentifier,
            matching: requested
        )
        return TUNListeningPortInspector.encodePorts(Array(verified))
    }
}

final class Session: NSObject, TUNHelperProtocol, @unchecked Sendable {
    let id = UUID()
    let runtime: Runtime
    init(runtime: Runtime) { self.runtime = runtime }
    func start(configuration: Data, reply: @escaping @Sendable (String?) -> Void) {
        runtime.queue.sync {
            do { try runtime.start(owner: id, data: configuration); reply(nil) }
            catch { reply(error.localizedDescription) }
        }
    }
    func stop(reply: @escaping @Sendable () -> Void) { runtime.queue.sync { runtime.stop(owner: id); reply() } }
    func status(reply: @escaping @Sendable (Bool, String) -> Void) {
        runtime.queue.sync { let result = runtime.status(owner: id); reply(result.0, result.1) }
    }
    func checkHealth(reply: @escaping @Sendable (Bool, Int32) -> Void) {
        runtime.queue.sync { let result = runtime.health(owner: id); reply(result.0, result.1) }
    }
    func flushDNSCache(reply: @escaping @Sendable () -> Void) {
        runtime.queue.sync { runtime.flushDNSCache(owner: id); reply() }
    }
    func verifiedListeningPorts(for encodedPorts: Data, reply: @escaping @Sendable (Data) -> Void) {
        runtime.queue.sync { reply(runtime.verifiedListeningPorts(owner: id, encodedPorts: encodedPorts)) }
    }
    func invalidate() { runtime.endSession(id) }
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    let runtime: Runtime
    init(runtime: Runtime) {
        self.runtime = runtime
    }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier != 0,
              let requirement = runtime.clientRequirement else { return false }
        let session = Session(runtime: runtime)
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: TUNHelperProtocol.self)
        connection.exportedObject = session
        connection.invalidationHandler = { session.invalidate() }
        connection.interruptionHandler = { session.invalidate() }
        guard runtime.acceptSession(session.id) else {
            connection.invalidationHandler = nil
            connection.interruptionHandler = nil
            connection.exportedObject = nil
            return false
        }
        connection.resume()
        return true
    }
}

guard geteuid() == 0 else { exit(77) }
umask(0o077)
guard let teamIdentifier = try? TUNServiceIdentity.teamIdentifier(),
      let executableURL = Bundle.main.executableURL?.resolvingSymlinksInPath(),
      let executableSnapshot = TUNExecutableSnapshot.capture(path: executableURL.path) else {
    exit(78)
}
let bundleContentsURL = executableURL.deletingLastPathComponent().deletingLastPathComponent()
let runtime = Runtime(
    teamIdentifier: teamIdentifier,
    executableSnapshot: executableSnapshot,
    bundleContentsURL: bundleContentsURL
)
let delegate = ListenerDelegate(runtime: runtime)
let listener = NSXPCListener(machServiceName: TUNServiceIdentity.name)
listener.delegate = delegate
signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: runtime.queue)
termination.setEventHandler { runtime.stop(); exit(0) }
termination.resume()
listener.resume()
runtime.queue.async { runtime.scheduleIdleExitIfNeeded() }
dispatchMain()
