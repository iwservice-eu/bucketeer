import CryptoKit
import Foundation
import NIOSSH
import Testing
@testable import BucketeerSSH

@Suite("SOCKS5 handshake")
struct SOCKS5HandshakeTests {
    @Test func domainConnect() {
        var handshake = SOCKS5ServerHandshake()
        #expect(handshake.feed([0x05, 0x01, 0x00]) == [.reply([0x05, 0x00])])
        let name = Array("silo".utf8)
        let request: [UInt8] = [0x05, 0x01, 0x00, 0x03, UInt8(name.count)] + name + [0x23, 0x28]
        #expect(handshake.feed(request) == [.connect(.init(address: .domain("silo"), port: 9000))])
    }

    @Test func byteByByteWithPipelinedData() {
        var handshake = SOCKS5ServerHandshake()
        let name = Array("s3.eu-central-1.amazonaws.com".utf8)
        let all: [UInt8] = [0x05, 0x02, 0x02, 0x00] + [0x05, 0x01, 0x00, 0x03, UInt8(name.count)] + name + [0x01, 0xBB] + Array("GET".utf8)
        var events: [SOCKS5ServerHandshake.Event] = []
        for byte in all.prefix(all.count - 3) { events += handshake.feed([byte]) }
        events += handshake.feed(Array(all.suffix(3)))
        #expect(events == [.reply([0x05, 0x00]), .connect(.init(address: .domain("s3.eu-central-1.amazonaws.com"), port: 443))])
        #expect(handshake.takeRemainingBytes() == Array("GET".utf8))
    }

    @Test func ipv4AndIPv6() {
        var v4 = SOCKS5ServerHandshake()
        _ = v4.feed([0x05, 0x01, 0x00])
        #expect(v4.feed([0x05, 0x01, 0x00, 0x01, 10, 0, 0, 7, 0x00, 0x50]) == [.connect(.init(address: .ipv4("10.0.0.7"), port: 80))])

        var v6 = SOCKS5ServerHandshake()
        _ = v6.feed([0x05, 0x01, 0x00])
        let address: [UInt8] = [0x20, 0x01, 0x0d, 0xb8] + [UInt8](repeating: 0, count: 11) + [0x01]
        #expect(v6.feed([0x05, 0x01, 0x00, 0x04] + address + [0x01, 0xBB]) == [.connect(.init(address: .ipv6("2001:db8:0:0:0:0:0:1"), port: 443))])
    }

    @Test func rejections() {
        var noAuth = SOCKS5ServerHandshake()
        #expect(noAuth.feed([0x05, 0x01, 0x02]) == [.fail([0x05, 0xFF], reason: "Client doesn't offer 'no authentication'")])

        var socks4 = SOCKS5ServerHandshake()
        if case .fail = socks4.feed([0x04, 0x01, 0x00, 0x50]).first {} else { Issue.record("SOCKS4 should fail") }

        var bind = SOCKS5ServerHandshake()
        _ = bind.feed([0x05, 0x01, 0x00])
        let events = bind.feed([0x05, 0x02, 0x00, 0x01, 127, 0, 0, 1, 0, 80])
        #expect(events == [.fail(SOCKS5ServerHandshake.replyBytes(.commandNotSupported), reason: "Unsupported command 2")])

        var badType = SOCKS5ServerHandshake()
        _ = badType.feed([0x05, 0x01, 0x00])
        if case .fail(let reply, _) = badType.feed([0x05, 0x01, 0x00, 0x09, 0, 0]).first {
            #expect(reply[1] == SOCKS5ServerHandshake.Reply.addressTypeNotSupported.rawValue)
        } else {
            Issue.record("Unknown address type should fail")
        }
    }

    @Test func replyEncoding() {
        #expect(SOCKS5ServerHandshake.replyBytes(.succeeded) == [5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        #expect(SOCKS5ServerHandshake.replyBytes(.connectionRefused)[1] == 5)
    }
}

@Suite("SSH agent protocol")
struct AgentProtocolTests {
    @Test func requestIdentitiesEncoding() {
        #expect(Array(SSHAgentProtocol.encodeRequestIdentities()) == [0, 0, 0, 1, 11])
    }

    @Test func signRequestEncoding() {
        let encoded = Array(SSHAgentProtocol.encodeSignRequest(publicKeyBlob: Data([0xAA, 0xBB]), data: Data([0x01]), flags: 4))
        #expect(encoded == [0, 0, 0, 16, 13, 0, 0, 0, 2, 0xAA, 0xBB, 0, 0, 0, 1, 0x01, 0, 0, 0, 4])
    }

    @Test func identitiesAnswerDecoding() throws {
        let key = Curve25519.Signing.PrivateKey()
        var blob = SSHWireWriter()
        blob.writeString("ssh-ed25519")
        blob.writeString(Array(key.publicKey.rawRepresentation))
        var answer = SSHWireWriter()
        answer.writeByte(12)
        answer.writeUInt32(2)
        answer.writeString(blob.bytes)
        answer.writeString("work-laptop")
        var rsa = SSHWireWriter()
        rsa.writeString("ssh-rsa")
        rsa.writeString([1, 0, 1])
        answer.writeString(rsa.bytes)
        answer.writeString("old")

        let identities = try SSHAgentProtocol.decodeIdentitiesAnswer(answer.data)
        #expect(identities.count == 2)
        #expect(identities[0].comment == "work-laptop")
        #expect(identities[0].algorithm == .ed25519)
        #expect(identities[0].algorithm?.isSupported == true)
        #expect(identities[1].algorithm == .rsa)
        #expect(identities[1].algorithm?.isSupported == true)
        let expectedFingerprint = SSHHostKeyInfo(NIOSSHPrivateKey(ed25519Key: key).publicKey).fingerprintSHA256
        #expect(identities[0].fingerprintSHA256 == expectedFingerprint)

        #expect(throws: SSHAgentError.agentFailure) { try SSHAgentProtocol.decodeIdentitiesAnswer(Data([5])) }
        #expect(throws: (any Error).self) { try SSHAgentProtocol.decodeIdentitiesAnswer(Data([12, 0, 0, 0, 3])) }
    }

    @Test func signResponseDecoding() throws {
        var response = SSHWireWriter()
        response.writeByte(14)
        response.writeString([9, 8, 7])
        #expect(try SSHAgentProtocol.decodeSignResponse(response.data) == Data([9, 8, 7]))
        #expect(throws: SSHAgentError.agentFailure) { try SSHAgentProtocol.decodeSignResponse(Data([5])) }
    }

    @Test func socketPaths() {
        #expect(SSHAgentSocket.system.resolvedPath(environment: ["SSH_AUTH_SOCK": "/tmp/agent.sock"]) == "/tmp/agent.sock")
        #expect(SSHAgentSocket.system.resolvedPath(environment: [:]) == nil)
        let onePassword = SSHAgentSocket.onePassword.resolvedPath(environment: [:]) ?? ""
        #expect(onePassword.hasSuffix("/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"))
        #expect(!onePassword.contains("/Containers/com."))
    }
}

@Suite("Host key TOFU and auth classification")
struct HostKeyAndAuthTests {
    let key = SSHHostKeyInfo(algorithm: "ssh-ed25519", fingerprintSHA256: "SHA256:abc", openSSHPublicKey: "ssh-ed25519 AAAA")

    @Test func policy() {
        #expect(SSHHostKeyPolicy.evaluate(presented: key, trusted: nil) == .unknown)
        let trusted = SSHTrustedHostKey(key)
        #expect(SSHHostKeyPolicy.evaluate(presented: key, trusted: trusted) == .trusted)
        let other = SSHTrustedHostKey(algorithm: "ssh-ed25519", fingerprintSHA256: "SHA256:xyz")
        #expect(SSHHostKeyPolicy.evaluate(presented: key, trusted: other) == .changed(expected: other))
        let otherType = SSHTrustedHostKey(algorithm: "ecdsa-sha2-nistp256", fingerprintSHA256: "SHA256:abc")
        #expect(SSHHostKeyPolicy.evaluate(presented: key, trusted: otherType) == .changed(expected: otherType))
    }

    @Test func fingerprintFormat() throws {
        let line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
        let info = SSHHostKeyInfo(try NIOSSHPublicKey(openSSHPublicKey: line))
        #expect(info.algorithm == "ssh-ed25519")
        #expect(info.displayType == "ED25519")
        #expect(info.fingerprintSHA256.hasPrefix("SHA256:"))
        #expect(!info.fingerprintSHA256.hasSuffix("="))
        #expect(info.fingerprintSHA256.count == 7 + 43)
    }

    @Test func changedKeyErrorIsNotRetryable() {
        let error = SSHTunnelError.hostKeyChanged(host: "bastion", port: 22, expected: SSHTrustedHostKey(key), received: key)
        #expect(!error.isRetryable)
        #expect(error.errorDescription == "the SSH host key for “bastion” has changed")
        #expect(SSHTunnelError.hostUnreachable(host: "h", port: 22, reason: .timedOut).isRetryable)
        #expect(SSHTunnelError.hostUnreachable(host: "h", port: 22, reason: .timedOut).errorDescription == "can’t reach h:22 (timed out)")
        #expect(!SSHTunnelError.authenticationRejected(host: "h", username: "u", method: .password, keyCount: nil).isRetryable)
    }

    @Test func authFailureClassification() {
        #expect(UserAuthFailureClassifier.classify(available: [], offered: .password, host: "bastion", username: "deploy")
            == .verificationCodeRequired(host: "bastion"))
        #expect(UserAuthFailureClassifier.classify(available: [.publicKey], offered: .password, host: "bastion", username: "deploy")
            == .authenticationMethodNotAccepted(host: "bastion", username: "deploy", method: .password))
        #expect(UserAuthFailureClassifier.classify(available: [.publicKey, .password], offered: .password, host: "bastion", username: "deploy")
            == .authenticationRejected(host: "bastion", username: "deploy", method: .password, keyCount: nil))
        #expect(UserAuthFailureClassifier.classify(available: [.publicKey], offered: .privateKey, host: "bastion", username: "deploy")
            == .authenticationRejected(host: "bastion", username: "deploy", method: .privateKey, keyCount: nil))
        #expect(SSHTunnelError.verificationCodeRequired(host: "bastion.example.com").errorDescription
            == "“bastion.example.com” asks for a verification code, which isn’t supported yet")
    }
}

@Suite("Tunnel configuration")
struct ConfigurationTests {
    @Test func codableRoundTrip() throws {
        let config = SSHTunnelConfiguration(hops: [
            SSHHop(host: "bastion.example.com", username: "deploy", authentication: .password,
                   trustedHostKey: SSHTrustedHostKey(algorithm: "ssh-ed25519", fingerprintSHA256: "SHA256:k3Jx",
                                                     trustedAt: Date(timeIntervalSince1970: 1_800_000_000))),
            SSHHop(host: "gw.internal", port: 2222, username: "ops", authentication: .privateKey(path: "~/.ssh/id_ed25519")),
            SSHHop(host: "deep.internal", username: "ops", authentication: .agent(.onePassword, keyFingerprint: "SHA256:x")),
            SSHHop(host: "deeper.internal", username: "ops", authentication: .agent(.custom(path: "/tmp/a.sock"))),
        ])
        let data = try JSONEncoder().encode(config)
        #expect(try JSONDecoder().decode(SSHTunnelConfiguration.self, from: data) == config)
        #expect(config.routeDescription(endpointHost: "minio.internal", endpointPort: 9000)
            == "This Mac → bastion.example.com → gw.internal:2222 → deep.internal → deeper.internal → minio.internal:9000")
    }

    @Test func validation() {
        #expect(throws: SSHTunnelError.invalidConfiguration("Add at least one SSH host.")) {
            try SSHTunnelConfiguration(hops: []).validate()
        }
        #expect(throws: (any Error).self) {
            try SSHTunnelConfiguration(hops: [SSHHop(host: "h", username: "", authentication: .password)]).validate()
        }
    }
}
