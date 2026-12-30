//
//  PixelConversion.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes

/// From a row as the file has it to a row as the caller wants it.
///
/// Everything is one of three things, chosen once for an image: a copy; for palettes, and grays below 8 bits, a lookup of whole
/// pixels in a table made from the palette (or from the grays); or a move of bytes, a register of output at a time, whose
/// indexes put the channels in order and double or drop bytes. Transparent colors and multiplied alpha are a second pass over
/// the row that was just written.
struct PixelConversion {
    enum Step {
        case copy
        /// Pixels looked up in the table, after unpacking them if they're smaller than a byte.
        case lookUp
        /// Bytes moved by ``index``, then ``opaque`` added.
        case move
        /// As `move`, to red, green, blue, and alpha in bytes or words, and then to other colors.
        case convertColors
        /// Pixels of 8 bytes looked up.
        case lookUpWide
    }

    /// Which of its rows ``convert(_:to:width:table:indexes:pixels:)`` needs.
    static func needsIndexes(_ info: PNGInfo, _ format: PixelFormat) -> Bool { info.bitDepth < 8 && format != .native }
    /// Bytes for each of a row's pixels, between the steps.
    static func pixelByteCount(_ format: PixelFormat, hasColors: Bool) -> Int {
        if hasColors { return 8 }
        return switch format {
        case .rgb8, .gray8, .rgba16: 4
        case .rgba16Float: 8
        case .native, .rgba8, .bgra8, .premultipliedRGBA8, .premultipliedBGRA8: 0
        }
    }

    /// Bytes of the table of pixels: with one of 8 bytes a pixel after that of 4, if there may be any.
    static func tableByteCount(_ format: PixelFormat, hasColors: Bool) -> Int { hasColors || format == .rgba16Float ? 1024 &+ 2048 : 1024 }

    /// The pixels' order in 4 bytes.
    enum Order { case rgba, bgra }

    let first: Step
    /// Bytes of a pixel after the first step.
    let firstPixelByteCount: Int
    /// The file's bits and bytes of a pixel (1 below 8 bits).
    let bitsPerPixel: Int
    var sourcePixelByteCount: Int { max(bitsPerPixel &>> 3, 1) }
    /// For each byte of 16 of output, the byte of the source it comes from, 255 for none. Four pixels of 6 or 8 bytes are more than a
    /// register of the source: the last two's bytes are counted from the third.
    private(set) var index = SIMD16<UInt8>(repeating: 255)
    /// Ones where an opaque pixel's alpha is.
    private(set) var opaque = SIMD16<UInt8>.zero
    /// The transparent color as the file writes a pixel of it, and whether there is one.
    private(set) var key: UInt64 = 0
    private(set) var hasKey = false
    /// Pixels of the transparent color after the first step, if no other color becomes the same (as 16 bits do in 8).
    private(set) var keyPixels: SIMD16<UInt8>?
    let isPremultiplied: Bool
    /// The last step, from 4 bytes a pixel: to three, to the first only, or to 16 bits each.
    enum Reduction { case none, dropAlpha, firstOnly, widen, halves }
    let reduction: Reduction
    /// Bytes of an output pixel (0 for native ones below 8 bits).
    let pixelByteCount: Int
    /// The loops that convert colors, if any are: where they are, for as long as their conversion is kept.
    private(set) var colors: ColorKernels.Place?

    /// - Parameters:
    ///   - table: Room for ``tableByteCount(_:hasColors:)``, filled if the conversion needs it.
    ///   - colors: Loops that convert colors, if any have to be, and whether they take words.
    /// - Throws: ``BytesError/unsupported`` for gray of an image with color.
    init(
        _ info: PNGInfo, _ file: RawSpan, to format: PixelFormat, table: UnsafeMutablePointer<UInt32>, colors: (kernels: ColorKernels.Place, needsWords: Bool)? = nil
    ) throws(BytesError) {
        bitsPerPixel = info.bitsPerPixel
        pixelByteCount = format.bytesPerPixel ?? bitsPerPixel &>> 3
        isPremultiplied = info.hasTransparency && (format == .premultipliedRGBA8 || format == .premultipliedBGRA8)
        let isGray = info.colorType == .gray || info.colorType == .grayAlpha
        guard format != .gray8 || isGray else { throw .unsupported }
        self.colors = colors?.kernels
        let isPlain = switch format {
        case .native: true
        case .rgba8: info.colorType == .rgba && info.bitDepth == 8
        case .rgb8: info.colorType == .rgb && info.bitDepth == 8
        case .gray8: info.colorType == .gray && info.bitDepth == 8
        case .bgra8, .premultipliedRGBA8, .premultipliedBGRA8, .rgba16, .rgba16Float: false
        }
        guard !isPlain || colors != nil else {
            first = .copy
            firstPixelByteCount = pixelByteCount
            reduction = .none
            return
        }
        let order: Order = format == .bgra8 || format == .premultipliedBGRA8 ? .bgra : .rgba
        // (Grays of 8 bits are 256 colors: converted once.)
        let isLookUp = info.colorType == .palette || info.colorType == .gray && (info.bitDepth < 8 || info.bitDepth == 8 && colors != nil)
        reduction = switch format {
        case .rgb8: .dropAlpha
        case .gray8: .firstOnly
        case .rgba16: isLookUp && colors == nil ? .widen : .none
        case .rgba16Float: isLookUp || colors != nil ? .none : .halves
        default: .none
        }
        if isLookUp, colors != nil || format == .rgba16Float {
            firstPixelByteCount = format.bytesPerPixel == 8 ? 8 : 4
            first = firstPixelByteCount == 8 ? .lookUpWide : .lookUp
            // Unsafe: addresses. Safe: there's room for 256 entries of 4 bytes and then as many of 8 (the parameter's rule).
            try unsafe Self.fill(table, info, file, .rgba)
            let wide = unsafe UnsafeMutableRawPointer(table + 256)
            if let colors, !colors.needsWords {
                unsafe colors.kernels.convertBytes(table, to: first == .lookUp ? UnsafeMutableRawPointer(table) : wide, count: 256)
            } else {
                for index in 0..<256 {
                    // Each byte twice: times 257.
                    let bytes = unsafe SIMD4<UInt16>(truncatingIfNeeded: UnsafeRawPointer(table + index).loadUnaligned(as: SIMD4<UInt8>.self))
                    unsafe wide.storeBytes(of: bytes &* SIMD4(repeating: 257), toByteOffset: index &* 8, as: SIMD4<UInt16>.self)
                }
                if let colors {
                    unsafe colors.kernels.convertWords(wide, to: first == .lookUp ? UnsafeMutableRawPointer(table) : wide, count: 256)
                } else {
                    unsafe ColorKernels.wordsToHalves(wide, to: wide, count: 256)
                }
            }
            return
        }
        guard !isLookUp else {
            first = .lookUp
            firstPixelByteCount = 4
            // Unsafe: an address. Safe: it has room for 256 entries (the parameter's rule).
            try unsafe Self.fill(table, info, file, order)
            return
        }
        first = colors == nil ? .move : .convertColors
        // (Colors are converted before anything is cut to 8 bits, from red first.)
        let isWide = colors.map(\.needsWords) ?? (format == .rgba16 || format == .rgba16Float)
        let isBlueFirst = order == .bgra && colors == nil
        firstPixelByteCount = isWide ? 8 : 4
        let sampleByteCount = info.bitDepth &>> 3
        let channels = info.colorType.channelCount
        for pixel in 0..<(16 / firstPixelByteCount) {
            for place in 0..<4 {
                let color = isBlueFirst && place < 3 ? 2 &- place : place
                // Gray is red, green, and blue; alpha is the last channel, if there is one.
                let channel = place == 3 ? (channels == 2 ? 1 : channels == 4 ? 3 : -1) : channels < 3 ? 0 : color
                let place16 = firstPixelByteCount == 4 && sourcePixelByteCount > 4 ? pixel & 1 : pixel
                let from = place16 &* channels &* sampleByteCount &+ channel &* sampleByteCount
                if isWide {
                    let lane = pixel &* 8 &+ place &* 2
                    if channel < 0 {
                        opaque[lane] = 255
                        opaque[lane &+ 1] = 255
                    } else {
                        // The low byte first here; it's the file's second, or the only one again (times 257).
                        index[lane] = UInt8(from &+ sampleByteCount &- 1)
                        index[lane &+ 1] = UInt8(from)
                    }
                } else if channel < 0 {
                    opaque[pixel &* 4 &+ place] = 255
                } else {
                    index[pixel &* 4 &+ place] = UInt8(from)
                }
            }
        }
        if let transparency = info.transparency {
            // Two bytes for each sample; for samples of 8 bits the first means nothing.
            var at = transparency.lowerBound
            var shift: UInt64 = 0
            while at < transparency.upperBound {
                if sampleByteCount == 2 {
                    key |= try UInt64(PNGChunk.byte(file, at: at)) &<< shift
                    shift &+= 8
                }
                key |= try UInt64(PNGChunk.byte(file, at: at &+ 1)) &<< shift
                shift &+= 8
                at &+= 2
            }
            hasKey = true
            if sampleByteCount == 1 || isWide {
                // Unsafe: the bits of one vector as another's. Safe: both are 16 bytes, of which every pattern is valid.
                let file = unsafe unsafeBitCast(SIMD2(key.littleEndian, 0), to: SIMD16<UInt8>.self)
                // The first pixel's bytes for each pixel.
                var first = index
                for lane in 0..<16 { first[lane] = index[lane % firstPixelByteCount] }
                keyPixels = ByteLanes(first).lookup(in: file) | opaque
            }
        }
    }

    /// The table of whole pixels for all 256 indexes: beyond the palette opaque black, as the specification requires.
    private static func fill(
        _ table: UnsafeMutablePointer<UInt32>, _ info: PNGInfo, _ file: RawSpan, _ order: Order
    ) throws(BytesError) {
        for index in 0..<256 {
            var (red, green, blue, alpha): (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 255)
            if info.colorType == .gray {
                let highest = 1 &<< info.bitDepth &- 1
                // 255 is a multiple of 1, 3, 15, and 255: exact.
                red = UInt8(truncatingIfNeeded: (index & highest) &* (255 / highest))
                (green, blue) = (red, red)
                if let transparency = info.transparency {
                    let color = try Int(PNGChunk.byte(file, at: transparency.lowerBound &+ 1)) & highest
                    if index == color { alpha = 0 }
                }
            } else if let palette = info.palette, index &* 3 < palette.count {
                let at = palette.lowerBound &+ index &* 3
                red = try PNGChunk.byte(file, at: at)
                green = try PNGChunk.byte(file, at: at &+ 1)
                blue = try PNGChunk.byte(file, at: at &+ 2)
                if let transparency = info.transparency, index < transparency.count {
                    alpha = try PNGChunk.byte(file, at: transparency.lowerBound &+ index)
                }
            }
            let bytes = order == .rgba ? (red, green, blue) : (blue, green, red)
            // Unsafe: an address. Safe: fewer than 256 entries in.
            unsafe table[index] = UInt32(littleEndian: UInt32(bytes.0) | UInt32(bytes.1) &<< 8 | UInt32(bytes.2) &<< 16 | UInt32(alpha) &<< 24)
        }
    }

    // MARK: Rows

    /// Converts a row.
    ///
    /// Unsafe: addresses without bounds. `source` may be read up to 32 bytes past its end, `indexes` and `pixels` written up to 64;
    /// `target` is written exactly.
    ///
    /// - Parameters:
    ///   - target: Room for `width` pixels.
    ///   - indexes: Room for `width` bytes.
    ///   - pixels: Room for `width` times ``pixelByteCount(_:hasColors:)``.
    @inline(__always)
    func convert(
        _ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, width: Int, table: UnsafePointer<UInt32>,
        indexes: UnsafeMutableRawPointer, pixels: UnsafeMutableRawPointer
    ) {
        // Unsafe and safe as said above, all of it.
        guard first != .copy else {
            return unsafe target.copyMemory(from: source, byteCount: PNGInfo.packedByteCount(width, bitsPerPixel))
        }
        // (Together, so that all others are asked once.)
        if first == .convertColors || first == .lookUpWide { return unsafe convertColors(source, to: target, width: width, table: table, indexes: indexes, pixels: pixels) }
        unsafe convertSamples(source, to: target, width: width, table: table, indexes: indexes, pixels: pixels)
    }

    /// What isn't a copy and keeps its colors.
    @inline(never)
    private func convertSamples(
        _ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, width: Int, table: UnsafePointer<UInt32>,
        indexes: UnsafeMutableRawPointer, pixels: UnsafeMutableRawPointer
    ) {
        // Unsafe and safe as `convert` says.
        let made = unsafe reduction == .none ? target : pixels
        if first == .lookUp {
            var bytes = unsafe source
            if bitsPerPixel < 8 {
                unsafe Self.unpack(source, bitsPerPixel, to: indexes, count: width)
                unsafe bytes = UnsafeRawPointer(indexes)
            }
            unsafe Self.lookUp(bytes, table, to: made, count: width)
        } else {
            unsafe Self.move(source, sourcePixelByteCount, index, opaque, to: made, firstPixelByteCount, count: width)
            if hasKey { unsafe clearKey(source, made, count: width) }
        }
        if isPremultiplied { unsafe Self.premultiply(made, count: width) }
        unsafe reduce(made, to: target, count: width)
    }

    /// Alpha 0 for the pixels of the transparent color, after the first step.
    @inline(__always)
    private func clearKey(_ source: UnsafeRawPointer, _ made: UnsafeMutableRawPointer, count: Int) {
        // Unsafe and safe as `convert` says.
        guard let keyPixels else { return unsafe clearAlpha(source, made, count: count) }
        if firstPixelByteCount == 4 {
            unsafe Self.clearAlpha(made, SIMD4<UInt32>.self, where: keyPixels, opaque, count: count)
        } else {
            unsafe Self.clearAlpha(made, SIMD2<UInt64>.self, where: keyPixels, opaque, count: count)
        }
    }

    /// The same with other colors, or looked up in 8 bytes a pixel: transparent ones are told by the file's, and alpha is multiplied after.
    @inline(never)
    private func convertColors(
        _ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, width: Int, table: UnsafePointer<UInt32>, indexes: UnsafeMutableRawPointer, pixels: UnsafeMutableRawPointer
    ) {
        if first == .lookUpWide {
            // Unsafe and safe as `convert` says: the table of 8 bytes a pixel is after that of 4.
            guard bitsPerPixel < 8 else { return unsafe Self.lookUpWide(source, table + 256, to: target, count: width) }
            unsafe Self.unpack(source, bitsPerPixel, to: indexes, count: width)
            return unsafe Self.lookUpWide(indexes, table + 256, to: target, count: width)
        }
        guard let colors else { return }
        // Unsafe and safe as `convert` says: `pixels` has room for 8 bytes a pixel here.
        let isWide = firstPixelByteCount == 8
        // In place where pixels stay as large as they are.
        let made = unsafe reduction == .none && colors.output == .bytes && !isWide ? target : pixels
        unsafe Self.move(source, sourcePixelByteCount, index, opaque, to: made, firstPixelByteCount, count: width)
        if hasKey { unsafe clearKey(source, made, count: width) }
        let converted = unsafe reduction == .none ? target : pixels
        if isWide {
            unsafe colors.convertWords(made, to: converted, count: width)
        } else {
            unsafe colors.convertBytes(made, to: converted, count: width)
        }
        if isPremultiplied { unsafe Self.premultiply(converted, count: width) }
        unsafe reduce(converted, to: target, count: width)
    }

    /// The last step.
    @inline(__always)
    private func reduce(_ made: UnsafeMutableRawPointer, to target: UnsafeMutableRawPointer, count width: Int) {
        // Unsafe and safe as `convert` says.
        switch reduction {
        case .none: break
        case .halves: unsafe ColorKernels.wordsToHalves(made, to: target, count: width)
        case .dropAlpha: unsafe Self.dropAlpha(made, to: target, count: width)
        case .firstOnly:
            for pixel in 0..<width {
                unsafe target.storeBytes(of: made.load(fromByteOffset: pixel &* 4, as: UInt8.self), toByteOffset: pixel, as: UInt8.self)
            }
        case .widen:
            let twice = SIMD16<UInt8>(0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7)
            unsafe Self.move(made, 4, twice, .zero, to: target, 8, count: width)
        }
    }

    /// Bytes of 1, 2, or 4 bits each, from the highest bits down, 16 at a time.
    @inline(never)
    private static func unpack(_ source: UnsafeRawPointer, _ bits: Int, to target: UnsafeMutableRawPointer, count: Int) {
        let perByte = 8 / bits
        var index = SIMD16<UInt8>()
        var shifts = SIMD16<UInt8>()
        for lane in 0..<16 {
            index[lane] = UInt8(truncatingIfNeeded: lane / perByte)
            shifts[lane] = UInt8(truncatingIfNeeded: 8 &- bits &- lane % perByte &* bits)
        }
        let mask = SIMD16<UInt8>(repeating: 1 &<< UInt8(truncatingIfNeeded: bits) &- 1)
        let step = 2 &* bits
        var from = 0
        var to = 0
        while to < count {
            // Unsafe and safe as `convert` says.
            let bytes = unsafe source.loadUnaligned(fromByteOffset: from, as: SIMD16<UInt8>.self)
            let values = (ByteLanes(index).lookup(in: bytes) &>> shifts) & mask
            unsafe target.storeBytes(of: values, toByteOffset: to, as: SIMD16<UInt8>.self)
            from &+= step
            to &+= 16
        }
    }

    @inline(never)
    private static func lookUp(_ source: UnsafeRawPointer, _ table: UnsafePointer<UInt32>, to target: UnsafeMutableRawPointer, count: Int) {
        var pixel = 0
        // Unsafe and safe as `convert` says: an index is a byte, and the table has 256 entries.
        while pixel &+ 8 <= count {
            let indexes = unsafe source.loadUnaligned(fromByteOffset: pixel, as: UInt64.self).littleEndian
            @inline(__always)
            func entry(_ place: UInt64) -> UInt32 { unsafe table[Int(truncatingIfNeeded: indexes &>> (place &* 8) & 0xFF)] }
            unsafe target.storeBytes(of: SIMD4(entry(0), entry(1), entry(2), entry(3)), toByteOffset: pixel &* 4, as: SIMD4<UInt32>.self)
            unsafe target.storeBytes(of: SIMD4(entry(4), entry(5), entry(6), entry(7)), toByteOffset: pixel &* 4 &+ 16, as: SIMD4<UInt32>.self)
            pixel &+= 8
        }
        while pixel < count {
            let index = unsafe Int(source.load(fromByteOffset: pixel, as: UInt8.self))
            unsafe target.storeBytes(of: table[index], toByteOffset: pixel &* 4, as: UInt32.self)
            pixel &+= 1
        }
    }

    /// Unsafe: `table` has 256 entries of 8 bytes, at a multiple of 4.
    @inline(never)
    private static func lookUpWide(_ source: UnsafeRawPointer, _ table: UnsafePointer<UInt32>, to target: UnsafeMutableRawPointer, count: Int) {
        let table = unsafe UnsafeRawPointer(table)
        for pixel in 0..<count {
            // Unsafe and safe as `convert` says: an index is a byte.
            let index = unsafe Int(source.load(fromByteOffset: pixel, as: UInt8.self))
            unsafe target.storeBytes(of: table.loadUnaligned(fromByteOffset: index &* 8, as: UInt64.self), toByteOffset: pixel &* 8, as: UInt64.self)
        }
    }

    /// 16 bytes of output from up to 16 of input, four times a step.
    @inline(never)
    private static func move(
        _ source: UnsafeRawPointer, _ sourcePixelByteCount: Int, _ index: SIMD16<UInt8>, _ opaque: SIMD16<UInt8>,
        to target: UnsafeMutableRawPointer, _ pixelByteCount: Int, count: Int
    ) {
        // Unsafe and safe as `convert` says: a register's pixels are at most 16 bytes of the source.
        let step = 16 / pixelByteCount &* sourcePixelByteCount
        let byteCount = count &* pixelByteCount
        var from = 0
        var to = 0
        if pixelByteCount == 4, sourcePixelByteCount > 4 {
            return unsafe moveFromTwo(source, sourcePixelByteCount, index, opaque, to: target, count: count)
        }
        @inline(__always)
        func register(_ from: Int) -> SIMD16<UInt8> {
            unsafe ByteLanes(index).lookup(in: source.loadUnaligned(fromByteOffset: from, as: SIMD16<UInt8>.self)) | opaque
        }
        while to &+ 64 <= byteCount {
            unsafe target.storeBytes(of: register(from), toByteOffset: to, as: SIMD16<UInt8>.self)
            unsafe target.storeBytes(of: register(from &+ step), toByteOffset: to &+ 16, as: SIMD16<UInt8>.self)
            unsafe target.storeBytes(of: register(from &+ 2 &* step), toByteOffset: to &+ 32, as: SIMD16<UInt8>.self)
            unsafe target.storeBytes(of: register(from &+ 3 &* step), toByteOffset: to &+ 48, as: SIMD16<UInt8>.self)
            from &+= 4 &* step
            to &+= 64
        }
        while to < byteCount {
            var last = register(from)
            withUnsafeBytes(of: &last) { bytes in
                unsafe (target + to).copyMemory(from: bytes.baseAddress.unsafelyUnwrapped, byteCount: min(16, byteCount &- to))
            }
            from &+= step
            to &+= 16
        }
    }

    /// `move` to 4 bytes a pixel from 6 or 8: a register of output from two of the source.
    @inline(never)
    private static func moveFromTwo(
        _ source: UnsafeRawPointer, _ sourcePixelByteCount: Int, _ index: SIMD16<UInt8>, _ opaque: SIMD16<UInt8>,
        to target: UnsafeMutableRawPointer, count: Int
    ) {
        // Unsafe and safe as `convert` says.
        let none = SIMD8<UInt8>(repeating: 255)
        let low = SIMD16(lowHalf: index.lowHalf, highHalf: none)
        let high = SIMD16(lowHalf: none, highHalf: index.highHalf)
        let byteCount = count &* 4
        var from = 0
        var to = 0
        @inline(__always)
        func register() -> SIMD16<UInt8> {
            let first = unsafe source.loadUnaligned(fromByteOffset: from, as: SIMD16<UInt8>.self)
            let second = unsafe source.loadUnaligned(fromByteOffset: from &+ 2 &* sourcePixelByteCount, as: SIMD16<UInt8>.self)
            return ByteLanes(low).lookup(in: first) | ByteLanes(high).lookup(in: second) | opaque
        }
        while to &+ 16 <= byteCount {
            unsafe target.storeBytes(of: register(), toByteOffset: to, as: SIMD16<UInt8>.self)
            from &+= 4 &* sourcePixelByteCount
            to &+= 16
        }
        if to < byteCount {
            var last = register()
            withUnsafeBytes(of: &last) { bytes in
                unsafe (target + to).copyMemory(from: bytes.baseAddress.unsafelyUnwrapped, byteCount: byteCount &- to)
            }
        }
    }

    /// Alpha 0 for the pixels that equal `key`'s, a pixel a lane.
    @inline(__always)
    private static func clearAlpha<Pixels: SIMD>(
        _ target: UnsafeMutableRawPointer, _: Pixels.Type, where key: SIMD16<UInt8>, _ alpha: SIMD16<UInt8>, count: Int
    ) where Pixels.Scalar: FixedWidthInteger & BitwiseCopyable, Pixels: BitwiseCopyable {
        // Unsafe and safe as `convert` says; and the bits of vectors as others' of 16 bytes, of which every pattern is valid.
        let (keys, colors) = unsafe (unsafeBitCast(key, to: Pixels.self), unsafeBitCast(~alpha, to: Pixels.self))
        let size = MemoryLayout<Pixels.Scalar>.size
        var pixel = 0
        while pixel &+ Pixels.scalarCount <= count {
            let pixels = unsafe target.loadUnaligned(fromByteOffset: pixel &* size, as: Pixels.self)
            unsafe target.storeBytes(of: pixels.replacing(with: pixels & colors, where: pixels .== keys), toByteOffset: pixel &* size, as: Pixels.self)
            pixel &+= Pixels.scalarCount
        }
        while pixel < count {
            let value = unsafe target.loadUnaligned(fromByteOffset: pixel &* size, as: Pixels.Scalar.self)
            if value == keys[0] { unsafe target.storeBytes(of: value & colors[0], toByteOffset: pixel &* size, as: Pixels.Scalar.self) }
            pixel &+= 1
        }
    }

    /// Alpha 0 for the pixels of the transparent color, by what they are in the file: 16-bit colors that are 8 bits now.
    @inline(never)
    private func clearAlpha(_ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, count: Int) {
        let from = sourcePixelByteCount
        // The pixel's bytes of the eight from its first: at most 6.
        let mask = UInt64.max &>> UInt64(truncatingIfNeeded: 64 &- 8 &* from)
        let to = firstPixelByteCount
        for pixel in 0..<count {
            // Unsafe and safe as `convert` says.
            let bytes = unsafe source.loadUnaligned(fromByteOffset: pixel &* from, as: UInt64.self).littleEndian & mask
            guard bytes == key else { continue }
            if to == 8 {
                unsafe target.storeBytes(of: 0, toByteOffset: pixel &* 8 &+ 6, as: UInt16.self)
            } else {
                unsafe target.storeBytes(of: 0, toByteOffset: pixel &* 4 &+ 3, as: UInt8.self)
            }
        }
    }

    /// Colors times alpha over 255, rounded to the nearest: `(x + 128 + (x + 128) / 256) / 256` of the product, which is exact.
    @inline(never)
    private static func premultiply(_ pixels: UnsafeMutableRawPointer, count: Int) {
        // In 16-bit lanes, two pixels a register: each byte, and its factor, which is the pixel's alpha for a color and 255 for alpha itself.
        // (Table lookups for both: from halves of a vector of bytes Swift makes moves through general registers.)
        let none: UInt8 = 255
        let wide = SIMD16<UInt8>(0, none, 1, none, 2, none, 3, none, 4, none, 5, none, 6, none, 7, none)
        let alphas = SIMD16<UInt8>(3, none, 3, none, 3, none, none, none, 7, none, 7, none, 7, none, none, none)
        // (Added: an OR with these zeros LLVM does lane by lane, in general registers.)
        let whole = SIMD8<UInt16>(0, 0, 0, 255, 0, 0, 0, 255)
        // The same for the register's last two pixels: 8 more, and still none where there's none.
        let up = SIMD16<UInt8>(8, 0, 8, 0, 8, 0, 8, 0, 8, 0, 8, 0, 8, 0, 8, 0)
        let (wideHigh, alphasHigh) = (wide &+ up, (alphas &+ up) | SIMD16(0, 0, 0, 0, 0, 0, none, 0, 0, 0, 0, 0, 0, 0, none, 0))
        @inline(__always)
        func multiplied(_ bytes: SIMD16<UInt8>) -> SIMD16<UInt8> {
            @inline(__always)
            func words(_ index: SIMD16<UInt8>) -> SIMD8<UInt16> {
                // Unsafe: the bits of one vector as another's. Safe: both are 16 bytes, of which every pattern is valid.
                unsafe unsafeBitCast(ByteLanes(index).lookup(in: bytes), to: SIMD8<UInt16>.self)
            }
            @inline(__always)
            func half(_ bytes: SIMD16<UInt8>, _ alphas: SIMD16<UInt8>) -> SIMD8<UInt8> {
                let product = words(bytes) &* (words(alphas) &+ whole) &+ SIMD8(repeating: 128)
                return SIMD8<UInt8>(truncatingIfNeeded: (product &+ product &>> SIMD8(repeating: 8)) &>> SIMD8(repeating: 8))
            }
            return SIMD16(lowHalf: half(wide, alphas), highHalf: half(wideHigh, alphasHigh))
        }
        let byteCount = count &* 4
        var offset = 0
        // Unsafe and safe as `convert` says.
        while offset &+ 16 <= byteCount {
            let result = unsafe multiplied(pixels.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self))
            unsafe pixels.storeBytes(of: result, toByteOffset: offset, as: SIMD16<UInt8>.self)
            offset &+= 16
        }
        while offset < byteCount {
            var one = SIMD4<UInt32>()
            one[0] = unsafe pixels.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            let result = unsafe multiplied(unsafeBitCast(one, to: SIMD16<UInt8>.self))
            unsafe pixels.storeBytes(of: unsafeBitCast(result, to: SIMD4<UInt32>.self)[0], toByteOffset: offset, as: UInt32.self)
            offset &+= 4
        }
    }

    /// The first three bytes of each pixel.
    @inline(never)
    private static func dropAlpha(_ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int) {
        var pixel = 0
        // Unsafe and safe as `convert` says. A register writes 16 bytes, 12 of them pixels: only while there's room for all.
        while pixel &* 3 &+ 16 <= count &* 3 {
            let index = SIMD16<UInt8>(0, 1, 2, 4, 5, 6, 8, 9, 10, 12, 13, 14, 255, 255, 255, 255)
            let bytes = unsafe ByteLanes(index).lookup(in: source.loadUnaligned(fromByteOffset: pixel &* 4, as: SIMD16<UInt8>.self))
            unsafe target.storeBytes(of: bytes, toByteOffset: pixel &* 3, as: SIMD16<UInt8>.self)
            pixel &+= 4
        }
        while pixel < count {
            for place in 0..<3 {
                let byte = unsafe source.load(fromByteOffset: pixel &* 4 &+ place, as: UInt8.self)
                unsafe target.storeBytes(of: byte, toByteOffset: pixel &* 3 &+ place, as: UInt8.self)
            }
            pixel &+= 1
        }
    }
}
