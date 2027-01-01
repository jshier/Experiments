//
//  Encode.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesImage
import Darwin

/// Pixels for the encoders: 8 bits, red, green, and blue, and alpha if there is any. A file of them has width, height, and channels as words of 32 bits, and the rows.
struct RawImage {
    let path: String
    let width: Int
    let height: Int
    let channels: Int
    let pixels: [UInt8]

    init?(_ path: String) {
        guard let bytes = contents(path), bytes.count > 12 else { return nil }
        func word(_ at: Int) -> Int { (0..<4).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) } }
        (self.path, width, height, channels) = (path, word(0), word(4), word(8))
        pixels = Array(bytes[12...])
        guard pixels.count == width * height * channels else { return nil }
    }
}

extension Ours {
    /// Decodes images to files of their pixels, named by their numbers in the list, kinds before them.
    static func pixels(of list: String, into folder: String) throws {
        guard let list = contents(list) else { throw BytesError.insufficientData }
        var decoder = PNGDecoder()
        for (index, path) in String(decoding: list, as: UTF8.self).split(separator: "\n").map(String.init).enumerated() {
            guard let file = contents(path) else { throw BytesError.insufficientData }
            let info = try PNGInfo(file.span.bytes)
            let channels = info.hasTransparency ? 4 : 3
            let format: PixelFormat = channels == 4 ? .rgba8 : .rgb8
            var pixels = try [UInt8](repeating: 0, count: info.byteCount(as: format))
            do {
                var span = pixels.mutableSpan
                var bytes = span.mutableBytes
                try decoder.decode(file.span.bytes, as: format, into: &bytes)
            }
            let kind = path.split(separator: "/").suffix(2).first ?? ""
            let number = String(index)
            guard let target = fopen("\(folder)/\(kind)@\(String(repeating: "0", count: 4 - number.count))\(number).raw", "wb") else { throw BytesError.insufficientCapacity }
            defer { fclose(target) }
            for word in [info.width, info.height, channels] { withUnsafeBytes(of: UInt32(word)) { _ = fwrite($0.baseAddress, 1, 4, target) } }
            fwrite(pixels, 1, pixels.count, target)
        }
    }

    /// Each setting over and over with each image. Lines: encoder, image, width, height, bytes of pixels, the best time in ns, instructions, cycles, the file's size, and whether it decodes to the same.
    static func encode(_ budget: UInt64, _ list: String, _ names: ArraySlice<String>) throws {
        let settings: [(String, PNGEncoder.Compression, PNGEncoder.Reductions)] = [("fastest", .fastest, []), ("fast", .fast, [])]
            + [1, 2, 4, 6, 7, 8, 9].map { ("\($0)", .level($0), []) } + [("fast, reduced", .fast, .all), ("6, reduced", .level(6), .all)]
        guard let list = contents(list) else { throw BytesError.insufficientData }
        var encoders: [(name: String, compression: PNGEncoder.Compression, reductions: PNGEncoder.Reductions, lanes: Int)] = []
        for lanes in [1, 8] {
            for (name, compression, reductions) in settings { encoders.append(("BytesImage \(name)" + (lanes > 1 ? ", \(lanes) threads" : ""), compression, reductions, lanes)) }
        }
        var decoder = PNGDecoder()
        for path in String(decoding: list, as: UTF8.self).split(separator: "\n").map(String.init) {
            guard let image = RawImage(path) else {
                perror(path)
                exit(2)
            }
            let layout: PixelLayout = image.channels == 4 ? .rgba8 : .rgb8
            for (name, compression, reductions, lanes) in encoders where names.isEmpty || names.contains(name) {
                var encoder = PNGEncoder(compression, reductions: reductions, lanes: lanes)
                var file = ByteBuffer(capacity: encoder.maximumByteCount(width: image.width, height: image.height, as: layout) ?? 0)
                func encode() throws(BytesError) {
                    file.removeAll()
                    try encoder.encode(image.pixels.span.bytes, width: image.width, height: image.height, as: layout, appendingTo: &file)
                }
                try encode()
                var decoded = [UInt8](repeating: 0, count: image.pixels.count)
                do {
                    var span = decoded.mutableSpan
                    var bytes = span.mutableBytes
                    try decoder.decode(file.unread, as: image.channels == 4 ? .rgba8 : .rgb8, into: &bytes)
                }
                var best = UInt64.max, spent: UInt64 = 0, rounds: UInt64 = 0
                let before = counts()
                repeat {
                    let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    try encode()
                    let time = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start
                    best = min(best, time)
                    spent += time
                    rounds += 1
                } while spent < budget * 1_000_000 || rounds < leastRounds(budget)
                let after = counts()
                print(
                    name, path, image.width, image.height, image.pixels.count, best, (after.instructions - before.instructions) / rounds, (after.cycles - before.cycles) / rounds,
                    file.unread.byteCount, decoded == image.pixels ? "ok" : "bad", separator: "\t"
                )
            }
        }
    }
}
