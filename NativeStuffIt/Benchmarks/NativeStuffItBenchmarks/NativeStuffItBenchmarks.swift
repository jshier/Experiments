import Benchmark
import BytesBenchmarking
import BytesTestSupport
import Disk
import Foundation
import NativeStuffIt

/// The samples (`Tools/test-data fetch stuffit-samples compactpro-archives`) and where extractions go.
enum Samples {
    /// 490 KB: 19 entries, most of the bytes in a few method-13 forks (an application's resource fork).
    static let application = "StuffItReader/OrgPlus1.0.sit"
    /// 143 KB: 208 entries, icons (small resource forks) in folders.
    static let icons = "archive.org-mg-icons/scooby_doo_icons.sit"
    /// 860 KB: StuffIt X, 54 entries, 33 files' forks in one solid Iron stream (2.58 MB): read once, not once per fork.
    static let solid = "archive.org-macgarden-sitx/iGlasses.sitx"

    /// 124 KB: Compact Pro, 82 entries in folders (small text files, some with both forks). In a set of its own.
    static let compactPro = "programming-thinkc405upd.sea"

    static let output = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "NativeStuffItBenchmarks.noindex")

    static func path(_ name: String) throws -> FilePath {
        try FilePath(TestData.file(set: name == compactPro ? "compactpro-archives" : "stuffit-samples", name: name).path(percentEncoded: false))
    }

    static func removeOutput() {
        guard FileManager.default.fileExists(atPath: output.path) else { return }
        try? FileManager.default.removeItem(at: output)
    }
}

// The benchmark tool launches this executable once to list the benchmarks and again for each one it runs, so
// registration does no work: archives are opened in each benchmark's body, before `startMeasurement()`. Every row stops
// at 5 s. The codec's own row (method 13, memory to memory) is BytesCompression's (CompressionBenchmarks).
let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = .init(
        metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .peakMemoryResident],
        warmupIterations: 1,
        scalingFactor: .one,
        maxDuration: .seconds(1),
        maxIterations: 100
    )
    let rows = [("application", Samples.application), ("icons", Samples.icons), ("solid", Samples.solid), ("compactpro", Samples.compactPro)]

    // MARK: Opening

    // The archive mapped, its headers checked (CRC-16 each) and cataloged. Thresholds (`Thresholds/…Open-*`): a few
    // mallocs (the catalog's array), not one per entry.
    for (row, name) in rows {
        Benchmark("Open-\(row)") { benchmark in
            let path = try Samples.path(name)
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                let archive = try StuffItArchive(path: path)
                blackHole(archive.entries.count)
                archive.close()
            }
        }
    }

    // MARK: Verifying

    // Every fork decoded and its CRC checked, nothing written: one reader (a decoder and a 1 MiB buffer) for the run.
    // Thresholds (`Thresholds/…Verify-*`): the reader's mallocs, not one per fork. One worker, so that counts don't depend on who
    // claims what; the parallel row's threshold allows for that (a worker is its task and a reader).
    for (row, name, workers) in rows.map({ ($0, $1, 1) }) + [("parallel", Samples.application, 8)] {
        Benchmark(
            "Verify-\(row)",
            configuration: .init(metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .peakMemoryResident, .throughput])
        ) { benchmark in
            let archive = try StuffItArchive(path: Samples.path(name))
            defer { archive.close() }
            var failures: [StuffItFailure] = []
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                failures = try await archive.verify(workers: workers)
            }
            benchmark.stopMeasurement()
            precondition(failures.isEmpty, "\(name): \(failures)")
        }
    }

    // MARK: Extraction

    // Every file written with its forks and Finder information, the writers decoding (a reader each, made once). Each
    // iteration extracts into its own directory, removed in the teardown. No malloc thresholds: Disk's writers'
    // interleaving moves the counts between runs.
    for (row, name) in rows {
        Benchmark(
            "Extract-\(row)",
            configuration: .init(
                metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
                maxIterations: 20,
                setup: { Samples.removeOutput() },
                teardown: { Samples.removeOutput() }
            )
        ) { benchmark in
            let archive = try StuffItArchive(path: Samples.path(name))
            defer { archive.close() }
            var options = StuffItExtractionOptions()
            options.existingItems = .replace
            var summary = StuffItSummary()
            benchmark.startMeasurement()
            for iteration in benchmark.scaledIterations {
                let target = Samples.output.appending(path: "extract-\(row)-\(iteration)")
                summary = try await archive.extract(to: FilePath(target.path(percentEncoded: false)), options: options)
            }
            benchmark.stopMeasurement()
            precondition(summary.failures.isEmpty, "\(name): \(summary.failures)")
        }
    }

    // MARK: Contents

    // `readContents` on the largest sample (the solid StuffIt X one): its last fork with bytes (the stream decoded up to
    // it, the forks before it dropped), and every fork (the stream decoded once). Pieces are counted, not kept.
    for (row, late) in [("late", true), ("all", false)] {
        Benchmark(
            "Contents-solid-\(row)",
            configuration: .init(metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .peakMemoryResident], maxIterations: 20)
        ) { benchmark in
            let archive = try StuffItArchive(path: Samples.path(Samples.solid))
            defer { archive.close() }
            let entries = archive.entries
            var selection: [StuffItForkSelection] = entries.indices.flatMap { [($0, StuffItFork.Kind.resource), ($0, .data)] }
            if late, let last = entries.last(where: { ($0.dataFork?.size ?? 0) > 0 }) { selection = [(last.index, .data)] }
            var given = 0
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                given = 0
                _ = try archive.readContents(
                    of: selection, begin: { _, _ in .continue }, piece: { piece in
                        given += piece.byteCount
                        return .continue
                    }, end: { _, _, _ in .continue }
                )
            }
            benchmark.stopMeasurement()
            precondition(given > 0, "nothing read")
        }
    }
    BenchmarkLimit.enforce()
}
