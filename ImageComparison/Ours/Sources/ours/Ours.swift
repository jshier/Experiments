//
//  Ours.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesImage
import Darwin

/// Instructions and cycles of the process so far.
func counts() -> (instructions: UInt64, cycles: UInt64) {
    var info = rusage_info_v4()
    _ = withUnsafeMutablePointer(to: &info) { address in
        address.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return (info.ri_instructions, info.ri_cycles)
}

/// How often an image is timed at least, whatever the budget: once without one (`C/measure.h`).
func leastRounds(_ budget: UInt64) -> UInt64 { budget == 0 ? 1 : 5 }

func contents(_ path: String) -> [UInt8]? {
    guard let file = fopen(path, "rb") else { return nil }
    defer { fclose(file) }
    fseek(file, 0, SEEK_END)
    let count = ftell(file)
    rewind(file)
    return [UInt8](unsafeUninitializedCapacity: count) { buffer, made in made = fread(buffer.baseAddress, 1, count, file) }
}

@main
enum Ours {
    static func main() throws {
        let arguments = CommandLine.arguments
        if arguments.count == 4, arguments[1] == "write" { return try write(arguments[2], to: arguments[3]) }
        if arguments.count == 4, arguments[1] == "pixels" { return try pixels(of: arguments[2], into: arguments[3]) }
        if arguments.count >= 4, arguments[1] == "encode", let budget = UInt64(arguments[2]) { return try encode(budget, arguments[3], arguments[4...]) }
        if arguments.count > 5, arguments[1] == "colors", let budget = UInt64(arguments[2]) { return try colors(budget, arguments[3], arguments[4], arguments[5...]) }
        guard arguments.count >= 4, let budget = UInt64(arguments[2]), let list = contents(arguments[3]) else {
            print("usage: ours rgba|native MILLISECONDS LIST [DECODER…]\n       ours write IMAGE OUTPUT\n       ours pixels LIST FOLDER\n       ours encode MILLISECONDS LIST [ENCODER…]\n       ours colors MILLISECONDS SOURCE.icc TARGET.icc FILE…")
            exit(2)
        }
        let decoders = [
            ("BytesImage", true, 1), ("BytesImage, unchecked", false, 1), ("BytesImage, 2 threads", true, 2), ("BytesImage, 4 threads", true, 4),
            ("BytesImage, 8 threads", true, 8),
        ]
        let format: PixelFormat = arguments[1] == "rgba" ? .rgba8 : .native
        for path in String(decoding: list, as: UTF8.self).split(separator: "\n").map(String.init) {
            guard let file = contents(path) else {
                perror(path)
                exit(2)
            }
            for (name, verifies, lanes) in decoders where arguments.count == 4 || arguments[4...].contains(name) {
                var decoder = PNGDecoder(verifiesChecksums: verifies, lanes: lanes)
                guard let info = try? PNGInfo(file.span.bytes) else { continue }
                let count = try info.byteCount(as: format)
                var pixels = [UInt8](repeating: 1, count: count)
                func decode() throws(BytesError) {
                    var span = pixels.mutableSpan
                    var bytes = span.mutableBytes
                    try decoder.decode(file.span.bytes, as: format, into: &bytes)
                }
                do {
                    try decode()
                } catch {
                    print("\(name): \(path): \(error)", to: &standardError)
                    continue
                }
                var best = UInt64.max
                var spent: UInt64 = 0
                var rounds: UInt64 = 0
                let before = counts()
                repeat {
                    let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    try decode()
                    let time = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start
                    best = min(best, time)
                    spent += time
                    rounds += 1
                } while spent < budget * 1_000_000 || rounds < leastRounds(budget)
                let after = counts()
                let sum = String(CRC32.checksum(pixels.span.bytes), radix: 16)
                print(
                    name, path, info.width, info.height, count, best, (after.instructions - before.instructions) / rounds,
                    (after.cycles - before.cycles) / rounds, String(repeating: "0", count: 8 - sum.count) + sum, separator: "\t"
                )
            }
        }
    }
}

extension Ours {
    /// Decodes an image to a file of its pixels, as the file has them.
    static func write(_ path: String, to output: String) throws {
        guard let file = contents(path), let target = fopen(output, "wb") else {
            perror(path)
            exit(1)
        }
        defer { fclose(target) }
        var decoder = PNGDecoder()
        let count = try PNGInfo(file.span.bytes).byteCount(as: .native)
        var pixels = [UInt8](repeating: 0, count: count)
        var span = pixels.mutableSpan
        var bytes = span.mutableBytes
        try decoder.decode(file.span.bytes, as: .native, into: &bytes)
        fwrite(pixels, 1, count, target)
    }
}

struct StandardError: TextOutputStream {
    mutating func write(_ string: String) { fputs(string, stderr) }
}

nonisolated(unsafe) var standardError = StandardError()
