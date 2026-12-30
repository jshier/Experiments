import Bytes
import BytesImage
import BytesImageTestSupport
import BytesTestSupport
import FuzzCore

/// PNG: one lane against several, checksums checked or not, and every format of pixels.
enum PNGTargets {
    static let targets: [FuzzTarget] = {
        var small = png("png", lanes: 1) {
            var random = SplitMix64(seed: 9)
            var seeds = Codecs.files(["png-suite"], [".png"], most: 6000, count: 200).map(\.bytes)
            for (color, depths) in [(0, [1, 2, 4, 8, 16]), (2, [8, 16]), (3, [1, 2, 4, 8]), (4, [8, 16]), (6, [8, 16])] {
                for depth in depths {
                    let image = TestImage(width: 13, height: 9, colorType: color, depth: depth, using: &random)
                    seeds.append(image.file(isInterlaced: false) { UInt8($0 % 5) })
                    seeds.append(image.file(isInterlaced: true) { UInt8($0 % 5) })
                }
            }
            return seeds
        }
        small.maximumInputByteCount = 16 << 10
        // Several lanes start at 192 KB of data.
        var large = png("png-lanes", lanes: 4) {
            var random = SplitMix64(seed: 10)
            return [(6, 8), (2, 16)].map { color, depth in TestImage(width: 256, height: 230, colorType: color, depth: depth, using: &random).file(isInterlaced: false) { UInt8($0 % 5) } }
        }
        large.maximumInputByteCount = 400 << 10
        large.isParallel = true
        return [small, large].map { target in
            var target = target
            target.dictionary = ["IHDR", "PLTE", "IDAT", "IEND", "tRNS", "gAMA", "cICP", "iCCP", "sRGB", "eXIf", "pHYs", "acTL", "CgBI", "cHRM"].map { Array($0.utf8) }
            target.repair = Repairs.png
            return target
        }
    }()

    private static func png(_ name: String, lanes: Int, seeds: @escaping @Sendable () -> [[UInt8]]) -> FuzzTarget {
        FuzzTarget(name, seeds: seeds) { _ in
            var one = PNGDecoder(maximumPixelCount: 1 << 18, maximumRowByteCount: 1 << 20)
            var several = PNGDecoder(maximumPixelCount: 1 << 18, maximumRowByteCount: 1 << 20, lanes: max(2, lanes))
            var unchecked = PNGDecoder(maximumPixelCount: 1 << 18, maximumRowByteCount: 1 << 20, verifiesChecksums: false)
            return { file in
                let info: PNGInfo
                do throws(BytesError) { info = try PNGInfo(file, verifiesChecksums: false) } catch {
                    if (try? PNGInfo(file)) != nil { return .wrong("refused without its checksums, and read with them") }
                    return .fine(outputByteCount: 0)
                }
                guard info.width * info.height <= 1 << 18 else { return .fine(outputByteCount: 0) }
                var total = 0
                // One format for each input, by its length; all of them come in time.
                let formats = Array(PixelFormat.allCases)
                let format = formats[file.byteCount % formats.count]
                do throws(BytesError) {
                    let used = info.rowByteCount(as: format)
                    let stride = used + [0, 0, 5][file.byteCount / 7 % 3]
                    guard try info.byteCount(as: format) <= 4 << 20 else { return .fine(outputByteCount: 0) }
                    let count = stride * (info.height - 1) + used
                    total = count * 3
                    let a = decode(&one, file, format, count, stride, 0xA5), b = decode(&several, file, format, count, stride, 0xA5), c = decode(&unchecked, file, format, count, stride, 0xA5)
                    if let wrong = CodecBody.difference(a, b, "one lane, several") { return .wrong(wrong) }
                    // (A chunk with a wrong checksum that the pixels can do without is ignored, or used.)
                    if case .bytes = a, (try? PNGInfo(file))?.warnings.isEmpty == true, let wrong = CodecBody.difference(a, c, "checked, unchecked") { return .wrong(wrong) }
                    // What isn't written would show here.
                    if case let .bytes(pixels) = a, stride == used {
                        let other = decode(&one, file, format, count, stride, 0x5A)
                        if other != .bytes(pixels) { return .wrong("another image into other memory") }
                    }
                } catch {
                    return .fine(outputByteCount: 0)
                }
                return .fine(outputByteCount: total)
            }
        }
    }

    private static func decode(_ decoder: inout PNGDecoder, _ file: RawSpan, _ format: PixelFormat, _ count: Int, _ stride: Int, _ filler: UInt8) -> Decoded {
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: count, alignment: 1)
        defer { room.deallocate() }
        room.initializeMemory(as: UInt8.self, repeating: filler)
        var span = MutableRawSpan(_unsafeBytes: room)
        do throws(BytesError) {
            try decoder.decode(file, as: format, into: &span, rowByteCount: stride)
        } catch {
            return .failed(error)
        }
        return .bytes(Array(room))
    }
}
