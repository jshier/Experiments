import Benchmark
import Bytes
import BytesBenchmarking
import BytesImage
import BytesImageTestSupport
import BytesTestSupport
import Foundation

/// An image, a decoder that has decoded it once, and the memory it decodes to.
final class Fixture {
    let file: [UInt8]
    let format: PixelFormat
    var decoder: PNGDecoder
    var pixels: [UInt8]

    init(_ file: [UInt8], as format: PixelFormat, lanes: Int = 1) {
        self.file = file
        decoder = PNGDecoder(lanes: lanes)
        self.format = format
        do {
            pixels = try [UInt8](repeating: 0, count: PNGInfo(file.span.bytes).byteCount(as: format))
        } catch {
            preconditionFailure("Not a PNG: \(error)")
        }
    }

    /// Decodes the image; its rows.
    func decode() -> Int { Self.decode(file, as: format, with: &decoder, into: &pixels) }

    private static func decode(_ file: [UInt8], as format: PixelFormat, with decoder: inout PNGDecoder, into pixels: inout [UInt8]) -> Int {
        var span = pixels.mutableSpan
        var bytes = span.mutableBytes
        do {
            return try decoder.decode(file.span.bytes, as: format, into: &bytes).height
        } catch {
            preconditionFailure("\(error)")
        }
    }
}

/// Registers a decoding: setup makes the fixture and decodes once, which allocates what a decoder keeps.
///
/// Counts are gates (`Thresholds/`): no allocations, and instructions within half a percent. (The two system calls a
/// row counts are package-benchmark's own.)
private func register(_ name: String, _ fixture: Lazy<Fixture>) {
    let configuration = Benchmark.Configuration(
        metrics: [.wallClock, .instructions, .cycles, .mallocCountTotal, .syscalls],
        warmupIterations: 1,
        maxDuration: .milliseconds(300),
        maxIterations: 300,
        thresholds: [
            .instructions: .init(relative: [.p90: 0.5]), .mallocCountTotal: .init(absolute: [.p90: 0]),
        ]
    )
    Benchmark(name, configuration: configuration) { benchmark in
        let fixture = fixture.value
        for _ in benchmark.scaledIterations {
            blackHole(fixture.decode())
        }
    } setup: {
        let rows = fixture.value.decode()
        precondition(rows > 0)
    }
}

/// An image of noise in a file that doesn't compress it, so that its decoding is all filters and conversion (and a copy and two checksums).
private func noise(_ colorType: Int, _ depth: Int, isInterlaced: Bool = false, hasKey: Bool = false, filter: @escaping (Int) -> UInt8) -> [UInt8] {
    var generator = SplitMix64(seed: 1)
    var image = TestImage(width: 512, height: 512, colorType: colorType, depth: depth, using: &generator)
    image.transparency = hasKey ? Array(image.samples.prefix(image.channels)) : []
    return image.file(isInterlaced: isInterlaced, level: 0, filter: filter)
}

/// The images ImageComparison's suite has (`Tools/test-data fetch image-suite`), one of each kind: rows are missing without them.
private let suite = [
    ("icon_512", "actions-edit-cut"), ("icon_64", "apps-system-users"), ("photo_kodak", "kodim08"), ("photo_tecnick", "RGB_OR_1200x1200_044"),
    ("photo_wikipedia", "028"), ("pngimg", "christmas_wreath_PNG57"), ("screenshot_game", "Chasing_Aurora_screenshot_09_(Wii_U)"),
    ("screenshot_web", "duckduckgo.com"), ("textures_photo", "IMGP5498_seamless"), ("textures_pk", "pk_chinwall2e"),
    ("textures_pk01", "pk01_panel03b_add"), ("textures_pk02", "pk02_floor08b_N"), ("textures_plants", "plant_04"),
]

let benchmarks: @Sendable () -> Void = {
    // Each filter alone, then what encoders choose row by row, for each size of pixel with kernels of its own.
    let types = [("1_byte", 0, 8), ("3_bytes", 2, 8), ("4_bytes", 6, 8), ("8_bytes", 6, 16)]
    let filters: [(String, @Sendable (Int) -> UInt8)] = [
        ("None", { _ in 0 }), ("Sub", { _ in 1 }), ("Up", { _ in 2 }), ("Average", { _ in 3 }), ("Paeth", { _ in 4 }),
        ("Paeth_and_Up", { [4, 4, 2][$0 % 3] }), ("all", { UInt8($0 % 5) }),
    ]
    for (type, colorType, depth) in types {
        for (name, filter) in filters {
            register("Filter:\(name),\(type)", Lazy { Fixture(noise(colorType, depth, filter: filter), as: .native) })
        }
    }

    // Conversions, without filters.
    let conversions: [(String, Int, Int, PixelFormat)] = [
        ("Gray1_to_RGBA", 0, 1, .rgba8), ("Gray8_to_RGBA", 0, 8, .rgba8), ("Palette4_to_RGBA", 3, 4, .rgba8), ("Palette8_to_RGBA", 3, 8, .rgba8),
        ("Palette8_to_RGB", 3, 8, .rgb8), ("RGB_to_RGBA", 2, 8, .rgba8), ("RGBA_to_BGRA", 6, 8, .bgra8),
        ("RGBA_to_premultiplied_BGRA", 6, 8, .premultipliedBGRA8), ("RGB16_to_RGBA", 2, 16, .rgba8), ("RGBA16_to_RGBA", 6, 16, .rgba8),
        ("RGBA16_to_RGBA16", 6, 16, .rgba16), ("RGB_to_RGBA16", 2, 8, .rgba16),
    ]
    for (name, colorType, depth, format) in conversions {
        register("Convert:\(name)", Lazy { Fixture(noise(colorType, depth, filter: { _ in 0 }), as: format) })
    }
    register("Convert:RGB_with_key_to_RGBA", Lazy { Fixture(noise(2, 8, hasKey: true, filter: { _ in 0 }), as: .rgba8) })
    register("Convert:interlaced_RGBA", Lazy { Fixture(noise(6, 8, isInterlaced: true, filter: { _ in 0 }), as: .rgba8) })

    // Whole images, one of each kind of ImageComparison's.
    let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../TestData/image-suite").standardizedFileURL
    for (kind, name) in suite {
        let path = root.appending(path: "\(kind)/\(name).png").path
        guard FileManager.default.fileExists(atPath: path) else { continue }
        register("Image:\(kind)", Lazy { Fixture(FileManager.default.contents(atPath: path).map { [UInt8]($0) } ?? [], as: .rgba8) })
    }

    // On several threads: how many instructions they need together depends on who came first, so only allocations are gates.
    for (kind, name) in suite where kind == "photo_tecnick" || kind == "photo_wikipedia" {
        let path = root.appending(path: "\(kind)/\(name).png").path
        guard FileManager.default.fileExists(atPath: path) else { continue }
        for lanes in [2, 4, 8] {
            register("Threads:\(kind),\(lanes)", Lazy { Fixture(FileManager.default.contents(atPath: path).map { [UInt8]($0) } ?? [], as: .rgba8, lanes: lanes) })
        }
    }
    BenchmarkLimit.enforce()
}
