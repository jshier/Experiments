//
//  EncodeBenchmarks.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Benchmark
import Bytes
import BytesBenchmarkCores
import BytesBenchmarking
import BytesImage
import BytesImageAsync
import BytesTestSupport
import Foundation

/// Pixels, an encoder that has encoded them once, and room for the file.
final class EncodeFixture {
    let pixels: [UInt8]
    let width: Int
    let height: Int
    let layout: PixelLayout
    let space: ColorSpace?
    var encoder: PNGEncoder
    var file: ByteBuffer

    init(_ pixels: [UInt8], width: Int, height: Int, as layout: PixelLayout, in space: ColorSpace? = nil, with encoder: consuming PNGEncoder) {
        (self.pixels, self.width, self.height, self.layout, self.space) = (pixels, width, height, layout, space)
        file = ByteBuffer(capacity: encoder.maximumByteCount(width: width, height: height, as: layout) ?? 0)
        self.encoder = encoder
    }

    /// The pixels of a PNG.
    convenience init(_ path: String, with encoder: consuming PNGEncoder) {
        let file = FileManager.default.contents(atPath: path).map { [UInt8]($0) } ?? []
        do {
            let info = try PNGInfo(file.span.bytes)
            var pixels = try [UInt8](repeating: 0, count: info.byteCount(as: .rgba8))
            var decoder = PNGDecoder()
            var span = pixels.mutableSpan
            var bytes = span.mutableBytes
            try decoder.decode(file.span.bytes, into: &bytes)
            self.init(pixels, width: info.width, height: info.height, as: .rgba8, with: encoder)
        } catch {
            preconditionFailure("Not a PNG: \(error)")
        }
    }

    /// Encodes the image; the file's size.
    func encode() -> Int { Self.encode(pixels, width, height, as: layout, in: space, with: &encoder, into: &file) }

    private static func encode(
        _ pixels: [UInt8], _ width: Int, _ height: Int, as layout: PixelLayout, in space: ColorSpace?, with encoder: inout PNGEncoder, into file: inout ByteBuffer
    ) -> Int {
        file.removeAll()
        do throws(BytesError) {
            try encoder.encode(pixels.span.bytes, width: width, height: height, as: layout, in: space, appendingTo: &file)
        } catch {
            preconditionFailure("\(error)")
        }
        return file.unread.byteCount
    }
}

/// Registers an encoding: setup makes the fixture and encodes twice, which allocates what an encoder keeps.
private func register(_ name: String, _ fixture: Lazy<EncodeFixture>, cores: MeasuredCores = .one, isGated: Bool = true) {
    var thresholds: [BenchmarkMetric: BenchmarkThresholds] = [.mallocCountTotal: .init(absolute: [.p90: cores.tolerance(0, perCore: 2)])]
    // How many instructions threads need together depends on who came first.
    if isGated { thresholds[.instructions] = .init(relative: [.p90: 0.5]) }
    let configuration = Benchmark.Configuration(
        metrics: [.wallClock, .instructions, .cycles, .mallocCountTotal, .syscalls], warmupIterations: 1, maxDuration: .milliseconds(300), maxIterations: 300, thresholds: thresholds
    )
    Benchmark(name, configuration: configuration) { benchmark in
        let fixture = fixture.value
        for _ in benchmark.scaledIterations { blackHole(fixture.encode()) }
    } setup: {
        precondition(fixture.value.encode() == fixture.value.encode())
    }
}

/// 512 x 512 pixels: ramps with noise on them, and a third of the rows flat, so that there are literals and runs. Alphas are high.
private func drawing(_ layout: PixelLayout) -> [UInt8] {
    var generator = SplitMix64(seed: 2)
    let size = layout.bytesPerPixel, step = layout.depth == .sixteen ? 2 : 1
    var pixels = [UInt8](repeating: 0, count: 512 * 512 * size)
    for y in 0..<512 {
        for x in 0..<512 {
            let noise = y % 3 == 0 ? 0 : generator.next()
            for byte in 0..<size {
                let isAlpha = layout.channels.hasAlpha && byte >= size - step
                let value = y % 3 == 0 ? 90 + byte : (x + y * (byte / step + 1)) / 5 + Int(noise &>> UInt64(byte * 8) & 7)
                pixels[(y * 512 + x) * size + byte] = isAlpha ? UInt8(248 + value % 8) : UInt8(value % 240)
            }
        }
    }
    return pixels
}

/// The encoder's rows. `path` says where an image of ImageComparison's suite is, or `nil` if it isn't there.
func registerEncoding(_ path: @Sendable (String) -> String?) {
    @Sendable func fixture(_ layout: PixelLayout, in space: ColorSpace? = nil, _ encoder: @escaping @Sendable () -> PNGEncoder) -> Lazy<EncodeFixture> {
        Lazy { EncodeFixture(drawing(layout), width: 512, height: 512, as: layout, in: space, with: encoder()) }
    }
    // Each size of pixel, as it is; then the ways in which others are changed.
    let types: [(String, PixelLayout)] = [("1_byte", .gray8), ("3_bytes", .rgb8), ("4_bytes", .rgba8)]
    for (name, layout) in types {
        register("Encode:fastest,\(name)", fixture(layout) { PNGEncoder(.fastest) })
        register("Encode:fast,\(name)", fixture(layout) { PNGEncoder(.fast) })
    }
    for level in [1, 6, 9] { register("Encode:level_\(level),4_bytes", fixture(.rgba8) { PNGEncoder(.level(level)) }) }
    let layouts: [(String, PixelLayout)] = [("BGRA", .bgra8), ("premultiplied_BGRA", .premultipliedBGRA8), ("RGBA16", .rgba16), ("premultiplied_RGBA16", PixelLayout(.rgba, depth: .sixteen, isPremultiplied: true))]
    for (name, layout) in layouts { register("Encode:fastest,\(name)", fixture(layout) { PNGEncoder(.fastest) }) }
    register("Encode:fastest,all_reductions", fixture(.rgba8) { PNGEncoder(.fastest, reductions: .all) })
    if let space = try? ColorSpace(primaries: .adobeRGB, transfer: .table([0, 9000, 30000, 65535])) {
        register("Encode:fastest,ICC_profile", fixture(.rgba8, in: space) { PNGEncoder(.fastest) })
    }

    for (name, kind) in [("photo", "photo_tecnick"), ("page", "screenshot_web"), ("drawing", "pngimg")] {
        guard let path = path(kind) else { continue }
        for (setting, compression) in [("fastest", .fastest), ("fast", .fast), ("level_1", .level(1))] as [(String, PNGEncoder.Compression)] {
            register("Encode_image:\(name),\(setting)", Lazy { EncodeFixture(path, with: PNGEncoder(compression)) })
        }
    }
    // A lane for each performance core.
    guard let path = path("photo_tecnick") else { return }
    for cores in MeasuredCores.allCases {
        register("Encode_threads:photo,fast\(cores.suffix)", Lazy { EncodeFixture(path, with: PNGEncoder(resources: cores.resources, .fast)) }, cores: cores, isGated: cores == .one)
        register("Encode_threads:photo,level_1\(cores.suffix)", Lazy { EncodeFixture(path, with: PNGEncoder(resources: cores.resources, .level(1))) }, cores: cores, isGated: cores == .one)
    }
}
