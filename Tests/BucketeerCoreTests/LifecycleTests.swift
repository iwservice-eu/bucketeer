import CryptoKit
import Foundation
import Testing
@testable import BucketeerCore

@Suite("Lifecycle configuration")
struct LifecycleTests {
    static let sample = """
    <?xml version="1.0" encoding="UTF-8"?>
    <LifecycleConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
      <Rule>
        <ID>archive logs</ID>
        <Filter><Prefix>logs/</Prefix></Filter>
        <Status>Enabled</Status>
        <Transition><Days>30</Days><StorageClass>STANDARD_IA</StorageClass></Transition>
        <Transition><Days>90</Days><StorageClass>WARM_TIER</StorageClass></Transition>
        <Expiration><Days>365</Days></Expiration>
        <AbortIncompleteMultipartUpload><DaysAfterInitiation>7</DaysAfterInitiation></AbortIncompleteMultipartUpload>
      </Rule>
      <Rule>
        <ID>tagged</ID>
        <Filter><Tag><Key>tier</Key><Value>cold &amp; old</Value></Tag></Filter>
        <Status>Disabled</Status>
        <Expiration><Date>2027-01-01T00:00:00.000Z</Date></Expiration>
      </Rule>
      <Rule>
        <ID>and</ID>
        <Filter><And><Prefix>data/</Prefix><Tag><Key>a</Key><Value>1</Value></Tag><Tag><Key>b</Key><Value>2</Value></Tag>
          <ObjectSizeGreaterThan>1024</ObjectSizeGreaterThan><ObjectSizeLessThan>1048576</ObjectSizeLessThan></And></Filter>
        <Status>Enabled</Status>
        <NoncurrentVersionTransition><NoncurrentDays>10</NoncurrentDays><NewerNoncurrentVersions>2</NewerNoncurrentVersions><StorageClass>GLACIER</StorageClass></NoncurrentVersionTransition>
        <NoncurrentVersionExpiration><NoncurrentDays>40</NoncurrentDays><NewerNoncurrentVersions>3</NewerNoncurrentVersions></NoncurrentVersionExpiration>
      </Rule>
      <Rule>
        <ID>legacy</ID>
        <Prefix>tmp/</Prefix>
        <Status>Enabled</Status>
        <Expiration><ExpiredObjectDeleteMarker>true</ExpiredObjectDeleteMarker></Expiration>
      </Rule>
      <Rule>
        <ID>all</ID>
        <Filter></Filter>
        <Status>Enabled</Status>
        <Transition><Date>2027-06-01T00:00:00Z</Date><StorageClass>DEEP_ARCHIVE</StorageClass></Transition>
      </Rule>
      <Rule>
        <ID>size</ID>
        <Filter><ObjectSizeGreaterThan>500</ObjectSizeGreaterThan></Filter>
        <Status>Enabled</Status>
        <Expiration><Days>1</Days></Expiration>
      </Rule>
      <Rule>
        <ID>custom-one</ID>
        <Filter><Prefix>x/</Prefix></Filter>
        <Status>Enabled</Status>
        <Expiration><Days>5</Days></Expiration>
        <FutureElement><Nested attr="ignored">value &lt; 3</Nested></FutureElement>
      </Rule>
      <Rule>
        <ID>custom-two</ID>
        <Filter><Prefix>y/</Prefix></Filter>
        <Status>Enabled</Status>
        <Expiration><Days>5</Days><FutureOption>true</FutureOption></Expiration>
      </Rule>
    </LifecycleConfiguration>
    """

    @Test func parsesSupportedElements() throws {
        let config = try LifecycleConfiguration(xml: Data(Self.sample.utf8))
        #expect(config.rules.count == 8)
        #expect(config.rules.map(\.isCustom) == [false, false, false, false, false, false, true, true])

        guard case .standard(let logs) = config.rules[0] else { Issue.record("rule 0 not standard"); return }
        #expect(logs.id == "archive logs")
        #expect(logs.isEnabled)
        #expect(logs.filter == .prefix("logs/"))
        #expect(logs.transitions == [LifecycleTransition(days: 30, storageClass: "STANDARD_IA"),
                                     LifecycleTransition(days: 90, storageClass: "WARM_TIER")])
        #expect(logs.expiration == LifecycleExpiration(days: 365))
        #expect(logs.abortIncompleteMultipartUploadDays == 7)

        guard case .standard(let tagged) = config.rules[1] else { Issue.record("rule 1 not standard"); return }
        #expect(!tagged.isEnabled)
        #expect(tagged.filter == .tag(S3Tag(key: "tier", value: "cold & old")))
        #expect(tagged.expiration?.date == S3DateParser.parse("2027-01-01T00:00:00Z"))

        guard case .standard(let and) = config.rules[2] else { Issue.record("rule 2 not standard"); return }
        #expect(and.filter == .and(LifecycleFilterAnd(prefix: "data/", tags: [S3Tag(key: "a", value: "1"), S3Tag(key: "b", value: "2")],
                                                      objectSizeGreaterThan: 1024, objectSizeLessThan: 1_048_576)))
        #expect(and.noncurrentVersionTransitions == [NoncurrentVersionTransition(noncurrentDays: 10, newerNoncurrentVersions: 2, storageClass: "GLACIER")])
        #expect(and.noncurrentVersionExpiration == NoncurrentVersionExpiration(noncurrentDays: 40, newerNoncurrentVersions: 3))

        guard case .standard(let legacy) = config.rules[3] else { Issue.record("rule 3 not standard"); return }
        #expect(legacy.filter == .legacyPrefix("tmp/"))
        #expect(legacy.expiration == LifecycleExpiration(expiredObjectDeleteMarker: true))

        guard case .standard(let all) = config.rules[4] else { Issue.record("rule 4 not standard"); return }
        #expect(all.filter == .all)
        #expect(all.transitions.first?.date != nil)

        guard case .standard(let size) = config.rules[5] else { Issue.record("rule 5 not standard"); return }
        #expect(size.filter == .objectSizeGreaterThan(500))

        #expect(config.rules[6].id == "custom-one")
        #expect(config.rules[6].isEnabled)
    }

    @Test func roundTripIsLossless() throws {
        let parsed = try LifecycleConfiguration(xml: Data(Self.sample.utf8))
        let written = parsed.xmlData
        let reparsed = try LifecycleConfiguration(xml: written)
        #expect(reparsed == parsed)
        // Serialising again is stable.
        #expect(reparsed.xmlData == written)

        let text = String(decoding: written, as: UTF8.self)
        #expect(text.contains("<FutureElement><Nested>value &lt; 3</Nested></FutureElement>"))
        #expect(text.contains("<FutureOption>true</FutureOption>"))
        #expect(text.contains("<Value>cold &amp; old</Value>"))
        #expect(text.hasPrefix(#"<?xml version="1.0" encoding="UTF-8"?><LifecycleConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">"#))
    }

    @Test func unusualValuesBecomeCustom() throws {
        let xml = """
        <LifecycleConfiguration>
          <Rule><ID>a</ID><Filter><Prefix>p</Prefix></Filter><Status>Paused</Status></Rule>
          <Rule><ID>b</ID><Filter><Prefix>p</Prefix><Tag><Key>k</Key><Value>v</Value></Tag></Filter><Status>Enabled</Status></Rule>
          <Rule><ID>c</ID><Status>Enabled</Status><Expiration><Days>1</Days></Expiration></Rule>
          <Rule><ID>d</ID><Filter/><Status>Enabled</Status><Expiration><Days>ten</Days></Expiration></Rule>
          <Rule><ID>e</ID><Filter/><Status>Enabled</Status><AbortIncompleteMultipartUpload/></Rule>
        </LifecycleConfiguration>
        """
        let config = try LifecycleConfiguration(xml: Data(xml.utf8))
        #expect(config.rules.allSatisfy { $0.isCustom })
        #expect(config.rules.map(\.id) == ["a", "b", "c", "d", "e"])
        #expect(try LifecycleConfiguration(xml: config.xmlData) == config)
    }

    @Test func builtRulesSerialise() throws {
        let rule = StandardLifecycleRule(id: "new", filter: .prefix("a/"),
                                         expiration: LifecycleExpiration(days: 3),
                                         transitions: [LifecycleTransition(days: 1, storageClass: "COLD")])
        let custom = try CustomLifecycleRule(rawXML: "<Rule><ID>raw</ID><Status>Disabled</Status><X>1</X></Rule>")
        #expect(custom.id == "raw")
        #expect(!custom.isEnabled)
        let config = LifecycleConfiguration(rules: [.standard(rule), .custom(custom)])
        let text = String(decoding: config.xmlData, as: UTF8.self)
        #expect(text.contains("<Rule><ID>new</ID><Filter><Prefix>a/</Prefix></Filter><Status>Enabled</Status><Expiration><Days>3</Days></Expiration><Transition><Days>1</Days><StorageClass>COLD</StorageClass></Transition></Rule>"))
        #expect(text.contains("<Rule><ID>raw</ID><Status>Disabled</Status><X>1</X></Rule>"))
        #expect(try LifecycleConfiguration(xml: config.xmlData) == config)
    }

    @Test func clientLifecycleOperations() async throws {
        let transport = MockTransport([
            .init(status: 404, body: "<Error><Code>NoSuchLifecycleConfiguration</Code><Message>none</Message></Error>"),
            .init(status: 200),
            .init(status: 200, body: Self.sample),
            .init(status: 204),
            .init(status: 501, body: "<Error><Code>NotImplemented</Code><Message>no</Message></Error>"),
        ])
        let client = S3Client(endpoint: S3Endpoint(baseURL: URL(string: "http://127.0.0.1:9000")!, region: "us-east-1"),
                              credentials: StaticCredentialsProvider(AWSCredentials(accessKeyID: "AK", secretAccessKey: "SK")),
                              transport: transport)
        #expect(try await client.getBucketLifecycle(bucket: "b").rules.isEmpty)

        let config = try LifecycleConfiguration(xml: Data(Self.sample.utf8))
        try await client.putBucketLifecycle(bucket: "b", configuration: config)
        let put = transport.requests[1]
        #expect(put.httpMethod == "PUT")
        #expect(put.url?.query == "lifecycle=")
        let body = try #require(put.httpBody)
        #expect(put.value(forHTTPHeaderField: "Content-MD5") == Data(Insecure.MD5.hash(data: body)).base64EncodedString())

        #expect(try await client.getBucketLifecycle(bucket: "b") == config)
        try await client.putBucketLifecycle(bucket: "b", configuration: LifecycleConfiguration())
        #expect(transport.requests[3].httpMethod == "DELETE")

        let error = await #expect(throws: S3ServiceError.self) { _ = try await client.getBucketLifecycle(bucket: "b") }
        #expect(error?.isNotImplemented == true)
    }
}
