import Foundation
import Testing
@testable import BucketeerCore

@Suite("Endpoint addressing")
struct EndpointTests {
    @Test func automaticUsesVirtualHostOnAWS() {
        let endpoint = S3Endpoint.aws(region: "eu-central-1")
        #expect(endpoint.url(bucket: "my-bucket", key: "a/b.txt").absoluteString
                == "https://my-bucket.s3.eu-central-1.amazonaws.com/a/b.txt")
    }

    @Test func automaticFallsBackToPathForDottedBucketsOverTLS() {
        let endpoint = S3Endpoint.aws(region: "us-east-1")
        #expect(endpoint.resolvedStyle(for: "static.acme.example") == .path)
        #expect(endpoint.url(bucket: "static.acme.example").absoluteString
                == "https://s3.amazonaws.com/static.acme.example")
    }

    @Test func automaticUsesPathForNonAWS() {
        let endpoint = S3Endpoint(baseURL: URL(string: "http://127.0.0.1:9000")!, region: "us-east-1")
        #expect(endpoint.url(bucket: "dev", key: "x").absoluteString == "http://127.0.0.1:9000/dev/x")
    }

    @Test func forcedVirtualHostKeepsPort() {
        let endpoint = S3Endpoint(baseURL: URL(string: "https://s3.example.net:8443")!, region: "us-east-1",
                                  addressingStyle: .virtualHosted)
        #expect(endpoint.url(bucket: "dev").absoluteString == "https://dev.s3.example.net:8443/")
    }

    @Test func keysAreEncodedPerSegment() {
        let endpoint = S3Endpoint(baseURL: URL(string: "http://h:9000")!, region: "us-east-1")
        let url = endpoint.url(bucket: "b", key: "folder one/zażółć+&?.txt")
        #expect(url.absoluteString == "http://h:9000/b/folder%20one/za%C5%BC%C3%B3%C5%82%C4%87%2B%26%3F.txt")
    }

    @Test func queryIsSortedAndEncoded() {
        let endpoint = S3Endpoint(baseURL: URL(string: "http://h:9000")!, region: "us-east-1")
        let url = endpoint.url(bucket: "b", query: [URLQueryItem(name: "prefix", value: "a b/"),
                                                    URLQueryItem(name: "list-type", value: "2")])
        #expect(url.query(percentEncoded: true) == "list-type=2&prefix=a%20b%2F")
    }

    @Test func dnsCompatibility() {
        #expect(S3Endpoint.isDNSCompatible("my-bucket"))
        #expect(!S3Endpoint.isDNSCompatible("My_Bucket"))
        #expect(!S3Endpoint.isDNSCompatible("ab"))
        #expect(!S3Endpoint.isDNSCompatible("a..b"))
    }
}
