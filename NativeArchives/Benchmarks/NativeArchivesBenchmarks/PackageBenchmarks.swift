import Benchmark
import BytesBenchmarkCores
import BytesTestSupport
import Disk
import Foundation
import NativeArchives

/// Installer packages extracted (`Tools/test-data fetch installer-packages`; without it nothing is registered): one component, and a
/// product of 100 tiny ones, each an extraction of its own (`CompositeReading`), so what a part costs to set up is the difference
/// between them. Allocations are a part's, whatever it holds.
func packageBenchmarks() {
    let packages = TestData.directory(set: "installer-packages")
    let output = FileManager.default.temporaryDirectory.appending(path: "NativeArchivesBenchmarks-\(ProcessInfo.processInfo.processIdentifier).noindex")
    for name in ["gzip", "latest-12", "product-100"] {
        let path = packages.appending(path: "\(name).pkg")
        guard FileManager.default.fileExists(atPath: path.path) else { continue }
        Benchmark(
            // No spaces: these rows have malloc thresholds (package-benchmark#373).
            "Package-\(name)",
            configuration: .init(
                metrics: [.wallClock, .instructions, .cycles, .mallocCountTotal], warmupIterations: 1, scalingFactor: .one, maxDuration: .seconds(1), maxIterations: 10,
                thresholds: [.mallocCountTotal: BenchmarkThresholds(relative: [.p90: 2])],
                teardown: { try FileManager.default.removeItem(at: output) }
            )
        ) { (benchmark: Benchmark) async throws in
            let archive = try await Archive.open(at: FilePath(path.path))
            defer { archive.close() }
            // A machine of one core, one writer and one decoder: the counts then don't depend on the machine or on who wakes first.
            var options = ArchiveOptions(resources: MeasuredCores.one.resources)
            options.disk.writers = 1
            options.read.decodeThreads = 1
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                try await blackHole(archive.extract(to: FilePath(output.appending(path: UUID().uuidString).path), options: options))
            }
            benchmark.stopMeasurement()
        }
    }
}
