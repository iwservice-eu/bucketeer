import BucketeerCore
import Foundation

/// Outcome of a streamed download.
struct DownloadResponse: Sendable {
    var response: HTTPURLResponse
    /// Error body for non-2xx responses (the file isn't touched then).
    var errorBody: Data
    /// Bytes written to the file by this request.
    var bytesWritten: Int64
}

/// Streams uploads from files and downloads into files with progress, speed limits and cancellation.
/// One instance (one `URLSession`) per account connection.
final class TransferSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Handler: @unchecked Sendable {
        var continuation: CheckedContinuation<Void, any Error>?
        var response: HTTPURLResponse?
        var body = Data()
        var progress: (@Sendable (Int64) -> Void)?
        var limiter: TokenBucket?
        /// Rate-limited uploads: the body is fed by a pump paced by `limiter` (so the limit applies to the bytes
        /// actually sent, not to bytes already handed to the socket).
        var bodySource: URL?
        var bodyLength: Int64 = 0
        var pump: UploadBodyPump?
        // Downloads
        var fileURL: URL?
        var fileOffset: Int64 = 0
        var fileHandle: FileHandle?
        var bytesWritten: Int64 = 0
        var writeError: (any Error)?
    }

    private let lock = NSLock()
    private var handlers: [Int: Handler] = [:]
    private let trustDelegate: (any URLSessionDelegate & Sendable)?
    private let delegateQueue: OperationQueue
    private(set) var session: URLSession!

    init(configuration: URLSessionConfiguration, trustDelegate: (any URLSessionDelegate & Sendable)?) {
        self.trustDelegate = trustDelegate
        delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.name = "BucketeerTransfer.session"
        super.init()
        let config = configuration.copy() as! URLSessionConfiguration
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = max(config.httpMaximumConnectionsPerHost, 16)
        session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
    }

    func invalidate() { session.finishTasksAndInvalidate() }

    // MARK: Public operations

    /// Sends a request whose body is read from `fileURL` (entire file). Returns the response and body.
    func upload(_ request: URLRequest, fromFile fileURL: URL, limiter: TokenBucket?,
                progress: (@Sendable (Int64) -> Void)?) async throws -> (Data, HTTPURLResponse) {
        let handler = Handler()
        handler.progress = progress
        let task: URLSessionTask
        if let limiter, limiter.isLimited {
            // Suspending an upload task doesn't stop bytes already queued in the socket, so a limited upload
            // streams its body through a pump that only hands over as many bytes as the limit allows.
            let length = Int64((try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
            var streamed = request
            streamed.setValue(String(length), forHTTPHeaderField: "Content-Length")
            handler.limiter = limiter
            handler.bodySource = fileURL
            handler.bodyLength = length
            task = session.uploadTask(withStreamedRequest: streamed)
        } else {
            task = session.uploadTask(with: request, fromFile: fileURL)
        }
        defer { handler.pump?.cancel() }
        try await run(task, handler: handler)
        guard let response = handler.response else { throw S3ClientError.invalidResponse("No HTTP response") }
        return (handler.body, response)
    }

    /// Sends a request with an optional in-memory body (small control requests such as CopyObject).
    func data(_ request: URLRequest, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        let handler = Handler()
        let task = body.map { session.uploadTask(with: request, from: $0) } ?? session.dataTask(with: request)
        try await run(task, handler: handler)
        guard let response = handler.response else { throw S3ClientError.invalidResponse("No HTTP response") }
        return (handler.body, response)
    }

    /// GETs into `fileURL`, appending at `offset` when the server answers 206, or replacing the file on 200.
    func download(_ request: URLRequest, to fileURL: URL, offset: Int64, limiter: TokenBucket?,
                  progress: (@Sendable (Int64) -> Void)?) async throws -> DownloadResponse {
        let handler = Handler()
        handler.progress = progress
        handler.limiter = limiter
        handler.fileURL = fileURL
        handler.fileOffset = offset
        let task = session.dataTask(with: request)
        do {
            try await run(task, handler: handler)
        } catch {
            try? handler.fileHandle?.close()
            throw error
        }
        try? handler.fileHandle?.synchronize()
        try? handler.fileHandle?.close()
        if let writeError = handler.writeError { throw writeError }
        guard let response = handler.response else { throw S3ClientError.invalidResponse("No HTTP response") }
        return DownloadResponse(response: response, errorBody: handler.fileHandle == nil ? handler.body : Data(),
                                bytesWritten: handler.bytesWritten)
    }

    // MARK: Task plumbing

    private func run(_ task: URLSessionTask, handler: Handler) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                handler.continuation = continuation
                lock.withLock { handlers[task.taskIdentifier] = handler }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func handler(for task: URLSessionTask) -> Handler? {
        lock.withLock { handlers[task.taskIdentifier] }
    }

    private func throttle(_ task: URLSessionTask, handler: Handler, bytes: Int64) {
        guard let limiter = handler.limiter else { return }
        let delay = limiter.consume(bytes)
        guard delay > 0.01 else { return }
        task.suspend()
        DispatchQueue.global().asyncAfter(deadline: .now() + min(delay, 5)) { task.resume() }
    }

    // MARK: URLSessionDelegate

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let trustDelegate, trustDelegate.responds(to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))) {
            trustDelegate.urlSession?(session, didReceive: challenge, completionHandler: completionHandler)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let handler = handler(for: task) else { return }
        handler.progress?(bytesSent)
        // Streamed bodies are already paced by their pump.
        if handler.bodySource == nil { throttle(task, handler: handler, bytes: bytesSent) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void) {
        guard let handler = handler(for: task), let source = handler.bodySource, let limiter = handler.limiter else {
            return completionHandler(nil)
        }
        // Called again when the request is re-sent (e.g. after an auth challenge): start over with a new pump.
        handler.pump?.cancel()
        let pump = UploadBodyPump(fileURL: source, length: handler.bodyLength, limiter: limiter)
        handler.pump = pump
        completionHandler(pump.start())
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let handler = handler(for: dataTask) else { return completionHandler(.cancel) }
        let http = response as? HTTPURLResponse
        handler.response = http
        if let fileURL = handler.fileURL, let http, (200..<300).contains(http.statusCode) {
            do {
                let fm = FileManager.default
                // 200 = the whole object (server ignored or we didn't send Range): start the file over.
                let append = http.statusCode == 206 && handler.fileOffset > 0
                if !append || !fm.fileExists(atPath: fileURL.path) {
                    try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    guard fm.createFile(atPath: fileURL.path, contents: nil) else {
                        throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: fileURL.path])
                    }
                }
                let fileHandle = try FileHandle(forWritingTo: fileURL)
                if append {
                    try fileHandle.truncate(atOffset: UInt64(handler.fileOffset))
                    try fileHandle.seek(toOffset: UInt64(handler.fileOffset))
                }
                handler.fileHandle = fileHandle
            } catch {
                handler.writeError = error
                return completionHandler(.cancel)
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let handler = handler(for: dataTask) else { return }
        if let fileHandle = handler.fileHandle {
            do {
                try fileHandle.write(contentsOf: data)
                handler.bytesWritten += Int64(data.count)
            } catch {
                handler.writeError = error
                dataTask.cancel()
                return
            }
            handler.progress?(Int64(data.count))
            throttle(dataTask, handler: handler, bytes: Int64(data.count))
        } else if handler.body.count < 4 * 1024 * 1024 {
            handler.body.append(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let handler = lock.withLock { handlers.removeValue(forKey: task.taskIdentifier) }
        guard let handler, let continuation = handler.continuation else { return }
        handler.continuation = nil
        if handler.response == nil, let http = task.response as? HTTPURLResponse { handler.response = http }
        if let writeError = handler.writeError {
            continuation.resume(throwing: writeError)
        } else if let error {
            let urlError = error as? URLError
            continuation.resume(throwing: urlError?.code == .cancelled ? CancellationError() : error)
        } else {
            continuation.resume()
        }
    }
}

/// Feeds a file into a bound stream pair no faster than a `TokenBucket` allows. Runs on its own thread because
/// writes to the bound stream block until URLSession has read from the other end.
final class UploadBodyPump: @unchecked Sendable {
    static let chunkSize = 32 * 1024
    private let fileURL: URL
    private let length: Int64
    private let limiter: TokenBucket
    private let lock = NSLock()
    private var cancelled = false

    init(fileURL: URL, length: Int64, limiter: TokenBucket) {
        self.fileURL = fileURL
        self.length = length
        self.limiter = limiter
    }

    /// Returns the stream URLSession reads the body from.
    func start() -> InputStream? {
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: Self.chunkSize * 2, inputStream: &input, outputStream: &output)
        guard let input, let output else { return nil }
        let thread = Thread { [self] in pump(into: output) }
        thread.name = "BucketeerTransfer.uploadPump"
        thread.qualityOfService = .userInitiated
        thread.start()
        return input
    }

    func cancel() { lock.withLock { cancelled = true } }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    private func pump(into output: OutputStream) {
        output.open()
        defer { output.close() }
        guard let file = try? FileHandle(forReadingFrom: fileURL) else { return }
        defer { try? file.close() }
        var remaining = length
        while remaining > 0, !isCancelled {
            let size = Int(min(Int64(Self.chunkSize), remaining))
            // Pay for the chunk before sending it: the long-run rate equals the limit.
            let delay = limiter.consume(Int64(size))
            if delay > 0 { Thread.sleep(forTimeInterval: min(delay, 5)) }
            guard !isCancelled, let data = try? file.read(upToCount: size), !data.isEmpty else { return }
            var offset = 0
            while offset < data.count {
                let written = data.withUnsafeBytes { buffer in
                    output.write(buffer.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self),
                                 maxLength: data.count - offset)
                }
                // 0 / -1: the reader closed the stream (task cancelled or finished early).
                guard written > 0, !isCancelled else { return }
                offset += written
            }
            remaining -= Int64(data.count)
        }
    }
}
