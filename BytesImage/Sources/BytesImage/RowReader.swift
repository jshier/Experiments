//
//  RowReader.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes

/// From a row as the caller has it to one as the file will: colors divided by alpha, then moves of bytes, a register at a time, which put the channels in order, the high
/// byte of 16 bits first, and leave out what isn't needed; or a lookup in a palette.
///
/// Unsafe throughout: addresses without bounds. ``PNGEncoder`` checks that the caller's rows are there, and nothing beyond a row's pixels is read; it writes to lines of its own, with
/// ``slack`` after them.
struct RowReader {
    /// Bytes that may be written after a line.
    static var slack: Int { 32 }

    /// The palette's lookup: 1,024 places with a color, as the four bytes that the caller has for it (or three, and 0), and after them its index and 1, or 0 for no color.
    @safe struct Colors {
        static var placeCount: Int { 1024 }
        static var byteCount: Int { placeCount &* 8 }
        let keys: UnsafeMutablePointer<UInt32>
        let entries: UnsafeMutablePointer<UInt32>

        init(_ storage: UnsafeMutableRawPointer) {
            unsafe keys = storage.assumingMemoryBound(to: UInt32.self)
            unsafe entries = keys + Self.placeCount
        }

        /// Where a color is looked for first.
        @inline(__always)
        static func firstPlace(of color: UInt32) -> Int { Int((color &* 0x9E37_79B1) &>> 22) }

        /// Where a color is, or could be.
        @inline(__always)
        func place(of color: UInt32) -> Int {
            // Unsafe: places below 1,024. Safe: a palette has at most 256 of them, so there's an empty one.
            var place = Self.firstPlace(of: color)
            while unsafe entries[place] != 0, unsafe keys[place] != color { place = (place &+ 1) & (Self.placeCount &- 1) }
            return place
        }
    }

    let width: Int
    let sourcePixelByteCount: Int
    /// Bytes of a pixel in the file; 1 for palettes and grays below 8 bits, whatever their depth.
    let pixelByteCount: Int
    /// Bits of what a pixel is looked up as, or 8.
    let indexBits: Int
    /// The file's bytes of a row.
    let byteCount: Int
    private let layout: PixelLayout
    private let isCopy: Bool
    /// Whether pixels are looked up: their indexes in a palette, or grays below 8 bits.
    private let isLookup: Bool
    /// For each byte of 16 the byte of the source.
    private let index: SIMD16<UInt8>

    /// - Parameters:
    ///   - type: What the file will have.
    ///   - depth: Bits of its samples: 8 or 16, or 1, 2, 4, or 8 of palettes and grays.
    init(_ layout: PixelLayout, width: Int, to type: PNGInfo.ColorType, depth: Int) {
        self.width = width
        self.layout = layout
        sourcePixelByteCount = layout.bytesPerPixel
        isLookup = type == .palette || depth < 8
        indexBits = isLookup ? depth : 8
        pixelByteCount = isLookup ? 1 : type.channelCount &* depth &>> 3
        byteCount = isLookup ? PNGInfo.packedByteCount(width, depth) : width &* pixelByteCount
        // Which of the source's samples each of the file's is. Grays of colors are the green ones.
        let isColor = layout.channels.count > 2
        let red = layout.channels == .bgra ? 2 : 0
        let samples: SIMD4<Int> = switch type {
        case .gray, .palette: SIMD4(isColor ? 1 : 0, 0, 0, 0)
        case .grayAlpha: SIMD4(isColor ? 1 : 0, layout.channels.count &- 1, 0, 0)
        case .rgb, .rgba: SIMD4(red, 1, 2 &- red, 3)
        }
        let sampleByteCount = layout.depth == .sixteen ? 2 : 1
        #if _endian(little)
        let highByte = sampleByteCount &- 1
        #else
        let highByte = 0
        #endif
        var index = SIMD16<UInt8>(repeating: 255)
        var isCopy = !isLookup && pixelByteCount == sourcePixelByteCount
        if !isLookup {
            for pixel in 0..<(16 / sourcePixelByteCount) {
                for byte in 0..<pixelByteCount {
                    let (sample, isLow) = depth == 16 ? (byte &>> 1, byte & 1) : (byte, 0)
                    let from = samples[sample] &* sampleByteCount &+ (highByte ^ isLow)
                    if from != byte { isCopy = false }
                    index[pixel &* pixelByteCount &+ byte] = UInt8(pixel &* sourcePixelByteCount &+ from)
                }
            }
        }
        self.index = index
        self.isCopy = isCopy
    }

    /// Whether ``read(_:to:plain:colors:)`` needs a line for pixels before their bytes are moved.
    var needsPlainLine: Bool { layout.isPremultiplied && !isCopy }

    /// Reads a row.
    ///
    /// - Parameters:
    ///   - plain: A line for a row of the source, if ``needsPlainLine``.
    ///   - colors: The colors' places, if they're looked up.
    @unsafe
    func read(_ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, plain: UnsafeMutableRawPointer, colors: UnsafeMutableRawPointer?) {
        // Unsafe and safe as the type says, all of it.
        if isLookup {
            if let colors = unsafe colors { unsafe lookUp(source, to: target, Colors(colors)) }
            return
        }
        var from = unsafe source
        if layout.isPremultiplied {
            let to = unsafe isCopy ? target : plain
            unsafe Self.divide(source, to: to, count: width, layout)
            if isCopy { return }
            unsafe from = UnsafeRawPointer(to)
        }
        if isCopy {
            unsafe target.copyMemory(from: from, byteCount: byteCount)
        } else {
            unsafe Self.move(from, to: target, count: width, index, sourcePixelByteCount, pixelByteCount)
        }
    }

    /// Moves bytes: pixels of `size` bytes become pixels of `targetSize`.
    @unsafe @inline(never)
    static func move(_ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int, _ index: SIMD16<UInt8>, _ size: Int, _ targetSize: Int) {
        // Unsafe and safe as the type says: 16 bytes are read only where the row has them.
        let index = ByteLanes(index)
        let pixels = 16 / size
        let (step, targetStep) = (pixels &* size, pixels &* targetSize)
        var from = unsafe source
        var to = unsafe target
        var remaining = count &* size
        while remaining >= 16 {
            unsafe to.storeBytes(of: index.lookup(in: from.loadUnaligned(as: SIMD16<UInt8>.self)), as: SIMD16<UInt8>.self)
            unsafe from += step
            unsafe to += targetStep
            remaining &-= step
        }
        // Fewer than 16 bytes are at most as many pixels as a step's.
        unsafe to.storeBytes(of: index.lookup(in: partial(from, remaining)), as: SIMD16<UInt8>.self)
    }

    /// Fewer than 16 bytes, and zeros.
    @unsafe @inline(__always)
    static func partial(_ source: UnsafeRawPointer, _ count: Int) -> SIMD16<UInt8> {
        var last = SIMD16<UInt8>.zero
        // Unsafe: copies into a vector. Safe: `count` is below 16.
        withUnsafeMutableBytes(of: &last) { unsafe $0.baseAddress.unsafelyUnwrapped.copyMemory(from: source, byteCount: count) }
        return last
    }

    private func lookUp(_ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, _ colors: Colors) {
        // Unsafe and safe as the type says. Every color has its place: they were made from these rows.
        var last = unsafe Self.color(source, sourcePixelByteCount)
        var value = unsafe colors.entries[colors.place(of: last)] &- 1
        var byte: UInt32 = 0, shift = 8, to = 0
        for pixel in 0..<width {
            let color = unsafe Self.color(source + pixel &* sourcePixelByteCount, sourcePixelByteCount)
            if color != last {
                last = color
                unsafe value = colors.entries[colors.place(of: color)] &- 1
            }
            shift &-= indexBits
            byte |= value &<< UInt32(truncatingIfNeeded: shift)
            if shift == 0 {
                unsafe target.storeBytes(of: UInt8(truncatingIfNeeded: byte), toByteOffset: to, as: UInt8.self)
                (byte, shift, to) = (0, 8, to &+ 1)
            }
        }
        if shift < 8 { unsafe target.storeBytes(of: UInt8(truncatingIfNeeded: byte), toByteOffset: to, as: UInt8.self) }
    }

    /// A pixel of 1 to 4 bytes as a number.
    @unsafe @inline(__always)
    static func color(_ source: UnsafeRawPointer, _ size: Int) -> UInt32 {
        // Unsafe and safe as the type says.
        if size == 4 { return unsafe source.loadUnaligned(as: UInt32.self) }
        if size == 2 { return unsafe UInt32(source.loadUnaligned(as: UInt16.self)) }
        if size == 1 { return unsafe UInt32(source.load(as: UInt8.self)) }
        return unsafe UInt32(source.loadUnaligned(as: UInt16.self)) | UInt32(source.load(fromByteOffset: 2, as: UInt8.self)) &<< 16
    }

    // MARK: Alpha

    /// Divides colors by alpha.
    @unsafe
    static func divide(_ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int, _ layout: PixelLayout) {
        // Unsafe and safe as the type says.
        switch (layout.depth, layout.channels.count) {
        case (.eight, 4): unsafe divideBytes(source, to: target, count: count)
        case (.eight, _): unsafe divide(source, to: target, count: count, channels: 2, UInt8.self)
        case (.sixteen, 4): unsafe divide(source, to: target, count: count, channels: 4, UInt16.self)
        case (.sixteen, _): unsafe divide(source, to: target, count: count, channels: 2, UInt16.self)
        }
    }

    /// Four pixels of 4 bytes at a time.
    @unsafe @inline(never)
    private static func divideBytes(_ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int) {
        // Unsafe and safe as the type says.
        var pixel = 0
        while pixel &+ 4 <= count {
            unsafe target.storeBytes(of: divided(source.loadUnaligned(fromByteOffset: pixel &* 4, as: SIMD4<UInt32>.self)), toByteOffset: pixel &* 4, as: SIMD4<UInt32>.self)
            pixel &+= 4
        }
        while pixel < count {
            unsafe target.storeBytes(of: divided(SIMD4(repeating: source.loadUnaligned(fromByteOffset: pixel &* 4, as: UInt32.self)))[0], toByteOffset: pixel &* 4, as: UInt32.self)
            pixel &+= 1
        }
    }

    /// Four pixels, alpha in their highest bytes, with their colors divided.
    ///
    /// With `Float`s that are exact until the division, and a product after it: what's off then is below 2^-14 of a step. A quotient that isn't a half between two steps is 1/510 from one at least. So 2^-11 more
    /// takes the halves up and nothing else, and rounding to the nearest is what the definition says.
    @inline(__always)
    private static func divided(_ pixels: SIMD4<UInt32>) -> SIMD4<UInt32> {
        // Numbers below 2^23 as the low bits of `Float`s from 2^23 on, there and back: conversions that Swift makes vector instructions of.
        let magic = SIMD4<Float>(repeating: 8_388_608)
        @inline(__always)
        func bits(_ floats: SIMD4<Float>) -> SIMD4<UInt32> {
            // Unsafe: one vector's bits as another's (so the next two). Safe: both have 16 bytes, of which every pattern is valid.
            unsafe unsafeBitCast(floats, to: SIMD4<UInt32>.self)
        }
        @inline(__always)
        func float(_ words: SIMD4<UInt32>) -> SIMD4<Float> { unsafe unsafeBitCast(words | bits(magic), to: SIMD4<Float>.self) - magic }

        // No color above its alpha, and no alpha of 0: then its colors are 0 already.
        let alpha = pixels &>> SIMD4(repeating: 24)
        let alphas = unsafe unsafeBitCast(alpha &* SIMD4(repeating: 0x0101_0101), to: SIMD16<UInt8>.self)
        let colors = unsafe unsafeBitCast(ByteLanes(unsafeBitCast(pixels, to: SIMD16<UInt8>.self)).least(ByteLanes(alphas)).vector, to: SIMD4<UInt32>.self)
        let isClear = unsafe unsafeBitCast(ByteLanes(alphas).isEqual(to: ByteLanes(.zero)).vector, to: SIMD4<UInt32>.self)
        let divisor = alpha | isClear & SIMD4(repeating: 1)
        let factor = SIMD4<Float>(repeating: 255) / float(divisor)
        @inline(__always)
        func channel(_ values: SIMD4<UInt32>) -> SIMD4<UInt32> {
            let quotient = float(values & SIMD4(repeating: 255)) * factor + SIMD4(repeating: 0x1p-11)
            return bits(quotient + magic) & SIMD4(repeating: 255)
        }
        let low = channel(colors) | channel(colors &>> SIMD4(repeating: 8)) &<< SIMD4(repeating: 8)
        return low | channel(colors &>> SIMD4(repeating: 16)) &<< SIMD4(repeating: 16) | pixels & SIMD4(repeating: 0xFF00_0000)
    }

    @unsafe @inline(__always)
    private static func divide<Sample: FixedWidthInteger & UnsignedInteger & BitwiseCopyable>(
        _ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int, channels: Int, _: Sample.Type
    ) {
        // Unsafe and safe as the type says.
        let size = MemoryLayout<Sample>.size
        let highest = UInt32(truncatingIfNeeded: Sample.max)
        for pixel in 0..<count {
            let first = pixel &* channels &* size
            let alpha = unsafe UInt32(truncatingIfNeeded: source.loadUnaligned(fromByteOffset: first &+ (channels &- 1) &* size, as: Sample.self))
            for channel in 0..<(channels &- 1) {
                let color = unsafe UInt32(truncatingIfNeeded: source.loadUnaligned(fromByteOffset: first &+ channel &* size, as: Sample.self))
                // (65,535 squared and half of 65,535 more is below 2^32.)
                let value = alpha == highest ? color : alpha == 0 ? 0 : min(highest, (color &* highest &+ alpha &>> 1) / alpha)
                unsafe target.storeBytes(of: Sample(truncatingIfNeeded: value), toByteOffset: first &+ channel &* size, as: Sample.self)
            }
            unsafe target.storeBytes(of: Sample(truncatingIfNeeded: alpha), toByteOffset: first &+ (channels &- 1) &* size, as: Sample.self)
        }
    }
}
