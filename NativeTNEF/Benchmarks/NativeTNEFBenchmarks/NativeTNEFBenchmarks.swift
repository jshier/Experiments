import Benchmark
import BytesBenchmarking
import BytesTestSupport
import Disk
import Foundation
import NativeTNEF

/// Messages written once per process, and where extractions go.
enum Samples {
    static let output = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "NativeTNEFBenchmarks.noindex")

    static func path(_ url: URL) -> FilePath { FilePath(url.path(percentEncoded: false)) }

    static func removeOutput() {
        guard FileManager.default.fileExists(atPath: output.path(percentEncoded: false)) else { return }
        try? FileManager.default.removeItem(at: output)
    }

    /// `count` attachments of `size` bytes, each with a long name in its properties: the same work an attachment whatever
    /// the count, for what must not grow with it.
    static func message(_ count: Int, size: Int = 5) throws -> FilePath {
        let url = output.appending(path: "message-\(count)-\(size).dat")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        func le(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        var bytes: [UInt8] = [0x78, 0x9F, 0x3E, 0x22, 1, 0]
        func attribute(_ id: Int, _ data: [UInt8]) {
            bytes.append(2)
            bytes += le(id, 4) + le(data.count, 4) + data + le(data.reduce(0) { $0 + Int($1) }, 2)
        }
        let contents = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        for index in 0..<count {
            attribute(0x0006_9002, le(1, 2) + le(-1, 4) + le(0, 8))
            attribute(0x0006_800F, contents)
            var name: [UInt8] = []
            for unit in "attachment \(index).txt".utf16 { name += le(Int(unit), 2) }
            name += [0, 0]
            var list = le(1, 4)
            list += le(0x001F, 2) + le(0x3707, 2)
            list += le(1, 4) + le(name.count, 4)
            list += name
            list += le(0, (4 - name.count % 4) % 4)
            attribute(0x0006_9005, list)
        }
        try Data(bytes).write(to: url)
        return path(url)
    }
}

// The benchmark tool launches this executable once to list the benchmarks and again for each one it runs, so
// registration does no work. Every row stops at 5 s.
let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = .init(
        metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .peakMemoryResident], warmupIterations: 1, scalingFactor: .one,
        maxDuration: .seconds(2), maxIterations: 50
    )

    // Opening: the file mapped, its attributes walked twice, the arrays made. Thresholds: the same mallocs for 200
    // attachments and for 2,000. Verifying: a pump a worker, nothing an attachment.
    for count in [200, 2000] {
        Benchmark("Open-\(count)") { benchmark in
            let path = try Samples.message(count)
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations { try blackHole(TNEFArchive(path: path).entries.count) }
            benchmark.stopMeasurement()
            Samples.removeOutput()
        }
        Benchmark("Verify-\(count)") { benchmark in
            let archive = try TNEFArchive(path: Samples.message(count))
            var failures: [TNEFFailure] = []
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations { failures = try await archive.verify(workers: 1) }
            benchmark.stopMeasurement()
            precondition(failures.isEmpty, "\(failures)")
            Samples.removeOutput()
        }
        Benchmark(
            "Extract-\(count)-one-writer",
            configuration: .init(
                metrics: [.wallClock, .instructions, .mallocCountTotal, .syscalls], maxIterations: 10,
                thresholds: [.mallocCountTotal: .init(absolute: [.p90: 8]), .syscalls: .init(absolute: [.p90: 40])]
            )
        ) { benchmark in
            let archive = try TNEFArchive(path: Samples.message(count))
            var options = TNEFExtractionOptions()
            options.disk.writers = 1
            var summary = TNEFSummary()
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                summary = try await archive.extract(to: Samples.path(Samples.output.appending(path: UUID().uuidString)), options: options)
            }
            benchmark.stopMeasurement()
            precondition(summary.failures.isEmpty && summary.report.files == count, "\(summary.failures)")
            Samples.removeOutput()
        }
    }

    // One large attachment: the sum's rate.
    Benchmark("Verify-64MB") { benchmark in
        let archive = try TNEFArchive(path: Samples.message(1, size: 64 << 20))
        var failures: [TNEFFailure] = []
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations { failures = try await archive.verify(workers: 1) }
        benchmark.stopMeasurement()
        precondition(failures.isEmpty, "\(failures)")
        Samples.removeOutput()
    }

    BenchmarkLimit.enforce()
}
