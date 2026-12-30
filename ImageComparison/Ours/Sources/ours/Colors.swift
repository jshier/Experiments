//
//  Colors.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesImage
import Darwin

extension Ours {
    /// Converts what `C/colors.c` does, with its arguments and lines: pixels in a PNG that's neither filtered nor compressed. What's told is a decoding into the target's space less one without
    /// a space. The pixels go to FILE.other, for `colors` to compare.
    static func colors(_ milliseconds: UInt64, _ source: String, _ target: String, _ files: ArraySlice<String>) throws {
        guard let source = contents(source), let target = contents(target) else {
            perror("a profile")
            exit(2)
        }
        let space = try ColorSpace(ICCProfile(target.span.bytes))
        for path in files {
            guard let pixels = contents(path) else {
                perror(path)
                exit(2)
            }
            let isDeep = path.hasSuffix(".rgba16")
            let size = isDeep ? 8 : 4
            let width = min(1024, pixels.count / size), height = pixels.count / size / width
            let file = stored(pixels, width: width, height: height, isDeep: isDeep, profile: source)
            var decoder = PNGDecoder(verifiesChecksums: false)
            var output = [UInt8](repeating: 0, count: width * height * 4)
            func decode(_ space: ColorSpace?) throws(BytesError) {
                var span = output.mutableSpan
                var bytes = span.mutableBytes
                try decoder.decode(file.span.bytes, as: .rgba8, in: space, into: &bytes)
            }
            try decode(space)
            // In turns, so that both meet the same machine.
            var best = (UInt64.max, UInt64.max), spent: UInt64 = 0, rounds: UInt64 = 0
            var counted = (UInt64(0), UInt64(0))
            repeat {
                let before = counts()
                let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                try decode(nil)
                let middle = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let between = counts()
                let again = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                try decode(space)
                let end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let after = counts()
                best = (min(best.0, middle - start), min(best.1, end - again))
                counted.0 &+= (after.instructions - between.instructions) &- (between.instructions - before.instructions)
                counted.1 &+= (after.cycles - between.cycles) &- (between.cycles - before.cycles)
                spent += end - start
                rounds += 1
            } while spent < milliseconds * 2_000_000
            print("BytesImage", path, 0, 0, width * height, best.1 - min(best.0, best.1), counted.0 / rounds, counted.1 / rounds, separator: "\t")
            guard let other = fopen(path + ".other", "wb") else {
                perror(path)
                exit(1)
            }
            fwrite(output, 1, output.count, other)
            fclose(other)
        }
    }

    private static func big(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }

    /// A zlib stream of stored blocks.
    private static func zlib(_ bytes: [UInt8]) -> [UInt8] {
        var result: [UInt8] = [0x78, 1]
        for start in stride(from: 0, to: bytes.count, by: 65535) {
            let count = min(65535, bytes.count - start)
            result += [start + count == bytes.count ? 1 : 0] + big(count, 2).reversed() + big(~count, 2).reversed()
            result += bytes[start..<(start + count)]
        }
        return result + big(Int(Adler32.checksum(bytes.span.bytes)), 4)
    }

    private static func stored(_ pixels: [UInt8], width: Int, height: Int, isDeep: Bool, profile: [UInt8]) -> [UInt8] {
        func chunk(_ type: String, _ contents: [UInt8]) -> [UInt8] {
            let body = Array(type.utf8) + contents
            return big(contents.count, 4) + body + big(Int(CRC32.checksum(body.span.bytes)), 4)
        }
        let row = width * (isDeep ? 8 : 4)
        var rows: [UInt8] = []
        rows.reserveCapacity((row + 1) * height)
        for y in 0..<height {
            rows.append(0)
            if isDeep {
                for at in stride(from: y * row, to: (y + 1) * row, by: 2) { rows += [pixels[at + 1], pixels[at]] }
            } else {
                rows += pixels[(y * row)..<((y + 1) * row)]
            }
        }
        return [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + chunk("IHDR", big(width, 4) + big(height, 4) + [isDeep ? 16 : 8, 6, 0, 0, 0])
            + chunk("iCCP", [65, 0, 0] + zlib(profile)) + chunk("IDAT", zlib(rows)) + chunk("IEND", [])
    }
}
