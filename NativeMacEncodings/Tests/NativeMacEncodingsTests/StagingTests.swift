import BytesTestSupport
import NativeMacEncodings
import NativeMacEncodingsTestSupport
import Testing

/// The decoders' answers don't depend on the staging memory they're given: BinHex and uuencode/Base64 decoded through
/// small and odd staging sizes (a group or line split across refills, a staging smaller than a line) against the size
/// extraction gives them.
@Suite struct StagingTests {
    /// BinHex needs a group (7 bytes) at least; uuencode and Base64 a line's room (128 bytes).
    static let binHexSizes = [7, 8, 13, 128, 1031, 64 << 10]
    static let streamedSizes = [128, 129, 1031, 64 << 10]
    static let dataSizes = [0, 1, 45, 1000, 70_001]

    static func file(_ size: Int, kind: Int) -> MacFile {
        var file = MacFile()
        file.data = RoundTrip.contents(size, kind: kind, seed: UInt64(size) &+ 7)
        file.resource = RoundTrip.contents(size / 3 + 5, kind: kind + 1, seed: UInt64(size) &+ 11)
        return file
    }

    @Test(arguments: binHexSizes)
    func binHex(staging: Int) throws {
        for (kind, size) in Self.dataSizes.enumerated() {
            let file = Self.file(size, kind: kind)
            let encoded = file.binHex(lineEnding: [0x0D])
            let full = try MacEncodedFile.decodeBinHex(encoded, stagingByteCount: 64 << 10)
            let small = try MacEncodedFile.decodeBinHex(encoded, stagingByteCount: staging)
            #expect(full.data == file.data, "\(size) bytes")
            #expect(full.resourceFork == file.resource, "\(size) bytes")
            #expect(small == full, "\(size) bytes, staging \(staging)")
        }
    }

    @Test(arguments: streamedSizes)
    func uuencodeAndBase64(staging: Int) throws {
        for (kind, size) in Self.dataSizes.enumerated() {
            let file = Self.file(size, kind: kind)
            for encoded in [file.uuencoded(lineEnding: [0x0A]), file.base64(lineEnding: [0x0D, 0x0A])] {
                let full = try MacEncodedFile.decodeStreamed(encoded, stagingByteCount: 64 << 10)
                let small = try MacEncodedFile.decodeStreamed(encoded, stagingByteCount: staging)
                #expect(full == [file.data], "\(size) bytes")
                #expect(small == full, "\(size) bytes, staging \(staging)")
            }
        }
    }
}
