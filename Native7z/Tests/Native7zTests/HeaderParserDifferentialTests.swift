import Bytes
import BytesTestSupport
import DiskTesting
import Foundation
import Native7z
import System
import Testing

/// The header parsers rewritten on Bytes' readers (2026-12-06: the variable-length number as one read, the signature
/// header as a record, names through `read(utf16TerminatedBy:)`, 7zAES's properties as bit fields), each against a copy
/// of the code it replaced (`Old7z` below) on generated and mutated input, cut at every byte.
@Suite(.diskLifetimes) struct HeaderParserDifferentialTests {
    /// A value or the error's description: what two parsers are compared by.
    static func outcome<T, E: Error>(_ body: () throws(E) -> T) -> String {
        do throws(E) { return try "\(body())" } catch { return "error: \(error)" }
    }

    // MARK: Numbers

    /// The number at the start of `bytes` now, and the bytes it took.
    static func newNumber(_ bytes: [UInt8]) -> String {
        let span = bytes.span.bytes
        var parser = HeaderParser(span, in: span, isDecoded: true, dataStart: 0, dataEnd: 0)
        do throws(SevenZipError) {
            let value = try parser.number()
            return "\(value) \(bytes.count - parser.remaining)"
        } catch {
            return "error: \(error)"
        }
    }

    @Test func numbersAsBefore() {
        var random = SplitMix64(seed: 0x7B1)
        var inputs: [[UInt8]] = [[]]
        // Every first byte, followed by 0 through 9 bytes: every length, and every cut of each.
        for first in 0...255 {
            for count in 0...9 {
                inputs.append([UInt8(first)] + random.bytes(count))
                inputs.append([UInt8(first)] + [UInt8](repeating: 0xFF, count: count))
            }
        }
        // Encodings of values at every width's edges, and non-minimal ones (a small value in 9 bytes).
        for shift in 0..<64 {
            for value: UInt64 in [1 << UInt64(shift), (1 << UInt64(shift)) &- 1, random.next() >> UInt64(shift)] {
                inputs.append(HostileTests.number(value))
            }
        }
        inputs.append([0xFF, 5, 0, 0, 0, 0, 0, 0, 0])
        inputs.append([0xC0, 0x01, 0x00])
        for input in inputs {
            // The error now carries its offset (checked below): compare failure, not the message.
            let new = Self.newNumber(input)
            #expect((new.hasPrefix("error") ? "error" : new) == Old7z.number(input), "\(input)")
        }
        // A cut number's error is at its first byte (an `IntegerEncoding` read consumes nothing when it fails; until
        // 2026-12-10 it was the byte after the first).
        #expect(Self.newNumber([0xC0, 1]) == "error: \(SevenZipError.invalidHeader("decoded header (at its byte 0)"))")
        #expect(Self.newNumber([0x01, 0xC0, 1]) == "1 1")
        #expect(Self.newNumber([]) == "error: \(SevenZipError.invalidHeader("decoded header (at its byte 0)"))")
    }

    // MARK: The signature header

    static func newSignature(_ bytes: [UInt8]) -> String {
        outcome { () throws(SevenZipError) in
            let header = try SevenZipArchive.signatureFields(bytes.span.bytes)
            return "\(header.major) \(header.minor) \(header.nextHeaderOffset) \(header.nextHeaderSize) \(header.nextHeaderCRC)"
        }
    }

    @Test func signatureHeadersAsBefore() {
        var random = SplitMix64(seed: 0x7B2)
        let valid = Array(HostileTests.archive(packed: [1, 2, 3], header: [0x01, 0x05, 0x00, 0x00, 0x00]).prefix(32))
        var inputs: [[UInt8]] = []
        for count in 0...40 {
            inputs.append(Array((valid + random.bytes(8)).prefix(count)))
        }
        for _ in 0..<20_000 {
            var bytes = valid + random.bytes(Int(random.next() % 4))
            for _ in 0..<Int(random.next() % 3) {
                bytes[Int(random.next() % 32)] = UInt8(truncatingIfNeeded: random.next())
            }
            // A version past 0 with the start header's CRC right, now and then.
            if random.next() % 8 == 0 {
                bytes[6] = UInt8(truncatingIfNeeded: random.next())
            }
            if random.next() % 2 == 0 {
                let crc = CRC32.checksum(bytes.span.bytes.extracting(12..<32))
                bytes.replaceSubrange(8..<12, with: HostileTests.little32(crc))
            }
            inputs.append(bytes)
        }
        for input in inputs {
            #expect(Self.newSignature(input) == Old7z.signature(input), "\(input)")
        }
    }

    // MARK: Names

    /// An archive of `count` directories (empty streams) whose names property holds `names`, after its external byte.
    static func archive(names: [UInt8], count: Int) -> [UInt8] {
        let header: [UInt8] = [0x01, 0x05] + HostileTests.number(UInt64(count))
            + Crafted.property(0x0E, Crafted.bits(Array(repeating: true, count: count))) + Crafted.property(0x11, [0x00] + names) + [0x00, 0x00]
        return HostileTests.archive(packed: [], header: header)
    }

    static func newPaths(names: [UInt8], count: Int, in directory: TemporaryDirectory) throws -> String {
        let url = directory.path("names.7z")
        try Data(archive(names: names, count: count)).write(to: url)
        return outcome { () throws(SevenZipError) in
            try SevenZipArchive(path: FilePath(url.path(percentEncoded: false))).entries.map(\.path)
        }
    }

    static func utf16(_ text: String) -> [UInt8] {
        text.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] } + [0, 0]
    }

    @Test func namesAsBefore() throws {
        let directory = try TemporaryDirectory(prefix: "HeaderParserDifferentialTests")
        defer { directory.remove() }
        var cases: [([UInt8], Int)] = [
            (Self.utf16("a"), 1), (Self.utf16("dir/") + Self.utf16("é/x"), 2), (Self.utf16("😀 emoji"), 1),
            ([0x3D, 0xD8, 0x61, 0x00, 0, 0], 1), // An unpaired high surrogate.
            ([0x00, 0xDC, 0x61, 0x00, 0, 0], 1), // An unpaired low one.
            ([0x61, 0x00, 0x62, 0x00], 1), // No terminator.
            ([0x61, 0x00, 0, 0, 0x62], 1), // An odd byte after the names.
            ([0x61, 0x00, 0, 0, 0x62], 2), // The second name is cut.
            ([], 2), // No names: every path is empty.
            (Self.utf16("a") + Self.utf16("b"), 3), // Fewer names than entries.
            (Self.utf16("a") + Self.utf16("b"), 1), // More.
        ]
        let full = Self.utf16("first") + Self.utf16("sé/cond/") + Self.utf16("😀")
        for count in 1..<full.count {
            cases.append((Array(full.prefix(count)), 3))
        }
        var random = SplitMix64(seed: 0x7B3)
        let units: [UInt16] = [0, 0x61, 0x2F, 0xE9, 0xD83D, 0xDE00, 0xDC00, 0xFFFF, 0x80]
        for _ in 0..<1500 {
            var names: [UInt8] = []
            for _ in 0..<Int(random.next() % 12) {
                let unit = units[Int(random.next() % UInt64(units.count))]
                names += [UInt8(truncatingIfNeeded: unit), UInt8(unit >> 8)]
            }
            if random.next() % 8 == 0 { names.append(0x41) }
            cases.append((names, 1 + Int(random.next() % 4)))
        }
        for (names, count) in cases {
            let new = try Self.newPaths(names: names, count: count, in: directory)
            let old = Old7z.paths(names, count: count)
            // The error now carries the offset where the name failed: compare failure, not the message.
            #expect(old.hasPrefix("error") ? new.hasPrefix("error: Invalid header (at byte") : new == old, "\(names) × \(count): \(new) vs \(old)")
        }
    }

    // MARK: 7zAES properties

    @Test func aesPropertiesAsBefore() {
        var random = SplitMix64(seed: 0x7B4)
        var inputs: [[UInt8]] = [[], [0x13], [0x3F], [0x19], [0xD3, 0x0F] + random.bytes(17), [0xC0], [0x40, 0x00, 0x01]]
        for first in 0...255 {
            for _ in 0..<12 {
                let second = UInt8(truncatingIfNeeded: random.next())
                let exact = Int(first >> 7) + Int(second >> 4) + Int((first >> 6) & 1) + Int(second & 0x0F)
                // The exact length, one short, one long, and a random one.
                for count in [exact, max(0, exact - 1), exact + 1, Int(random.next() % 36)] {
                    inputs.append([UInt8(first), second] + random.bytes(count))
                }
                inputs.append([UInt8(first)])
            }
        }
        for input in inputs {
            let new = Self.outcome { () throws(SevenZipError) in
                let properties = try AESProperties(input.span.bytes)
                return "\(properties.cyclesPower) \(properties.salt) \(properties.iv)"
            }
            #expect(new == Old7z.aesProperties(input), "\(input)")
        }
    }
}

// MARK: - The code replaced, as it was

/// Native7z's header parsing before 2026-12-06 (`HeaderParser.swift`, `AES.swift`), on arrays.
enum Old7z {
    /// The tests' number writer before `append(_:as: .sevenZip)` (2026-12-10): the fewest bytes.
    static func numberBytes(_ value: UInt64) -> [UInt8] {
        if value < 0x80 { return [UInt8(value)] }
        for extra in 1...8 {
            let limit: UInt64 = extra == 8 ? .max : 1 << UInt64(7 * (extra + 1))
            if extra < 8, value >= limit { continue }
            var first = UInt8(truncatingIfNeeded: 0xFF00 >> extra)
            if extra < 8 { first |= UInt8(truncatingIfNeeded: value >> UInt64(8 * extra)) }
            var bytes = [first]
            for index in 0..<extra {
                bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(8 * index)))
            }
            return bytes
        }
        return []
    }

    /// The number at the start of `bytes`, and the bytes it took.
    static func number(_ bytes: [UInt8]) -> String {
        var index = 0
        func byte() -> UInt8? {
            guard index < bytes.count else { return nil }
            defer { index += 1 }
            return bytes[index]
        }
        guard let first = byte() else { return "error" }
        if first & 0x80 == 0 { return "\(UInt64(first)) \(index)" }
        var value: UInt64 = 0
        var mask: UInt8 = 0x80
        for position in 0..<8 {
            if first & mask == 0 {
                let high = UInt64(first & (mask &- 1))
                return "\(value | high << (8 * position)) \(index)"
            }
            guard let next = byte() else { return "error" }
            value |= UInt64(next) << (8 * position)
            mask >>= 1
        }
        return "\(value) \(index)"
    }

    static func signature(_ bytes: [UInt8]) -> String {
        let magic: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]
        guard bytes.count >= 6, Array(bytes[0..<6]) == magic else { return "error: \(SevenZipError.notA7zArchive)" }
        guard bytes.count >= 32 else { return "error: \(SevenZipError.truncated("the signature header"))" }
        func little(_ offset: Int, _ count: Int) -> UInt64 {
            (0..<count).reduce(0) { $0 | UInt64(bytes[offset + $1]) << (8 * UInt64($1)) }
        }
        let major = bytes[6], minor = bytes[7]
        guard CRC32.checksum(Array(bytes[12..<32]).span.bytes) == UInt32(little(8, 4)) else {
            return "error: \(SevenZipError.invalidHeader("start header (its CRC doesn't match)"))"
        }
        guard major == 0 else { return "error: \(SevenZipError.unsupportedVersion(major: major, minor: minor))" }
        return "\(major) \(minor) \(little(12, 8)) \(little(20, 8)) \(UInt32(little(28, 4)))"
    }

    /// The paths of `count` entries named by `names` (the names property after its external byte).
    static func paths(_ names: [UInt8], count: Int) -> String {
        var paths: [String] = []
        var namePosition = 0
        var units: [UInt16] = []
        for _ in 0..<count {
            units.removeAll(keepingCapacity: true)
            var terminated = names.isEmpty
            while namePosition + 1 < names.count {
                let unit = UInt16(names[namePosition]) | UInt16(names[namePosition + 1]) << 8
                namePosition += 2
                if unit == 0 {
                    terminated = true
                    break
                }
                units.append(unit)
            }
            guard terminated else { return "error" }
            var path = String(decoding: units, as: UTF16.self)
            while path.hasSuffix("/") {
                path.removeLast()
            }
            paths.append(path)
        }
        return "\(paths)"
    }

    static func aesProperties(_ bytes: [UInt8]) -> String {
        var salt: [UInt8] = []
        var iv = SIMD16<UInt8>.zero
        var cyclesPower = 0
        let unsupported = "error: \(SevenZipError.unsupportedFeature("7zAES properties"))"
        if !bytes.isEmpty {
            let first = bytes[0]
            cyclesPower = Int(first & 0x3F)
            if first & 0xC0 == 0 {
                guard bytes.count == 1 else { return unsupported }
            } else {
                guard bytes.count >= 2 else { return unsupported }
                let second = bytes[1]
                let saltSize = Int((first >> 7) & 1) + Int(second >> 4)
                let ivSize = Int((first >> 6) & 1) + Int(second & 0x0F)
                guard bytes.count == 2 + saltSize + ivSize else { return unsupported }
                for index in 0..<saltSize {
                    salt.append(bytes[2 + index])
                }
                for index in 0..<ivSize {
                    iv[index] = bytes[2 + saltSize + index]
                }
            }
        }
        guard cyclesPower <= 24 || cyclesPower == 0x3F else {
            return "error: \(SevenZipError.unsupportedFeature("7zAES with 2^\(cyclesPower) key rounds"))"
        }
        return "\(cyclesPower) \(salt) \(iv)"
    }
}
