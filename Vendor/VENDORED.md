# Vendored dependencies

## swift-nio-ssh

| | |
|---|---|
| Upstream | https://github.com/apple/swift-nio-ssh |
| Version | **0.15.3** (revision `86d7e386aeb814d63671713c5f4752b85f2de766`) |
| License | Apache License 2.0 — `swift-nio-ssh/LICENSE.txt` (upstream ships no NOTICE file) |
| Location | `Vendor/swift-nio-ssh`, used by `Package.swift` via `.package(path: "Vendor/swift-nio-ssh")` |
| Removed from the copy | `.git`, `.github`, `Benchmarks/`, `dev/` (not needed to build or test) |
| Patch | `Vendor/patches/swift-nio-ssh-0.15.3-external-signer.patch` (applies with `patch -p1` in the upstream checkout) |

### Why

Bucketeer must sign in with keys whose private part NIOSSH doesn't hold: SSH agents (`SSH_AUTH_SOCK`, the
1Password agent) and RSA keys (signed by Security.framework). In 0.15.3 the user-auth signature is produced
internally from `NIOSSHPrivateKey`, whose backing keys are a closed set of CryptoKit types, and the session
identifier needed to build the signed data is internal. NIOSSH also doesn't implement `rsa-sha2-256/512`.

### The patch: external signer for client user authentication

Additive, client side only; every change is marked `BUCKETEER PATCH (external signer)`.

- **New public API** — `NIOSSHUserAuthenticationOffer.Offer.externalKey(ExternalKey)` and
  `NIOSSHUserAuthenticationOffer.Offer.ExternalKey`:
  - `algorithm: String` — public key algorithm of the request (`ssh-ed25519`, `ecdsa-sha2-nistp256/384/521`,
    `rsa-sha2-256`, `rsa-sha2-512`, …);
  - `publicKeyBlob: ByteBuffer` — SSH wire-format public key (for RSA the blob is `ssh-rsa`);
  - `sign: (ByteBuffer, EventLoop) -> EventLoopFuture<ByteBuffer>` (plus an `async throws` convenience init)
    — receives the RFC 4252 §7 payload (session id, `SSH_MSG_USERAUTH_REQUEST`, user, service, `"publickey"`,
    `TRUE`, algorithm, key blob) and returns the SSH signature blob (`string format, string signature`, i.e. an
    agent's `SSH_AGENT_SIGN_RESPONSE` content).
- `UserAuthenticationMethod.swift`: `ExternalKey`; `SSHMessage.UserAuthRequestMessage.make(request:sessionID:eventLoop:)`
  builds the payload, calls the signer and checks that the returned blob is `string, string` whose format equals
  `algorithm` (otherwise `NIOSSHError.invalidUserAuthSignature`).
- `UserAuthSignablePayload.swift`: an initializer taking an algorithm name + key blob instead of `NIOSSHPublicKey`.
- `UserAuthenticationStateMachine.swift`: the client's next request is built with `flatMap` (the signature may be
  asynchronous); the server path treats the new internal case like an unknown key (it is never parsed).
- `SSHMessages.swift`: internal `PublicKeyAuthType.external(algorithm:publicKeyBlob:signature:)` and its writer.
- `Tests/NIOSSHTests/ExternalKeyUserAuthTests.swift`: payload equality with in-memory keys, RSA payload layout,
  wire round trip + signature verification, wrong-format and signer-error failures, end-to-end auth.

Not touched: key exchange, host keys, server host-key verification (`NIOSSHPublicKey` / `NIOSSHSignature` backing
types are unchanged). Upstreaming note: adding a case to the public `Offer` enum is source-breaking for code that
switches exhaustively over it.

### Updating

1. Replace `Vendor/swift-nio-ssh` with the new upstream tag (without `.git`, `.github`, `Benchmarks`, `dev`).
2. `cd Vendor/swift-nio-ssh && patch -p1 < ../patches/swift-nio-ssh-0.15.3-external-signer.patch` (resolve rejects).
3. `swift test --scratch-path /tmp/nio-ssh-build` in `Vendor/swift-nio-ssh`, then the BucketeerSSH tests.
4. Update the version above.
