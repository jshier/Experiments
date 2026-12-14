import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeMacEncodings
import NativeMacEncodingsTestSupport
import Testing

/// The headers read through records (MacBinary's, BinHex's fields, Disk's AppleSingle header and entries, Finder info)
/// and checked with `expectChecksum`: the same formats detected, the same items, and the same refusals as the parsers
/// on byte offsets they replaced (kept below in ``Legacy``), for samples, cuts, and damaged copies.
@Suite(.diskLifetimes) struct ParsingDifferentialTests {
    /// What opening a file gave: its first item's header fields, or the error.
    enum Outcome: Equatable {
        case item(name: [UInt8], data: Int?, resource: Int, finderInfo: [UInt8]?, created: Timestamp?, modified: Timestamp?)
        case refused(MacEncodingError)
        /// A format the legacy parsers didn't cover (uuencode, Base64), or none: any of those, or not recognized.
        case other
        /// BinHex: its header is compared from the decoded stream (``binHexHeaders()``).
        case binHex
    }

    static func opened(_ bytes: [UInt8], in directory: TemporaryDirectory, _ name: String) -> Outcome {
        do {
            let file = try open(bytes, named: name, in: directory)
            defer { file.close() }
            switch file.format {
            case .uuencode, .base64: return .other
            default: break
            }
            let item = file.files[0]
            return .item(
                name: item.storedName, data: item.dataForkSize, resource: item.resourceForkSize, finderInfo: item.finderInfo.map { info in [UInt8](copying: info.bytes.span.bytes) },
                created: item.creationDate, modified: item.modificationDate
            )
        } catch let error as MacEncodingError {
            return .refused(error)
        } catch {
            Issue.record("\(name): \(error)")
            return .refused(.notRecognized)
        }
    }

    static func expectSame(_ bytes: [UInt8], _ label: String, in directory: TemporaryDirectory) {
        let new = opened(bytes, in: directory, "case.bin")
        let old = Legacy.open(bytes)
        if old == .binHex { return }
        if old == .other || old == .refused(.notRecognized) {
            // The formats the legacy code didn't parse (or nothing): never one it did.
            if case .item = new { Issue.record("\(label): \(new), where the legacy parsers found no MacBinary, BinHex, or AppleSingle") }
            return
        }
        #expect(new == old, "\(label)")
    }

    static var file: MacFile {
        var file = MacFile()
        file.name = Array("Sample".utf8)
        file.flags = 0xFFFF
        file.created = 3_064_017_906
        file.modified = 3_372_412_455
        file.data = Array(repeating: 0x41, count: 300)
        file.resource = [1, 2, 3, 4, 5]
        return file
    }

    static var samples: [(String, [UInt8])] {
        let file = Self.file
        var empty = file
        empty.data = []
        empty.resource = []
        return [
            ("MacBinary I", file.macBinary(version: 1)), ("MacBinary II", file.macBinary(version: 2)), ("MacBinary III", file.macBinary(version: 3)),
            ("MacBinary III, empty", empty.macBinary(version: 3)), ("AppleSingle", file.appleSingle()), ("AppleDouble", file.appleSingle(double: true)),
            ("BinHex", file.binHex()),
        ]
    }

    /// The CRC as a `RunningChecksum`: the tables against the bitwise reference, in pieces, and combined.
    @Test func crc16() {
        var generator = SplitMix64(seed: 16)
        for length in 0..<300 {
            let bytes = generator.bytes(length)
            let expected = MacFile.crc16(bytes)
            #expect(CRC16.checksum(bytes.span.bytes) == expected, "\(length)")
            let split = length == 0 ? 0 : Int(generator.next() % UInt64(length + 1))
            var running = CRC16()
            running.update(bytes.span.bytes.extracting(0..<split))
            running.update(bytes.span.bytes.extracting(split..<length))
            #expect(running.value == expected, "\(length) split at \(split)")
            let first = CRC16.checksum(bytes.span.bytes.extracting(0..<split)), second = CRC16.checksum(bytes.span.bytes.extracting(split..<length))
            #expect(CRC16.combine(first, second, secondLength: length - split) == expected, "\(length) combined at \(split)")
        }
        // Second lengths that use the exponent's high bits.
        for length in [65535, 65536, 65537, (1 << 20) + 7] {
            let bytes = generator.bytes(length + 3)
            let first = CRC16.checksum(bytes.span.bytes.extracting(0..<3)), second = CRC16.checksum(bytes.span.bytes.extracting(3...))
            #expect(CRC16.combine(first, second, secondLength: length) == MacFile.crc16(bytes), "\(length) combined")
        }
        // The check value of the catalog's CRC-16/XMODEM.
        #expect(CRC16.checksum(Array("123456789".utf8).span.bytes) == 0x31C3)
    }

    /// Detection by the first bytes: every sample, every cut of its head, damaged heads (CRCs fixed or not), random bytes.
    @Test func detection() {
        var generator = SplitMix64(seed: 0xDE7EC7)
        var inputs = Self.samples.map(\.1)
        for (_, bytes) in Self.samples {
            inputs += (0..<min(bytes.count, 200)).map { Array(bytes[..<$0]) }
            for _ in 0..<1500 {
                inputs.append(Self.damaged(bytes, &generator))
            }
        }
        for _ in 0..<2000 {
            inputs.append(generator.bytes(Int(generator.next() % 300)))
        }
        for bytes in inputs {
            let head = Array(bytes.prefix(MacEncodingFormat.detectionByteCount))
            let new = MacEncodingFormat(detecting: head.span.bytes, fileSize: bytes.count, pathExtension: nil)
            switch Legacy.detect(head.span.bytes, fileSize: bytes.count) {
            case let .some(expected): #expect(new == expected, "\(bytes.prefix(130))")
            case nil: #expect(new == nil || new == .uuencode || new == .base64, "\(bytes.prefix(130))")
            }
        }
    }

    /// Opened: every cut of each sample's first 160 bytes, and damaged copies.
    @Test func headers() throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var generator = SplitMix64(seed: 0x4EAD)
        for (label, bytes) in Self.samples {
            Self.expectSame(bytes, label, in: directory)
            for cut in 0..<min(bytes.count, 160) {
                Self.expectSame(Array(bytes[..<cut]), "\(label) cut at \(cut)", in: directory)
            }
            for round in 0..<150 {
                Self.expectSame(Self.damaged(bytes, &generator), "\(label), round \(round)", in: directory)
            }
        }
    }

    /// BinHex headers damaged in the decoded stream (lengths left alone: the claim check reads the text's length), their
    /// CRC the damaged bytes' or the original's.
    @Test func binHexHeaders() throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var generator = SplitMix64(seed: 0xB1)
        let file = Self.file
        for round in 0..<300 {
            var header = Legacy.binHexHeader(of: file)
            let lengths = (header.count - 8)..<header.count
            for _ in 0...(generator.next() % 2) {
                let index = Int(generator.next() % UInt64(header.count))
                if lengths.contains(index) { continue }
                // The name's length only to one the decoder refuses (another would move the lengths).
                header[index] = index == 0 ? [0, 64, 0xFF][Int(generator.next() % 3)] : UInt8(truncatingIfNeeded: generator.next())
            }
            let crc = MacFile.crc16(generator.next() % 2 == 0 ? header : Legacy.binHexHeader(of: file))
            let stream = header + [UInt8(crc >> 8), UInt8(truncatingIfNeeded: crc)] + file.data + Self.crcBytes(file.data) + file.resource + Self.crcBytes(file.resource)
            let text = [0x3A] + MacFile.sixBit(MacFile.runLengthEncoded(stream), alphabet: MacFile.binHexAlphabet) + [0x3A]
            let bytes = Array("(This file must be converted with BinHex 4.0)\n".utf8) + text + [0x0A]
            #expect(Self.opened(bytes, in: directory, "case.hqx") == Legacy.binHex(stream), "round \(round)")
        }
        // The decoded stream cut anywhere in the header and its CRC.
        let header = Legacy.binHexHeader(of: file)
        let full = header + Self.crcBytes(header)
        for cut in 0..<full.count {
            let stream = Array(full[..<cut])
            let text = [0x3A] + MacFile.sixBit(MacFile.runLengthEncoded(stream), alphabet: MacFile.binHexAlphabet) + [0x3A]
            let bytes = Array("(This file must be converted with BinHex 4.0)\n".utf8) + text + [0x0A]
            #expect(Self.opened(bytes, in: directory, "cut.hqx") == Legacy.binHex(stream), "cut at \(cut)")
        }
    }

    static func crcBytes(_ bytes: [UInt8]) -> [UInt8] {
        let crc = MacFile.crc16(bytes)
        return [UInt8(crc >> 8), UInt8(truncatingIfNeeded: crc)]
    }

    /// One to three bytes of the first 140 changed (MacBinary II's and III's CRC fixed for half of them).
    static func damaged(_ original: [UInt8], _ generator: inout SplitMix64) -> [UInt8] {
        var bytes = original
        for _ in 0...(generator.next() % 3) {
            let index = Int(generator.next() % UInt64(min(bytes.count, 140)))
            bytes[index] = generator.next() % 2 == 0 ? UInt8(truncatingIfNeeded: generator.next()) : bytes[index] ^ (1 << (generator.next() % 8))
        }
        if bytes.count >= 128, generator.next() % 2 == 0 {
            let crc = MacFile.crc16(bytes[0..<124])
            bytes[124] = UInt8(crc >> 8)
            bytes[125] = UInt8(truncatingIfNeeded: crc)
        }
        return bytes
    }
}

// MARK: - The parsers on byte offsets (NativeMacEncodings, 2026-12-05)

enum Legacy {
    static func word(_ bytes: RawSpan, _ offset: Int) -> UInt32 { UInt32(bigEndian: bytes.unsafeLoadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    static func byte(_ bytes: RawSpan, _ offset: Int) -> UInt8 { bytes.load(fromByteOffset: offset, as: UInt8.self) }

    static func detect(_ head: RawSpan, fileSize: Int) -> MacEncodingFormat? {
        if let (isDouble, _) = appleSingleKind(head) { return isDouble ? .appleDouble : .appleSingle }
        if let version = macBinaryVersion(head, fileSize: fileSize) { return .macBinary(version: version) }
        if binHexTextStart(head) != nil { return .binHex }
        return nil
    }

    static func open(_ bytes: [UInt8]) -> ParsingDifferentialTests.Outcome {
        let span = bytes.span.bytes
        let head = span.extracting(first: min(span.byteCount, MacEncodingFormat.detectionByteCount))
        if appleSingleKind(head) != nil { return appleSingle(span) }
        if let version = macBinaryVersion(head, fileSize: span.byteCount) { return macBinary(span, version: version) }
        return binHexTextStart(head) != nil ? .binHex : .other
    }

    // AppleSingle.

    static func appleSingleKind(_ head: RawSpan) -> (isDouble: Bool, version: Int)? {
        guard head.byteCount >= 26 else { return nil }
        let magic = word(head, 0), version = word(head, 4)
        guard magic == 0x0005_1600 || magic == 0x0005_1607, version == 0x0001_0000 || version == 0x0002_0000 else { return nil }
        return (magic == 0x0005_1607, version == 0x0001_0000 ? 1 : 2)
    }

    static func appleSingle(_ input: RawSpan) -> ParsingDifferentialTests.Outcome {
        guard let (isDouble, version) = appleSingleKind(input) else { return .refused(.notRecognized) }
        let count = Int(byte(input, 24)) << 8 | Int(byte(input, 25))
        guard 26 + 12 * count <= input.byteCount else { return .refused(.truncated("AppleSingle entry table")) }
        var name: [UInt8]?, finderInfo: [UInt8]?, created: Timestamp?, modified: Timestamp?, data: Int?, resource: Int?
        for index in 0..<count {
            let record = 26 + 12 * index
            let id = word(input, record), offset = Int(word(input, record + 4)), length = Int(word(input, record + 8))
            guard offset + length <= input.byteCount else { return .refused(.truncated("AppleSingle entry \(id)")) }
            let entry = input.extracting(offset..<(offset + length))
            switch id {
            case 1: data = length
            case 2: resource = length
            case 3: name = [UInt8](copying: entry)
            case 7 where version == 1 && length >= 8:
                created = local(word(entry, 0))
                modified = local(word(entry, 4))
            case 8 where length >= 8:
                created = appleSingleDate(word(entry, 0))
                modified = appleSingleDate(word(entry, 4))
            case 9:
                var info = [UInt8](repeating: 0, count: 32)
                for index in 0..<min(32, length) {
                    info[index] = byte(entry, index)
                }
                if !isDouble {
                    info[8] &= 0xAC
                    info[9] &= 0x4E
                    info[24] &= 0x04
                    info[28] = 0
                    info[29] = 0
                }
                finderInfo = info
            default: continue
            }
        }
        return .item(name: name ?? [], data: data ?? 0, resource: resource ?? 0, finderInfo: finderInfo, created: created, modified: modified)
    }

    // MacBinary.

    static func crc16(_ bytes: RawSpan) -> UInt16 {
        var crc: UInt16 = 0
        for index in 0..<bytes.byteCount {
            crc ^= UInt16(byte(bytes, index)) << 8
            for _ in 0..<8 {
                crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1
            }
        }
        return crc
    }

    static func padded(_ count: Int) -> Int { (count + 127) & ~127 }

    static func macBinaryVersion(_ head: RawSpan, fileSize: Int) -> Int? {
        guard head.byteCount >= 128 else { return nil }
        let header = head.extracting(first: 128)
        guard byte(header, 0) == 0, byte(header, 74) == 0, byte(header, 82) == 0, byte(header, 1) >= 1, byte(header, 1) <= 63 else { return nil }
        let dataLength = word(header, 83), resourceLength = word(header, 87)
        guard dataLength < 0x8000_0000, resourceLength < 0x8000_0000 else { return nil }
        let stored = UInt16(byte(header, 124)) << 8 | UInt16(byte(header, 125))
        if crc16(header.extracting(first: 124)) == stored {
            guard byte(header, 123) <= 130 else { return nil }
            return word(header, 102) == 0x6D42_494E ? 3 : 2
        }
        for offset in 99...125 where byte(header, offset) != 0 {
            return nil
        }
        guard dataLength > 0 || resourceLength > 0 else { return nil }
        let needed = resourceLength > 0 ? 128 + padded(Int(dataLength)) + Int(resourceLength) : 128 + Int(dataLength)
        return needed <= fileSize ? 1 : nil
    }

    static func macBinary(_ input: RawSpan, version: Int) -> ParsingDifferentialTests.Outcome {
        let header = input.extracting(first: 128)
        func half(_ offset: Int) -> UInt16 { UInt16(byte(header, offset)) << 8 | UInt16(byte(header, offset + 1)) }
        let nameLength = Int(byte(header, 1))
        var info = [UInt8](repeating: 0, count: 32)
        for index in 0..<8 {
            info[index] = byte(header, 65 + index)
        }
        let flags = (UInt16(byte(header, 73)) << 8 | UInt16(byte(header, 101))) & 0x4EFF
        info[8] = UInt8(flags >> 8)
        info[9] = UInt8(truncatingIfNeeded: flags)
        for offset in 0..<6 {
            info[10 + offset] = byte(header, 75 + offset)
        }
        info[24] = byte(header, 107) & 0x04
        info[25] = byte(header, 106)
        let secondary = version >= 2 ? Int(half(120)) : 0
        let dataStart = 128 + padded(secondary)
        let dataLength = Int(word(header, 83)), resourceLength = Int(word(header, 87))
        let resourceStart = dataStart + padded(dataLength)
        guard dataStart + dataLength <= input.byteCount else { return .refused(.truncated("MacBinary data fork")) }
        guard resourceLength == 0 || resourceStart + resourceLength <= input.byteCount else { return .refused(.truncated("MacBinary resource fork")) }
        return .item(
            name: [UInt8](copying: header.extracting(2..<(2 + nameLength))), data: dataLength, resource: resourceLength, finderInfo: info,
            created: local(word(header, 91)), modified: local(word(header, 95))
        )
    }

    // BinHex.

    static func binHexTextStart(_ input: RawSpan) -> Int? {
        let pattern = Array("(This file must be converted with BinHex".utf8)
        var start = 0
        var banner: Int?
        while start + pattern.count <= input.byteCount {
            if input.extracting(start..<(start + pattern.count)).bytesEqual(pattern.span.bytes) {
                banner = start
                break
            }
            start += 1
        }
        guard let banner else { return nil }
        var offset = banner + pattern.count
        while offset < input.byteCount {
            if byte(input, offset) == 0x3A { return offset + 1 }
            offset += 1
        }
        return nil
    }

    static func binHexHeader(of file: MacFile) -> [UInt8] {
        var header: [UInt8] = [UInt8(file.name.count)] + file.name + [0] + file.type + file.creator + [UInt8(file.flags >> 8), UInt8(truncatingIfNeeded: file.flags)]
        for value in [UInt32(file.data.count), UInt32(file.resource.count)] {
            header += [UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
        }
        return header
    }

    /// The decoder's header checks on the decoded stream (the claim check left out: the tests keep the lengths).
    static func binHex(_ stream: [UInt8]) -> ParsingDifferentialTests.Outcome {
        let span = stream.span.bytes
        guard !stream.isEmpty else { return .refused(.truncated("BinHex header")) }
        let nameLength = Int(stream[0])
        guard nameLength >= 1, nameLength <= 63 else { return .refused(.invalid("BinHex header (a name of \(nameLength) bytes)")) }
        guard stream.count >= 1 + nameLength + 21 else { return .refused(.truncated("BinHex header")) }
        let checked = 1 + nameLength + 19
        let expected = UInt16(stream[checked]) << 8 | UInt16(stream[checked + 1])
        let actual = crc16(span.extracting(0..<checked))
        guard expected == actual else { return .refused(.checksumMismatch("BinHex header", expected: expected, actual: actual)) }
        var info = [UInt8](repeating: 0, count: 32)
        let fields = 1 + nameLength + 1
        for index in 0..<8 {
            info[index] = stream[fields + index]
        }
        info[8] = stream[fields + 8] & 0xAC
        info[9] = stream[fields + 9] & 0x4E
        return .item(
            name: Array(stream[1..<(1 + nameLength)]), data: Int(word(span, fields + 10)), resource: Int(word(span, fields + 14)), finderInfo: info,
            created: nil, modified: nil
        )
    }

    // Dates.

    static func local(_ seconds: UInt32) -> Timestamp? {
        guard seconds != 0 else { return nil }
        var wall = time_t(Int64(seconds) - 2_082_844_800)
        var fields = tm()
        guard gmtime_r(&wall, &fields) != nil else { return nil }
        fields.tm_isdst = -1
        let utc = mktime(&fields)
        return Timestamp(seconds: Int64(utc == -1 ? wall : utc))
    }

    static func appleSingleDate(_ value: UInt32) -> Timestamp? {
        guard value != 0x8000_0000 else { return nil }
        return Timestamp(seconds: Int64(Int32(bitPattern: value)) + 946_684_800)
    }
}
