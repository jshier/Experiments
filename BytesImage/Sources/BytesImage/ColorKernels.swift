//
//  ColorKernels.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes

/// The loops that convert colors, with the addresses of their tables (``ColorConversion``).
///
/// Unsafe throughout: addresses without bounds. Every index into a table is made of as many bits as the table has entries; pixels come from and go to memory with room for all of them, whose rule is
/// ``PixelConversion/convert(_:to:width:table:indexes:pixels:)``'s.
@safe
struct ColorKernels {
    /// Kernels in memory that somebody else keeps.
    ///
    /// Unsafe: an address, valid for as long as the conversion they're of.
    @safe
    struct Place {
        private let address: UnsafePointer<ColorKernels>

        init(_ address: UnsafePointer<ColorKernels>) { unsafe self.address = address }

        var output: ColorConversion.Output { unsafe address.pointee.output }
        func convertBytes(_ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int) { unsafe address.pointee.convertBytes(source, to: target, count: count) }
        func convertWords(_ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int) { unsafe address.pointee.convertWords(source, to: target, count: count) }
    }

    /// How a pixel's light is made: a curve for each channel, HLG's light that depends on all three, or a table of colors.
    enum Kind { case curves, hlg, lookup }

    /// The first line of the tables that are looked into by a light's own bits: 2^-32's.
    static var firstLine: Int { 95 &<< 7 }
    /// 2^-32 and the last number below 1.
    static var leastLight: Float { 0x1p-32 }
    static var mostLight: Float { 0x1.FFFFFEp-1 }

    private let base: UnsafeRawPointer
    let output: ColorConversion.Output
    let isBlueFirst: Bool
    /// From one output channel's table of bytes to the next one's: 0 if they share it.
    private let sampleStep: Int
    var kind = Kind.curves
    /// From the input's light to the output's: what red, green, and blue add to its channels.
    var matrix = (SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero)
    /// What the input's channels count for the eye, for HLG; and the output's, if that is HLG.
    var luminance = SIMD4<Float>.zero
    var targetLuminance: SIMD4<Float>?
    var lookup: LookupKernel?

    init(base: UnsafeRawPointer, output: ColorConversion.Output, isBlueFirst: Bool, hasOneCurve: Bool) {
        unsafe self.base = base
        self.output = output
        self.isBlueFirst = isBlueFirst
        sampleStep = hasOneCurve ? 0 : Tables.byteSampleCount
    }

    private typealias Lines = UnsafePointer<SIMD2<Float>>
    private typealias Tables = ColorConversion.Tables

    private func lines(_ offset: Int, _ channel: Int) -> Lines {
        unsafe (base + offset + channel &* Tables.linesByteCount).assumingMemoryBound(to: SIMD2<Float>.self)
    }

    // MARK: From 8 bits

    /// Converts pixels of four bytes, red first. `target` may be `source` if the output has bytes too.
    func convertBytes(_ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int) {
        // Unsafe and safe as the type says, all of it.
        switch output {
        case .bytes: unsafe bytesToBytes(source, target, count)
        case .words: unsafe bytesToMore(source, target, count, WordOutput(lines(Tables.wordSamples, 0), nil, nil))
        case .halves: unsafe bytesToMore(source, target, count, HalfOutput())
        }
    }

    /// Two pixels a step: three registers added for each, and all six channels cut to the range and looked up. Pixels like the two before are those again, as they are in drawings and screenshots.
    @inline(never)
    private func bytesToBytes(_ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ count: Int) {
        // Unsafe and safe as the type says, all of it.
        let red = unsafe (base + Tables.contributions).assumingMemoryBound(to: SIMD4<Int32>.self)
        let (green, blue) = unsafe (red + 256, red + 512)
        let first = unsafe (base + Tables.byteSamples).assumingMemoryBound(to: UInt8.self)
        let (second, third) = unsafe (first + sampleStep, first + 2 &* sampleStep)
        let (none, all) = (SIMD8<Int32>.zero, SIMD8<Int32>(repeating: 65535 &<< 8 | 255))
        @inline(__always)
        func converted(_ two: UInt64) -> UInt64 {
            @inline(__always)
            func value(_ shift: UInt64) -> Int { Int(truncatingIfNeeded: two &>> shift & 0xFF) }
            let low = unsafe red[value(0)] &+ green[value(8)] &+ blue[value(16)]
            let high = unsafe red[value(32)] &+ green[value(40)] &+ blue[value(48)]
            var light = SIMD8(lowHalf: low, highHalf: high)
            light = light.replacing(with: all, where: light .> all)
            light = light.replacing(with: none, where: light .< none)
            // Unsafe: the bits of one vector as another's. Safe: both are 16 bytes, of which every pattern is valid.
            let words = unsafe unsafeBitCast(SIMD8<UInt16>(truncatingIfNeeded: light &>> SIMD8(repeating: 8)), to: SIMD2<UInt64>.self)
            @inline(__always)
            func samples(_ light: UInt64) -> UInt64 {
                let one = unsafe UInt64(first[Int(truncatingIfNeeded: light & 0xFFFF)])
                let two = unsafe UInt64(second[Int(truncatingIfNeeded: light &>> 16 & 0xFFFF)])
                let three = unsafe UInt64(third[Int(truncatingIfNeeded: light &>> 32 & 0xFFFF)])
                return one | two &<< 8 | three &<< 16
            }
            return two & 0xFF00_0000_FF00_0000 | samples(words[0]) | samples(words[1]) &<< 32
        }
        guard count > 0 else { return }
        var last = unsafe UInt64(source.loadUnaligned(as: UInt32.self).littleEndian) &* 0x1_0000_0001
        var made = converted(last)
        var pixel = 0
        while pixel &+ 2 <= count {
            let two = unsafe source.loadUnaligned(fromByteOffset: pixel &* 4, as: UInt64.self).littleEndian
            if two != last {
                made = converted(two)
                last = two
            }
            unsafe target.storeBytes(of: made.littleEndian, toByteOffset: pixel &* 4, as: UInt64.self)
            pixel &+= 2
        }
        if pixel < count {
            let one = unsafe UInt64(source.loadUnaligned(fromByteOffset: pixel &* 4, as: UInt32.self).littleEndian)
            unsafe target.storeBytes(of: UInt32(truncatingIfNeeded: converted(one)).littleEndian, toByteOffset: pixel &* 4, as: UInt32.self)
        }
    }

    /// To words or half floats: `target` is other memory than `source`.
    @inline(never)
    private func bytesToMore<Target: LightOutput>(_ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ count: Int, _ output: Target) {
        // Unsafe and safe as the type says, all of it.
        let red = unsafe (base + Tables.contributions).assumingMemoryBound(to: SIMD4<Float>.self)
        let (green, blue) = unsafe (red + 256, red + 512)
        for pixel in 0..<count {
            let color = unsafe source.loadUnaligned(fromByteOffset: pixel &* 4, as: UInt32.self).littleEndian
            @inline(__always)
            func value(_ shift: UInt32) -> Int { Int(truncatingIfNeeded: color &>> shift & 0xFF) }
            let light = unsafe red[value(0)] + green[value(8)] + blue[value(16)]
            unsafe output.store(light, alpha: UInt64(color &>> 24) &* 257, to: target, pixel)
        }
    }

    // MARK: From 16 bits

    /// Converts pixels of four words, red first, in the machine's byte order. `target` may be `source`.
    func convertWords(_ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int) {
        // Unsafe and safe as the type says, all of it.
        let curves = unsafe CurveInput(lines(Tables.wordLight, 0), matrix)
        let powers = unsafe lines(Tables.powers, 0)
        switch output {
        case .bytes:
            let output = unsafe ByteOutput((base + Tables.byteSamples).assumingMemoryBound(to: UInt8.self), sampleStep)
            if kind == .lookup, let lookup {
                unsafe Self.wordsToAny(source, target, count, LookupInput(curves, lookup), output)
            } else {
                unsafe Self.wordsToAny(source, target, count, curves, output)
            }
        case .words:
            let output = unsafe WordOutput(lines(Tables.wordSamples, 0), targetLuminance == nil ? nil : lines(Tables.targetPowers, 0), targetLuminance)
            if kind == .hlg {
                unsafe Self.wordsToAny(source, target, count, SceneInput(curves, powers, luminance), output)
            } else if kind == .lookup, let lookup {
                unsafe Self.wordsToAny(source, target, count, LookupInput(curves, lookup), output)
            } else {
                unsafe Self.wordsToAny(source, target, count, curves, output)
            }
        case .halves:
            if kind == .hlg {
                unsafe Self.wordsToAny(source, target, count, SceneInput(curves, powers, luminance), HalfOutput())
            } else if kind == .lookup, let lookup {
                unsafe Self.wordsToAny(source, target, count, LookupInput(curves, lookup), HalfOutput())
            } else {
                unsafe Self.wordsToAny(source, target, count, curves, HalfOutput())
            }
        }
    }

    /// One pixel after the other, as each is a register of three channels: from words, by any way to light, to any output.
    @inline(never)
    private static func wordsToAny<Source: LightInput, Target: LightOutput>(
        _ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ count: Int, _ input: Source, _ output: Target
    ) {
        // Unsafe and safe as the type says, all of it.
        for pixel in 0..<count {
            let color = unsafe source.loadUnaligned(fromByteOffset: pixel &* 8, as: UInt64.self)
            unsafe output.store(input.light(color), alpha: color &>> 48, to: target, pixel)
        }
    }

    // MARK: Without colors

    /// Words as half floats, 65,535 as 1. `target` may be `source`.
    @inline(never)
    static func wordsToHalves(_ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int) {
        for pixel in 0..<count {
            // Unsafe and safe as the type says.
            let words = unsafe source.loadUnaligned(fromByteOffset: pixel &* 8, as: SIMD4<UInt16>.self)
            let halves = SIMD4<Float16>(SIMD4<Float>(words) * SIMD4(repeating: 1 / 65535))
            unsafe target.storeBytes(of: halves, toByteOffset: pixel &* 8, as: SIMD4<Float16>.self)
        }
    }
}

// MARK: - Light from words

private typealias Lines = UnsafePointer<SIMD2<Float>>

/// A way from a pixel's words to the output's light, in the output's order and scale; the fourth lane is anything.
private protocol LightInput {
    func light(_ color: UInt64) -> SIMD4<Float>
}

/// Three lines' values, each at a place of its own.
///
/// Unsafe: addresses, valid for a table's entry.
@inline(__always)
private func values(_ red: Lines, _ green: Lines, _ blue: Lines, at places: SIMD4<Float>) -> SIMD4<Float> {
    let (r, g, b) = unsafe (red.pointee, green.pointee, blue.pointee)
    let low = SIMD4(lowHalf: r, highHalf: b)
    let high = SIMD4(lowHalf: g, highHalf: .zero)
    let starts = SIMD4(low.x, high.x, low.z, high.z)
    let slopes = SIMD4(low.y, high.y, low.w, high.w)
    return starts.addingProduct(slopes, places)
}

/// A curve for each channel, and a matrix.
@safe
private struct CurveInput: LightInput {
    let red, green, blue: Lines
    let matrix: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)

    init(_ lines: Lines, _ matrix: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)) {
        let count = ColorConversion.Tables.lineCount
        unsafe (red, green, blue) = (lines, lines + count, lines + 2 &* count)
        self.matrix = matrix
    }

    /// The channels' own light.
    @inline(__always)
    func channels(_ color: UInt64) -> SIMD4<Float> {
        @inline(__always)
        func line(_ shift: UInt64) -> Int { Int(truncatingIfNeeded: color &>> shift & 0xFFF) }
        // Unsafe: the bits of a word as a vector's. Safe: both are 8 bytes, of which every pattern is valid.
        let words = unsafe unsafeBitCast(color, to: SIMD4<UInt16>.self)
        // Unsafe: entries by 12 bits of an index. Safe: the tables have 4,096.
        return unsafe values(red + line(4), green + line(20), blue + line(36), at: SIMD4<Float>(words))
    }

    @inline(__always)
    func converted(_ light: SIMD4<Float>) -> SIMD4<Float> {
        (matrix.0 * SIMD4(repeating: light.x)).addingProduct(matrix.1, SIMD4(repeating: light.y)).addingProduct(matrix.2, SIMD4(repeating: light.z))
    }

    @inline(__always)
    func light(_ color: UInt64) -> SIMD4<Float> { converted(channels(color)) }
}

/// Light between the least and the most that tables by its bits have.
@inline(__always)
private func inRange(_ light: SIMD4<Float>) -> SIMD4<Float> {
    let (least, most) = (SIMD4(repeating: ColorKernels.leastLight), SIMD4(repeating: ColorKernels.mostLight))
    let above = light.replacing(with: least, where: light .< least)
    return above.replacing(with: most, where: above .> most)
}

/// The line for a light in range, by its exponent and first seven bits.
@inline(__always)
private func line(_ light: Float) -> Int { (Int(truncatingIfNeeded: light.bitPattern &>> 16) &- ColorKernels.firstLine) & 0xFFF }

/// A power of a color's luminance.
///
/// Unsafe: `powers` is a table's address.
@inline(__always)
private func power(_ light: SIMD4<Float>, _ luminance: SIMD4<Float>, _ powers: Lines) -> Float {
    let sum = inRange(SIMD4(repeating: (light * luminance).sum())).x
    // Unsafe: an entry by 12 bits of an index. Safe: the table has 4,096.
    let entry = unsafe powers[line(sum)]
    return entry.x + entry.y * sum
}

/// HLG: the scene's light, and what a display makes of it, brighter where all of it is.
@safe
private struct SceneInput: LightInput {
    let curves: CurveInput
    let powers: Lines
    let luminance: SIMD4<Float>

    init(_ curves: CurveInput, _ powers: Lines, _ luminance: SIMD4<Float>) {
        self.curves = curves
        unsafe self.powers = powers
        self.luminance = luminance
    }

    @inline(__always)
    func light(_ color: UInt64) -> SIMD4<Float> {
        let scene = curves.channels(color)
        return unsafe curves.converted(scene * SIMD4(repeating: power(scene, luminance, powers)))
    }
}

/// A profile's table of colors.
@safe
private struct LookupInput: LightInput {
    let curves: CurveInput
    let lookup: LookupKernel

    init(_ curves: CurveInput, _ lookup: LookupKernel) {
        self.curves = curves
        self.lookup = lookup
    }

    @inline(__always)
    func light(_ color: UInt64) -> SIMD4<Float> { curves.converted(lookup.connected(curves.channels(color))) }
}

/// From samples through a table of colors to XYZ.
///
/// Unsafe: addresses in the profile, which has the whole table and 8 bytes after it, and in the conversion's tables.
@safe
struct LookupKernel {
    private let grid: UnsafeRawPointer?
    private let isWide: Bool
    /// Points along each channel, less 1, and bytes from one to the next.
    private let steps: SIMD4<Float>
    private let strides: SIMD4<Int32>
    /// `steps`, and less by a 65,536th.
    private let lowSteps: SIMD4<Float>
    private let hasMiddle, hasLast: Bool
    private let middle, last: UnsafePointer<SIMD2<Float>>
    private let matrix: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
    private let offset: SIMD4<Float>
    private let connection: ColorLookup.Connection

    init(_ lookup: ColorLookup, _ profile: UnsafeRawPointer, base: UnsafeRawPointer) {
        func vector(_ value: SIMD3<Double>) -> SIMD4<Float> { SIMD4(Float(value.x), Float(value.y), Float(value.z), 0) }
        // Unsafe and safe as the type says.
        unsafe middle = (base + ColorConversion.Tables.middle).assumingMemoryBound(to: SIMD2<Float>.self)
        unsafe last = (base + ColorConversion.Tables.last).assumingMemoryBound(to: SIMD2<Float>.self)
        hasMiddle = lookup.matrix != .identity || lookup.offset != .zero || lookup.middle != .none
        hasLast = lookup.last != .none
        matrix = (vector(lookup.matrix.red), vector(lookup.matrix.green), vector(lookup.matrix.blue))
        offset = vector(lookup.offset)
        connection = lookup.connection
        guard let grid = lookup.grid else {
            unsafe grid = nil
            isWide = false
            (steps, strides, lowSteps) = (.zero, .zero, .zero)
            return
        }
        unsafe self.grid = profile + grid.offset
        isWide = grid.entryByteCount == 2
        steps = SIMD4(Float(grid.red - 1), Float(grid.green - 1), Float(grid.blue - 1), 0)
        lowSteps = steps * SIMD4(repeating: 0x1.FFFEp-1)
        let one = Int32(3 * grid.entryByteCount)
        strides = SIMD4(one * Int32(grid.green * grid.blue), one * Int32(grid.blue), one, 0)
    }

    @inline(__always)
    private static func inOne(_ value: SIMD4<Float>) -> SIMD4<Float> {
        let above = value.replacing(with: SIMD4<Float>.zero, where: value .< SIMD4<Float>.zero)
        return above.replacing(with: SIMD4(repeating: 1), where: above .> SIMD4(repeating: 1))
    }

    /// The whole numbers in some of 0 and more, or for whole ones the number before: both have the same value on lines that meet there. In a float this large the bits count by 1; half of them less rounds down.
    @inline(__always)
    private static func whole(_ value: SIMD4<Float>) -> (number: SIMD4<Float>, bits: SIMD4<UInt32>) {
        let large = SIMD4<Float>(repeating: 0x1.8p23)
        let sum = value - SIMD4(repeating: 0.5) + large
        // Unsafe: the bits of one vector as another's. Safe: both are 16 bytes, of which every pattern is valid.
        return unsafe (sum - large, unsafeBitCast(sum, to: SIMD4<UInt32>.self))
    }

    /// Curves of a table of lines, for numbers from 0 to 1.
    @inline(__always)
    private func curved(_ value: SIMD4<Float>, _ lines: UnsafePointer<SIMD2<Float>>) -> SIMD4<Float> {
        let value = Self.inOne(value)
        let count = ColorConversion.Tables.lineCount
        let line = Self.whole(value * SIMD4(repeating: 65535 / 16)).bits & SIMD4(repeating: 0xFFF)
        return unsafe values(
            lines + Int(truncatingIfNeeded: line.x), lines + count + Int(truncatingIfNeeded: line.y), lines + 2 &* count + Int(truncatingIfNeeded: line.z), at: value * SIMD4(repeating: 65535)
        )
    }

    /// Three numbers of the table, from 0 to 1.
    @inline(__always)
    private func entry(_ grid: UnsafeRawPointer, _ offset: Int32) -> SIMD4<Float> {
        if isWide {
            let words = unsafe (grid + Int(offset)).loadUnaligned(as: SIMD4<UInt16>.self)
            let swapped = words &<< SIMD4(repeating: 8) | words &>> SIMD4(repeating: 8)
            return SIMD4<Float>(swapped) * SIMD4(repeating: 1 / 65535)
        }
        return unsafe SIMD4<Float>((grid + Int(offset)).loadUnaligned(as: SIMD4<UInt8>.self)) * SIMD4(repeating: 1 / 255)
    }

    /// The table's color, from the four points of the tetrahedron around the place that has the grays on its longest edge.
    @inline(__always)
    private func looked(_ grid: UnsafeRawPointer, _ value: SIMD4<Float>) -> SIMD4<Float> {
        let value = Self.inOne(value)
        let place = value * steps
        // (From a place that's a bit too low, so that 1 is the last cell's end, not the next one's start, which isn't there. A cell's lines go on that bit beyond it.)
        let (number, bits) = Self.whole(value * lowSteps)
        let part = place - number
        let cell = SIMD4<Int32>(truncatingIfNeeded: bits & SIMD4(repeating: 0xFF)) &* strides
        let start = cell.x &+ cell.y &+ cell.z
        // Along the channel with the largest part first, and the least last. By masks: which it is, is anyone's guess for a branch.
        let (r, g, b) = (part.x, part.y, part.z)
        let (rg, rb, gb) = (r >= g ? -1 : 0 as Int32, r >= b ? -1 : 0 as Int32, g >= b ? -1 : 0 as Int32)
        let first = strides.x & rg & rb | strides.y & ~rg & gb | strides.z & ~rb & ~gb
        let final = strides.x & ~rg & ~rb | strides.y & rg & ~gb | strides.z & rb & gb
        let (larger, less) = (rg != 0 ? r : g, rg != 0 ? g : r)
        let (largest, middle, least) = (larger >= b ? larger : b, larger >= b ? (less >= b ? less : b) : larger, less >= b ? b : less)
        let end = start &+ strides.x &+ strides.y &+ strides.z
        let (one, two) = unsafe (entry(grid, start &+ first), entry(grid, end &- final))
        let (from, to) = unsafe (entry(grid, start), entry(grid, end))
        return from.addingProduct(one - from, SIMD4(repeating: largest)).addingProduct(two - one, SIMD4(repeating: middle))
            .addingProduct(to - two, SIMD4(repeating: least))
    }

    /// XYZ relative to D50 of a pixel after its first curves.
    @inline(__always)
    func connected(_ samples: SIMD4<Float>) -> SIMD4<Float> {
        // Unsafe and safe as the type says.
        var value = samples
        if let grid = unsafe grid { value = unsafe looked(grid, value) }
        if hasMiddle {
            let light = unsafe curved(value, middle)
            value = offset.addingProduct(matrix.0, SIMD4(repeating: light.x)).addingProduct(matrix.1, SIMD4(repeating: light.y))
                .addingProduct(matrix.2, SIMD4(repeating: light.z))
        }
        value = unsafe hasLast ? curved(value, last) : Self.inOne(value)
        switch connection {
        case .xyz: return value * SIMD4(repeating: 65535 / 32768)
        case .lab: return Self.xyz(value * SIMD4(100, 255, 255, 0) - SIMD4(0, 128, 128, 0))
        case .earlyLab: return Self.xyz(value * SIMD4(100 * 65535 / 65280, 65535 / 256, 65535 / 256, 0) - SIMD4(0, 128, 128, 0))
        }
    }

    @inline(__always)
    private static func xyz(_ lab: SIMD4<Float>) -> SIMD4<Float> {
        let y = (lab.x + 16) * (1 / 116)
        let roots = SIMD4(y + lab.y * (1 / 500), y, y - lab.z * (1 / 200), 0)
        let cubes = roots * roots * roots
        let lines = (roots - SIMD4(repeating: 16 / 116)) * SIMD4(repeating: 108 / 841)
        return cubes.replacing(with: lines, where: roots .<= SIMD4(repeating: 6 / 29)) * SIMD4(0.9642, 1, 0.8249, 0)
    }
}

// MARK: - Light to pixels

/// Where a pixel's light goes. Its alpha comes in 16 bits.
private protocol LightOutput {
    func store(_ light: SIMD4<Float>, alpha: UInt64, to target: UnsafeMutableRawPointer, _ pixel: Int)
}

/// Samples of 8 bits, from light in 1/65,535ths.
@safe
private struct ByteOutput: LightOutput {
    let samples: UnsafePointer<UInt8>
    let step: Int

    init(_ samples: UnsafePointer<UInt8>, _ step: Int) {
        unsafe self.samples = samples
        self.step = step
    }

    @inline(__always)
    func store(_ light: SIMD4<Float>, alpha: UInt64, to target: UnsafeMutableRawPointer, _ pixel: Int) {
        let most = SIMD4<Float>(repeating: 65535)
        var value = light.replacing(with: most, where: light .> most)
        value = value.replacing(with: SIMD4<Float>.zero, where: value .< SIMD4<Float>.zero)
        // To whole numbers by adding 2^23, whose last bits then are the number's.
        // Unsafe: the bits of one vector as another's, and entries by 16 bits. Safe: every pattern is valid; the tables have 65,536 entries each.
        let index = unsafe unsafeBitCast(value + SIMD4(repeating: 0x1p23), to: SIMD2<UInt64>.self)
        let one = unsafe UInt32(samples[Int(truncatingIfNeeded: index.x & 0xFFFF)])
        let two = unsafe UInt32(samples[Int(truncatingIfNeeded: index.x &>> 32 & 0xFFFF) &+ step])
        let three = unsafe UInt32(samples[Int(truncatingIfNeeded: index.y & 0xFFFF) &+ 2 &* step])
        let color = one | two &<< 8 | three &<< 16 | UInt32(truncatingIfNeeded: alpha &>> 8) &<< 24
        unsafe target.storeBytes(of: color.littleEndian, toByteOffset: pixel &* 4, as: UInt32.self)
    }
}

/// Samples of 16 bits, from light whose brightest is 1.
@safe
private struct WordOutput: LightOutput {
    let lines: Lines
    let powers: Lines?
    let luminance: SIMD4<Float>

    init(_ lines: Lines, _ powers: Lines?, _ luminance: SIMD4<Float>?) {
        unsafe self.lines = lines
        unsafe self.powers = powers
        self.luminance = luminance ?? .zero
    }

    @inline(__always)
    func store(_ light: SIMD4<Float>, alpha: UInt64, to target: UnsafeMutableRawPointer, _ pixel: Int) {
        var light = light
        if let powers = unsafe powers { light *= unsafe SIMD4(repeating: power(light, luminance, powers)) }
        let value = inRange(light)
        let count = ColorConversion.Tables.lineCount
        // Unsafe: entries by 12 bits of an index. Safe: the tables have 4,096 each.
        let samples = unsafe values(lines + line(value.x), lines + count + line(value.y), lines + 2 &* count + line(value.z), at: value)
        // Rounded by adding 2^23, as above: what a line has a little below 0 is 0 by that.
        let bits = unsafe unsafeBitCast(samples + SIMD4(repeating: 0x1p23), to: SIMD4<UInt32>.self)
        // Unsafe and safe as above.
        var words = unsafe unsafeBitCast(SIMD4<UInt16>(truncatingIfNeeded: bits), to: UInt64.self)
        words = words & 0xFFFF_FFFF_FFFF | alpha &<< 48
        unsafe target.storeBytes(of: words, toByteOffset: pixel &* 8, as: UInt64.self)
    }
}

/// Light itself, in half floats, alpha too.
private struct HalfOutput: LightOutput {
    @inline(__always)
    func store(_ light: SIMD4<Float>, alpha: UInt64, to target: UnsafeMutableRawPointer, _ pixel: Int) {
        var light = light
        light.w = Float(alpha) * (1 / 65535)
        // Unsafe and safe as `ColorKernels` says.
        unsafe target.storeBytes(of: SIMD4<Float16>(light), toByteOffset: pixel &* 8, as: SIMD4<Float16>.self)
    }
}
