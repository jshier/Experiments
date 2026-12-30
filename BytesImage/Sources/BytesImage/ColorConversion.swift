//
//  ColorConversion.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif
import Bytes

/// Colors of one space made colors of another: tables, made once for a pair of spaces, and the loops that use them (`ColorKernels.swift`).
///
/// Samples become light by a table for each channel, light becomes the other space's by a matrix, and that becomes samples by a table again. In 8 bits the first table has the
/// matrix in it: a channel's sample gives what it adds to all three.
struct ColorConversion {
    /// What a loop writes: 4 bytes a pixel, 4 words, or 4 half floats of light.
    enum Output: Hashable { case bytes, words, halves }

    /// What the tables were made for.
    struct Key: Equatable {
        var source: ColorModel
        /// Which profile the source's places are in.
        var profile: Int
        var target: ColorSpace
        /// Whether the file has 16 bits a sample.
        var isDeep: Bool
        var output: Output
        /// Whether blue comes first in the output.
        var isBlueFirst: Bool
    }

    let key: Key
    /// Whether both spaces come to the same numbers: there's nothing to do.
    private(set) var isSame = false
    private let storage: RawStorage
    /// From the source's light to the target's.
    private var matrix = ColorMatrix.identity

    /// Whether the source has to come in 16 bits a sample, whatever the file has: its channels aren't independent before the matrix.
    var needsWords: Bool { key.isDeep || Self.needsWords(key.source) || key.target.model.red == .hlg || hasLargeNumbers }
    /// Light in 32 bits for bytes: 1/65,535ths, and 8 bits more, so that three of them added are right to the last.
    private static var wholeScale: Double { 65535 * 256 }
    /// Whether there may be too much light for that, 128 times white from three channels: 40 times from one, or 30 where a narrow range goes on beyond white, to 1.28.
    private var hasLargeNumbers: Bool {
        let most: Double = key.source.isNarrowRange ? 30 : 40
        for column in [matrix.red, matrix.green, matrix.blue] as InlineArray<3, SIMD3<Double>> where column.max() > most || column.min() < -most { return true }
        return false
    }

    private static func needsWords(_ model: ColorModel) -> Bool { model.lookup != nil || model.red == .hlg }

    /// Makes the tables.
    ///
    /// - Parameters:
    ///   - storage: Memory of the last conversion, used again if it's enough.
    ///   - bytes: The source's: its profile.
    /// - Throws: ``BytesError/unsupported`` for a target that's no target, and for light brighter than white where there's no room for it.
    init(_ key: Key, _ bytes: RawSpan, reusing last: consuming RawStorage?) throws(BytesError) {
        self.key = key
        let (source, target) = (key.source, key.target.model)
        guard target.lookup == nil, !target.isNarrowRange, !target.isGray || source.isGray else { throw .unsupported }
        var old = last
        storage = PNGDecoder.storage(&old, Tables.byteCount(source.lookup != nil))
        let targetBytes = key.target.bytes.span.bytes
        if key.output != .halves, source == target && !source.hasTable || source.isNearly(target, bytes, targetBytes) {
            isSame = true
            return
        }
        if key.output != .halves, source.isHighDynamicRange || target.isHighDynamicRange {
            guard key.output == .words, target.isHighDynamicRange else { throw .unsupported }
        }

        // Relative to white: both matrices have D50's.
        guard let inverse = target.matrix.inverse else { throw .invalidValue }
        matrix = source.lookup != nil ? inverse : inverse * source.matrix
        if source.isGray { matrix = .identity }
        guard matrix.isReasonable else { throw .unsupported }
        // Where white becomes white but for the profiles' rounding, grays stay gray exactly.
        let white = matrix.red + matrix.green + matrix.blue
        if source.lookup == nil, abs(white.x - 1) < 1e-3, abs(white.y - 1) < 1e-3, abs(white.z - 1) < 1e-3 {
            matrix = ColorMatrix(red: matrix.red / white, green: matrix.green / white, blue: matrix.blue / white)
        }

        if key.output == .bytes {
            fillByteSamples(targetBytes)
            if !Self.needsWords(source), !hasLargeNumbers, !source.isNarrowRange {
                fillContributions(bytes, scale: Self.wholeScale, isWhole: true)
                if comesToTheSame() {
                    isSame = true
                    return
                }
            }
        } else if key.output == .words {
            fillWordSamples(targetBytes)
        }
        if needsWords {
            fillWordLight(bytes)
        } else {
            let scale = key.output == .bytes ? Self.wholeScale : key.output == .words ? 1 / target.red.highest : 1
            fillContributions(bytes, scale: scale, isWhole: key.output == .bytes)
        }
        if source.red == .hlg { fillPowers(Tables.powers, ColorModel.hlgGamma) }
        if target.red == .hlg { fillPowers(Tables.targetPowers, 1 / (1 + ColorModel.hlgGamma) - 1) }
    }

    /// The memory, for another conversion.
    consuming func takeStorage() -> RawStorage { storage }

    // MARK: Tables

    /// Where things are in the storage.
    enum Tables {
        /// For each value of red, then green, then blue: what it adds to the output's channels, four numbers of 32 bits.
        static var contributions: Int { 0 }
        /// For light in 1/65,535ths, for each of the output's channels: the sample. If they have the same curve it's one table, so that it stays in the first cache.
        static var byteSamples: Int { contributions &+ 3 &* 256 &* 16 }
        static var byteSampleCount: Int { 65536 }
        /// For each 16 values of a word, for each of the input's channels: a line, as its value at 0 and its slope.
        static var wordLight: Int { byteSamples &+ 3 &* byteSampleCount }
        static var lineCount: Int { 4096 }
        static var linesByteCount: Int { lineCount &* 8 }
        /// For each 128th of each power of 2 down to 2^-32, for each of the output's channels: a line as above.
        static var wordSamples: Int { wordLight &+ 3 &* linesByteCount }
        /// The same for a power of luminance.
        static var powers: Int { wordSamples &+ 3 &* linesByteCount }
        static var targetPowers: Int { powers &+ linesByteCount }
        /// A lookup's curves after its table, as `wordLight`.
        static var middle: Int { targetPowers &+ linesByteCount }
        static var last: Int { middle &+ 3 &* linesByteCount }

        static func byteCount(_ hasLookup: Bool) -> Int { (hasLookup ? last &+ 3 &* linesByteCount : middle) &+ MemoryLayout<ColorKernels>.stride }
    }

    /// Unsafe: an address in the storage, for `count` elements there. All fit in it by ``Tables``, at multiples of 16 bytes.
    private func table<T>(_ offset: Int, _: T.Type) -> UnsafeMutablePointer<T> { unsafe storage.pointer(offset).assumingMemoryBound(to: T.self) }

    private static func rows(_ matrix: ColorMatrix, _ channel: Int) -> SIMD3<Double> { channel == 0 ? matrix.red : channel == 1 ? matrix.green : matrix.blue }
    private static func curve(_ model: ColorModel, _ channel: Int) -> ColorCurve { channel == 0 ? model.red : channel == 1 ? model.green : model.blue }

    /// The output's channels in its order: which is first, second, and third.
    private var order: SIMD3<Int> { key.isBlueFirst ? [2, 1, 0] : [0, 1, 2] }

    private func fillContributions(_ bytes: RawSpan, scale: Double, isWhole: Bool) {
        let table = unsafe table(Tables.contributions, SIMD4<UInt32>.self)
        let source = key.source
        for value in 0..<256 {
            let sample = source.meant(Double(value) / 255, depth: 8)
            let red = source.red.light(sample, bytes)
            let green = source.hasOneCurve ? red : source.green.light(sample, bytes)
            let blue = source.hasOneCurve ? red : source.blue.light(sample, bytes)
            let parts = (matrix.red * red * scale, matrix.green * green * scale, matrix.blue * blue * scale)
            var bits = (SIMD4<UInt32>.zero, SIMD4<UInt32>.zero, SIMD4<UInt32>.zero)
            for lane in 0..<3 {
                let from = order[lane]
                let (r, g, b) = (parts.0[from], parts.1[from], parts.2[from])
                if isWhole {
                    // (Blue has the rounding of all three: grays stay gray. All fit, as `hasLargeNumbers` says.)
                    let sum = Int32((r + g + b).rounded())
                    let (whole, more) = (Int32(r.rounded()), Int32(g.rounded()))
                    bits.0[lane] = UInt32(bitPattern: whole)
                    bits.1[lane] = UInt32(bitPattern: more)
                    // And half a 65,535th, as the kernel cuts to those: the darkest are several samples apart where a curve starts steeply.
                    bits.2[lane] = UInt32(bitPattern: (source.hasOneCurve ? sum &- whole &- more : Int32(b.rounded())) &+ 128)
                } else {
                    bits.0[lane] = Float(r).bitPattern
                    bits.1[lane] = Float(g).bitPattern
                    bits.2[lane] = Float(b).bitPattern
                }
            }
            // Unsafe: an address. Safe: 768 entries, by the layout.
            unsafe table[value] = bits.0
            unsafe table[256 + value] = bits.1
            unsafe table[512 + value] = bits.2
        }
    }

    private func fillByteSamples(_ bytes: RawSpan) {
        let target = key.target.model
        for lane in 0..<3 {
            let table = unsafe table(Tables.byteSamples &+ lane &* Tables.byteSampleCount, UInt8.self)
            guard lane == 0 || !target.hasOneCurve else { return }
            // From the light at which a sample becomes the next one: 255 powers instead of 65,536.
            let curve = Self.curve(target, order[lane])
            var start = 0
            for sample in 0..<255 {
                let edge = curve.light((Double(sample) + 0.5) / 255, bytes) * 65535
                let end = min(max(Int(edge.rounded(.up)), start), Tables.byteSampleCount)
                // Unsafe: an address. Safe: `start` and `end` are in the table.
                unsafe (table + start).update(repeating: UInt8(sample), count: end - start)
                start = end
            }
            unsafe (table + start).update(repeating: 255, count: Tables.byteSampleCount - start)
        }
    }

    /// Lines for a curve from words.
    private func fillLines(_ offset: Int, _ light: (Double) -> Double) {
        let table = unsafe table(offset, SIMD2<Float>.self)
        var start = light(0)
        for line in 0..<Tables.lineCount {
            let from = Double(line * 16)
            let to = min(from + 16, 65535)
            let end = light(to / 65535)
            let slope = (end - start) / (to - from)
            // Unsafe: an address. Safe: fewer than `lineCount` in.
            unsafe table[line] = SIMD2(Float(start - slope * from), Float(slope))
            start = end
        }
    }

    private func fillWordLight(_ bytes: RawSpan) {
        let source = key.source
        for channel in 0..<3 {
            let offset = Tables.wordLight &+ channel &* Tables.linesByteCount
            if let lookup = source.lookup {
                func curve(_ curves: ColorLookup.Curves) -> ColorCurve { channel == 0 ? curves.red : channel == 1 ? curves.green : curves.blue }
                fillLines(offset) { curve(lookup.first).light($0, bytes) }
                fillLines(Tables.middle &+ channel &* Tables.linesByteCount) { curve(lookup.middle).light($0, bytes) }
                fillLines(Tables.last &+ channel &* Tables.linesByteCount) { curve(lookup.last).light($0, bytes) }
            } else if channel > 0, source.hasOneCurve {
                // Unsafe: addresses. Safe: both have all the lines, by the layout.
                unsafe storage.pointer(offset).copyMemory(from: storage.pointer(Tables.wordLight), byteCount: Tables.linesByteCount)
            } else {
                let curve = Self.curve(source, channel)
                fillLines(offset) { curve.light(source.meant($0, depth: key.isDeep ? 16 : 8), bytes) }
            }
        }
    }

    /// Lines for a function of light from 2^-32 to 1, by the light's own first bits.
    private func fillPowersOfTwo(_ offset: Int, _ value: (Double) -> Double) {
        let table = unsafe table(offset, SIMD2<Float>.self)
        func light(_ line: Int) -> Double { Double(Float(bitPattern: UInt32(truncatingIfNeeded: ColorKernels.firstLine &+ line) &<< 16)) }
        var start = value(light(0))
        for line in 0..<Tables.lineCount {
            let (from, to) = (light(line), light(line + 1))
            let end = value(to)
            let slope = (end - start) / (to - from)
            // Unsafe: an address. Safe: fewer than `lineCount` in.
            unsafe table[line] = SIMD2(Float(start - slope * from), Float(slope))
            start = end
        }
    }

    private func fillWordSamples(_ bytes: RawSpan) {
        let target = key.target.model
        for lane in 0..<3 {
            let offset = Tables.wordSamples &+ lane &* Tables.linesByteCount
            if lane > 0, target.hasOneCurve {
                // Unsafe: addresses. Safe: both have all the lines, by the layout.
                unsafe storage.pointer(offset).copyMemory(from: storage.pointer(Tables.wordSamples), byteCount: Tables.linesByteCount)
                continue
            }
            let curve = Self.curve(target, order[lane])
            fillPowersOfTwo(offset) { curve.sample($0 * curve.highest, bytes) * 65535 }
            // No light comes to the first line too, whose least is 2^-32: that's several samples from black where a curve starts steeply.
            // Unsafe: an address. Safe: the table's first entry.
            unsafe table(offset, SIMD2<Float>.self)[0] = SIMD2(Float(curve.sample(0, bytes) * 65535), 0)
        }
    }

    private func fillPowers(_ offset: Int, _ power: Double) { fillPowersOfTwo(offset) { pow($0, power) } }

    /// Whether colors stay what they are in 8 bits: each channel's values with the others at either end, where they'd change most.
    private func comesToTheSame() -> Bool {
        withUnsafeTemporaryAllocation(byteCount: 256, alignment: 16) { room in
            // Unsafe: an address. Safe: 64 pixels of the room.
            let pixels = unsafe room.baseAddress.unsafelyUnwrapped
            let kernels = unsafe kernels(nil)
            for block in 0..<48 {
                func color(_ index: Int) -> UInt32 {
                    let value = UInt32(block % 4 * 64 + index)
                    let ends: UInt32 = block / 4 % 4 == 0 ? 0 : block / 4 % 4 == 1 ? 0xFF : block / 4 % 4 == 2 ? 0xFF00 : 0xFFFF
                    let others = ends &<< 8 | value
                    // Red's place first, then moved on to green's and blue's.
                    return block / 16 == 0 ? others : block / 16 == 1 ? (others &<< 8 | others &>> 16) & 0xFF_FFFF : (others &<< 16 | others &>> 8) & 0xFF_FFFF
                }
                for index in 0..<64 { unsafe pixels.storeBytes(of: color(index).littleEndian, toByteOffset: index * 4, as: UInt32.self) }
                unsafe kernels.convertBytes(pixels, to: pixels, count: 64)
                for index in 0..<64 {
                    var expected = color(index)
                    if key.isBlueFirst { expected = expected.byteSwapped &>> 8 }
                    if unsafe pixels.load(fromByteOffset: index * 4, as: UInt32.self).littleEndian != expected { return false }
                }
            }
            return true
        }
    }

    // MARK: Kernels

    /// The loops with their tables.
    ///
    /// Unsafe: they're in this conversion's storage, after the tables, and have addresses in it and in the profile, which has to have 8 bytes after it: whoever has them keeps both.
    ///
    /// - Parameter profile: The source's bytes, if its colors are looked up in them.
    /// - Returns: Where they are. (By value they'd be 400 bytes, copied for each row of an image, whether it has colors to convert or not.)
    func kernels(_ profile: UnsafeRawPointer?) -> ColorKernels.Place {
        let (source, target) = (key.source, key.target.model)
        var result = unsafe ColorKernels(base: UnsafeRawPointer(storage.pointer(0)), output: key.output, isBlueFirst: key.isBlueFirst, hasOneCurve: target.hasOneCurve)
        // (Words are of the target's whole range, whatever its brightest is.)
        var scale = key.output == .bytes ? 65535 : key.output == .words ? 1 / target.red.highest : 1
        if source.red == .hlg {
            result.kind = .hlg
            result.luminance = Self.vector(source.luminance)
            scale *= ColorModel.hlgPeak
        }
        // (Floats are light as it's shown, not the scene's.)
        if target.red == .hlg, key.output != .halves {
            result.targetLuminance = Self.vector(SIMD3(target.luminance[order.x], target.luminance[order.y], target.luminance[order.z]))
            scale /= ColorModel.hlgPeak
        }
        func column(_ color: SIMD3<Double>) -> SIMD4<Float> { Self.vector(SIMD3(color[order.x], color[order.y], color[order.z]) * scale) }
        result.matrix = (column(matrix.red), column(matrix.green), column(matrix.blue))
        if let lookup = source.lookup, let profile = unsafe profile {
            result.kind = .lookup
            unsafe result.lookup = LookupKernel(lookup, profile, base: UnsafeRawPointer(storage.pointer(0)))
        }
        // Unsafe: an address in the storage. Safe: there's room for one after the tables, by the layout, which nobody else uses; it's plain numbers and addresses.
        let place = unsafe storage.pointer(Tables.byteCount(source.lookup != nil) &- MemoryLayout<ColorKernels>.stride).bindMemory(to: ColorKernels.self, capacity: 1)
        unsafe place.initialize(to: result)
        return unsafe ColorKernels.Place(place)
    }

    private static func vector(_ value: SIMD3<Double>) -> SIMD4<Float> { SIMD4(Float(value.x), Float(value.y), Float(value.z), 0) }
}

extension ColorModel {
    /// Whether it's only whole with its bytes.
    var hasTable: Bool {
        if lookup != nil { return true }
        for curve in [red, green, blue] as InlineArray<3, ColorCurve> {
            switch curve {
            case .table, .lightnessTable: return true
            case .parametric, .pq, .hlg, .lightness: break
            }
        }
        return false
    }
}
