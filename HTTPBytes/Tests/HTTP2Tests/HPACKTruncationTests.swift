import Bytes
import BytesTestSupport
import HTTP2
import HTTPBytes
import Testing

/// What the decoder says of the corpus' blocks cut off at every byte, and with each byte changed: the fields before the
/// trouble, the verdicts on their characters, and the error. The digests were made by the decoder as it was before HPACK and
/// QPACK shared their strings (2026-12-24), so a change of any answer shows.
@Suite struct HPACKTruncationTests {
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

        mutating func add(_ block: [UInt8], _ decoder: inout HPACKDecoder) {
            do throws(HPACKError) {
                while let field = try decoder.next(in: block.span.bytes) {
                    add(field.name)
                    add(field.value)
                    add((field.isNeverIndexed ? 1 : 0) | (field.hasValidCharacters ? 2 : 0) | (field.knownName == nil ? 4 : 0))
                }
                add(0)
            } catch {
                add(Array("\(error)".utf8).span.bytes)
            }
            add(UInt8(truncatingIfNeeded: decoder.tableCount))
            add(UInt8(truncatingIfNeeded: decoder.tableSize))
        }
    }

    @Test(arguments: [("nghttp2/story_00.json", 4096, 65_536), ("nghttp2/story_20.json", 256, 300), ("python-hpack/story_05.json", 4096, 65_536),
                      ("haskell-http2-linear/story_10.json", 0, 40), ("swift-nio-hpack-plain-text/story_02.json", 128, 150)])
    func everyCutAndChange(_ path: String, _ tableSize: Int, _ limit: Int) throws {
        var digest = Digest(), random = SplitMix64(seed: 11)
        for item in try HPACKCorpus.load(path).prefix(4) {
            for cut in 0...item.wire.count {
                var decoder = HPACKDecoder(maximumTableSize: tableSize, maximumHeaderListSize: limit)
                digest.add(Array(item.wire[..<cut]), &decoder)
                guard cut < item.wire.count else { continue }
                var changed = item.wire
                changed[cut] = UInt8.random(in: 0...255, using: &random)
                var second = HPACKDecoder(maximumTableSize: tableSize, maximumHeaderListSize: limit)
                digest.add(changed, &second)
            }
        }
        #expect(digest.value == Self.digests[path])
    }

    private static let digests: [String: UInt64] = [
        "nghttp2/story_00.json": 9_693_139_282_912_119_325, "nghttp2/story_20.json": 5_327_948_766_644_946_530,
        "python-hpack/story_05.json": 11_948_184_899_679_628_696, "haskell-http2-linear/story_10.json": 10_099_706_705_594_402_184,
        "swift-nio-hpack-plain-text/story_02.json": 16_372_716_230_877_517_687,
    ]
}
