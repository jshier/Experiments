import Bytes
import BytesBase64

/// Encoders for the tests' and benchmarks' inputs, written from the specifications as the fixtures' Perl encoders are
/// (Tests/NativeMacEncodingsTests/Fixtures/macencode.pl; the tests' `EncoderTests` checks they agree): any size, any
/// bytes, any line ending. Simple, not fast: a few MB a second in debug builds.
package struct MacFile: Sendable {
    package var name: [UInt8] = Array("Sample".utf8)
    package var type: [UInt8] = Array("TEXT".utf8)
    package var creator: [UInt8] = Array("ttxt".utf8)
    package var flags: UInt16 = 0
    /// The dates as each format stores them: MacBinary's seconds since 1904 (local time), AppleSingle's since 2000.
    package var created: UInt32 = 0
    package var modified: UInt32 = 0
    package var data: [UInt8] = []
    package var resource: [UInt8] = []

    package init() {}

    /// CRC-16/XMODEM, a bit at a time.
    package static func crc16(_ bytes: some Sequence<UInt8>) -> UInt16 {
        var crc: UInt16 = 0
        for byte in bytes {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1
            }
        }
        return crc
    }

    static func padded(_ bytes: [UInt8]) -> [UInt8] {
        bytes + [UInt8](repeating: 0, count: (128 - bytes.count % 128) % 128)
    }

    static func bigEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }

    // MARK: MacBinary

    /// MacBinary I, II (a CRC), or III (`mBIN`).
    package func macBinary(version: Int = 3) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: 128)
        header[1] = UInt8(name.count)
        header.replaceSubrange(2..<(2 + name.count), with: name)
        header.replaceSubrange(65..<69, with: type)
        header.replaceSubrange(69..<73, with: creator)
        header[73] = UInt8(flags >> 8)
        header.replaceSubrange(83..<99, with: Self.bigEndian(UInt32(data.count)) + Self.bigEndian(UInt32(resource.count)) + Self.bigEndian(created) + Self.bigEndian(modified))
        if version >= 2 {
            header[101] = UInt8(truncatingIfNeeded: flags)
            header[122] = version == 3 ? 130 : 129
            header[123] = 129
        }
        if version == 3 { header.replaceSubrange(102..<106, with: Array("mBIN".utf8)) }
        if version >= 2 {
            let crc = Self.crc16(header[0..<124])
            header[124] = UInt8(crc >> 8)
            header[125] = UInt8(truncatingIfNeeded: crc)
        }
        return header + Self.padded(data) + Self.padded(resource)
    }

    // MARK: BinHex

    /// BinHex's run-length encoding: runs of 3 to 255 as the byte, 0x90, the count; 0x90 as 0x90 0x00.
    package static func runLengthEncoded(_ bytes: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count + bytes.count / 8)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            var run = 1
            while index + run < bytes.count, bytes[index + run] == byte, run < 255 {
                run += 1
            }
            for _ in 0..<(run >= 3 ? 1 : run) {
                output.append(byte)
                if byte == 0x90 { output.append(0x00) }
            }
            if run >= 3 {
                output.append(0x90)
                output.append(UInt8(run))
            }
            index += run
        }
        return output
    }

    package static let binHexAlphabet = Array("!\"#$%&'()*+,-012345689@ABCDEFGHIJKLMNPQRSTUVXYZ[`abcdefhijklmpqr".utf8)

    /// Bytes as 6-bit characters of `alphabet`, high bits first; the last group's missing bits zero.
    package static func sixBit(_ bytes: [UInt8], alphabet: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count / 3 * 4 + 4)
        var bits: UInt32 = 0
        var count = 0
        for byte in bytes {
            bits = bits << 8 | UInt32(byte)
            count += 8
            while count >= 6 {
                count -= 6
                output.append(alphabet[Int((bits >> UInt32(count)) & 0x3F)])
            }
        }
        if count > 0 { output.append(alphabet[Int((bits << UInt32(6 - count)) & 0x3F)]) }
        return output
    }

    /// The BinHex header (before its CRC).
    package var binHexHeader: [UInt8] {
        [UInt8(name.count)] + name + [0] + type + creator + [UInt8(flags >> 8), UInt8(truncatingIfNeeded: flags)]
            + Self.bigEndian(UInt32(data.count)) + Self.bigEndian(UInt32(resource.count))
    }

    /// A BinHex file: the banner, then the text in lines of `lineLength` ended with `lineEnding`.
    package func binHex(lineEnding: [UInt8] = [0x0A], lineLength: Int = 64, before: [UInt8] = []) -> [UInt8] {
        func withCRC(_ bytes: [UInt8]) -> [UInt8] {
            let crc = Self.crc16(bytes)
            return bytes + [UInt8(crc >> 8), UInt8(truncatingIfNeeded: crc)]
        }
        let stream = withCRC(binHexHeader) + withCRC(data) + withCRC(resource)
        let text = [0x3A] + Self.sixBit(Self.runLengthEncoded(stream), alphabet: Self.binHexAlphabet) + [0x3A]
        var output = before + Array("(This file must be converted with BinHex 4.0)".utf8) + lineEnding
        output.reserveCapacity(output.count + text.count + text.count / lineLength * lineEnding.count + 8)
        var start = 0
        while start < text.count {
            let end = min(text.count, start + lineLength)
            output += text[start..<end]
            output += lineEnding
            start = end
        }
        return output
    }

    // MARK: uuencode

    /// uuencode's lines of up to `lineBytes` (45: `M`) bytes, `` ` `` for 0, then `` ` `` and `end`.
    package func uuencoded(mode: String = "644", lineEnding: [UInt8] = [0x0A], lineBytes: Int = 45) -> [UInt8] {
        let alphabet = (0..<64).map { $0 == 0 ? UInt8(ascii: "`") : UInt8(0x20 + $0) }
        var output = Array("begin \(mode) ".utf8) + name + lineEnding
        output.reserveCapacity(data.count / 3 * 4 + data.count / lineBytes * (1 + lineEnding.count) + 64)
        var start = 0
        while start < data.count {
            let line = Array(data[start..<min(data.count, start + lineBytes)])
            // Whole groups: the last padded with zeros.
            let padded = line + [UInt8](repeating: 0, count: (3 - line.count % 3) % 3)
            output.append(alphabet[line.count])
            output += Self.sixBit(padded, alphabet: alphabet)
            output += lineEnding
            start += lineBytes
        }
        return output + Array("`".utf8) + lineEnding + Array("end".utf8) + lineEnding
    }

    /// `uuencode -m`'s Base64 in lines of 76 characters, then `====`.
    package func base64(mode: String = "644", lineEnding: [UInt8] = [0x0A]) -> [UInt8] {
        let text = Array(Base64.encodedString(data.span.bytes).utf8)
        var output = Array("begin-base64 \(mode) ".utf8) + name + lineEnding
        output.reserveCapacity(text.count + text.count / 76 * lineEnding.count + 64)
        var start = 0
        while start < text.count {
            output += text[start..<min(text.count, start + 76)]
            output += lineEnding
            start += 76
        }
        return output + Array("====".utf8) + lineEnding
    }

    // MARK: AppleSingle

    /// AppleSingle version 2 (or AppleDouble, without the data fork), with Apple's 8-byte Macintosh file info.
    package func appleSingle(double: Bool = false) -> [UInt8] {
        let finderInfo = type + creator + [UInt8(flags >> 8), UInt8(truncatingIfNeeded: flags)] + [UInt8](repeating: 0, count: 22)
        // `created` and `modified` as stored: here, AppleSingle's seconds since 2000.
        let dates = Self.bigEndian(created) + Self.bigEndian(modified) + Self.bigEndian(0x8000_0000) + Self.bigEndian(0x8000_0000)
        var entries: [(UInt32, [UInt8])] = [(3, name), (8, dates), (9, finderInfo), (10, [UInt8](repeating: 0, count: 8))]
        if !resource.isEmpty || double { entries.append((2, resource)) }
        if !double { entries.append((1, data)) }
        var output = Self.bigEndian(double ? 0x0005_1607 : 0x0005_1600) + Self.bigEndian(0x0002_0000) + [UInt8](repeating: 0, count: 16)
        output += [UInt8(entries.count >> 8), UInt8(truncatingIfNeeded: entries.count)]
        var offset = UInt32(output.count + 12 * entries.count)
        var body: [UInt8] = []
        for (id, bytes) in entries {
            output += Self.bigEndian(id) + Self.bigEndian(offset) + Self.bigEndian(UInt32(bytes.count))
            body += bytes
            offset += UInt32(bytes.count)
        }
        return output + body
    }
}
