//
//  PNGWriter.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesCompression

/// An image to write as a PNG in any way the format allows, and to compare a decoder's output with: samples as numbers, in no
/// hurry.
///
/// Written from the specification, a sample at a time, and sharing no code with the decoder.
public struct TestImage: Sendable {
    public var width: Int
    public var height: Int
    /// As in `IHDR`: 0 gray, 2 RGB, 3 palette, 4 gray and alpha, 6 RGBA.
    public var colorType: Int
    public var depth: Int
    /// All samples, row by row.
    public var samples: [UInt16]
    /// Red, green, blue of each color.
    public var palette: [[UInt8]] = []
    /// `tRNS`: alphas of the palette's colors, or a color's samples; empty for none.
    public var transparency: [UInt16] = []

    public var channels: Int { [1, 0, 3, 1, 2, 0, 4][colorType] }

    /// An image of random samples, some of them runs of the same or nearly the same, so that every predictor has ties and matches.
    public init(width: Int, height: Int, colorType: Int, depth: Int, using generator: inout some RandomNumberGenerator) {
        (self.width, self.height, self.colorType, self.depth) = (width, height, colorType, depth)
        samples = []
        let highest = depth == 16 ? 65535 : 1 << depth - 1
        let count = width * height * [1, 0, 3, 1, 2, 0, 4][colorType]
        samples.reserveCapacity(count)
        var word = generator.next()
        for index in 0..<count {
            if index % 8 == 0 { word = generator.next() }
            let bits = Int(truncatingIfNeeded: word >> UInt64(index % 8 * 8)) & 0xFF
            if bits < 96, index >= 4 {
                samples.append(samples[index - 4])
            } else if bits < 128, index >= 4 {
                samples.append(UInt16(min(Int(samples[index - 4]) + 1, highest)))
            } else {
                samples.append(UInt16(truncatingIfNeeded: (bits * 257) ^ (index * 40503)) & UInt16(highest))
            }
        }
        if colorType == 3 {
            palette = (0..<(1 << depth)).map { _ in [UInt8.random(in: 0...255, using: &generator), UInt8.random(in: 0...255, using: &generator), UInt8.random(in: 0...255, using: &generator)] }
        }
    }

    // MARK: What a decoder makes of it

    /// The pixels as 16-bit red, green, blue, and alpha, and whether they came from 16 bits.
    private func color(_ index: Int) -> (red: Int, green: Int, blue: Int, alpha: Int) {
        let at = index * channels
        let highest = depth == 16 ? 65535 : 1 << depth - 1
        func scaled(_ sample: UInt16) -> Int { Int(sample) * 65535 / highest }
        let own = Array(samples[at..<(at + channels)])
        let isKey = (colorType == 0 || colorType == 2) && !transparency.isEmpty && own == transparency.map { $0 & UInt16(highest) }
        switch colorType {
        case 0: return (scaled(own[0]), scaled(own[0]), scaled(own[0]), isKey ? 0 : 65535)
        case 2: return (scaled(own[0]), scaled(own[1]), scaled(own[2]), isKey ? 0 : 65535)
        case 3:
            let entry = Int(own[0])
            let color = entry < palette.count ? palette[entry] : [0, 0, 0]
            let alpha = entry < transparency.count && entry < palette.count ? Int(transparency[entry]) : 255
            return (Int(color[0]) * 257, Int(color[1]) * 257, Int(color[2]) * 257, alpha * 257)
        case 4: return (scaled(own[0]), scaled(own[0]), scaled(own[0]), scaled(own[1]))
        default: return (scaled(own[0]), scaled(own[1]), scaled(own[2]), scaled(own[3]))
        }
    }

    /// Red, green, blue, alpha, 16 bits each, little-endian.
    public var rgba16: [UInt8] {
        (0..<(width * height)).flatMap { index in
            let color = color(index)
            return [color.red, color.green, color.blue, color.alpha].flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] }
        }
    }

    /// Red, green, blue, alpha: the high bytes.
    public var rgba8: [UInt8] {
        (0..<(width * height)).flatMap { index in
            let color = color(index)
            return [UInt8(color.red >> 8), UInt8(color.green >> 8), UInt8(color.blue >> 8), UInt8(color.alpha >> 8)]
        }
    }

    /// Rows of packed samples, as in the file.
    public var native: [UInt8] {
        (0..<height).flatMap { y in packed((0..<width).map { (x: $0, y: y) }) }
    }

    /// Pixels packed into a row.
    private func packed(_ pixels: [(x: Int, y: Int)]) -> [UInt8] {
        var bytes: [UInt8] = []
        var bits = 0
        var current = 0
        for pixel in pixels {
            for channel in 0..<channels {
                let sample = Int(samples[(pixel.y * width + pixel.x) * channels + channel])
                if depth == 16 {
                    bytes += [UInt8(sample >> 8), UInt8(sample & 255)]
                } else {
                    current = current << depth | sample
                    bits += depth
                    if bits == 8 {
                        bytes.append(UInt8(current))
                        (current, bits) = (0, 0)
                    }
                }
            }
        }
        if bits > 0 { bytes.append(UInt8(current << (8 - bits))) }
        return bytes
    }

    // MARK: Writing

    /// The filtered rows, before compression: a filter byte and a row's bytes, pass by pass.
    ///
    /// - Parameter filter: The filter of each row, in the order they're written.
    public func filtered(isInterlaced: Bool = false, filter: (Int) -> UInt8) -> [UInt8] {
        let pixelBytes = max(channels * depth / 8, 1)
        var result: [UInt8] = []
        var row = 0
        for pass in 0..<(isInterlaced ? 7 : 1) {
            let (x0, y0, dx, dy) = isInterlaced
                ? [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)][pass] : (0, 0, 1, 1)
            let columns = Array(stride(from: x0, to: width, by: dx))
            guard !columns.isEmpty else { continue }
            var above: [UInt8] = []
            for y in stride(from: y0, to: height, by: dy) {
                let bytes = packed(columns.map { (x: $0, y: y) })
                if above.isEmpty { above = [UInt8](repeating: 0, count: bytes.count) }
                let kind = filter(row)
                result.append(kind)
                for index in bytes.indices {
                    let left = index >= pixelBytes ? Int(bytes[index - pixelBytes]) : 0
                    let corner = index >= pixelBytes ? Int(above[index - pixelBytes]) : 0
                    let up = Int(above[index])
                    let predicted: Int
                    switch kind {
                    case 1: predicted = left
                    case 2: predicted = up
                    case 3: predicted = (left + up) / 2
                    case 4:
                        let estimate = left + up - corner
                        let (a, b, c) = (abs(estimate - left), abs(estimate - up), abs(estimate - corner))
                        predicted = a <= b && a <= c ? left : b <= c ? up : corner
                    default: predicted = 0
                    }
                    result.append(bytes[index] &- UInt8(predicted))
                }
                above = bytes
                row += 1
            }
        }
        return result
    }

    /// The whole file.
    ///
    /// - Parameters:
    ///   - filter: As ``filtered(isInterlaced:filter:)``.
    ///   - imageData: The compressed data instead of the image's own.
    ///   - chunkSizes: The sizes of the `IDAT` chunks but for the last, which has the rest.
    ///   - extra: Chunks before the image data.
    public func file(
        isInterlaced: Bool = false, chunkSizes: [Int] = [], extra: [(String, [UInt8])] = [], imageData: [UInt8]? = nil, level: Int = 1,
        filter: (Int) -> UInt8 = { UInt8($0 % 5) }
    ) -> [UInt8] {
        var file: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        file += Self.chunk("IHDR", Self.word(width) + Self.word(height) + [UInt8(depth), UInt8(colorType), 0, 0, isInterlaced ? 1 : 0])
        if !palette.isEmpty { file += Self.chunk("PLTE", palette.flatMap(\.self)) }
        if !transparency.isEmpty {
            file += Self.chunk("tRNS", colorType == 3 ? transparency.map { UInt8($0) } : transparency.flatMap { [UInt8($0 >> 8), UInt8($0 & 255)] })
        }
        for (type, contents) in extra {
            file += Self.chunk(type, contents)
        }
        var data = imageData ?? Self.compressed(filtered(isInterlaced: isInterlaced, filter: filter), level: level)
        for size in chunkSizes where size <= data.count {
            file += Self.chunk("IDAT", Array(data.prefix(size)))
            data.removeFirst(size)
        }
        return file + Self.chunk("IDAT", data) + Self.chunk("IEND", [])
    }

    /// A zlib stream of `bytes`.
    public static func compressed(_ bytes: [UInt8], level: Int = 1) -> [UInt8] {
        var encoder = DeflateEncoder(format: .zlib, level: level)
        return [UInt8](unsafeUninitializedCapacity: bytes.count + bytes.count / 8 + 1024) { buffer, count in
            var output = OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(buffer), initializedCount: 0)
            do {
                try encoder.compressAll(bytes.span.bytes, into: &output)
            } catch {
                preconditionFailure("The test's own data doesn't compress: \(error)")
            }
            count = output.finalize(for: UnsafeMutableRawBufferPointer(buffer))
        }
    }

    /// How many bytes a zlib stream that may be cut off has: what a decoder can get out of it.
    public static func inflatedCount(_ stream: some Collection<UInt8>, atMost most: Int) -> Int { inflated(stream, byteCount: most).count }

    /// What a stream decompresses to, or its first bytes.
    public static func inflated(_ stream: some Collection<UInt8>, byteCount most: Int) -> [UInt8] {
        var decoder = DeflateDecoder(format: .zlib)
        let input = Array(stream)
        var output = [UInt8](repeating: 0, count: most)
        let count = output.withUnsafeMutableBytes { bytes in
            var room = OutputRawSpan(buffer: bytes, initializedCount: 0)
            let progress = try? decoder.decompress(input.span.bytes, into: &room)
            _ = room.finalize(for: bytes)
            return progress?.produced ?? 0
        }
        return Array(output.prefix(count))
    }

    /// A chunk with its length and checksum.
    public static func chunk(_ type: String, _ contents: [UInt8]) -> [UInt8] {
        let body = Array(type.utf8) + contents
        return word(contents.count) + body + word(Int(CRC32.checksum(body.span.bytes)))
    }

    static func word(_ value: Int) -> [UInt8] { [UInt8(value >> 24 & 255), UInt8(value >> 16 & 255), UInt8(value >> 8 & 255), UInt8(value & 255)] }
}
