import Benchmark
import BytesBenchmarking
import BytesTestSupport
import Disk
import Foundation
import NativeLha

/// The archives (`lha-samples`, and `lha-large`, whose rows are left out without it), and where extractions go.
enum Samples {
    static let output = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "NativeLhaBenchmarks.noindex")

    static func large(_ name: String) -> URL { TestData.directory(set: "lha-large").appending(path: "\(name).lzh") }
    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
    static func path(_ url: URL) -> FilePath { FilePath(url.path(percentEncoded: false)) }

    static func removeOutput() {
        guard exists(output) else { return }
        try? FileManager.default.removeItem(at: output)
    }

    /// An archive of `count` stored files of 5 bytes in 20 folders, written once per process: the same work an entry whatever
    /// the count, for what must not grow with it.
    static func stored(_ count: Int) throws -> FilePath {
        let url = output.appending(path: "stored-\(count).lzh")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        func le(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        var bytes: [UInt8] = []
        for index in 0..<count {
            let name = Array("f\(index)".utf8), folder = Array("d\(index % 20)".utf8) + [0xFF]
            let chain = le(name.count + 3, 2) + [1] + name + le(folder.count + 3, 2) + [2] + folder + [0, 0]
            // The CRC-16 of "hello".
            bytes += le(24 + chain.count, 2) + Array("-lh0-".utf8) + le(5, 4) + le(5, 4) + le(1_000_000_000, 4) + [0x20, 2] + le(0x34D2, 2)
            bytes += [UInt8(ascii: "U")] + chain + Array("hello".utf8)
        }
        try Data(bytes + [0]).write(to: url)
        return path(url)
    }
}

// The benchmark tool launches this executable once to list the benchmarks and again for each one it runs, so
// registration does no work: archives are opened in each benchmark's body, before `startMeasurement()`. Every row stops
// at 5 s. The codecs' own rows are BytesCompression's (CompressionBenchmarks, "LHA").
let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = .init(
        metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .peakMemoryResident], warmupIterations: 1, scalingFactor: .one,
        maxDuration: .seconds(2), maxIterations: 50
    )

    // Opening: the archive mapped, its headers read twice, two arrays made. Thresholds: the same mallocs for 200 entries and
    // for 2,000. Verifying: a pump a worker, nothing an entry. One worker, so that counts don't depend on who claims what.
    for count in [200, 2000] {
        Benchmark("Open-\(count)") { benchmark in
            let path = try Samples.stored(count)
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations { try blackHole(LhaArchive(path: path).entries.count) }
            benchmark.stopMeasurement()
            Samples.removeOutput()
        }
        Benchmark("Verify-\(count)") { benchmark in
            let archive = try LhaArchive(path: Samples.stored(count))
            var failures: [LhaFailure] = []
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations { failures = try await archive.verify(workers: 1) }
            benchmark.stopMeasurement()
            precondition(failures.isEmpty, "\(failures)")
            Samples.removeOutput()
        }
        // One writer, for counts that repeat but for how the planner and it interleave (the tolerances): the mallocs are the
        // extraction's, not the entries'.
        Benchmark(
            "Extract-\(count)-one-writer",
            configuration: .init(
                metrics: [.wallClock, .instructions, .mallocCountTotal, .syscalls], maxIterations: 10,
                thresholds: [.mallocCountTotal: .init(absolute: [.p90: 8]), .syscalls: .init(absolute: [.p90: 40])]
            )
        ) { benchmark in
            let archive = try LhaArchive(path: Samples.stored(count))
            var options = LhaExtractionOptions()
            options.disk.writers = 1
            var summary = LhaSummary()
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                summary = try await archive.extract(to: Samples.path(Samples.output.appending(path: UUID().uuidString)), options: options)
            }
            benchmark.stopMeasurement()
            precondition(summary.failures.isEmpty && summary.report.files == count, "\(summary.failures)")
            Samples.removeOutput()
        }
    }

    let rows = [("Silesia-lh5", "silesia-lh5"), ("Silesia-lh7", "silesia-lh7"), ("Silesia-lh1", "silesia-lh1"), ("2000-files", "small-lh5")]
    for (row, name) in rows where Samples.exists(Samples.large(name)) {
        for workers in [1, 32] {
            Benchmark("Verify-\(row)-\(workers == 1 ? "one-worker" : "all-cores")", configuration: .init(maxIterations: 10)) { benchmark in
                let archive = try LhaArchive(path: Samples.path(Samples.large(name)))
                var failures: [LhaFailure] = []
                benchmark.startMeasurement()
                for _ in benchmark.scaledIterations { failures = try await archive.verify(workers: workers) }
                benchmark.stopMeasurement()
                precondition(failures.isEmpty, "\(failures)")
            }
        }
        // Each iteration into a directory of its own, removed in the teardown. No malloc thresholds: Disk's writers'
        // interleaving moves the counts between runs.
        Benchmark(
            "Extract-\(row)",
            configuration: .init(
                metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls], maxIterations: 10,
                setup: { Samples.removeOutput() }, teardown: { Samples.removeOutput() }
            )
        ) { benchmark in
            let archive = try LhaArchive(path: Samples.path(Samples.large(name)))
            var summary = LhaSummary()
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                summary = try await archive.extract(to: Samples.path(Samples.output.appending(path: UUID().uuidString)))
            }
            benchmark.stopMeasurement()
            precondition(summary.failures.isEmpty, "\(summary.failures)")
        }
    }
    BenchmarkLimit.enforce()
}
