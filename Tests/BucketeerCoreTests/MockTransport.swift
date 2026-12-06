import Foundation
@testable import BucketeerCore

/// Returns canned responses and records requests.
final class MockTransport: HTTPTransport, @unchecked Sendable {
    struct Canned { var status: Int; var headers: [String: String] = [:]; var body: String = "" }
    private let lock = NSLock()
    private var queue: [Canned]
    private(set) var requests: [URLRequest] = []

    init(_ responses: [Canned]) { queue = responses }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let canned: Canned = lock.withLock {
            requests.append(request)
            return queue.isEmpty ? Canned(status: 500) : queue.removeFirst()
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: canned.status,
                                       httpVersion: "HTTP/1.1", headerFields: canned.headers)!
        return (Data(canned.body.utf8), response)
    }
}

extension URLRequest {
    var bodyString: String { httpBody.map { String(decoding: $0, as: UTF8.self) } ?? "" }
    var queryString: String { url?.query(percentEncoded: true) ?? "" }
}
