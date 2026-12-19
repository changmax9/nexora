import Foundation

enum BoundedHTTPDownloadError: Error, Equatable, Sendable {
    case payloadTooLarge
}

/// Streams HTTP response bodies in OS-sized chunks via per-task `URLSessionDataDelegate`
/// instead of byte-by-byte async iteration, aborting immediately if the payload
/// exceeds `maximumBytes` or the enclosing Swift task is cancelled.
enum BoundedHTTPDownload {
    static func data(
        for request: URLRequest,
        using session: URLSession,
        maximumBytes: Int,
        validateResponse: (@Sendable (URLResponse) throws -> Void)? = nil
    ) async throws -> (data: Data, response: URLResponse) {
        try Task.checkCancellation()
        let delegate = Collector(maximumBytes: maximumBytes, validateResponse: validateResponse)
        let task = session.dataTask(with: request)
        task.delegate = delegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if delegate.start(task: task, continuation: continuation) {
                    task.resume()
                }
            }
        } onCancel: {
            delegate.cancel(task: task)
        }
    }

    private final class Collector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let maximumBytes: Int
        private let validateResponse: (@Sendable (URLResponse) throws -> Void)?
        private var continuation: CheckedContinuation<(data: Data, response: URLResponse), Error>?
        private var response: URLResponse?
        private var data = Data()
        private var failure: Error?
        private var cancelled = false

        init(maximumBytes: Int, validateResponse: (@Sendable (URLResponse) throws -> Void)?) {
            self.maximumBytes = max(0, maximumBytes)
            self.validateResponse = validateResponse
        }

        func start(
            task: URLSessionDataTask,
            continuation: CheckedContinuation<(data: Data, response: URLResponse), Error>
        ) -> Bool {
            let shouldResume = lock.withLock { () -> Bool in
                if cancelled { return false }
                self.continuation = continuation
                return true
            }
            if !shouldResume {
                task.cancel()
                continuation.resume(throwing: CancellationError())
            }
            return shouldResume
        }

        func cancel(task: URLSessionDataTask) {
            let pending = lock.withLock { () -> CheckedContinuation<(data: Data, response: URLResponse), Error>? in
                cancelled = true
                let continuation = self.continuation
                self.continuation = nil
                return continuation
            }
            task.cancel()
            pending?.resume(throwing: CancellationError())
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            if let validateResponse {
                do {
                    try validateResponse(response)
                } catch {
                    lock.withLock { failure = failure ?? error }
                    completionHandler(.cancel)
                    return
                }
            }
            if response.expectedContentLength > Int64(maximumBytes) {
                lock.withLock { failure = failure ?? BoundedHTTPDownloadError.payloadTooLarge }
                completionHandler(.cancel)
                return
            }
            lock.withLock {
                self.response = response
                if response.expectedContentLength > 0 {
                    data.reserveCapacity(min(Int(response.expectedContentLength), maximumBytes))
                }
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            let exceeded = lock.withLock { () -> Bool in
                guard failure == nil, !cancelled else { return true }
                if data.count + chunk.count > maximumBytes {
                    failure = BoundedHTTPDownloadError.payloadTooLarge
                    return true
                }
                data.append(chunk)
                return false
            }
            if exceeded {
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let outcome = lock.withLock { () -> (
                CheckedContinuation<(data: Data, response: URLResponse), Error>?,
                Result<(data: Data, response: URLResponse), Error>
            ) in
                let continuation = self.continuation
                self.continuation = nil
                if cancelled {
                    return (continuation, .failure(CancellationError()))
                }
                if let failure {
                    return (continuation, .failure(failure))
                }
                if let error {
                    return (continuation, .failure(error))
                }
                guard let response else {
                    return (continuation, .failure(URLError(.badServerResponse)))
                }
                return (continuation, .success((data, response)))
            }
            outcome.0?.resume(with: outcome.1)
        }
    }
}
