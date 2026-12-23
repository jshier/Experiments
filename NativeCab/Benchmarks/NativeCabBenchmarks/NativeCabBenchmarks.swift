import Benchmark
import BytesAsync
import BytesBenchmarking
import BytesTestSupport
import CabinetTestArchives
import Disk
import Foundation
import NativeCab

/// The machine rows are measured for: this one, or a described one, whose workers and writers (and so its counts) are the same
/// everywhere.
enum CountedCores: CaseIterable {
    case current, eightAndTwo

    var suffix: String { self == .current ? "" : "-8P2E" }
    var resources: SystemResources {
        self == .current ? .current : SystemResources(
            coreLevels: [.init(.performance, count: 8, clusterCores: 4), .init(.efficiency, count: 2)], memory: 16 << 30
        )
    }

    /// The fixed rows are for their counts, not their times.
    func iterations(_ current: Int) -> Int { self == .current ? current : 3 }
}

/// Cabinets written by the tests' encoders into a temporary directory, each made when a benchmark first needs it, and one of
/// Microsoft's (`Tools/test-data fetch cabinet-packages cabinet-samples`).
enum Fixtures {
    static let root = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "NativeCabBenchmarks.noindex")
    static let output = root.appending(path: "output")
    static let sample = TestData.directory(set: "cabinet-samples").appending(path: "Aug2009_d3dcsx_42_x86.cab")
    static var hasSample: Bool { FileManager.default.fileExists(atPath: sample.path(percentEncoded: false)) }

    static func path(_ name: String) throws -> FilePath {
        if name == "sample" { return FilePath(sample.path(percentEncoded: false)) }
        let url = root.appending(path: "\(name).cab")
        if !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data(make(name).bytes()).write(to: url, options: .atomic)
        }
        return FilePath(url.path(percentEncoded: false))
    }

    static func make(_ name: String) -> TestCabinet {
        // `folders`, or `small-N`: what the `cabinet-large` set has too.
        name == "folders" ? .textFolders() : .smallFiles(Int(name.split(separator: "-")[1])!)
    }

    /// A directory for each of `iterations`, made paths before the measurement.
    static func targets(_ prefix: String, _ iterations: Range<Int>) -> [FilePath] {
        let run = UUID().uuidString
        return iterations.map { FilePath(output.appending(path: "\(prefix)-\($0)-\(run)").path(percentEncoded: false)) }
    }

    static func removeOutput() {
        try? FileManager.default.removeItem(at: output)
    }
}

// Registration does no work: cabinets are made and opened in each benchmark's body, before `startMeasurement()`. The codecs' own
// rows are BytesCompression's (CompressionBenchmarks: `LZX decode`, `Quantum decode`, `MSZIP decode`).
let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = .init(
        metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .peakMemoryResident],
        warmupIterations: 1, scalingFactor: .one, maxDuration: .seconds(1), maxIterations: 100
    )

    // Opening: the header, folders, and files read, one array of records. Thresholds: a few mallocs, whatever the count.
    for count in [1000, 10000] {
        Benchmark("Open-\(count)") { benchmark in
            let path = try Fixtures.path("small-\(count)")
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                try blackHole(CabinetArchive(path: path).entries.count)
            }
        }
    }

    // Verifying: every folder decoded, every block's checksum. Thresholds: a decoder and a buffer a worker.
    for name in (Fixtures.hasSample ? ["sample"] : []) + ["small-1000", "small-10000", "folders"] {
        Benchmark("Verify-\(name)", configuration: .init(maxDuration: .seconds(2), maxIterations: 50)) { benchmark in
            let archive = try CabinetArchive(path: Fixtures.path(name))
            var failures: [CabinetExtractionFailure] = []
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                failures = try await archive.verify()
            }
            benchmark.stopMeasurement()
            precondition(failures.isEmpty, "\(name): \(failures)")
        }
    }

    // Extraction, each iteration into its own directory. The two counts of small files: mallocs that grow with the files show as
    // a difference (Disk's own do, a little).
    for name in (Fixtures.hasSample ? ["sample"] : []) + ["small-1000", "small-10000", "folders"] {
        for cores in CountedCores.allCases {
            Benchmark(
                "Extract-\(name)\(cores.suffix)",
                configuration: .init(
                    metrics: [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal, .syscalls],
                    warmupIterations: 1, maxDuration: .seconds(3), maxIterations: cores.iterations(10),
                    // Counts follow the workers and writers that start.
                    thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 8])],
                    setup: { Fixtures.removeOutput() }, teardown: { Fixtures.removeOutput() }
                )
            ) { benchmark in
                let archive = try CabinetArchive(path: Fixtures.path(name))
                let options = CabinetExtractionOptions(resources: cores.resources)
                let targets = Fixtures.targets(name, benchmark.scaledIterations)
                benchmark.startMeasurement()
                for iteration in benchmark.scaledIterations {
                    try await blackHole(archive.extract(to: targets[iteration - benchmark.scaledIterations.lowerBound], options: options))
                }
            }
        }
    }
    BenchmarkLimit.enforce()
}
