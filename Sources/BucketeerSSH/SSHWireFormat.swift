import Foundation

/// Errors while decoding SSH wire-format data (RFC 4251 §5).
public struct SSHWireFormatError: Error, Sendable, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Reads RFC 4251 primitives (`uint32`, `string`, `mpint`) from a byte buffer.
struct SSHWireReader {
    private let bytes: [UInt8]
    private(set) var offset: Int = 0

    init<D: Collection<UInt8>>(_ data: D) {
        self.bytes = Array(data)
    }

    var remaining: Int { bytes.count - offset }
    var isAtEnd: Bool { offset >= bytes.count }
    var remainingBytes: [UInt8] { Array(bytes[offset...]) }

    mutating func readByte() throws -> UInt8 {
        guard remaining >= 1 else { throw SSHWireFormatError("Unexpected end of data") }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else { throw SSHWireFormatError("Unexpected end of data reading uint32") }
        defer { offset += 4 }
        return UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    mutating func readBytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else { throw SSHWireFormatError("Unexpected end of data reading \(count) bytes") }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    /// An SSH `string`: uint32 length followed by that many bytes.
    mutating func readString() throws -> [UInt8] {
        let length = try readUInt32()
        guard length <= UInt32(remaining) else { throw SSHWireFormatError("String length \(length) exceeds remaining data") }
        return try readBytes(Int(length))
    }

    mutating func readUTF8String() throws -> String {
        let raw = try readString()
        guard let string = String(bytes: raw, encoding: .utf8) else { throw SSHWireFormatError("Invalid UTF-8 string") }
        return string
    }
}

/// Writes RFC 4251 primitives.
struct SSHWireWriter {
    private(set) var bytes: [UInt8] = []

    mutating func writeByte(_ value: UInt8) { bytes.append(value) }

    mutating func writeUInt32(_ value: UInt32) {
        bytes += [UInt8(value >> 24 & 0xff), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
    }

    mutating func writeString<D: Collection<UInt8>>(_ value: D) {
        writeUInt32(UInt32(value.count))
        bytes += value
    }

    mutating func writeString(_ value: String) { writeString(Array(value.utf8)) }

    mutating func writeRaw<D: Collection<UInt8>>(_ value: D) { bytes += value }

    var data: Data { Data(bytes) }
}

extension Array where Element == UInt8 {
    /// Removes the sign-padding zero bytes of an SSH `mpint` and left-pads to `length`.
    func mpintNormalized(toLength length: Int) -> [UInt8]? {
        var trimmed = self[...]
        while trimmed.count > length, trimmed.first == 0 { trimmed = trimmed.dropFirst() }
        guard trimmed.count <= length else { return nil }
        return [UInt8](repeating: 0, count: length - trimmed.count) + trimmed
    }
}
