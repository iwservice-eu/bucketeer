import BucketeerCore
import CryptoKit
import Foundation
@testable import BucketeerTransfer

/// A request as seen by the fake server.
struct FakeRequest: Sendable {
    var method: String
    var bucket: String
    var key: String
    var query: [String: String]
    var headers: [String: String]
    var body: Data

    func header(_ name: String) -> String? { headers[name.lowercased()] }

    var operation: String {
        switch method {
        case "GET":
            if key.isEmpty { return query["versions"] != nil ? "ListObjectVersions" : "ListObjectsV2" }
            return query["uploadId"] != nil ? "ListParts" : "GetObject"
        case "HEAD": return "HeadObject"
        case "PUT":
            if query["partNumber"] != nil { return header("x-amz-copy-source") != nil ? "UploadPartCopy" : "UploadPart" }
            return header("x-amz-copy-source") != nil ? "CopyObject" : "PutObject"
        case "POST":
            if query["delete"] != nil { return "DeleteObjects" }
            return query["uploads"] != nil ? "CreateMultipartUpload" : "CompleteMultipartUpload"
        case "DELETE": return query["uploadId"] != nil ? "AbortMultipartUpload" : "DeleteObject"
        default: return method
        }
    }
}

/// What an injected fault does.
enum FakeFault: Sendable {
    /// Respond with an S3 error.
    case error(status: Int, code: String, message: String = "")
    /// Respond normally after a delay (seconds).
    case delay(TimeInterval)
    /// Send `bytes` of the body, then drop the connection.
    case truncate(bytes: Int)
    /// Flip the bytes of the response body (same length).
    case corrupt
}

struct FakeObject: Sendable {
    var data: Data
    var eTag: String
    var contentType: String
    var metadata: [String: String]
    var storageClass: String?
    var sse: String?
    var lastModified = Date()
}

/// In-memory S3 server shared by every request to one host.
final class FakeS3Store: @unchecked Sendable {
    private let lock = NSLock()
    private var buckets: [String: [String: FakeObject]] = [:]
    private var uploads: [String: (bucket: String, key: String, parts: [Int: Data], contentType: String, metadata: [String: String])] = [:]
    private(set) var log: [FakeRequest] = []
    var injector: (@Sendable (FakeRequest, Int) -> FakeFault?)?
    /// Keys whose DeleteObjects entries fail with AccessDenied.
    var deleteDenied: Set<String> = []

    func withLock<T>(_ body: () throws -> T) rethrows -> T { try lock.withLock(body) }

    func put(_ bucket: String, _ key: String, _ data: Data, contentType: String = "binary/octet-stream") {
        withLock {
            buckets[bucket, default: [:]][key] = FakeObject(data: data, eTag: md5Hex(data), contentType: contentType, metadata: [:])
        }
    }

    func createBucket(_ name: String) { withLock { buckets[name] = buckets[name] ?? [:] } }

    func object(_ bucket: String, _ key: String) -> FakeObject? { withLock { buckets[bucket]?[key] } }

    func keys(_ bucket: String) -> [String] { withLock { (buckets[bucket] ?? [:]).keys.sorted() } }

    func uploadCount() -> Int { withLock { uploads.count } }

    func requests(_ operation: String) -> [FakeRequest] { withLock { log.filter { $0.operation == operation } } }

    func clearLog() { withLock { log.removeAll() } }

    /// Logs the request and returns the injected fault (if any).
    func prepare(_ request: FakeRequest) -> FakeFault? {
        let attempt: Int = withLock {
            log.append(request)
            return log.filter { $0.operation == request.operation && $0.key == request.key
                && $0.query["partNumber"] == request.query["partNumber"] }.count
        }
        return injector?(request, attempt)
    }

    /// Handles a request; returns status, headers, body.
    func handle(_ request: FakeRequest, fault: FakeFault?) -> (Int, [String: String], Data) {
        if case .error(let status, let code, let message) = fault {
            let r = errorResponse(status, code, message)
            return (r.0, r.1, r.2)
        }
        return withLock { route(request) }
    }

    private func errorResponse(_ status: Int, _ code: String, _ message: String) -> (Int, [String: String], Data, FakeFault?) {
        let xml = "<?xml version=\"1.0\"?><Error><Code>\(code)</Code><Message>\(message)</Message><RequestId>fake</RequestId></Error>"
        return (status, ["Content-Type": "application/xml"], Data(xml.utf8), nil)
    }

    private func xml(_ body: String) -> (Int, [String: String], Data) {
        (200, ["Content-Type": "application/xml"], Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\(body)".utf8))
    }

    private func error(_ status: Int, _ code: String) -> (Int, [String: String], Data) {
        let r = errorResponse(status, code, "")
        return (r.0, r.1, r.2)
    }

    private func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    private func route(_ r: FakeRequest) -> (Int, [String: String], Data) {
        guard buckets[r.bucket] != nil else { return error(404, "NoSuchBucket") }
        switch r.operation {
        case "ListObjectsV2":
            let prefix = r.query["prefix"] ?? ""
            let maxKeys = Int(r.query["max-keys"] ?? "1000") ?? 1000
            let after = r.query["continuation-token"] ?? ""
            let all = buckets[r.bucket]!.keys.sorted().filter { $0.hasPrefix(prefix) && $0 > after }
            let page = Array(all.prefix(maxKeys))
            let truncated = all.count > page.count
            var body = "<ListBucketResult><Name>\(r.bucket)</Name><IsTruncated>\(truncated)</IsTruncated>"
            for key in page {
                let object = buckets[r.bucket]![key]!
                body += "<Contents><Key>\(escape(key))</Key><Size>\(object.data.count)</Size><ETag>\"\(object.eTag)\"</ETag>"
                body += "<StorageClass>\(object.storageClass ?? "STANDARD")</StorageClass></Contents>"
            }
            if truncated, let last = page.last { body += "<NextContinuationToken>\(escape(last))</NextContinuationToken>" }
            return xml(body + "</ListBucketResult>")
        case "ListObjectVersions":
            let prefix = r.query["prefix"] ?? ""
            var body = "<ListVersionsResult><IsTruncated>false</IsTruncated>"
            for key in buckets[r.bucket]!.keys.sorted() where key.hasPrefix(prefix) {
                let object = buckets[r.bucket]![key]!
                body += "<Version><Key>\(escape(key))</Key><VersionId>null</VersionId><IsLatest>true</IsLatest><Size>\(object.data.count)</Size></Version>"
            }
            return xml(body + "</ListVersionsResult>")
        case "HeadObject", "GetObject":
            guard let object = buckets[r.bucket]![r.key] else { return error(404, "NoSuchKey") }
            var headers = ["ETag": "\"\(object.eTag)\"", "Content-Type": object.contentType,
                           "Last-Modified": "Wed, 01 Jan 2025 00:00:00 GMT"]
            if let sse = object.sse { headers["x-amz-server-side-encryption"] = sse }
            if let storageClass = object.storageClass { headers["x-amz-storage-class"] = storageClass }
            for (name, value) in object.metadata { headers["x-amz-meta-\(name)"] = value }
            if let ifMatch = r.header("If-Match"), ifMatch.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) != object.eTag {
                return error(412, "PreconditionFailed")
            }
            if r.method == "HEAD" {
                headers["Content-Length"] = String(object.data.count)
                return (200, headers, Data())
            }
            if let range = r.header("Range"), range.hasPrefix("bytes="), let start = Int64(range.dropFirst(6).split(separator: "-").first ?? "") {
                guard start < object.data.count else { return error(416, "InvalidRange") }
                let slice = object.data.subdata(in: Int(start)..<object.data.count)
                headers["Content-Range"] = "bytes \(start)-\(object.data.count - 1)/\(object.data.count)"
                headers["Content-Length"] = String(slice.count)
                return (206, headers, slice)
            }
            headers["Content-Length"] = String(object.data.count)
            return (200, headers, object.data)
        case "PutObject":
            if let md5 = r.header("Content-MD5"), md5 != Data(Insecure.MD5.hash(data: r.body)).base64EncodedString() {
                return error(400, "BadDigest")
            }
            var object = FakeObject(data: r.body, eTag: md5Hex(r.body), contentType: r.header("Content-Type") ?? "binary/octet-stream",
                                    metadata: metadata(r))
            object.storageClass = r.header("x-amz-storage-class")
            object.sse = r.header("x-amz-server-side-encryption")
            buckets[r.bucket]![r.key] = object
            return (200, ["ETag": "\"\(object.eTag)\""], Data())
        case "CopyObject":
            guard let (sourceBucket, sourceKey) = parseCopySource(r.header("x-amz-copy-source")),
                  var source = buckets[sourceBucket]?[sourceKey] else { return error(404, "NoSuchKey") }
            if let ifMatch = r.header("x-amz-copy-source-if-match"),
               ifMatch.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) != source.eTag {
                return error(412, "PreconditionFailed")
            }
            if let storageClass = r.header("x-amz-storage-class") { source.storageClass = storageClass }
            if let sse = r.header("x-amz-server-side-encryption") { source.sse = sse }
            buckets[r.bucket]![r.key] = source
            return xml("<CopyObjectResult><ETag>\"\(source.eTag)\"</ETag></CopyObjectResult>")
        case "CreateMultipartUpload":
            let id = UUID().uuidString
            uploads[id] = (r.bucket, r.key, [:], r.header("Content-Type") ?? "binary/octet-stream", metadata(r))
            return xml("<InitiateMultipartUploadResult><UploadId>\(id)</UploadId></InitiateMultipartUploadResult>")
        case "UploadPart":
            guard let id = r.query["uploadId"], uploads[id] != nil, let number = Int(r.query["partNumber"] ?? "") else {
                return error(404, "NoSuchUpload")
            }
            if let md5 = r.header("Content-MD5"), md5 != Data(Insecure.MD5.hash(data: r.body)).base64EncodedString() {
                return error(400, "BadDigest")
            }
            uploads[id]!.parts[number] = r.body
            return (200, ["ETag": "\"\(md5Hex(r.body))\""], Data())
        case "UploadPartCopy":
            guard let id = r.query["uploadId"], uploads[id] != nil, let number = Int(r.query["partNumber"] ?? ""),
                  let (sourceBucket, sourceKey) = parseCopySource(r.header("x-amz-copy-source")),
                  let source = buckets[sourceBucket]?[sourceKey] else { return error(404, "NoSuchUpload") }
            var data = source.data
            if let range = r.header("x-amz-copy-source-range")?.dropFirst(6).split(separator: "-"),
               let lower = Int(range[0]), let upper = Int(range[1]) {
                data = source.data.subdata(in: lower..<(upper + 1))
            }
            uploads[id]!.parts[number] = data
            return xml("<CopyPartResult><ETag>\"\(md5Hex(data))\"</ETag></CopyPartResult>")
        case "ListParts":
            guard let id = r.query["uploadId"], let upload = uploads[id] else { return error(404, "NoSuchUpload") }
            var body = "<ListPartsResult><IsTruncated>false</IsTruncated>"
            for (number, data) in upload.parts.sorted(by: { $0.key < $1.key }) {
                body += "<Part><PartNumber>\(number)</PartNumber><ETag>\"\(md5Hex(data))\"</ETag><Size>\(data.count)</Size></Part>"
            }
            return xml(body + "</ListPartsResult>")
        case "CompleteMultipartUpload":
            guard let id = r.query["uploadId"], let upload = uploads[id] else { return error(404, "NoSuchUpload") }
            guard let root = try? XMLElementNode.parse(r.body) else { return error(400, "MalformedXML") }
            var data = Data()
            var digests = Data()
            let parts = root.children("Part")
            for part in parts {
                guard let number = Int(part.string("PartNumber") ?? ""), let stored = upload.parts[number] else { return error(400, "InvalidPart") }
                data.append(stored)
                digests.append(Data(Insecure.MD5.hash(data: stored)))
            }
            let eTag = md5Hex(digests) + "-\(parts.count)"
            buckets[upload.bucket]![upload.key] = FakeObject(data: data, eTag: eTag, contentType: upload.contentType, metadata: upload.metadata)
            uploads[id] = nil
            return xml("<CompleteMultipartUploadResult><ETag>\"\(eTag)\"</ETag></CompleteMultipartUploadResult>")
        case "AbortMultipartUpload":
            uploads[r.query["uploadId"] ?? ""] = nil
            return (204, [:], Data())
        case "DeleteObject":
            buckets[r.bucket]![r.key] = nil
            return (204, [:], Data())
        case "DeleteObjects":
            guard let root = try? XMLElementNode.parse(r.body) else { return error(400, "MalformedXML") }
            var body = "<DeleteResult>"
            for object in root.children("Object") {
                guard let key = object.child("Key")?.text else { continue }
                if deleteDenied.contains(key) {
                    body += "<Error><Key>\(escape(key))</Key><Code>AccessDenied</Code><Message>Access Denied</Message></Error>"
                } else {
                    buckets[r.bucket]![key] = nil
                }
            }
            return xml(body + "</DeleteResult>")
        default:
            return error(501, "NotImplemented")
        }
    }

    private func metadata(_ r: FakeRequest) -> [String: String] {
        var result: [String: String] = [:]
        for (name, value) in r.headers where name.hasPrefix("x-amz-meta-") { result[String(name.dropFirst(11))] = value }
        return result
    }

    private func parseCopySource(_ value: String?) -> (String, String)? {
        guard let value else { return nil }
        let path = value.split(separator: "?").first.map(String.init) ?? value
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard let slash = trimmed.firstIndex(of: "/") else { return nil }
        let bucket = String(trimmed[..<slash]).removingPercentEncoding ?? ""
        let key = String(trimmed[trimmed.index(after: slash)...]).removingPercentEncoding ?? ""
        return (bucket, key)
    }
}

func md5Hex(_ data: Data) -> String {
    Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Routes requests for `<name>.fake.test` hosts to their `FakeS3Store`.
final class FakeS3Protocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var stores: [String: FakeS3Store] = [:]
    static let registryLock = NSLock()
    private let stateLock = NSLock()
    private var stopped = false

    static func register(_ store: FakeS3Store) -> String {
        let host = "s\(UUID().uuidString.prefix(8).lowercased()).fake.test"
        registryLock.withLock { stores[host] = store }
        return host
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".fake.test") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let store = Self.registryLock.withLock({ Self.stores[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let path = components.percentEncodedPath.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        let bucket = path.first.map { String($0).removingPercentEncoding ?? String($0) } ?? ""
        let key = path.count > 1 ? (String(path[1]).removingPercentEncoding ?? "") : ""
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] { headers[name.lowercased()] = value }
        let fakeRequest = FakeRequest(method: request.httpMethod ?? "GET", bucket: bucket, key: key, query: query,
                                      headers: headers, body: body)
        let fault = store.prepare(fakeRequest)
        var delay: TimeInterval = 0
        if case .delay(let seconds) = fault { delay = seconds }
        let deliver: @Sendable () -> Void = { [self] in
            guard !stateLock.withLock({ stopped }) else { return }
            let (status, responseHeaders, responseBody) = store.handle(fakeRequest, fault: fault)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: responseHeaders)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            var payload = responseBody
            if case .corrupt = fault { payload = Data(payload.map { ~$0 }) }
            var limit = payload.count
            if case .truncate(let bytes) = fault { limit = min(bytes, payload.count) }
            var offset = 0
            let chunk = 64 * 1024
            while offset < limit {
                let end = min(offset + chunk, limit)
                client?.urlProtocol(self, didLoad: payload.subdata(in: offset..<end))
                offset = end
            }
            if limit < payload.count {
                // Let the delivered bytes reach the delegate before the connection "drops".
                Thread.sleep(forTimeInterval: 0.2)
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
        if delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() {
        stateLock.withLock { stopped = true }
    }
}

/// Provider backed by the fake server. `failure` makes `connection(for:)` throw (sign-in tests).
final class FakeProvider: TransferClientProvider, @unchecked Sendable {
    let host: String
    private let lock = NSLock()
    private var _failure: (any Error)?
    var failure: (any Error)? {
        get { lock.withLock { _failure } }
        set { lock.withLock { _failure = newValue } }
    }

    init(host: String) { self.host = host }

    var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeS3Protocol.self]
        return configuration
    }

    func client() -> S3Client {
        S3Client(endpoint: S3Endpoint(baseURL: URL(string: "http://\(host)")!, region: "us-east-1", addressingStyle: .path),
                 credentials: StaticCredentialsProvider(AWSCredentials(accessKeyID: "test", secretAccessKey: "test")),
                 transport: URLSessionTransport(session: URLSession(configuration: configuration)))
    }

    func connection(for accountID: String) async throws -> TransferConnection {
        if let failure { throw failure }
        return TransferConnection(client: client(), sessionConfiguration: configuration)
    }
}

struct SignInExpired: Error {}

/// A fake server, provider and scratch directory for one test.
struct FakeEnvironment {
    let store = FakeS3Store()
    let provider: FakeProvider
    let directory: URL

    init() {
        provider = FakeProvider(host: FakeS3Protocol.register(store))
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bucketeer-transfer-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store.createBucket("bucket")
    }

    var journal: URL { directory.appendingPathComponent("journal", isDirectory: true) }

    func folder(_ name: String) -> URL {
        let url = directory.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    func file(_ relative: String, _ data: Data) -> URL {
        let url = directory.appendingPathComponent(relative)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
        return url
    }

    func engine(_ configure: (inout TransferConfiguration) -> Void = { _ in }, journal: URL? = nil,
                callbacks: TransferCallbacks = TransferCallbacks()) -> TransferEngine {
        var configuration = TransferConfiguration()
        configuration.retryBaseDelay = 0.01
        configuration.temporaryDirectory = directory.appendingPathComponent("tmp", isDirectory: true)
        configuration.cacheDirectory = directory.appendingPathComponent("cache", isDirectory: true)
        configure(&configuration)
        return TransferEngine(configuration: configuration, journalDirectory: journal, provider: provider, callbacks: callbacks)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }
}

func randomData(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    var data = Data(count: count)
    data.withUnsafeMutableBytes { buffer in
        for index in stride(from: 0, to: count, by: 8) {
            var value = generator.next()
            withUnsafeBytes(of: &value) { bytes in
                for offset in 0..<min(8, count - index) { buffer[index + offset] = bytes[offset] }
            }
        }
    }
    return data
}

/// Polls until `condition` is true (or the timeout passes).
func eventually(timeout: TimeInterval = 10, _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return await condition()
}

/// Thread-safe counter / box for callbacks.
final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
    func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&_value) } }
}
