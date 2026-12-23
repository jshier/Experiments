import Benchmark
import BytesBenchmarking
import BytesTestSupport
import Disk
import Foundation
import NativeRar

/// The corpora (`TestData/rar-corpora`, `Tools/test-data fetch rar-corpora`) and where extractions go.
enum Corpora {
    /// 189 MB holding 1.78 GB: one solid file (a VTK mesh), a 32 MiB dictionary.
    static let solid = "zenodo-rar5-solid/local3b_kf5_15_utm_vtk.rar"
    /// 7 volumes, 640 MB holding 2.66 GB: 6,714 files of ~396 KB and a folder, non-solid (a stream per file), a 512 KiB
    /// dictionary, CRC-32, 6 files split across volumes.
    static let volumes = "zenodo-rar5-multivolume/sg2.part01.rar"

    /// RAR 1.5–4.x: howfar (29,210 entries, LZ, 4 MiB dictionaries, a stream per file), MITgcm (LZ with filters), S3
    /// (3,922 small files, each a PPMd stream with a 25 MiB model).
    static let rar4: [(row: String, name: String)] = [
        ("howfar", "zenodo-rar4-howfar/howfar.rar"),
        ("MITgcm", "zenodo-rar4/MITgcm_c67k.rar"),
        ("S3", "zenodo-rar4-ppmd/S3.rar"),
    ]

    /// The `Allocations-` rows' tolerance around their thresholds (`Thresholds/`): a run's counts move by one or two (the
    /// runtime's and the cooperative pool's own), never with the entries.
    static let countTolerance: [BenchmarkMetric: BenchmarkThresholds] = [
        .mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 2]),
        .syscalls: BenchmarkThresholds(absolute: [.p90: 2]),
    ]

    static let output = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "NativeRarBenchmarks.noindex")

    static func path(_ name: String) throws -> FilePath {
        try FilePath(TestData.file(set: "rar-corpora", name: name).path(percentEncoded: false))
    }

    static func removeOutput() {
        guard FileManager.default.fileExists(atPath: output.path) else { return }
        if (try? FileManager.default.removeItem(at: output)) != nil { return }
        _ = try? ExternalTool.run("/bin/chmod", ["-R", "u+w", output.path])
        try? FileManager.default.removeItem(at: output)
    }
}

// The benchmark tool launches this executable once to list the benchmarks and again for each one it runs, so
// registration does no work: archives are opened in each benchmark's body, before `startMeasurement()`. Every row
// stops at 5 s (the corpora: 1–3 iterations). The codec rows (one stream memory to memory, a reused `RAR5Decoder`) are
// BytesCompression's (CompressionBenchmarks).
let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = .init(
        metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .peakMemoryResident],
        warmupIterations: 0,
        scalingFactor: .one,
        maxDuration: .seconds(3),
        maxIterations: 3
    )

    // MARK: Opening

    // Every volume found and mapped, the headers read, the entries listed (the multi-volume set from its third volume:
    // the first found by name first). Throughput isn't meaningful: instructions and mallocs per open. Thresholds
    // (`Thresholds/NativeRarBenchmarks.Open-*`): mallocs grow with the entries (names, pieces), not with anything else.
    for (row, name) in [("solid", Corpora.solid), ("7volumes", "zenodo-rar5-multivolume/sg2.part03.rar")] {
        Benchmark(
            "Open-\(row)",
            configuration: .init(
                maxDuration: .seconds(3),
                maxIterations: 20,
                thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 16])]
            )
        ) { benchmark in
            let path = try Corpora.path(name)
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                let archive = try RarArchive(path: path)
                blackHole(archive.entries.count)
                archive.close()
            }
        }
    }

    // MARK: Verifying

    // Every file decoded and its checksum checked, nothing written (`unrar t`): the solid file by one stream worker,
    // the multi-volume set's files in parallel (packed parts' checksums checked at each volume boundary). The solid
    // row's threshold (`Thresholds/NativeRarBenchmarks.Verify-solid`) is its point: 1.78 GB in 4 MiB chunks, mallocs
    // that don't grow with the chunks (or the blocks). The parallel rows' malloc counts vary by thousands between runs.
    for (row, name) in [("solid", Corpora.solid), ("7volumes", Corpora.volumes)] {
        Benchmark(
            "Verify-\(row)",
            configuration: .init(
                metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .peakMemoryResident, .throughput],
                maxDuration: .seconds(3),
                maxIterations: 2,
                thresholds: row == "solid" ? [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 4])] : nil
            )
        ) { benchmark in
            let archive = try RarArchive(path: Corpora.path(name))
            defer { archive.close() }
            var failures: [RarExtractionFailure] = []
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                failures = try await archive.verify()
            }
            benchmark.stopMeasurement()
            precondition(failures.isEmpty, "\(name): \(failures)")
        }
    }

    // MARK: Extraction

    // The solid file written as its stream worker decodes it (chunks to the writer), and the 6,714 files of the volume
    // set decoded by the writers in parallel (stored ones written from the mappings). Each iteration extracts into its
    // own directory, removed in the teardown.
    // No malloc thresholds: the writers' and workers' interleaving changes the counts by thousands between runs.
    for (row, name) in [("solid", Corpora.solid), ("7volumes", Corpora.volumes)] {
        Benchmark(
            "Extract-\(row)",
            configuration: .init(
                metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
                maxDuration: .seconds(3),
                maxIterations: 2,
                setup: { Corpora.removeOutput() },
                teardown: { Corpora.removeOutput() }
            )
        ) { benchmark in
            let archive = try RarArchive(path: Corpora.path(name))
            defer { archive.close() }
            var options = RarExtractionOptions()
            options.existingItems = .replace
            var summary = RarSummary()
            benchmark.startMeasurement()
            for iteration in benchmark.scaledIterations {
                let target = Corpora.output.appending(path: "extract-\(row)-\(iteration)-\(UUID().uuidString)")
                summary = try await archive.extract(to: FilePath(target.path(percentEncoded: false)), options: options)
            }
            benchmark.stopMeasurement()
            precondition(summary.failures.isEmpty, "\(name): \(summary.failures)")
        }
    }

    // MARK: Subsets

    // One file extracted (`RarExtractionOptions.subset`): the last of the volume set's 6,714 (a stream each: the others
    // not decoded; against `Extract-7volumes`), and the first and last file of RARLAB's solid RAR 2.9 installer (its
    // one stream decoded up to the file), with the whole installer for comparison.
    for (row, name, which) in [
        ("7volumes", Corpora.volumes, "last"), ("wrar420", "rarlab-sfx/wrar420.exe", "all"), ("wrar420", "rarlab-sfx/wrar420.exe", "first"),
        ("wrar420", "rarlab-sfx/wrar420.exe", "last"),
    ] {
        Benchmark(
            which == "all" ? "Extract-\(row)" : "Extract-subset-\(which)-\(row)",
            configuration: .init(
                metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
                maxDuration: .seconds(3),
                maxIterations: 10,
                setup: { Corpora.removeOutput() },
                teardown: { Corpora.removeOutput() }
            )
        ) { benchmark in
            let archive = try RarArchive(path: Corpora.path(name))
            defer { archive.close() }
            let files = archive.entries.filter { $0.kind == .file && ($0.size ?? 0) > 0 }.map(\.index)
            var options = RarExtractionOptions()
            options.existingItems = .replace
            if which != "all" { options.subset = EntrySubset(selected: [which == "first" ? files.first! : files.last!]) }
            var summary = RarSummary()
            benchmark.startMeasurement()
            for iteration in benchmark.scaledIterations {
                let target = Corpora.output.appending(path: "subset-\(which)-\(row)-\(iteration)-\(UUID().uuidString)")
                summary = try await archive.extract(to: FilePath(target.path(percentEncoded: false)), options: options)
            }
            benchmark.stopMeasurement()
            precondition(summary.failures.isEmpty && (which == "all" || summary.report.files == 1), "\(name): \(summary.failures)")
        }
    }

    // MARK: RAR 1.5–4.x

    // The RAR 1.5–4.x corpora opened, verified, and extracted, single-threaded (one decoder, one writer: the reference
    // tools' `unrar t -mt1`, `7zz t -mmt1`) and with the defaults.
    for (row, name) in Corpora.rar4 {
        Benchmark(
            "Open-\(row)",
            configuration: .init(maxDuration: .seconds(3), maxIterations: 20)
        ) { benchmark in
            let path = try Corpora.path(name)
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                let archive = try RarArchive(path: path)
                blackHole(archive.entries.count)
                archive.close()
            }
        }
        for threads in [1, 0] {
            let suffix = threads == 1 ? "-1thread" : ""
            Benchmark(
                "Verify-\(row)\(suffix)",
                configuration: .init(
                    metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .peakMemoryResident, .syscalls],
                    maxDuration: .seconds(3),
                    maxIterations: 3
                )
            ) { benchmark in
                let archive = try RarArchive(path: Corpora.path(name))
                defer { archive.close() }
                var options = RarExtractionOptions()
                if threads > 0 { options.maxDecoders = threads }
                var failures: [RarExtractionFailure] = []
                benchmark.startMeasurement()
                for _ in benchmark.scaledIterations {
                    failures = try await archive.verify(options: options)
                }
                benchmark.stopMeasurement()
                precondition(failures.isEmpty, "\(name): \(failures)")
            }
            Benchmark(
                "Extract-\(row)\(suffix)",
                configuration: .init(
                    metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
                    maxDuration: .seconds(3),
                    maxIterations: 2,
                    setup: { Corpora.removeOutput() },
                    teardown: { Corpora.removeOutput() }
                )
            ) { benchmark in
                let archive = try RarArchive(path: Corpora.path(name))
                defer { archive.close() }
                var options = RarExtractionOptions()
                options.existingItems = .replace
                if threads > 0 {
                    options.maxDecoders = threads
                    options.disk.writers = threads
                }
                var summary = RarSummary()
                benchmark.startMeasurement()
                for iteration in benchmark.scaledIterations {
                    let target = Corpora.output.appending(path: "extract-\(row)\(suffix)-\(iteration)-\(UUID().uuidString)")
                    summary = try await archive.extract(to: FilePath(target.path(percentEncoded: false)), options: options)
                }
                benchmark.stopMeasurement()
                precondition(summary.failures.isEmpty, "\(name): \(summary.failures)")
            }
        }
    }

    // MARK: Allocations

    // howfar's 29,210 entries opened, and verified by one decoder: mallocs and system calls that don't grow with the
    // entries (`Thresholds/NativeRarBenchmarks.Allocations-*`; the catalog's arrays are reserved from the headers'
    // counts, and a worker's reader and buffers are reused for every stream). Single-threaded: counts that don't
    // vary between runs.
    Benchmark(
        "Allocations-Open-howfar",
        configuration: .init(metrics: [.mallocCountTotal, .syscalls, .instructions], maxDuration: .seconds(3), maxIterations: 10, thresholds: Corpora.countTolerance)
    ) { benchmark in
        let path = try Corpora.path(Corpora.rar4[0].name)
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            let archive = try RarArchive(path: path)
            blackHole(archive.entries.count)
            archive.close()
        }
    }
    Benchmark(
        "Allocations-Verify-howfar-1thread",
        configuration: .init(metrics: [.mallocCountTotal, .syscalls, .instructions], maxDuration: .seconds(3), maxIterations: 3, thresholds: Corpora.countTolerance)
    ) { benchmark in
        let archive = try RarArchive(path: Corpora.path(Corpora.rar4[0].name))
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.maxDecoders = 1
        var failures: [RarExtractionFailure] = []
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            failures = try await archive.verify(options: options)
        }
        benchmark.stopMeasurement()
        precondition(failures.isEmpty, "howfar: \(failures)")
    }

    // MARK: Contents

    contentsBenchmarks()
    BenchmarkLimit.enforce()
}

/// The contents reads (`RarArchive.readContents`): one small file late in a solid stream (every file before it decoded
/// and dropped), and every file of the stream at once (decoded once). The largest multi-file solid stream in TestData
/// is the RAR samples' `sharpcompress/Rar5.solid.rar` (6 files, 101 KB): a large one needs a corpus made by `rar`.
/// Instructions and mallocs: the work is under a millisecond.
let contentsBenchmarks: @Sendable () -> Void = {
    for (row, last) in [("lastEntry", true), ("allEntries", false)] {
        Benchmark(
            "Contents-solid-\(row)",
            configuration: .init(metrics: [.wallClock, .instructions, .mallocCountTotal], maxDuration: .seconds(3), maxIterations: 100)
        ) { benchmark in
            let archive = try RarArchive(path: FilePath(TestData.file(set: "rar-samples", name: "sharpcompress/Rar5.solid.rar").path(percentEncoded: false)))
            defer { archive.close() }
            let files = archive.entries.filter { $0.kind == .file }.map(\.index)
            let indices = last ? [files[files.count - 1]] : files
            var given = 0
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                _ = try archive.readContents(at: indices, range: nil, verifies: true) { _ in
                    .continue
                } piece: { bytes in
                    given &+= bytes.byteCount
                    return .continue
                } end: { _, check in
                    if case .failed = check { given = -1 << 40 }
                    return .continue
                }
            }
            benchmark.stopMeasurement()
            precondition(given > 0, "Rar5.solid.rar: a file failed its check")
        }
    }
}
