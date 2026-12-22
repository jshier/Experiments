import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeMacEncodings
import NativeMacEncodingsTestSupport
import Testing

/// Every format encoded by the tests' encoders (checked against the Perl ones' fixtures in `EncoderTests`) and decoded:
/// sizes around every boundary (a line, a 64-character block, the 64 KiB staging pass, the 1 MiB piece), contents that
/// exercise BinHex's runs and its 0x90 escape, and every line ending.
enum RoundTrip {
    enum Format: String, CaseIterable, Sendable {
        case macBinary1, macBinary2, macBinary3, binHex, uuencode, base64, appleSingle, appleDouble
    }

    /// Contents of `count` bytes: random, runs (long and short, of 0x90 too), or text.
    static func contents(_ count: Int, kind: Int, seed: UInt64) -> [UInt8] {
        switch kind % 3 {
        case 0: return SampleBytes.random(count, seed: seed)
        case 1:
            var generator = SplitMix64(seed: seed)
            var bytes: [UInt8] = []
            bytes.reserveCapacity(count)
            while bytes.count < count {
                let byte: UInt8 = generator.next() % 4 == 0 ? 0x90 : UInt8(truncatingIfNeeded: generator.next() % 6)
                let run = Int(generator.next() % 600)
                bytes += [UInt8](repeating: byte, count: min(run, count - bytes.count))
            }
            return bytes
        default: return SampleBytes.text(count, seed: seed)
        }
    }

    static func encode(_ file: MacFile, as format: Format, lineEnding: [UInt8]) -> [UInt8] {
        switch format {
        case .macBinary1: file.macBinary(version: 1)
        case .macBinary2: file.macBinary(version: 2)
        case .macBinary3: file.macBinary(version: 3)
        case .binHex: file.binHex(lineEnding: lineEnding)
        case .uuencode: file.uuencoded(lineEnding: lineEnding)
        case .base64: file.base64(lineEnding: lineEnding)
        case .appleSingle: file.appleSingle()
        case .appleDouble: file.appleSingle(double: true)
        }
    }

    /// Encodes `data` (and a resource fork where the format has one), extracts it, and checks what was written.
    static func check(_ format: Format, data: [UInt8], resource: [UInt8] = [], lineEnding: [UInt8] = [0x0A]) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var file = MacFile()
        file.name = Array("Round trip".utf8)
        file.data = format == .appleDouble ? [] : data
        let hasFork = format != .uuencode && format != .base64
        file.resource = hasFork ? resource : []
        file.flags = 0x0400 // kHasCustomIcon: kept by every tool
        let opened = try open(encode(file, as: format, lineEnding: lineEnding), named: "input.\(format)", in: directory)
        defer { opened.close() }
        let extracted = try await extract(opened, in: directory)
        let item = try #require(extracted.items["Round trip"], "\(format): \(extracted.items.keys)")
        #expect(item.contents == file.data, "\(format), \(data.count) bytes: data")
        #expect((item.attributes?["com.apple.ResourceFork"] ?? []) == (TestDisk.current.kept(file.resource, .extendedAttributes) ?? []), "\(format): resource fork")
        if hasFork {
            let finderInfo = item.attributes?["com.apple.FinderInfo"].map { Array($0.prefix(10)) }
            #expect(finderInfo == TestDisk.current.kept(Array("TEXTttxt".utf8) + [0x04, 0x00], .extendedAttributes), "\(format): \(hex(finderInfo ?? []))")
        }
        #expect(extracted.summary.dataForkBytes == file.data.count)
        let verified = try await opened.verify()
        #expect(verified.fileCount == 1)
        #expect(verified.dataForkBytes == file.data.count)
    }
}

@Suite(.diskLifetimes) struct RoundTripTests {
    static let sizes = [0, 1, 2, 3, 44, 45, 46, 47, 63, 64, 65, 127, 128, 129, 1000, 65535, 65536, 65537, 1 << 20, (1 << 20) + 17]

    @Test(arguments: RoundTrip.Format.allCases)
    func everyFormatAtTheBoundaries(format: RoundTrip.Format) async throws {
        for (index, size) in Self.sizes.enumerated() where !(size == 0 && format == .macBinary1) {
            // MacBinary I with neither fork isn't recognized (Apple's tool's rule): its fork is a byte, below.
            try await RoundTrip.check(format, data: RoundTrip.contents(size, kind: index, seed: UInt64(size)), resource: [1, 2, 3])
        }
    }

    @Test(arguments: [[UInt8(0x0A)], [0x0D, 0x0A], [0x0D]])
    func everyLineEnding(ending: [UInt8]) async throws {
        for format in [RoundTrip.Format.binHex, .uuencode, .base64] {
            try await RoundTrip.check(format, data: RoundTrip.contents(5000, kind: 2, seed: 7), lineEnding: ending)
        }
    }

    /// A file of several pieces, whose last piece is held until both CRCs are checked (BinHex), or until the stream's
    /// end is known (uuencode, Base64).
    @Test(arguments: [RoundTrip.Format.binHex, .uuencode, .base64, .macBinary3])
    func severalPieces(format: RoundTrip.Format) async throws {
        try await RoundTrip.check(format, data: RoundTrip.contents((3 << 20) + 5, kind: 1, seed: 3), resource: Array(repeating: 0x90, count: 700))
    }
}

/// Every size up to a few lines, every line length, larger random files.
@Suite(.bulk, .diskLifetimes) struct RoundTripBulkTests {
    @Test(arguments: RoundTrip.Format.allCases)
    func everySizeTo300(format: RoundTrip.Format) async throws {
        for size in 0...300 where !(size == 0 && format == .macBinary1) {
            try await RoundTrip.check(format, data: RoundTrip.contents(size, kind: size, seed: UInt64(size) &* 31), resource: [9])
        }
    }

    @Test func uuencodeLineLengths() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        for lineBytes in 1...63 {
            var file = MacFile()
            file.name = Array("lines".utf8)
            file.data = RoundTrip.contents(1000 + lineBytes, kind: 0, seed: UInt64(lineBytes))
            let opened = try open(file.uuencoded(lineBytes: lineBytes), named: "lines-\(lineBytes).uu", in: directory)
            defer { opened.close() }
            let extracted = try await extract(opened, in: directory, out: "out-\(lineBytes)")
            #expect(extracted.items["lines"]?.contents == file.data, "\(lineBytes) bytes a line")
        }
    }

    @Test(arguments: [RoundTrip.Format.binHex, .uuencode, .base64])
    func large(format: RoundTrip.Format) async throws {
        try await RoundTrip.check(format, data: RoundTrip.contents(40 << 20, kind: 2, seed: 11), resource: RoundTrip.contents(100_000, kind: 1, seed: 5))
    }
}
