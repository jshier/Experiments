import Benchmark
import BytesBenchmarking
import BytesTestSupport
import Disk
import Foundation
import NativeMacEncodings
import NativeMacEncodingsTestSupport

// The benchmark tool launches this executable once to list the benchmarks and again for every benchmark it runs, so
// registration does no work: inputs are encoded in a benchmark's `setup` (into a `.noindex` directory under the user's
// temporary directory, removed by the teardown), and each is decoded once there and checked before it's measured.
//
// Rows:
// - `Verify-FORMAT-NMiB`: the decode alone (BinHex's CRCs, uuencode's and Base64's lines), one task, nothing written.
// - `Extract-FORMAT-NMiB`: the decode and Disk's writers, into a destination (the file replaced each iteration).
// - `File-NAME-verify`, `File-NAME-extract`: files encoded by macOS's own tools (uuencode, `uuencode -m`, binhex,
//   macbinary, applesingle), from `NATIVEMACENCODINGS_INPUTS` (a directory), for the comparisons with uudecode,
//   `base64 -d`, Apple's decoders, and unar:
//       NATIVEMACENCODINGS_INPUTS=~/Scratch/step6-mac.noindex/inputs swift package --disable-sandbox benchmark --filter 'File-.*'
//
// 8 and 32 MiB of each, so mallocs that grow with the input (per line, per piece, per pass) show as a difference between
// the two sizes: the malloc thresholds (`Thresholds/`) hold them flat.

enum Inputs {
    enum Format: String, CaseIterable {
        case uuencode, base64, binHex, macBinary, appleSingle

        var isText: Bool { self == .uuencode || self == .base64 || self == .binHex }
    }

    /// Where inputs and outputs go: removed in the teardown.
    static let directory = FileManager.default.temporaryDirectory.appending(path: "NativeMacEncodingsBenchmarks.noindex")

    /// `mebibytes` of mixed text and random bytes (with a 2 KB resource fork), encoded as `format`, written once.
    static func file(_ format: Format, mebibytes: Int) throws -> FilePath {
        let url = directory.appending(path: "\(format)-\(mebibytes)MiB")
        if !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var file = MacFile()
            file.name = Array("Decoded".utf8)
            file.data = SampleBytes.mixed(mebibytes << 20, seed: UInt64(mebibytes))
            file.resource = SampleBytes.text(2000, seed: 3)
            let bytes = switch format {
            case .uuencode: file.uuencoded()
            case .base64: file.base64()
            case .binHex: file.binHex()
            case .macBinary: file.macBinary()
            case .appleSingle: file.appleSingle()
            }
            try Data(bytes).write(to: url)
        }
        return FilePath(url.path(percentEncoded: false))
    }

    static func output(_ name: String) -> FilePath {
        FilePath(directory.appending(path: "out-\(name)").path(percentEncoded: false))
    }

    static func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The files in `NATIVEMACENCODINGS_INPUTS` with a format's extension.
    static var external: [URL] {
        guard let path = ProcessInfo.processInfo.environment["NATIVEMACENCODINGS_INPUTS"] else { return [] }
        let url = URL(filePath: path, directoryHint: .isDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return names.filter { name in [".uu", ".hqx", ".bin", ".as"].contains { name.hasSuffix($0) } }.sorted().map { url.appending(path: $0) }
    }
}

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = .init(
        metrics: [.wallClock, .cpuTotal, .instructions, .cycles, .mallocCountTotal, .peakMemoryResident, .throughput],
        warmupIterations: 1,
        maxDuration: .seconds(3),
        maxIterations: 10
    )

    for format in Inputs.Format.allCases {
        for mebibytes in [8, 32] {
            if format.isText {
                Benchmark(
                    // No spaces: these rows have malloc thresholds (package-benchmark#373).
                    "Verify-\(format)-\(mebibytes)MiB",
                    configuration: .init(
                        // One task, nothing between processes but the runtime's: exact counts.
                        thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 0])],
                        setup: {
                            let file = try MacEncodedFile(path: Inputs.file(format, mebibytes: mebibytes))
                            defer { file.close() }
                            let verified = try await file.verify()
                            precondition(verified.dataForkBytes == mebibytes << 20, "\(format): decoded \(verified.dataForkBytes)")
                        },
                        teardown: { Inputs.remove() }
                    )
                ) { (benchmark: Benchmark) async throws in
                    let file = try MacEncodedFile(path: Inputs.file(format, mebibytes: mebibytes))
                    defer { file.close() }
                    benchmark.startMeasurement()
                    for _ in benchmark.scaledIterations {
                        try await blackHole(file.verify())
                    }
                }
            }
            Benchmark(
                "Extract-\(format)-\(mebibytes)MiB",
                configuration: .init(
                    // Counts vary by one or two between processes (the cooperative pool's threads): a growth per piece
                    // (8 or 32 of them) or per line is past this.
                    thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 4])],
                    setup: { _ = try Inputs.file(format, mebibytes: mebibytes) },
                    teardown: { Inputs.remove() }
                )
            ) { (benchmark: Benchmark) async throws in
                let file = try MacEncodedFile(path: Inputs.file(format, mebibytes: mebibytes))
                defer { file.close() }
                let destination = try Destination(Inputs.output("\(format)-\(mebibytes)"))
                defer { destination.close() }
                var options = MacEncodingOptions()
                options.existingItems = .replace
                benchmark.startMeasurement()
                for _ in benchmark.scaledIterations {
                    try await blackHole(file.extract(into: destination, options: options))
                }
            }
        }
    }

    // `readContents`: 4 KiB at 30 MiB into a 32 MiB data fork (BinHex decodes and drops what's before it; MacBinary
    // seeks), the instructions and mallocs of a late range.
    for format in [Inputs.Format.binHex, .macBinary] {
        Benchmark(
            "Contents-\(format)-LateRange-32MiB",
            configuration: .init(
                setup: {
                    let file = try MacEncodedFile(path: Inputs.file(format, mebibytes: 32))
                    defer { file.close() }
                    var given = 0
                    _ = try file.readContents(
                        of: [(file: 0, fork: MacFork.data)], range: (30 << 20)..<((30 << 20) + 4096), verifies: true,
                        begin: { _, _ in .continue }, piece: { given += $0.byteCount; return .continue }, end: { _, _, _ in .continue }
                    )
                    precondition(given == 4096, "\(format): gave \(given)")
                },
                teardown: { Inputs.remove() }
            )
        ) { (benchmark: Benchmark) in
            let file = try MacEncodedFile(path: Inputs.file(format, mebibytes: 32))
            defer { file.close() }
            let range = (30 << 20)..<((30 << 20) + 4096)
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                var given = 0
                try blackHole(file.readContents(
                    of: [(file: 0, fork: MacFork.data)], range: range, verifies: true,
                    begin: { _, _ in .continue }, piece: { given += $0.byteCount; return .continue }, end: { _, _, _ in .continue }
                ))
                blackHole(given)
            }
        }
    }

    // Files from macOS's own encoders, for the comparisons with the system's tools (RESULTS.md).
    let external = Benchmark.Configuration(warmupIterations: 1, maxDuration: .seconds(3), maxIterations: 5, teardown: { Inputs.remove() })
    for url in Inputs.external {
        let name = url.lastPathComponent
        let path = FilePath(url.path(percentEncoded: false))
        Benchmark("File-\(name)-verify", configuration: external) { (benchmark: Benchmark) async throws in
            let file = try MacEncodedFile(path: path)
            defer { file.close() }
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                try await blackHole(file.verify())
            }
        }
        Benchmark("File-\(name)-extract", configuration: external) { (benchmark: Benchmark) async throws in
            let file = try MacEncodedFile(path: path)
            defer { file.close() }
            let destination = try Destination(Inputs.output(name))
            defer { destination.close() }
            var options = MacEncodingOptions()
            options.existingItems = .replace
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                try await blackHole(file.extract(into: destination, options: options))
            }
        }
    }
    BenchmarkLimit.enforce()
}
