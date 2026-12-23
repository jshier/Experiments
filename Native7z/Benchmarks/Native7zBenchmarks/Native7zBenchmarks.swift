import Benchmark
import BytesAsync
import BytesBenchmarking
import BytesTestSupport
import Disk
import Foundation
import Native7z

/// The fixtures (`TestData/native7z-formats`, `Tools/test-data fetch native7z-formats`) and where extractions go.
/// The cores the malloc-counted rows size their workers for: this Mac's, or a fixed 8 performance and 2 efficiency ones.
/// Mallocs follow the workers, which follow the cores, so the fixed rows' thresholds hold on every Mac, and compare with
/// those taken on 2026-11-29 on a Mac with these cores. Only the worker counts are described: the hardware, the system,
/// and so the times are this Mac's.
enum CountedCores: CaseIterable {
    case current, eightAndTwo

    var suffix: String { self == .current ? "" : "-8P2E" }
    var resources: SystemResources {
        self == .current ? .current : SystemResources(
            coreLevels: [.init(.performance, count: 8, clusterCores: 4), .init(.efficiency, count: 2)], memory: 64 << 30
        )
    }

    /// The fixed rows are for their counts, not their times.
    func iterations(_ current: Int) -> Int { self == .current ? current : 3 }
}

enum Fixtures {
    static let output = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "Native7zBenchmarks.noindex")

    static func path(_ name: String) throws -> FilePath {
        try FilePath(TestData.file(set: "native7z-formats", name: name).path(percentEncoded: false))
    }

    /// An archive of 7-Zip's added coders (`Tools/test-data fetch native7z-zstd`).
    static func addedPath(_ name: String) throws -> FilePath {
        try FilePath(TestData.file(set: "native7z-zstd", name: name).path(percentEncoded: false))
    }

    /// The archive `name` as a set of volumes no page or chunk has the size of (`-v70001b`), without a file for each.
    static func split(_ name: String) throws -> SevenZipArchive {
        let path = try path(name), file = try MappedFile(path: path), size = 70_001
        let parts = stride(from: 0, to: file.count, by: size).map { MappedParts.Part(file: file, range: $0..<min($0 + size, file.count)) }
        return try SevenZipArchive(parts: MappedParts(parts), path: path)
    }

    /// A directory per iteration in `iterations`, under ``output`` (made before `startMeasurement()`: the names'
    /// strings aren't the extraction's).
    static func targets(_ prefix: String, _ iterations: Range<Int>) -> [FilePath] {
        let run = UUID().uuidString
        return iterations.map { FilePath(output.appending(path: "\(prefix)-\($0)-\(run)").path(percentEncoded: false)) }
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
        for (count, cores) in [1000, 4000].flatMap({ count in CountedCores.allCases.map { (count, $0) } }) {
            Benchmark(
                // No spaces: these rows have malloc thresholds (package-benchmark#373).
                "Extract-solid-\(solid)-\(count)files\(cores.suffix)",
                configuration: .init(
                    metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
                    warmupIterations: 1,
                    maxDuration: .seconds(3),
                    maxIterations: cores.iterations(10),
                    // Counts follow the workers and writers that start: one run's samples span 2–4 with an M3 Ultra's 24
                    // writers (2026-12-21; 40 on 2026-12-11).
                    thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 8])],
                    setup: { Fixtures.removeOutput() },
                    teardown: { Fixtures.removeOutput() }
                )
            ) { benchmark in
                let archive = try SevenZipArchive(path: Fixtures.path("bench-\(count)-solid-\(solid).7z"))
                var options = SevenZipExtractionOptions(resources: cores.resources)
                options.existingItems = .replace
                // Each iteration's own directory, named before the measurement.
                let targets = Fixtures.targets("extract-\(solid)-\(count)", benchmark.scaledIterations)
                benchmark.startMeasurement()
                for iteration in benchmark.scaledIterations {
                    try await blackHole(archive.extract(to: targets[iteration - benchmark.scaledIterations.lowerBound], options: options))
                }
            }
        }
    }

    // The same thousand files with 7-Zip-zstd's coders, solid; and the LZMA archives as sets of volumes: mallocs as many as
    // for one file, and a few for the volumes. Thresholds: as above.
    let others: [(row: String, open: @Sendable () throws -> SevenZipArchive)] = ["zstd", "brotli", "lz4"].map { coder in
        ("\(coder)-1000files", { try SevenZipArchive(path: Fixtures.addedPath("bench-1000-\(coder).7z")) })
    } + ["on", "off"].map { solid in
        ("split-solid-\(solid)-1000files", { try Fixtures.split("bench-1000-solid-\(solid).7z") })
    }
    for (row, open) in others {
        for cores in CountedCores.allCases {
            Benchmark(
                "Extract-\(row)\(cores.suffix)",
                configuration: .init(
                    metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
                    warmupIterations: 1,
                    maxDuration: .seconds(3),
                    maxIterations: cores.iterations(10),
                    thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 8])],
                    setup: { Fixtures.removeOutput() },
                    teardown: { Fixtures.removeOutput() }
                )
            ) { benchmark in
                let archive = try open()
                var options = SevenZipExtractionOptions(resources: cores.resources)
                options.existingItems = .replace
                let targets = Fixtures.targets("extract-\(row)", benchmark.scaledIterations)
                benchmark.startMeasurement()
                for iteration in benchmark.scaledIterations {
                    try await blackHole(archive.extract(to: targets[iteration - benchmark.scaledIterations.lowerBound], options: options))
                }
            }
        }
    }

    // The sdk-shaped set's `7zz a -snl` archive (`Tools/test-data fetch sdk-shaped`; LESSONS.md, "Names an archive
    // repeats, full and read-only volumes"): a fixed part of the macOS SDK, 6,649 items (5,933 files, 91 MB, 151
    // symbolic links, 22 levels) in one solid LZMA2 folder. Threshold: `Thresholds/Native7zBenchmarks.Extract-sdk-shaped`.
    Benchmark(
        "Extract-sdk-shaped",
        configuration: .init(
            metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
            warmupIterations: 1,
            maxDuration: .seconds(3),
            maxIterations: 3,
            // One run's samples span 5 on an M3 Ultra (2026-12-21; the p90 read 2,890–2,955 across runs on 2026-12-11).
            thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 16])],
            setup: { Fixtures.removeOutput() },
            teardown: { Fixtures.removeOutput() }
        )
    ) { benchmark in
        let archive = try SevenZipArchive(path: FilePath(TestData.file(set: "sdk-shaped", name: "sdk.7z").path(percentEncoded: false)))
        let targets = Fixtures.targets("extract-sdk", benchmark.scaledIterations)
        benchmark.startMeasurement()
        for iteration in benchmark.scaledIterations {
            try await blackHole(archive.extract(to: targets[iteration - benchmark.scaledIterations.lowerBound]))
        }
    }

    // MARK: Subsets

    // One file extracted (`SevenZipExtractionOptions.subset`): the last of 4,000 small files, a folder each (the others
    // not decoded: against `Extract-solid-off-4000files`) or one solid folder (decoded to its end, nothing else
    // written); the first and the last file of the SDK's solid folder (decoded up to it: against `Extract-sdk-shaped`).
    for (row, file, which) in [
        ("solid-off-4000files", "bench-4000-solid-off.7z", "last"), ("solid-on-4000files", "bench-4000-solid-on.7z", "last"),
        ("sdk-shaped", "", "first"), ("sdk-shaped", "", "last"),
    ] {
        Benchmark(
            "Extract-subset-\(which)-\(row)",
            configuration: .init(
                metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
                warmupIterations: 1,
                maxDuration: .seconds(3),
                maxIterations: 10,
                setup: { Fixtures.removeOutput() },
                teardown: { Fixtures.removeOutput() }
            )
        ) { benchmark in
            let path = file.isEmpty ? try FilePath(TestData.file(set: "sdk-shaped", name: "sdk.7z").path(percentEncoded: false)) : try Fixtures.path(file)
            let archive = try SevenZipArchive(path: path)
            let files = archive.entries.filter { $0.kind == .file && $0.size > 0 }.map(\.index)
            var options = SevenZipExtractionOptions()
            options.existingItems = .replace
            options.subset = EntrySubset(selected: [which == "first" ? files.first! : files.last!])
            let targets = Fixtures.targets("subset-\(which)-\(row)", benchmark.scaledIterations)
            var summary = SevenZipSummary()
            benchmark.startMeasurement()
            for iteration in benchmark.scaledIterations {
                summary = try await archive.extract(to: targets[iteration - benchmark.scaledIterations.lowerBound], options: options)
            }
            benchmark.stopMeasurement()
            precondition(summary.failures.isEmpty && summary.report.files == 1, "\(row): \(summary.failures)")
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
            let failures = try await archive.verify()
            precondition(failures.isEmpty, "\(name): \(failures)")
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                try await blackHole(archive.verify())
            }
        }
    }

    // 100 MB of text in one folder of each added coder, verified on one decoder and on every core (Zstandard is one frame:
    // one decoder either way): throughput of the decoded bytes, and no malloc per chunk.
    for coder in ["zstd", "brotli", "lz4"] {
        for decoders in [1, nil] {
            Benchmark(
                "Verify-large-\(coder)\(decoders == nil ? "" : "-1-decoder")",
                configuration: .init(metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .throughput], maxIterations: 5)
            ) { benchmark in
                let archive = try SevenZipArchive(path: Fixtures.addedPath("large-\(coder).7z"))
                var options = SevenZipExtractionOptions()
                options.maxDecoders = decoders
                benchmark.startMeasurement()
                for _ in benchmark.scaledIterations {
                    try await blackHole(archive.verify(options: options))
                }
            }
        }
    }

    // Opened and verified each iteration: the folders' key derived with the work (2^19 SHA-256 rounds). A folder per
    // file, the header plain: the workers starting together all need the one key (derived once, the others waiting).
    Benchmark("Verify-aes-data-nonsolid-open", configuration: .init(metrics: [.wallClock, .cpuTotal, .instructions, .throughput])) { benchmark in
        let path = try Fixtures.path("aes-data-nonsolid.7z")
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            let archive = try SevenZipArchive(path: path, password: "secret")
            try await blackHole(archive.verify())
        }
    }

    // One large LZMA folder no worker splits (`Tools/test-data fetch native7z-large`: 192 MiB of a VTK mesh, 16 MB
    // packed), verified: one decoder reading a long packed stream (warm: the file is in the cache after the first
    // iteration).
    Benchmark("Verify-large-lzma", configuration: .init(metrics: [.wallClock, .cpuTotal, .instructions, .throughput], maxIterations: 3)) { benchmark in
        let archive = try SevenZipArchive(path: FilePath(TestData.file(set: "native7z-large", name: "vtk.7z").path(percentEncoded: false)))
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            try await blackHole(archive.verify())
        }
    }

    // MARK: Contents

    // `readContents`: one small entry at the end of a solid folder (4,000 files of 1–3 KB, the folder decoded up to it,
    // the rest dropped), and every entry of it (the folder decoded once). Bodies that only count; a malloc per entry
    // shows as 4,000.
    for selection in ["last", "every"] {
        Benchmark(
            "Contents-\(selection)-entry-solid-4000files",
            configuration: .init(metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal], maxDuration: .seconds(2), maxIterations: 50)
        ) { benchmark in
            let archive = try SevenZipArchive(path: Fixtures.path("bench-4000-solid-on.7z"))
            let files = archive.entries.filter { $0.kind == .file && $0.size > 0 }.map(\.index)
            let indices = selection == "last" ? [files.last!] : files
            // Checked once, outside the measurement.
            var count = 0
            _ = try archive.readContents(at: indices, begin: { _ in .continue }, piece: { count += $0.byteCount
                return .continue
            }, end: { _, check in
                if case .checked = check {} else { preconditionFailure("\(check)") }
                return .continue
            })
            precondition(count > 0)
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                var bytes = 0
                try blackHole(archive.readContents(at: indices, begin: { _ in .continue }, piece: { bytes += $0.byteCount
                    return .continue
                }, end: { _, _ in .continue }))
                blackHole(bytes)
            }
        }
    }
    BenchmarkLimit.enforce()
}
