import Foundation

/// Sends one HTTP request. Abstracted so the client can be tested without a network
/// and so the app can route traffic through an SSH tunnel (SOCKS proxy) or pin certificates.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Default transport backed by `URLSession`.
public struct URLSessionTransport: HTTPTransport {
    public let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw S3ClientError.invalidResponse("Not an HTTP response")
            }
            return (data, http)
        } catch let error as S3ClientError {
            throw error
        } catch {
            throw S3ClientError.transportFailure(error)
        }
    }
}
