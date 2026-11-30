import Benchmark
import BytesTestSupport
import Disk
import Foundation
import Native7z
import System

/// The fixtures (`TestData/native7z-formats`, `Tools/test-data fetch native7z-formats`) and where extractions go.
enum Fixtures {
    static let output = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "Native7zBenchmarks.noindex")

    static func path(_ name: String) throws -> FilePath {
        try FilePath(TestData.file(set: "native7z-formats", name: name).path(percentEncoded: false))
    }

    static func removeOutput() {
        guard FileManager.default.fileExists(atPath: output.path) else { return }
        if (try? FileManager.default.removeItem(at: output)) != nil { return }
        _ = try? ExternalTool.run("/bin/chmod", ["-R", "u+w", output.path])
        try? FileManager.default.removeItem(at: output)
    }
}

// The benchmark tool launches this executable once to list the benchmarks and again for each one it runs, so
// registration does no work: archives are opened in each benchmark's body, before `startMeasurement()`.
let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = .init(
        metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .peakMemoryResident],
        warmupIterations: 1,
        scalingFactor: .one,
        maxDuration: .seconds(2),
        maxIterations: 20
    )

    // MARK: Headers

    // Opening: the signature header, the encoded header decoded (LZMA), the folders and files parsed.
    for count in [1000, 4000] {
        Benchmark("Open-\(count)files") { benchmark in
            let path = try Fixtures.path("bench-\(count)-solid-on.7z")
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                try blackHole(SevenZipArchive(path: path))
            }
        }
    }

    // MARK: Extraction

    // 1,000 and 4,000 files of 1–3 KB, each folder a file (decoded by the writers) or one solid folder (decoded by a
    // folder worker, the writers reading its chunks): mallocs that grow with the entries show as a difference between
    // the two counts. Each iteration extracts into its own directory, removed in the teardown. Thresholds:
    // `Thresholds/Native7zBenchmarks.Extract-*`.
    for solid in ["on", "off"] {
        for count in [1000, 4000] {
            Benchmark(
                // No spaces: these rows have malloc thresholds (package-benchmark#373).
                "Extract-solid-\(solid)-\(count)files",
                configuration: .init(
                    metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
                    warmupIterations: 1,
                    maxDuration: .seconds(3),
                    maxIterations: 10,
                    // Counts vary by a few between processes (the cooperative pool's threads): a malloc per entry is
                    // 1,000 or 4,000 past this.
                    thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 8])],
                    setup: { Fixtures.removeOutput() },
                    teardown: { Fixtures.removeOutput() }
                )
            ) { benchmark in
                let archive = try SevenZipArchive(path: Fixtures.path("bench-\(count)-solid-\(solid).7z"))
                var options = SevenZipExtractionOptions()
                options.existingItems = .replace
                benchmark.startMeasurement()
                for iteration in benchmark.scaledIterations {
                    let target = Fixtures.output.appending(path: "extract-\(solid)-\(count)-\(iteration)-\(UUID().uuidString)")
                    try await blackHole(archive.extract(to: FilePath(target.path(percentEncoded: false)), options: options))
                }
            }
        }
    }

    // The sdk-shaped set's `7zz a -snl` archive (`Tools/test-data fetch sdk-shaped`; Writeups/Leftovers-Plan-2026-11-27.md):
    // a fixed part of the macOS SDK, 6,649 items (5,933 files, 91 MB, 151 symbolic links, 22 levels) in one solid LZMA2
    // folder. Threshold: `Thresholds/Native7zBenchmarks.Extract-sdk-shaped`.
    Benchmark(
        "Extract-sdk-shaped",
        configuration: .init(
            metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
            warmupIterations: 1,
            maxDuration: .seconds(10),
            maxIterations: 3,
            // 10,478–10,495 in one run's samples: a few dozen apart between processes.
            thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 32])],
            setup: { Fixtures.removeOutput() },
            teardown: { Fixtures.removeOutput() }
        )
    ) { benchmark in
        let archive = try SevenZipArchive(path: FilePath(TestData.file(set: "sdk-shaped", name: "sdk.7z").path(percentEncoded: false)))
        benchmark.startMeasurement()
        for iteration in benchmark.scaledIterations {
            let target = Fixtures.output.appending(path: "extract-sdk-\(iteration)-\(UUID().uuidString)")
            try await blackHole(archive.extract(to: FilePath(target.path(percentEncoded: false))))
        }
    }

    // MARK: Decoding

    // Each coder over the sample tree (5 MB: text, random, zeros), verified: decoded and every CRC checked, nothing
    // written. Throughput is the decoded bytes.
    for name in [
        "lzma2", "lzma2-nonsolid", "lzma", "ppmd", "bzip2", "deflate", "deflate64", "copy", "aes", "filter-bcj", "filter-bcj2",
        "filter-arm64", "filter-delta4", "lzma2-blocks",
    ] {
        Benchmark("Verify-\(name)", configuration: .init(metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .throughput])) { benchmark in
            let archive = try SevenZipArchive(path: Fixtures.path("\(name).7z"), password: name.hasPrefix("aes") ? "secret" : nil)
            // Checked once, outside the measurement.
            let failures = await archive.verify()
            precondition(failures.isEmpty, "\(name): \(failures)")
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                await blackHole(archive.verify())
            }
        }
    }
}
