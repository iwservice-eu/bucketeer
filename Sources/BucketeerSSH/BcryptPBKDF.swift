import CryptoKit
import Foundation

/// `bcrypt_pbkdf` as used by OpenSSH to derive the key and IV of encrypted private keys
/// (`openssh-key-v1` with `kdfname = "bcrypt"`). Port of OpenBSD's `bcrypt_pbkdf.c`.
public enum BcryptPBKDF {
    public enum Error: Swift.Error, Sendable, Equatable {
        case invalidParameters
    }

    /// Derives `keyLength` bytes from `password` and `salt` using `rounds` iterations.
    public static func derive(password: [UInt8], salt: [UInt8], rounds: Int, keyLength: Int) throws -> [UInt8] {
        guard rounds >= 1, keyLength >= 1, keyLength <= 32 * 32, !salt.isEmpty, salt.count <= 1 << 20 else {
            throw Error.invalidParameters
        }
        let hashLength = 32
        let stride = (keyLength + hashLength - 1) / hashLength
        var amount = (keyLength + stride - 1) / stride
        var key = [UInt8](repeating: 0, count: keyLength)
        let sha2pass = Array(SHA512.hash(data: password))
        var remaining = keyLength
        var count: UInt32 = 1
        var state = Blowfish()

        while remaining > 0 {
            var countSalt = salt
            countSalt += [UInt8(count >> 24 & 0xff), UInt8(count >> 16 & 0xff), UInt8(count >> 8 & 0xff), UInt8(count & 0xff)]
            var sha2salt = Array(SHA512.hash(data: countSalt))
            var tmp = bcryptHash(sha2pass: sha2pass, sha2salt: sha2salt, state: &state)
            var out = tmp
            if rounds > 1 {
                for _ in 1..<rounds {
                    sha2salt = Array(SHA512.hash(data: tmp))
                    tmp = bcryptHash(sha2pass: sha2pass, sha2salt: sha2salt, state: &state)
                    for index in 0..<out.count { out[index] ^= tmp[index] }
                }
            }
            amount = min(amount, remaining)
            var written = 0
            while written < amount {
                let destination = written * stride + Int(count - 1)
                if destination >= keyLength { break }
                key[destination] = out[written]
                written += 1
            }
            remaining -= written
            count += 1
        }
        return key
    }

    /// The modified bcrypt core (`bcrypt_hash` in OpenBSD), exposed for test vectors.
    static func bcryptHash(sha2pass: [UInt8], sha2salt: [UInt8]) -> [UInt8] {
        var state = Blowfish()
        return bcryptHash(sha2pass: sha2pass, sha2salt: sha2salt, state: &state)
    }

    private static let magic = Array("OxychromaticBlowfishSwatDynamite".utf8)

    private static func bcryptHash(sha2pass: [UInt8], sha2salt: [UInt8], state: inout Blowfish) -> [UInt8] {
        state.reset()
        state.expandState(data: sha2salt, key: sha2pass)
        for _ in 0..<64 {
            state.expand0State(key: sha2salt)
            state.expand0State(key: sha2pass)
        }
        var cdata = [UInt32](repeating: 0, count: 8)
        var position = 0
        for index in 0..<8 { cdata[index] = Blowfish.streamToWord(magic, &position) }
        for _ in 0..<64 {
            var index = 0
            while index < 8 {
                var left = cdata[index]
                var right = cdata[index + 1]
                state.encipher(&left, &right)
                cdata[index] = left
                cdata[index + 1] = right
                index += 2
            }
        }
        var out = [UInt8](repeating: 0, count: 32)
        for index in 0..<8 {
            out[4 * index + 3] = UInt8(cdata[index] >> 24 & 0xff)
            out[4 * index + 2] = UInt8(cdata[index] >> 16 & 0xff)
            out[4 * index + 1] = UInt8(cdata[index] >> 8 & 0xff)
            out[4 * index] = UInt8(cdata[index] & 0xff)
        }
        return out
    }
}

/// Blowfish state with the "expensive key schedule" operations bcrypt needs.
struct Blowfish {
    // S-boxes stored contiguously: s[0..<256] = S0, s[256..<512] = S1, ...
    private var p: [UInt32] = BlowfishConstants.p
    private var s: [UInt32] = BlowfishConstants.s

    mutating func reset() {
        p = BlowfishConstants.p
        s = BlowfishConstants.s
    }

    /// Reads 4 bytes cyclically from `data` as a big-endian word.
    static func streamToWord(_ data: [UInt8], _ position: inout Int) -> UInt32 {
        var word: UInt32 = 0
        for _ in 0..<4 {
            if position >= data.count { position = 0 }
            word = word << 8 | UInt32(data[position])
            position += 1
        }
        return word
    }

    mutating func encipher(_ left: inout UInt32, _ right: inout UInt32) {
        var l = left
        var r = right
        p.withUnsafeBufferPointer { p in
            s.withUnsafeBufferPointer { s in
                Self.encipher(&l, &r, p, s)
            }
        }
        left = l
        right = r
    }

    @inline(__always)
    private static func encipher(_ left: inout UInt32, _ right: inout UInt32,
                                 _ p: UnsafeBufferPointer<UInt32>, _ s: UnsafeBufferPointer<UInt32>) {
        @inline(__always) func f(_ x: UInt32) -> UInt32 {
            let a = s[Int(x >> 24)]
            let b = s[256 + Int(x >> 16 & 0xff)]
            let c = s[512 + Int(x >> 8 & 0xff)]
            let d = s[768 + Int(x & 0xff)]
            return ((a &+ b) ^ c) &+ d
        }
        var l = left ^ p[0]
        var r = right
        var index = 1
        while index <= 16 {
            r ^= f(l) ^ p[index]
            l ^= f(r) ^ p[index + 1]
            index += 2
        }
        left = r ^ p[17]
        right = l
    }

    /// `Blowfish_expandstate`: key schedule salted with `data`.
    mutating func expandState(data: [UInt8], key: [UInt8]) {
        var position = 0
        for index in 0..<18 { p[index] ^= Self.streamToWord(key, &position) }
        var dataPosition = 0
        var l: UInt32 = 0
        var r: UInt32 = 0
        p.withUnsafeMutableBufferPointer { p in
            s.withUnsafeMutableBufferPointer { s in
                var index = 0
                while index < 18 {
                    l ^= Self.streamToWord(data, &dataPosition)
                    r ^= Self.streamToWord(data, &dataPosition)
                    Self.encipher(&l, &r, UnsafeBufferPointer(p), UnsafeBufferPointer(s))
                    p[index] = l
                    p[index + 1] = r
                    index += 2
                }
                index = 0
                while index < 1024 {
                    l ^= Self.streamToWord(data, &dataPosition)
                    r ^= Self.streamToWord(data, &dataPosition)
                    Self.encipher(&l, &r, UnsafeBufferPointer(p), UnsafeBufferPointer(s))
                    s[index] = l
                    s[index + 1] = r
                    index += 2
                }
            }
        }
    }

    /// `Blowfish_expand0state`: plain Blowfish key schedule.
    mutating func expand0State(key: [UInt8]) {
        var position = 0
        for index in 0..<18 { p[index] ^= Self.streamToWord(key, &position) }
        var l: UInt32 = 0
        var r: UInt32 = 0
        p.withUnsafeMutableBufferPointer { p in
            s.withUnsafeMutableBufferPointer { s in
                var index = 0
                while index < 18 {
                    Self.encipher(&l, &r, UnsafeBufferPointer(p), UnsafeBufferPointer(s))
                    p[index] = l
                    p[index + 1] = r
                    index += 2
                }
                index = 0
                while index < 1024 {
                    Self.encipher(&l, &r, UnsafeBufferPointer(p), UnsafeBufferPointer(s))
                    s[index] = l
                    s[index + 1] = r
                    index += 2
                }
            }
        }
    }
}
