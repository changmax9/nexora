import Darwin
import Foundation
import Synchronization

/// Runs short-lived, owned tools. A nonblocking pipe prevents a full pipe or a
/// descendant holding stdout open from bypassing the deadline.
enum BoundedProcess {
    struct Output: Sendable {
        let status: Int32
        let data: Data
        let errorData: Data
        let truncated: Bool

        init(status: Int32, data: Data, errorData: Data = Data(), truncated: Bool) {
            self.status = status
            self.data = data
            self.errorData = errorData
            self.truncated = truncated
        }
    }

    enum Failure: LocalizedError {
        case timedOut(String)

        var errorDescription: String? {
            switch self {
            case .timedOut(let tool): "\(tool) did not finish before the deadline."
            }
        }
    }

    private final class Cancellation: Sendable {
        let requested = Mutex(false)
    }

    static func run(executable: URL, arguments: [String], timeout: Duration, limit: Int,
                    includeErrors: Bool = true, captureErrorsSeparately: Bool = false) async throws -> Output {
        try Task.checkCancellation()
        let cancellation = Cancellation()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        try collect(executable: executable, arguments: arguments,
                                    deadline: deadline, limit: max(1, limit),
                                    includeErrors: includeErrors,
                                    captureErrorsSeparately: captureErrorsSeparately,
                                    cancellation: cancellation)
                    })
                }
            }
        } onCancel: {
            cancellation.requested.withLock { $0 = true }
        }
    }

    static func runSynchronously(executable: URL, arguments: [String], timeout: Duration, limit: Int,
                                 includeErrors: Bool = false) throws -> Output {
        try collect(
            executable: executable,
            arguments: arguments,
            deadline: ContinuousClock.now.advanced(by: timeout),
            limit: max(1, limit),
            includeErrors: includeErrors,
            captureErrorsSeparately: false,
            cancellation: Cancellation()
        )
    }

    private static func collect(executable: URL, arguments: [String], deadline: ContinuousClock.Instant,
                                limit: Int, includeErrors: Bool, captureErrorsSeparately: Bool,
                                cancellation: Cancellation) throws -> Output {
        let process = Process()
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let fd = reader.fileDescriptor
        defer { try? reader.close() }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw POSIXError(.EIO) }

        let errorPipe: Pipe? = captureErrorsSeparately ? Pipe() : nil
        let errorReader = errorPipe?.fileHandleForReading
        let errorFD = errorReader?.fileDescriptor
        defer { try? errorReader?.close() }
        if let errorFD, fcntl(errorFD, F_SETFL, O_NONBLOCK) == -1 {
            throw POSIXError(.EIO)
        }

        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        if let errorPipe {
            process.standardError = errorPipe
        } else {
            process.standardError = includeErrors ? pipe : FileHandle.nullDevice
        }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var tail = Data()
        var errorTail = Data()
        let errorLimit = min(limit, 16_384)
        var truncated = false
        var eof = false
        var errorEOF = errorFD == nil

        func checkDeadline() throws {
            if cancellation.requested.withLock({ $0 }) { throw CancellationError() }
            if ContinuousClock.now >= deadline { throw Failure.timedOut(executable.lastPathComponent) }
        }
        try checkDeadline()
        try process.run()
        defer {
            if process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
        }
        while true {
            try checkDeadline()
            var progressed = false
            if !eof {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count > 0 {
                    tail.append(contentsOf: buffer.prefix(count))
                    if tail.count > limit {
                        truncated = true
                        tail.removeFirst(tail.count - limit)
                    }
                    progressed = true
                } else if count == 0 {
                    eof = true
                } else if errno != EAGAIN, errno != EINTR {
                    throw POSIXError(.EIO)
                }
            }
            if !errorEOF, let errorFD {
                let count = Darwin.read(errorFD, &buffer, buffer.count)
                if count > 0 {
                    errorTail.append(contentsOf: buffer.prefix(count))
                    if errorTail.count > errorLimit {
                        errorTail.removeFirst(errorTail.count - errorLimit)
                    }
                    progressed = true
                } else if count == 0 {
                    errorEOF = true
                } else if errno != EAGAIN, errno != EINTR {
                    throw POSIXError(.EIO)
                }
            }
            if progressed { continue }
            guard process.isRunning else {
                if !eof || !errorEOF {
                    // Drain any remaining buffered kernel pipe bytes after child exit.
                    var drained = false
                    if !eof {
                        let count = Darwin.read(fd, &buffer, buffer.count)
                        if count > 0 {
                            tail.append(contentsOf: buffer.prefix(count))
                            if tail.count > limit {
                                truncated = true
                                tail.removeFirst(tail.count - limit)
                            }
                            drained = true
                        } else {
                            eof = true
                        }
                    }
                    if !errorEOF, let errorFD {
                        let count = Darwin.read(errorFD, &buffer, buffer.count)
                        if count > 0 {
                            errorTail.append(contentsOf: buffer.prefix(count))
                            if errorTail.count > errorLimit {
                                errorTail.removeFirst(errorTail.count - errorLimit)
                            }
                            drained = true
                        } else {
                            errorEOF = true
                        }
                    }
                    if drained { continue }
                }
                break
            }
            var events: [pollfd] = []
            if !eof { events.append(pollfd(fd: fd, events: Int16(POLLIN), revents: 0)) }
            if !errorEOF, let errorFD { events.append(pollfd(fd: errorFD, events: Int16(POLLIN), revents: 0)) }
            if events.isEmpty {
                Thread.sleep(forTimeInterval: 0.005)
            } else {
                _ = events.withUnsafeMutableBufferPointer { ptr in
                    Darwin.poll(ptr.baseAddress, nfds_t(ptr.count), 25)
                }
            }
        }
        return Output(status: process.terminationStatus, data: tail, errorData: errorTail, truncated: truncated)
    }
}
