import Foundation
import Testing
@testable import BucketeerCore

/// Test vectors from the AWS S3 documentation (“Examples: Signature Calculations in AWS Signature Version 4”).
@Suite("SigV4 — AWS published examples")
struct SigV4Tests {
    let credentials = AWSCredentials(accessKeyID: "AKIAIOSFODNN7EXAMPLE",
                                     secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")
    let date = Date(timeIntervalSince1970: 1_369_353_600) // 2013-05-24T00:00:00Z

    @Test func getObjectWithRange() {
        let result = SigV4.sign(
            method: "GET",
            url: URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!,
            headers: ["Range": "bytes=0-9"],
            payloadHash: SigV4.emptyPayloadHash,
            credentials: credentials, region: "us-east-1", date: date)
        #expect(result.signature == "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")
        #expect(result.headers["Authorization"] ==
            "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")
    }

    @Test func putObject() {
        let body = Data("Welcome to Amazon S3.".utf8)
        let result = SigV4.sign(
            method: "PUT",
            url: URL(string: "https://examplebucket.s3.amazonaws.com/test%24file.text")!,
            headers: ["Date": "Fri, 24 May 2013 00:00:00 GMT", "x-amz-storage-class": "REDUCED_REDUNDANCY"],
            payloadHash: SigV4.sha256Hex(body),
            credentials: credentials, region: "us-east-1", date: date)
        #expect(SigV4.sha256Hex(body) == "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072")
        #expect(result.signature == "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd")
    }

    @Test func getBucketLifecycle() {
        let result = SigV4.sign(
            method: "GET",
            url: URL(string: "https://examplebucket.s3.amazonaws.com/?lifecycle")!,
            payloadHash: SigV4.emptyPayloadHash,
            credentials: credentials, region: "us-east-1", date: date)
        #expect(result.canonicalRequest.split(separator: "\n", omittingEmptySubsequences: false)[2] == "lifecycle=")
        #expect(result.signature == "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543")
    }

    @Test func listObjects() {
        let result = SigV4.sign(
            method: "GET",
            url: URL(string: "https://examplebucket.s3.amazonaws.com/?max-keys=2&prefix=J")!,
            payloadHash: SigV4.emptyPayloadHash,
            credentials: credentials, region: "us-east-1", date: date)
        #expect(result.signature == "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7")
    }

    @Test func sessionTokenIsSigned() {
        var temporary = credentials
        temporary.sessionToken = "token123"
        let result = SigV4.sign(method: "GET", url: URL(string: "https://s3.amazonaws.com/")!,
                                payloadHash: SigV4.emptyPayloadHash, credentials: temporary,
                                region: "us-east-1", date: date)
        #expect(result.headers["x-amz-security-token"] == "token123")
        #expect(result.headers["Authorization"]?.contains("x-amz-security-token") == true)
    }

    @Test func nonDefaultPortIsPartOfHost() {
        #expect(SigV4.hostHeader(for: URL(string: "http://127.0.0.1:9000/b")!) == "127.0.0.1:9000")
        #expect(SigV4.hostHeader(for: URL(string: "https://s3.amazonaws.com:443/b")!) == "s3.amazonaws.com")
    }
}
