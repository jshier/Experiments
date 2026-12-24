import Bytes
import BytesTestSupport
import HTTP3
import HTTPBytes
import Testing

/// What the decoder says of the interop corpus' sections and encoder streams cut off at every byte, and with each byte
/// changed. The digests were made by the decoder as it was before HPACK and QPACK shared their strings (2026-12-24), so a
/// change of any answer shows.
@Suite struct QPACKTruncationTests {
    private struct Digest {
        var value: UInt64 = 0xCBF2_9CE4_8422_2325

        mutating func add(_ byte: UInt8) { value = (value ^ UInt64(byte)) &* 0x100_0000_01B3 }

        mutating func add(_ bytes: RawSpan) {
            for offset in 0..<bytes.byteCount {
                add(bytes.byte(at: offset))
            }
            add(0xFF)
            add(UInt8(truncatingIfNeeded: bytes.byteCount))
        }

        mutating func addSection(_ section: [UInt8], _ decoder: inout QPACKDecoder) {
            do throws(QPACKError) {
                if try decoder.begin(section.span.bytes, stream: 4) {
                    while let field = try decoder.next(in: section.span.bytes) {
                        add(field.name)
                        add(field.value)
                        add((field.isNeverIndexed ? 1 : 0) | (field.hasValidCharacters ? 2 : 0) | (field.knownName == nil ? 4 : 0))
                    }
                    add(0)
                } else {
                    add(1)
                }
            } catch {
                add(Array("\(error)".utf8).span.bytes)
            }
            add(decoderInstructions(&decoder).span.bytes)
        }

        mutating func addInstructions(_ bytes: [UInt8], _ decoder: inout QPACKDecoder) {
            do throws(QPACKError) { try add(UInt8(truncatingIfNeeded: decoder.processEncoderStream(bytes.span.bytes))) } catch {
                add(Array("\(error)".utf8).span.bytes)
            }
            add(decoderInstructions(&decoder).span.bytes)
        }
    }

    @Test(arguments: [("qpack-05/nghttp3/fb-req-hq.out.4096.100.1", 4096, 65_536), ("qpack-05/ls-qpack/fb-resp-hq.out.256.0.0", 256, 700),
                      ("qpack-05/proxygen/fb-resp-hq.out.512.0.0", 512, 65_536), ("qpack-05/quinn/netbsd-hq.out.4096.0.0", 4096, 200)])
    func everyCutAndChange(_ path: String, _ capacity: Int, _ limit: Int) throws {
        var digest = Digest(), random = SplitMix64(seed: 13)
        var instructions: [UInt8] = [0x3F]
        // Set Dynamic Table Capacity, which draft 05's files leave out.
        var rest = capacity - 31
        while rest >= 128 {
            instructions.append(UInt8(rest & 127) | 128)
            rest >>= 7
        }
        instructions.append(UInt8(rest))
        func decoder() -> QPACKDecoder {
            QPACKDecoder(maximumTableCapacity: capacity, maximumBlockedStreams: 1, maximumFieldSectionSize: limit)
        }
        for (stream, bytes) in try QIFCorpus.records(path).prefix(8) {
            for cut in 0...min(bytes.count, 400) {
                var changed = bytes
                if cut < bytes.count { changed[cut] = UInt8.random(in: 0...255, using: &random) }
                for bytes in [Array(bytes[..<cut]), changed] {
                    var decoder = decoder()
                    if stream == 0 {
                        digest.addInstructions(instructions + bytes, &decoder)
                    } else {
                        digest.addInstructions(instructions, &decoder)
                        digest.addSection(bytes, &decoder)
                    }
                }
            }
            if stream == 0 { instructions += bytes }
        }
        #expect(digest.value == Self.digests[path])
    }

    private static let digests: [String: UInt64] = [
        "qpack-05/nghttp3/fb-req-hq.out.4096.100.1": 18_361_025_604_176_134_801, "qpack-05/ls-qpack/fb-resp-hq.out.256.0.0": 579_622_801_694_768_703,
        "qpack-05/proxygen/fb-resp-hq.out.512.0.0": 11_310_645_023_920_473_481, "qpack-05/quinn/netbsd-hq.out.4096.0.0": 1_699_732_344_472_894_248,
    ]
}
