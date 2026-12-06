import Foundation

enum TestSupport {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @discardableResult
    static func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "TestSupport", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "\(executable) \(arguments.joined(separator: " ")) failed: \(output)"])
        }
        return output
    }

    static func temporaryDirectory() throws -> URL {
        // Kept short: unix socket paths are limited to 104 bytes.
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bkt-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Generates a key with ssh-keygen and returns (private key path, public key line).
    static func generateKey(in directory: URL, name: String, arguments: [String], passphrase: String = "") throws -> (URL, String) {
        let path = directory.appendingPathComponent(name)
        try run("/usr/bin/ssh-keygen", ["-q"] + arguments + ["-N", passphrase, "-C", name, "-f", path.path])
        let pub = try String(contentsOf: path.appendingPathExtension("pub"), encoding: .utf8)
        return (path, pub)
    }

    static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
}
