import BytesTesting
import BytesTestSupport
import Disk
import Foundation
import NativeMacEncodings
import NativeMacEncodingsTestSupport
import Testing

/// Detection by a file's first bytes (then its extension): strict enough that other files aren't taken for these, as
/// Apple's tools and unar decide (MacBinary's checks measured header byte by header byte against `macbinary probe` and
/// `lsar`: NativeMacEncodings/RESULTS.md).
@Suite struct DetectionTests {
    static func detect(_ bytes: [UInt8], ext: String? = nil) -> MacEncodingFormat? {
        let head = Array(bytes.prefix(MacEncodingFormat.detectionByteCount))
        return MacEncodingFormat(detecting: head.span.bytes, fileSize: bytes.count, pathExtension: ext)
    }

    static var sample: MacFile {
        var file = MacFile()
        file.data = Array(repeating: 0x41, count: 300)
        file.resource = [1, 2, 3]
        return file
    }

    @Test func eachFormat() {
        let file = Self.sample
        #expect(Self.detect(file.macBinary(version: 1)) == .macBinary(version: 1))
        #expect(Self.detect(file.macBinary(version: 2)) == .macBinary(version: 2))
        #expect(Self.detect(file.macBinary(version: 3)) == .macBinary(version: 3))
        #expect(Self.detect(file.binHex()) == .binHex)
        #expect(Self.detect(file.uuencoded()) == .uuencode)
        #expect(Self.detect(file.base64()) == .base64)
        #expect(Self.detect(file.appleSingle()) == .appleSingle)
        #expect(Self.detect(file.appleSingle(double: true)) == .appleDouble)
    }

    /// MacBinary I as some programs of its time wrote it: anything after byte 98, or a data fork not padded. Taken for it only where the
    /// caller says the data fork is an archive's, and everything else holds.
    @Test func looseMacBinary() throws {
        let file = Self.sample
        let padded = file.macBinary(version: 1)
        var littered = padded
        littered.replaceSubrange(99..<128, with: (0..<29).map { UInt8($0 + 1) })
        let unpadded = Array(padded[..<(128 + 300)]) + file.resource
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        func detect(_ bytes: [UInt8], holdsArchive: Bool = true) -> MacEncodingFormat? {
            MacEncodingFormat(detecting: bytes.span.bytes, fileSize: bytes.count, pathExtension: nil) { head, size in
                #expect(size == 300 && head.byteCount == min(300, bytes.count - 128) && head.byte(at: 0) == 0x41)
                return holdsArchive
            }
        }
        for (index, bytes) in [littered, unpadded].enumerated() {
            #expect(Self.detect(bytes) == nil && detect(bytes, holdsArchive: false) == nil)
            let format = try #require(detect(bytes))
            #expect(format == .macBinary(version: 1))
            let url = directory.url.appending(path: "\(index)")
            try Data(bytes).write(to: url)
            let path = FilePath(url.path(percentEncoded: false))
            #expect(throws: MacEncodingError.self) { _ = try MacEncodedFile(path: path) }
            let opened = try MacEncodedFile(path: path, format: format)
            defer { opened.close() }
            let fork = try #require(try opened.dataForkMapping())
            let data = [UInt8](copying: fork.file.bytes.extracting(fork.range))
            #expect(data == file.data && fork.resourceFork == file.resource)
            // What's after byte 98 isn't version I's.
            #expect(opened.files[0].finderInfo?.flags == (UInt16(bytes[73]) << 8) & 0xFF00 && opened.files[0].finderInfo?.extendedInfo[9] == 0)
            // Cut short, it's one still, to say so.
            let cut = Array(bytes.prefix(200))
            #expect(detect(cut) == .macBinary(version: 1))
            // Sizes that aren't the file's, control characters in the name, the type, and the creator, and the bytes every version has as 0.
            // (With nothing after byte 98, more after the forks is what version I has always allowed.)
            #expect(index == 1 || detect(bytes + [UInt8](repeating: 0, count: 200)) == nil)
            for offset in [0, 2, 65, 69, 74, 82] {
                var changed = bytes
                changed[offset] = offset == 0 || offset > 73 ? 1 : 7
                #expect(detect(changed) == nil, "byte \(offset)")
            }
        }
    }

    /// Each of MacBinary's checks, broken alone: the header isn't one.
    @Test(arguments: 1...3)
    func macBinaryChecks(version: Int) {
        let file = Self.sample
        func broken(_ edit: (inout [UInt8]) -> Void, keepCRC: Bool = true) -> MacEncodingFormat? {
            var bytes = file.macBinary(version: version)
            edit(&bytes)
            if version >= 2, keepCRC {
                let crc = MacFile.crc16(bytes[0..<124])
                bytes[124] = UInt8(crc >> 8)
                bytes[125] = UInt8(truncatingIfNeeded: crc)
            }
            return DetectionTests.detect(bytes)
        }
        #expect(broken { $0[0] = 1 } == nil, "byte 0")
        #expect(broken { $0[74] = 1 } == nil, "byte 74")
        #expect(broken { $0[82] = 1 } == nil, "byte 82")
        #expect(broken { $0[1] = 0 } == nil, "no name")
        #expect(broken { $0[1] = 64 } == nil, "a name of 64 bytes")
        #expect(broken { $0.replaceSubrange(87..<91, with: [0x80, 0, 0, 0]) } == nil, "a resource fork of 2 GiB")
        #expect(broken { $0.replaceSubrange(83..<87, with: [0x80, 0, 0, 0]) } == nil, "a data fork of 2 GiB")
        if version >= 2 {
            #expect(broken({ $0[124] ^= 1 }, keepCRC: false) == nil, "a wrong CRC")
            #expect(broken { $0[123] = 131 } == nil, "a minimum version past III's")
        } else {
            for offset in [99, 100, 101, 108, 122, 125] {
                #expect(broken { $0[offset] = 1 } == nil, "byte \(offset) in version I")
            }
            #expect(broken { $0.replaceSubrange(83..<91, with: [UInt8](repeating: 0, count: 8)) } == nil, "both forks empty")
            #expect(broken { $0.replaceSubrange(83..<87, with: [0, 0, 0x10, 0]) } == nil, "forks past the file")
            // The last fork's padding may be missing.
            #expect(Self.detect(Array(file.macBinary(version: 1).dropLast(100))) == .macBinary(version: 1))
        }
    }

    /// Random headers and other files' first bytes aren't taken for any format.
    @Test func otherFiles() {
        var generator = SplitMix64(seed: 99)
        for _ in 0..<20000 {
            let bytes = generator.bytes(256)
            #expect(Self.detect(bytes) == nil)
        }
        #expect(Self.detect([UInt8](repeating: 0, count: 4096)) == nil)
        #expect(Self.detect(Array("begin is a word\nbegin 644\nbeginning\n".utf8)) == nil)
        #expect(Self.detect(Array("This file must be converted with BinHex 4.0".utf8)) == nil)
        // AppleSingle's magic with another version.
        #expect(Self.detect([0, 5, 0x16, 0, 0, 3, 0, 0] + [UInt8](repeating: 0, count: 40)) == nil)
    }

    /// The banner and `begin` lines after mail headers; the extension when the head shows nothing.
    @Test func textAfterHeadersAndExtensions() throws {
        let file = Self.sample
        let junk = Array(String(repeating: "Received: from somewhere\n", count: 1000).utf8)
        #expect(Self.detect(junk + file.binHex()) == .binHex)
        #expect(Self.detect(junk + file.uuencoded()) == .uuencode)
        #expect(Self.detect(junk, ext: "hqx") == .binHex)
        #expect(Self.detect(junk, ext: "UUE") == .uuencode)
        #expect(Self.detect(junk, ext: "bin") == nil)
        // Taken for BinHex by its extension, it isn't one when opened.
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        #expect(throws: MacEncodingError.notRecognized) { _ = try open(junk, named: "mail.hqx", in: directory) }
        // A banner past the first 64 KiB: found when opened.
        let far = Array(String(repeating: "x", count: 70000).utf8) + [0x0A] + file.binHex()
        let opened = try open(far, named: "far.hqx", in: directory)
        defer { opened.close() }
        #expect(opened.format == .binHex)
    }
}

/// The tests' encoders against the Perl encoders' fixtures: the same bytes for the same file.
@Suite(.enabled(if: Fixtures.available, "run Tools/test-data fetch mac-encodings"))
struct EncoderTests {
    @Test func matchTheFixtures() throws {
        let file = try MacEncodedFile(path: Fixtures.path("binhex.hqx"))
        defer { file.close() }
        let verified = try #require(Fixtures.references().first { $0.fixture == "binhex.hqx" && $0.tool == "unar" })
        var swift = MacFile()
        swift.name = file.files[0].storedName
        swift.flags = 0x0100
        swift.data = try verified.data()
        swift.resource = verified.resourceFork()
        let perl = try Fixtures.bytes("binhex-data-only.hqx")
        var dataOnly = swift
        dataOnly.resource = []
        #expect(dataOnly.binHex() == perl)
        // Perl's MacBinary dates: 2001-02-03 04:05:06 and 2010-11-12 13:14:15 as seconds since 1904.
        swift.created = 3_064_017_906
        swift.modified = 3_372_412_455
        var perlMacBinary = try Fixtures.bytes("macbinary2.bin")
        var swiftMacBinary = swift.macBinary(version: 2)
        // Perl writes the window position (100, 200); the Swift encoder doesn't: compare without it, and the CRC.
        for offset in 75..<81 {
            perlMacBinary[offset] = 0
            swiftMacBinary[offset] = 0
        }
        #expect(Array(perlMacBinary[0..<124]) == Array(swiftMacBinary[0..<124]))
        #expect(Array(perlMacBinary[128...]) == Array(swiftMacBinary[128...]))
    }
}
