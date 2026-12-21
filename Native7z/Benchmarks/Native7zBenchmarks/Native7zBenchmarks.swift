import Benchmark
import BytesTestSupport
import Disk
import Foundation
import Native7z

/// The fixtures (`TestData/native7z-formats`, `Tools/test-data fetch native7z-formats`) and where extractions go.
enum Fixtures {
    static let output = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "Native7zBenchmarks.noindex")

    static func path(_ name: String) throws -> FilePath {
        try FilePath(TestData.file(set: "native7z-formats", name: name).path(percentEncoded: false))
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
        for count in [1000, 4000] {
            Benchmark(
                // No spaces: these rows have malloc thresholds (package-benchmark#373).
                "Extract-solid-\(solid)-\(count)files",
                configuration: .init(
                    metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
                    warmupIterations: 1,
                    maxDuration: .seconds(3),
                    maxIterations: 10,
                    // Counts follow the workers and writers that start: one run's samples span about 40 with an M3
                    // Ultra's 24 writers (2026-12-11 sweep). A malloc per entry is 1,000 or 4,000 past this.
                    thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 32])],
                    setup: { Fixtures.removeOutput() },
                    teardown: { Fixtures.removeOutput() }
                )
            ) { benchmark in
                let archive = try SevenZipArchive(path: Fixtures.path("bench-\(count)-solid-\(solid).7z"))
                var options = SevenZipExtractionOptions()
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

    // The sdk-shaped set's `7zz a -snl` archive (`Tools/test-data fetch sdk-shaped`; LESSONS.md, "Names an archive
    // repeats, full and read-only volumes"): a fixed part of the macOS SDK, 6,649 items (5,933 files, 91 MB, 151
    // symbolic links, 22 levels) in one solid LZMA2 folder. Threshold: `Thresholds/Native7zBenchmarks.Extract-sdk-shaped`.
    Benchmark(
        "Extract-sdk-shaped",
        configuration: .init(
            metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
            warmupIterations: 1,
            maxDuration: .seconds(5),
            maxIterations: 3,
            // The p90 read 2,890–2,955 in four runs on an M3 Ultra (2026-12-11 sweep); a malloc per item is 6,649 past
            // this.
            thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 64])],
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
}
