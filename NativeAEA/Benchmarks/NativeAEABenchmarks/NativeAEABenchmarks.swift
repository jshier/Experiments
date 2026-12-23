import Benchmark
import BytesAsync
import BytesBenchmarking
import BytesCompression
import BytesTestSupport
import Disk
import Foundation
import NativeAEA
import Synchronization

// How package-benchmark runs this executable: once to list the benchmarks, then once more for each benchmark it runs,
// and every start runs the registration closure (`benchmarks`, below). So registration only names benchmarks;
// everything a benchmark needs (the opened archive, its first segment decoded) is made in its `setup`, in the one
// process that runs it.
//
// Iterations are set per group, so that one run gives stable numbers in a few seconds a benchmark:
// - Single-threaded operations report instructions and mallocs, which don't vary between iterations; the iterations
//   are there for the time's p50 (up to 1,000, or half a second).
// - Decoding segment 0 (about 0.1 s): 10 iterations.
// - Whole archives (listing: about 1.3 s for the synthetic archive; extraction: 1.3–2.3 s) run without warmup
//   iterations (`setup` reads the archive into the page cache instead), 3 and 2 times. A real archive runs once.

/// The synthetic archive `Tools/test-data fetch nativeaea-synthetic` makes, and optionally a real one named by
/// `NATIVEAEA_ARCHIVE` (with `NATIVEAEA_SIGN_PUB` if its certificate chain isn't Apple's).
///
/// The real archive's rows (named `Xcode`) are opt-in, for local timing only: every default row runs on generated
/// `TestData` sets, which any clone can make again. Xcode's archive is the user's download in `~/Scratch`
/// (`Xcode_27.3_beta_2.aea`, about 10 s an extraction), never in the repository:
///
///     NATIVEAEA_ARCHIVE=~/Scratch/Xcode_27.3_beta_2.aea swift package --disable-sandbox benchmark --filter '.*Xcode.*'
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
    static let directory = TestData.directory(set: "nativeaea-synthetic")
    static let synthetic = directory.appending(path: "synthetic.aea")
    static let syntheticKey = directory.appending(path: "signing.pub.pem")
    /// Extractions go here, each iteration into its own directory, removed after the benchmark (not between
    /// iterations, so removing one doesn't overlap the next one's measurement).
    static let output = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "NativeAEABenchmarks.noindex")

    static func open(_ url: URL, key: URL?) throws -> AEAArchive {
        try AEAArchive(url: url, signingKey: signingKey(key))
    }

    /// The public key in `key`, or the certificate chain when there's none.
    static func signingKey(_ key: URL?) -> AEASigningKey {
        key.map { try! AEASigningKey.publicKey(contentsOf: $0) } ?? .certificateChain
    }

    static var archives: [ArchiveFixture] {
        var archives: [ArchiveFixture] = []
        if FileManager.default.fileExists(atPath: synthetic.path) {
            archives.append(ArchiveFixture(name: "synthetic", url: synthetic, key: syntheticKey, isReal: false))
        } else {
            print("NativeAEABenchmarks: run `Tools/test-data fetch nativeaea-synthetic` for the synthetic archive's benchmarks")
        }
        if let path = ProcessInfo.processInfo.environment["NATIVEAEA_ARCHIVE"] {
            let key = ProcessInfo.processInfo.environment["NATIVEAEA_SIGN_PUB"].map { URL(fileURLWithPath: $0) }
            archives.append(ArchiveFixture(name: "Xcode", url: URL(fileURLWithPath: path), key: key, isReal: true))
        }
        return archives
    }

    static func removeOutput() {
        guard FileManager.default.fileExists(atPath: output.path) else { return }
        // Removing takes about as long as extracting (2.2 s for the synthetic archive's 30,000 entries, 13 s for
        // Xcode's 167,000), whatever the method: `rm -rf` on 4 or 8 subtrees at once saved 10–15%.
        if (try? FileManager.default.removeItem(at: output)) != nil { return }
        // Extracted directories can be read-only, which stops removing their entries: make those writable, then try
        // again. (Only after a failure: walking Xcode's tree for them costs 2.8 s, and neither archive has any.)
        _ = try? ExternalTool.run("/usr/bin/find", [output.path, "-type", "d", "!", "-perm", "-u+w", "-exec", "chmod", "u+w", "{}", "+"])
        try? FileManager.default.removeItem(at: output)
    }
}

/// An archive to benchmark, and what the benchmarks need from it, each made on first use (from a benchmark's
/// `setup`, so never inside a measurement).
///
/// `@unchecked Sendable`: a process runs one benchmark, and its setup, iterations, and teardown run one after another,
/// so the lazy properties are never made concurrently.
final class ArchiveFixture: @unchecked Sendable {
    let name: String
    let url: URL
    let key: URL?
    /// A real archive (Xcode's): whole-archive benchmarks run it once (the synthetic one: listing 3 times, extraction
    /// 2).
    let isReal: Bool

    init(name: String, url: URL, key: URL?, isReal: Bool) {
        self.name = name
        self.url = url
        self.key = key
        self.isReal = isReal
    }

    /// The signing key, loaded and PEM-decoded on first use (from a setup, never inside a measurement).
    lazy var signingKey: AEASigningKey = Fixtures.signingKey(key)

    private var opened: AEAArchive?

    /// The archive, opened on first use and kept until `close()`.
    var archive: AEAArchive {
        if let opened { return opened }
        let archive = try! Fixtures.open(url, key: key)
        opened = archive
        return archive
    }

    /// Closes the archive if it was opened: a benchmark's teardown.
    func close() {
        opened?.close()
        opened = nil
    }

    /// Segment 0, stored and decoded, and the headers that start in it.
    struct FirstSegment {
        var stored: [UInt8]
        /// Decoded by Compression (BytesReferenceCodecs), the reference both decoders' outputs are checked against.
        var decoded: [UInt8]
        /// The headers that end in the segment (their blobs may not).
        var headerCount = 0
    }

    lazy var firstSegment: FirstSegment = {
        let stored = try! archive.storedBytes(of: 0)
        let decoded = SegmentDecoder.reference(stored, rawSize: archive.segments[0].rawSize, compression: archive.rootHeader.compression)
        precondition(decoded.count == archive.segments[0].rawSize, "Compression decoded \(decoded.count) bytes of segment 0")
        var segment = FirstSegment(stored: stored, decoded: decoded)
        var position = 0
        let bytes = decoded.span.bytes
        while position + 6 <= bytes.byteCount {
            guard let size = try? AppleArchive.headerByteCount(bytes.extracting(position...)),
                  position + size <= bytes.byteCount,
                  let header = try? AppleArchive.parseHeader(bytes.extracting(position..<(position + size)))
            else { break }
            position += size + header.blobByteCount
            segment.headerCount += 1
        }
        return segment
    }()

    /// Reads the whole file once, so whole-archive benchmarks start from the page cache (their warmup iteration did
    /// this before, at the cost of a whole iteration).
    func warmPageCache() {
        _ = archive
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        while let chunk = try? handle.read(upToCount: 16 << 20), !chunk.isEmpty {}
    }
}

/// A segment decoder and its output buffer, made in the benchmark's setup.
///
/// `@unchecked Sendable`: used by one benchmark's setup and iterations, one after another.
final class DecodeState: @unchecked Sendable {
    var decoder: SegmentDecoder?
    var output: [UInt8] = []
}

let benchmarks: @Sendable () -> Void = {
    packageBenchmarks()
    // Single-threaded, microseconds or less: instructions and mallocs are the same every iteration, and up to 1,000
    // iterations give the time a stable p50.
    Benchmark.defaultConfiguration = .init(
        metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .peakMemoryResident],
        warmupIterations: 1,
        scalingFactor: .one,
        maxDuration: .milliseconds(500),
        maxIterations: 1_000
    )

    // Malloc counts where the pipeline runs: package-benchmark's malloc interposer used to trap when a thread exited
    // (`count_free` → `_tlv_get_addr` → `calloc`, in `_pthread_tsd_cleanup`), when the pipeline had threads of its
    // own. On the cooperative pool, with malloc-interposer 977dc06 (2026-10-29), it doesn't (2026-11-19: about 1,700
    // per synthetic extraction). The interposer adds its header to every allocation whether or not it counts, so
    // counting adds only the per-thread increments.
    // Instructions are the process's (every thread, and the kernel's work for its system calls): the measure that
    // doesn't move with the machine's load (2026-11-20, moving extraction onto Disk).
    let threadedMetrics: [BenchmarkMetric] = [.wallClock, .cpuTotal, .instructions, .peakMemoryResident, .mallocCountTotal]

    for fixture in Fixtures.archives {
        let name = fixture.name

        // MARK: Container

        // The key is loaded in setup: only the archive's opening and verification are measured.
        Benchmark("Open and verify: \(name)", configuration: .init(setup: { _ = fixture.signingKey })) { benchmark in
            let signingKey = fixture.signingKey
            for _ in benchmark.scaledIterations {
                let opened = try AEAArchive(url: fixture.url, signingKey: signingKey)
                blackHole(opened)
                opened.close()
            }
        }

        // MARK: Segments and headers

        // "bytes": BytesCompression's decoder, as NativeAEA runs it. "system": Apple's Compression, the reference (until
        // 2026-11-22 NativeAEA's other backend; since then called here, through the same buffer API and scratch memory).
        for kind in SegmentDecoderKind.available {
            // One 16 MiB segment, decoded: throughput is 16 MiB per iteration.
            let state = DecodeState()
            Benchmark(
                "Decode segment 0: \(name): \(kind)",
                configuration: .init(
                    metrics: [.wallClock, .cpuTotal, .instructions, .mallocCountTotal, .throughput],
                    warmupIterations: 1,
                    maxDuration: .seconds(2),
                    maxIterations: 10,
                    setup: {
                        let segment = fixture.firstSegment
                        var decoder = SegmentDecoder(fixture.archive, kind: kind)
                        var output = [UInt8](repeating: 0, count: segment.decoded.count)
                        try decoder.decode(segment.stored, into: &output)
                        precondition(output == segment.decoded)
                        state.decoder = consume decoder
                        state.output = output
                    },
                    teardown: { fixture.close() }
                )
            ) { benchmark in
                // Taken out for the iterations (a noncopyable value), put back after.
                var decoder = state.decoder.take()!
                let stored = fixture.firstSegment.stored
                benchmark.startMeasurement()
                for _ in benchmark.scaledIterations {
                    try decoder.decode(stored, into: &state.output)
                }
                state.decoder = consume decoder
            }
        }

        // A decoder's state, made once per decoding task (Compression's: its scratch memory).
        for kind in SegmentDecoderKind.available {
            Benchmark(
                "Make segment decoder: \(name): \(kind)",
                configuration: .init(setup: { _ = fixture.archive }, teardown: { fixture.close() })
            ) { benchmark in
                let archive = fixture.archive
                benchmark.startMeasurement()
                for _ in benchmark.scaledIterations {
                    keep(SegmentDecoder(archive, kind: kind))
                }
            }
        }

        // Headers in the first segment, parsed (blobs skipped): the walker's own work per entry. (The synthetic
        // archive's segment 0 has 170 headers, Xcode 27.3 beta 2's 308. The count was in this benchmark's name, which
        // would need the segment decoded in every process.)
        Benchmark(
            "Parse headers: \(name) segment 0",
            configuration: .init(setup: { _ = fixture.firstSegment }, teardown: { fixture.close() })
        ) { benchmark in
            let segment = fixture.firstSegment
            let decoded = segment.decoded
            let headerCount = segment.headerCount
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                var position = 0
                let bytes = decoded.span.bytes
                for _ in 0..<headerCount {
                    let size = try AppleArchive.headerByteCount(bytes.extracting(position...))
                    let header = try AppleArchive.parseHeader(bytes.extracting(position..<(position + size)))
                    position += size + header.blobByteCount
                }
                blackHole(position)
            }
        }

        // (The walker's parent lookups, "Resolve parents" and "Directory table", went with its directory table: Disk's
        // planner resolves parents now, 2026-11-20.)

        // MARK: Whole archives

        // Listing decodes on every core and writes nothing: its iterations spread 2–4% within a run, so 3 iterations'
        // p50 (their median). Its decoders are BytesCompression's ("bytes"; the "system" row went with NativeAEA's
        // Compression backend, 2026-11-22: the segment rows above keep Compression as the reference).
        Benchmark(
            "List (decode, verify, parse): \(name): bytes",
            configuration: .init(
                metrics: threadedMetrics,
                warmupIterations: 0,
                maxDuration: .seconds(3),
                maxIterations: fixture.isReal ? 1 : 3,
                setup: { fixture.warmPageCache() },
                teardown: { fixture.close() }
            )
        ) { (benchmark: Benchmark) async throws in
            let options = AEAReadOptions()
            let archive = fixture.archive
            for _ in benchmark.scaledIterations {
                try await blackHole(archive.forEachEntry(options: options) { _ in })
            }
        }

        // Extraction is bound by the file system: its iterations spread 2–14% within a run whatever their number, so
        // 2 iterations' p50 (their minimum). Each iteration extracts into its own directory, and the teardown removes
        // them all (2.2 s per synthetic tree, 13 s per Xcode tree), outside the measurement.
        // "progress": the same extraction counting into an `ExtractionProgress` (one relaxed add per entry and per
        // piece), against "archived" without it.
        let modes: [DiskCompressionMode] = [.archived, .compressed(.lzfse), .none]
        for (mode, counted) in modes.map({ ($0, false) }) + [(.archived, true)] {
            Benchmark(
                "Extract: \(name): \(mode.rawValue)\(counted ? ": progress" : "")",
                configuration: .init(
                    metrics: threadedMetrics,
                    warmupIterations: 0,
                    maxDuration: .seconds(3),
                    maxIterations: fixture.isReal ? 1 : 2,
                    setup: {
                        Fixtures.removeOutput()
                        fixture.warmPageCache()
                    },
                    teardown: {
                        fixture.close()
                        Fixtures.removeOutput()
                    }
                )
            ) { (benchmark: Benchmark) async throws in
                var options = AEAExtractionOptions()
                options.diskCompression = mode
                if counted { options.disk.progress = ExtractionProgress() }
                let destination = FilePath(Fixtures.output.appending(path: "\(benchmark.currentIteration)-\(UUID().uuidString)").path)
                let archive = fixture.archive
                benchmark.startMeasurement()
                for _ in benchmark.scaledIterations {
                    try await blackHole(archive.extract(to: destination, options: options))
                }
            }
        }
    }

    // MARK: The coverage tree

    // The archive-coverage set's LZFSE `.aar` (`Tools/test-data fetch archive-coverage`; the coverage tests' tree, so
    // the row moves with the set): 2,000 small files and a few large ones (14 MB), with what the synthetic archive
    // barely has: symbolic links of every kind, hard links across directories, extended attributes and resource forks,
    // ACLs, read-only and special modes, flags, 24 levels, long and Unicode names, and files `aa archive` marked
    // compressed (written plain: no `AFT`). The work after the writers (links, ACLs, directories' metadata) is a larger
    // share here. About 0.1 s an extraction: 20 samples; each extracts into its own directory, removed in the teardown.
    let coverage = TestData.directory(set: "archive-coverage").appending(path: "tree-lzfse-1m.aar")
    Benchmark(
        "Extract: coverage tree",
        configuration: .init(
            metrics: threadedMetrics,
            warmupIterations: 1,
            maxDuration: .seconds(3),
            maxIterations: 20,
            setup: {
                _ = try TestData.file(set: "archive-coverage", name: "tree-lzfse-1m.aar") // Says which fetch to run.
                Fixtures.removeOutput()
            },
            teardown: { Fixtures.removeOutput() }
        )
    ) { (benchmark: Benchmark) async throws in
        let archive = try AppleArchiveFile(path: FilePath(coverage.path))
        defer { archive.close() }
        let options = AEAExtractionOptions()
        let destination = FilePath(Fixtures.output.appending(path: "coverage-\(UUID().uuidString)").path)
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            try await blackHole(archive.extract(to: destination, options: options))
        }
    }

    // One file of the coverage `.aar` extracted with a complete filter (as `extract -- PATH`): the first file, the walk
    // stopped after it; the last, the whole walk. Each iteration extracts into its own directory.
    for (label, last) in [("first", false), ("last", true)] {
        Benchmark(
            "Extract selected: coverage tree, \(label) file",
            configuration: .init(
                metrics: threadedMetrics,
                warmupIterations: 1,
                maxDuration: .seconds(3),
                maxIterations: 20,
                setup: {
                    _ = try await last ? ContentsFixtures.lastFile() : ContentsFixtures.firstFile()
                    Fixtures.removeOutput()
                },
                teardown: { Fixtures.removeOutput() }
            )
        ) { (benchmark: Benchmark) async throws in
            let archive = try AppleArchiveFile(path: FilePath(coverage.path))
            defer { archive.close() }
            let path = try await last ? ContentsFixtures.lastFile() : ContentsFixtures.firstFile()
            let destinations = (0..<benchmark.scaledIterations.count).map {
                FilePath(Fixtures.output.appending(path: "selected-\($0)-\(UUID().uuidString)").path)
            }
            let filters = destinations.map { _ in OneEntryFilter(path) }
            benchmark.startMeasurement()
            for index in benchmark.scaledIterations {
                var options = AEAExtractionOptions()
                options.filter = filters[index]
                try await blackHole(archive.extract(to: destinations[index], options: options))
            }
        }
    }

    // MARK: Contents reads

    // `readContents` of the coverage tree's `.aar` (lzfse, 1 MiB blocks): the first file, the walk stopped after it
    // (`.stopWalk`: what `cat` of one early entry decodes), and the last file (the whole walk, every other entry
    // skipped). Instructions and mallocs: nothing per entry passed.
    for late in [false, true] {
        Benchmark(
            late ? "Contents-aar-lastFile" : "Contents-aar-firstFile-stop",
            configuration: .init(
                metrics: [.wallClock, .instructions, .mallocCountTotal], warmupIterations: 1, maxDuration: .seconds(3), maxIterations: 20,
                setup: { _ = try await ContentsFixtures.lastFile() }
            )
        ) { (benchmark: Benchmark) async throws in
            let archive = try AppleArchiveFile(path: FilePath(coverage.path))
            defer { archive.close() }
            let target = try await ContentsFixtures.lastFile()
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                var bytes = 0
                var done = false
                let stopped = try await archive.readContents(
                    selecting: { header, names in
                        if done { return .stopWalk }
                        guard header.kind == .file else { return .skip }
                        if !late {
                            done = true
                            return .read
                        }
                        return names.extracting(header.path).bytesEqual(target.span.bytes) ? .read : .skip
                    },
                    begin: { _ in .continue }, piece: { bytes += $0.byteCount; return .continue },
                    end: { _, _ in .continue }
                )
                blackHole((stopped, bytes))
            }
        }
    }

    // A late entry of a multi-segment `.aea` (the coverage tree's, signed, LZMA in 1 MiB segments): by its location (a
    // walk recorded it: the segments holding it only) and by a walk stopped after it (every segment before it too).
    // Instructions and mallocs.
    // Scattered: every other file, by location in one call (the segments holding them, each decoded once).
    for mode in ["byWalk", "byLocation", "scattered"] {
        let byLocation = mode != "byWalk"
        Benchmark(
            mode == "scattered" ? "Contents-aea-scatteredFiles-byLocation" : "Contents-aea-lateFile-\(mode)",
            configuration: .init(
                metrics: [.wallClock, .instructions, .mallocCountTotal], warmupIterations: 1, maxDuration: .seconds(3), maxIterations: 20,
                setup: { _ = try await ContentsFixtures.lateAEAFile() }
            )
        ) { (benchmark: Benchmark) async throws in
            let (url, key, files) = try await ContentsFixtures.lateAEAFile()
            let location = files.last!
            let chosen = mode == "scattered" ? files.enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element) : [location]
            let archive = try AEAArchive(url: url, signingKey: AEASigningKey.publicKey(contentsOf: key))
            defer { archive.close() }
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                var bytes = 0
                let stopped = if byLocation {
                    try await archive.readContents(
                        at: chosen, begin: { _ in .continue }, piece: { bytes += $0.byteCount; return .continue }, end: { _, _ in .continue }
                    )
                } else {
                    try await archive.readContents(
                        selecting: { header, _ in
                            if header.location.headerOffset > location.headerOffset { return .stopWalk }
                            return header.location == location ? .read : .skip
                        },
                        begin: { _ in .continue }, piece: { bytes += $0.byteCount; return .continue }, end: { _, _ in .continue }
                    )
                }
                blackHole((stopped, bytes))
            }
        }
    }

    // MARK: Single compressed files

    // One stream decoded by one task into 1 MiB pieces that Disk's writers write (`CompressedFile`, 2026-11-27): mixed
    // text and random bytes, 8 and 32 MiB, so mallocs that grow with the stream (per piece, per decoder chunk) show as
    // a difference between the two sizes (none: 128–131 for either, the pool, tasks, and destination). 10 iterations,
    // into one directory. Thresholds: `Thresholds/NativeAEABenchmarks.CompressedFile-*`.
    for format in CompressedFixtures.Format.allCases {
        for (mebibytes, cores) in [8, 32].flatMap({ size in CountedCores.allCases.map { (size, $0) } }) {
            Benchmark(
                // No spaces: these rows have malloc thresholds (package-benchmark#373).
                "CompressedFile-\(format)-\(mebibytes)MiB\(cores.suffix)",
                configuration: .init(
                    metrics: threadedMetrics + [.throughput],
                    warmupIterations: 1,
                    maxDuration: .seconds(3),
                    maxIterations: cores.iterations(10),
                    // Counts vary by one or two between processes (the cooperative pool's threads): a growth per
                    // piece (8 or 32 of them) is past this.
                    thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 4])],
                    setup: {
                        _ = try CompressedFixtures.file(format, mebibytes: mebibytes)
                        Fixtures.removeOutput()
                    },
                    teardown: { Fixtures.removeOutput() }
                )
            ) { (benchmark: Benchmark) async throws in
                let file = try CompressedFile(path: CompressedFixtures.file(format, mebibytes: mebibytes))
                defer { file.close() }
                let destination = try Destination(FilePath(Fixtures.output.appending(path: "single-\(UUID().uuidString)").path))
                defer { destination.close() }
                let options = AEAExtractionOptions(resources: cores.resources)
                benchmark.startMeasurement()
                for iteration in benchmark.scaledIterations {
                    try await blackHole(file.extract(into: destination, name: "out-\(iteration)", options: options))
                }
            }
        }
    }

    // MARK: tar and cpio

    // Many small files (1,000 and 4,000 of 1–3 KB), so mallocs per entry show as the difference between the two
    // sizes. Each iteration extracts into its own directory, removed in the teardown.
    for format in [StreamFixtures.Format.tar, .cpio] {
        for (files, cores) in [1_000, 4_000].flatMap({ files in CountedCores.allCases.map { (files, $0) } }) {
            Benchmark(
                "StreamArchive-\(format)-\(files)files\(cores.suffix)",
                configuration: .init(
                    metrics: threadedMetrics,
                    warmupIterations: 1,
                    maxDuration: .seconds(3),
                    maxIterations: cores.iterations(10),
                    // A malloc per entry (1,000 or 4,000 of them) is far past this; the counts vary by a few.
                    thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 6])],
                    setup: {
                        _ = try StreamFixtures.file(format, files: files)
                        Fixtures.removeOutput()
                    },
                    teardown: { Fixtures.removeOutput() }
                )
            ) { (benchmark: Benchmark) async throws in
                let archive = try StreamArchive(path: StreamFixtures.file(format, files: files))
                defer { archive.close() }
                let options = AEAExtractionOptions(resources: cores.resources)
                benchmark.startMeasurement()
                for _ in benchmark.scaledIterations {
                    let destination = try Destination(FilePath(Fixtures.output.appending(path: "stream-\(UUID().uuidString)").path))
                    defer { destination.close() }
                    try await blackHole(archive.extract(into: destination, options: options))
                }
            }
        }
    }

    // The tar walk alone: headers read, nothing made.
    Benchmark(
        "StreamArchive-verify-tar-4000files",
        configuration: .init(
            metrics: [.wallClock, .instructions, .mallocCountTotal],
            warmupIterations: 1,
            maxDuration: .seconds(1),
            maxIterations: 50,
            // A malloc per entry is far past this; the counts vary by a few.
            thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 6])],
            setup: { _ = try StreamFixtures.file(.tar, files: 4_000) }
        )
    ) { (benchmark: Benchmark) async throws in
        let archive = try StreamArchive(path: StreamFixtures.file(.tar, files: 4_000))
        defer { archive.close() }
        let options = AEAReadOptions(resources: CountedCores.eightAndTwo.resources)
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            try await blackHole(archive.verify(options: options))
        }
    }

    // Sparse files (the tar-sparse set): a tree of them, one of 5,000 pieces; and one file of 65,536 pieces, whose mallocs
    // aren't its pieces'. Read whole too: its holes made as zeros.
    for (row, name) in [("tree", "pax10.tar"), ("pieces", "hostile/pax10-many-pieces.tar"), ("pieces-gnu", "hostile/gnu-many-pieces.tar")] {
        for reads in [false, true] {
            Benchmark(
                "SparseTar-\(reads ? "read" : "extract")-\(row)",
                configuration: .init(
                    metrics: [.wallClock, .instructions, .mallocCountTotal, .syscalls],
                    warmupIterations: 1,
                    maxDuration: .seconds(1),
                    maxIterations: 5,
                    // A malloc a piece is far past this; the counts vary by a few.
                    thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 6])],
                    setup: {
                        _ = try TestData.file(set: "tar-sparse", name: name) // Says which fetch to run.
                        Fixtures.removeOutput()
                    },
                    teardown: { Fixtures.removeOutput() }
                )
            ) { (benchmark: Benchmark) async throws in
                let archive = try StreamArchive(path: FilePath(TestData.file(set: "tar-sparse", name: name).path))
                defer { archive.close() }
                let options = AEAExtractionOptions(resources: CountedCores.eightAndTwo.resources)
                benchmark.startMeasurement()
                for _ in benchmark.scaledIterations {
                    if reads {
                        var count = 0
                        _ = try await archive.readContents(
                            options: options.read, selecting: { _, _ in .read }, begin: { _ in .continue },
                            piece: { bytes in
                                count += bytes.byteCount
                                return .continue
                            }, end: { _, _ in .continue }
                        )
                        blackHole(count)
                    } else {
                        let destination = try Destination(FilePath(Fixtures.output.appending(path: "sparse-\(UUID().uuidString)").path))
                        defer { destination.close() }
                        try await blackHole(archive.extract(into: destination, options: options))
                    }
                }
            }
        }
    }

    // XAR (bsdtar's, gzip): the same trees. Extraction, as the tar and cpio rows; opening alone (the TOC decoded, checked,
    // and read into the catalog), whose mallocs are the catalog's growth, not one per member.
    for files in [1_000, 4_000] {
        Benchmark(
            "XARArchive-extract-\(files)files",
            configuration: .init(
                metrics: threadedMetrics,
                warmupIterations: 1,
                maxDuration: .seconds(3),
                maxIterations: 10,
                // A malloc per entry (1,000 or 4,000 of them) is far past this; the counts vary by a few.
                thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 6])],
                setup: {
                    _ = try StreamFixtures.file(.xar, files: files)
                    Fixtures.removeOutput()
                },
                teardown: { Fixtures.removeOutput() }
            )
        ) { (benchmark: Benchmark) async throws in
            let archive = try XARArchive(path: StreamFixtures.file(.xar, files: files))
            defer { archive.close() }
            let options = XARExtractionOptions()
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                let destination = try Destination(FilePath(Fixtures.output.appending(path: "xar-\(UUID().uuidString)").path))
                defer { destination.close() }
                try await blackHole(archive.extract(into: destination, options: options))
            }
        }
        Benchmark(
            "XARArchive-open-\(files)files",
            configuration: .init(
                metrics: [.wallClock, .instructions, .mallocCountTotal], maxDuration: .seconds(2), maxIterations: 100,
                // The catalog's growth (~40), not a malloc per member (review 2026-12-12: each time was a `String`).
                thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 6])],
                setup: { _ = try StreamFixtures.file(.xar, files: files) }
            )
        ) { (benchmark: Benchmark) throws in
            let path = try StreamFixtures.file(.xar, files: files)
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                let archive = try XARArchive(path: path)
                blackHole(archive)
                archive.close()
            }
        }
    }

    // Every member decoded and checked, on one worker (inline, so that the counts don't depend on who claims what): a reader's
    // mallocs, not one per member. And on every core.
    for files in [1_000, 4_000] {
        for workers in files == 1_000 ? [1] : [1, 32] {
            Benchmark(
                "XARArchive-verify-\(files)files\(workers == 1 ? "" : "-all-cores")",
                configuration: .init(
                    metrics: [.wallClock, .instructions, .mallocCountTotal], warmupIterations: 1, maxDuration: .seconds(2), maxIterations: 50,
                    setup: { _ = try StreamFixtures.file(.xar, files: files) }
                )
            ) { (benchmark: Benchmark) async throws in
                let archive = try XARArchive(path: StreamFixtures.file(.xar, files: files))
                defer { archive.close() }
                var failures: [XARFailure] = []
                benchmark.startMeasurement()
                for _ in benchmark.scaledIterations {
                    failures = try await archive.verify(workers: workers)
                }
                benchmark.stopMeasurement()
                precondition(failures.isEmpty, "\(failures)")
            }
        }
    }

    // Headers alone, parsed from memory (the extraction rows above are file-system work, blind to a header's
    // instructions): 4,000 of each kind, every field varied.
    for kind in CpioHeaderFixtures.Kind.allCases {
        Benchmark(
            "Parse headers: cpio \(kind) 4,000",
            configuration: .init(metrics: [.wallClock, .instructions, .mallocCountTotal], setup: { _ = CpioHeaderFixtures.headers(kind) })
        ) { benchmark in
            let headers = CpioHeaderFixtures.headers(kind)
            let size = kind.headerSize
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                let bytes = headers.span.bytes
                var sum = 0
                var offset = 0
                while offset < bytes.byteCount {
                    let header = bytes.extracting(offset..<(offset &+ size))
                    let parsed = try kind == .odc ? Cpio.parseHeader(header) : Cpio.parseNewcHeader(header)
                    sum &+= parsed.ino &+ parsed.mode &+ parsed.fileSize &+ parsed.nameSize &+ parsed.mtime
                    offset &+= size
                }
                blackHole(sum)
            }
        }
    }

    // MARK: The SDK-shaped set

    // The sdk-shaped set's archives NativeAEA reads (`Tools/test-data fetch sdk-shaped`; NativeArchives/Fixtures/
    // sdk-shaped): 6,649 items, 91 MB of a macOS SDK's headers and frameworks, as `aa archive` (LZFSE), `/usr/bin/tar
    // -czf`, and `ditto -c -z` make them. About a third of a second an extraction: 3 iterations, each into its own
    // directory, removed in the teardown. Thresholds: `Thresholds/NativeAEABenchmarks.SDK-*`.
    for ((row, name), cores) in SDKFixtures.archives.flatMap({ archive in CountedCores.allCases.map { (archive, $0) } }) {
        Benchmark(
            // No spaces: these rows have malloc thresholds (package-benchmark#373).
            "SDK-\(row)\(cores.suffix)",
            configuration: .init(
                metrics: threadedMetrics,
                warmupIterations: 1,
                maxDuration: .seconds(3),
                maxIterations: 3,
                // The counts vary by up to a few dozen between processes (tens of thousands: the archives' extended
                // attributes, every item's `com.apple.provenance`, cost mallocs each); one more per entry (6,649, 9–24%)
                // is far past 1%.
                thresholds: [.mallocCountTotal: BenchmarkThresholds(relative: [.p90: 1.0])],
                setup: {
                    _ = try TestData.file(set: SDKFixtures.set, name: name) // Says which fetch to run.
                    Fixtures.removeOutput()
                },
                teardown: { Fixtures.removeOutput() }
            )
        ) { (benchmark: Benchmark) async throws in
            let path = FilePath(TestData.directory(set: SDKFixtures.set).appending(path: name).path)
            let options = AEAExtractionOptions(resources: cores.resources)
            if name.hasSuffix(".aar") {
                let archive = try AppleArchiveFile(path: path)
                defer { archive.close() }
                benchmark.startMeasurement()
                for _ in benchmark.scaledIterations {
                    let destination = try Destination(FilePath(Fixtures.output.appending(path: "sdk-\(UUID().uuidString)").path))
                    defer { destination.close() }
                    try await blackHole(archive.extract(into: destination, options: options))
                }
            } else {
                let archive = try StreamArchive(path: path)
                defer { archive.close() }
                benchmark.startMeasurement()
                for _ in benchmark.scaledIterations {
                    let destination = try Destination(FilePath(Fixtures.output.appending(path: "sdk-\(UUID().uuidString)").path))
                    defer { destination.close() }
                    try await blackHole(archive.extract(into: destination, options: options))
                }
            }
        }
    }
    BenchmarkLimit.enforce()
}

/// The sdk-shaped set's archives NativeAEA reads: each row's name (no dots: the thresholds' file names) and its file.
enum SDKFixtures {
    static let set = "sdk-shaped"
    static let archives = [("aar", "sdk.aar"), ("tar-gz", "sdk.tar.gz"), ("cpgz", "sdk.cpgz")]
}

/// tar, cpio, and XAR archives of many small files, made on first use by the system's `tar` (pax), `cpio` (odc), and
/// `bsdtar` (XAR, gzip) in the temporary directory: the walkers' work per entry.
enum StreamFixtures {
    enum Format: String, CaseIterable {
        case tar, cpio, xar
    }

    static let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "NativeAEABenchmarkFixtures.noindex")

    /// The archive of `count` files of 1–3 KB in 10 directories, made if missing.
    static func file(_ format: Format, files count: Int) throws -> FilePath {
        let archive = directory.appending(path: "files-\(count).\(format.rawValue)")
        if FileManager.default.fileExists(atPath: archive.path) { return FilePath(archive.path) }
        let tree = directory.appending(path: "files-\(count)")
        var names = ["files-\(count)"]
        for index in 0..<count {
            let folder = tree.appending(path: "d\(index % 10)")
            if index < 10 {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                names.append("files-\(count)/d\(index)")
            }
            try Data(SampleBytes.text(1_000 + index % 2_000, seed: UInt64(index))).write(to: folder.appending(path: "f\(index).txt"))
            names.append("files-\(count)/d\(index % 10)/f\(index).txt")
        }
        switch format {
        case .tar:
            _ = try ExternalTool.run("/usr/bin/tar", ["-c", "--format", "pax", "-f", archive.path, "files-\(count)"], in: directory)
        case .cpio:
            _ = try ExternalTool.run("/usr/bin/cpio", ["-o", "-H", "odc", "-O", archive.path], in: directory, input: Array((names.joined(separator: "\n") + "\n").utf8))
        case .xar:
            _ = try ExternalTool.run("/usr/bin/bsdtar", ["-c", "--format", "xar", "-f", archive.path, "files-\(count)"], in: directory)
        }
        try? FileManager.default.removeItem(at: tree)
        return FilePath(archive.path)
    }
}

/// cpio headers back to back, without names or data: odc's 76 bytes (octal) and newc's 110 (hexadecimal, mixed case),
/// each field a different number.
enum CpioHeaderFixtures {
    enum Kind: String, CaseIterable, CustomStringConvertible {
        case odc, newc

        var headerSize: Int { self == .odc ? 76 : 110 }
        var description: String { rawValue }
    }

    static let odc = make(.odc)
    static let newc = make(.newc)

    static func headers(_ kind: Kind) -> [UInt8] { kind == .odc ? odc : newc }

    private static func make(_ kind: Kind) -> [UInt8] {
        var random = SplitMix64(seed: kind == .odc ? 0x6F64_63 : 0x6E65_7763)
        /// `value` in `radix`, with leading zeros to `width` digits (and every other letter capitalized in hex).
        func field(_ value: UInt64, _ radix: Int, _ width: Int) -> String {
            let digits = String(value, radix: radix, uppercase: value & 1 == 1)
            return String(repeating: "0", count: width - digits.count) + digits
        }
        var text = ""
        for _ in 0..<4_000 {
            let mode = 0o100000 | random.next() & 0o7777
            switch kind {
            case .odc:
                text += "070707"
                for width in [6, 6] {
                    text += field(random.next() & 0o77777, 8, width)
                } // dev, ino
                text += field(mode, 8, 6)
                for width in [6, 6, 6, 6] {
                    text += field(random.next() & 0o77777, 8, width)
                } // uid, gid, nlink, rdev
                text += field(random.next() & 0o777_7777_7777, 8, 11) // mtime
                text += field(1 + random.next() % 255, 8, 6) // namesize
                text += field(random.next() & 0o7777_7777, 8, 11) // filesize
            case .newc:
                text += "070701" + field(random.next() & 0xFFFF_FFFF, 16, 8) + field(mode, 16, 8)
                for _ in 0..<4 {
                    text += field(random.next() & 0xFFFF, 16, 8)
                } // uid, gid, nlink, mtime
                text += field(random.next() & 0xFF_FFFF, 16, 8) // filesize
                for _ in 0..<4 {
                    text += field(random.next() & 0xFF, 16, 8)
                } // dev, rdev major and minor
                text += field(1 + random.next() % 255, 16, 8) + field(0, 16, 8) // namesize, check
            }
        }
        return Array(text.utf8)
    }
}

/// Single compressed files for the benchmarks, made on first use in the temporary directory (system tools for bzip2
/// and xz, BytesCompression's encoders for gzip and Zstandard) from fixed bytes.
enum CompressedFixtures {
    enum Format: String, CaseIterable {
        case gz, bz2, xz, zst
    }

    static let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "NativeAEABenchmarkFixtures.noindex")

    /// The compressed file, made if missing: half text, half random bytes.
    static func file(_ format: Format, mebibytes: Int) throws -> FilePath {
        let packed = directory.appending(path: "mixed-\(mebibytes).\(format.rawValue)")
        if FileManager.default.fileExists(atPath: packed.path) { return FilePath(packed.path) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let half = mebibytes << 19
        let bytes = SampleBytes.text(half, seed: 41) + SampleBytes.random(half, seed: 42)
        let plain = directory.appending(path: "mixed-\(mebibytes)")
        switch format {
        case .gz:
            var compressor = try Compressor(for: .deflate(.gzip))
            try Data(compressor.compressAll(bytes.span.bytes)).write(to: packed)
        case .zst:
            var compressor = try Compressor(for: .zstd())
            try Data(compressor.compressAll(bytes.span.bytes)).write(to: packed)
        case .bz2:
            try Data(bytes).write(to: plain)
            _ = try ExternalTool.run("/usr/bin/bzip2", ["-k", "-f", plain.path])
        case .xz:
            try Data(bytes).write(to: plain)
            _ = try ExternalTool.run("/usr/bin/compression_tool", ["-encode", "-a", "lzma", "-i", plain.path, "-o", packed.path])
        }
        try? FileManager.default.removeItem(at: plain)
        return FilePath(packed.path)
    }
}

/// Takes a decoder and drops it, out of line (made, so measured, not optimized away).
@inline(never)
func keep(_ decoder: consuming SegmentDecoder) {
    _ = consume decoder
}

/// Selects the entry at one path (its first), complete once it's found: an exact selection's filter.
final class OneEntryFilter: EntryFilter, @unchecked Sendable {
    let path: [UInt8]
    private(set) var isComplete = false

    init(_ path: [UInt8]) {
        self.path = path
    }

    func selects(_ name: RawSpan, kind _: FilteredEntryKind, linkTarget _: RawSpan?, ordinal _: Int) -> Bool {
        // (A local: a span can't borrow a class's stored property.)
        let path = path
        guard !isComplete, name.bytesEqual(path.span.bytes) else { return false }
        isComplete = true
        return true
    }
}

/// The contents-read rows' fixture: the coverage `.aar`'s last file's path bytes, found by one walk in setup.
enum ContentsFixtures {
    private static let found = Mutex<[UInt8]?>(nil)
    private static let foundFirst = Mutex<[UInt8]?>(nil)

    /// The coverage `.aar`'s first file with data's path bytes.
    static func firstFile() async throws -> [UInt8] {
        if let path = foundFirst.withLock({ $0 }) { return path }
        let url = try TestData.file(set: "archive-coverage", name: "tree-lzfse-1m.aar")
        let archive = try AppleArchiveFile(path: FilePath(url.path))
        defer { archive.close() }
        let first = Mutex<String?>(nil)
        try await archive.forEachEntry { entry in
            if entry.header.type == .regularFile, entry.size > 0 { first.withLock { if $0 == nil { $0 = entry.path } } }
        }
        let path = Array((first.withLock { $0 } ?? "").utf8)
        foundFirst.withLock { $0 = path }
        return path
    }

    static func lastFile() async throws -> [UInt8] {
        if let path = found.withLock({ $0 }) { return path }
        let url = try TestData.file(set: "archive-coverage", name: "tree-lzfse-1m.aar")
        let archive = try AppleArchiveFile(path: FilePath(url.path))
        defer { archive.close() }
        let last = Mutex<String?>(nil)
        try await archive.forEachEntry { entry in
            if entry.header.type == .regularFile, entry.size > 0 { last.withLock { $0 = entry.path } }
        }
        let path = Array((last.withLock { $0 } ?? "").utf8)
        found.withLock { $0 = path }
        return path
    }

    private static let lateAEA = Mutex<(URL, URL, [StreamEntryLocation])?>(nil)

    /// The coverage tree's signed `.aea` (LZMA, 1 MiB segments), its public key, and the location of its last file
    /// with data (the last is the late one), recorded by a walk.
    static func lateAEAFile() async throws -> (URL, URL, [StreamEntryLocation]) {
        if let found = lateAEA.withLock({ $0 }) { return found }
        let url = try TestData.file(set: "archive-coverage", name: "tree-p0-lzma-1m.aea")
        let key = try TestData.file(set: "archive-coverage", name: "signing.pub.pem")
        let archive = try AEAArchive(url: url, signingKey: AEASigningKey.publicKey(contentsOf: key))
        defer { archive.close() }
        var files: [StreamEntryLocation] = []
        _ = try await archive.readContents(
            selecting: { header, _ in
                if header.kind == .file, (header.size ?? 0) > 0 { files.append(header.location) }
                return .skip
            },
            begin: { _ in .continue }, piece: { _ in .continue }, end: { _, _ in .continue }
        )
        guard !files.isEmpty, archive.segments.count > 1 else { throw AEAError.invalidArchive("no late file in segments") }
        let found = (url, key, files)
        lateAEA.withLock { $0 = found }
        return found
    }
}
