import Benchmark
import BytesAsync
import BytesBenchmarkCores
import BytesBenchmarking
import BytesTestSupport
import Disk
import Foundation
import Synchronization

// Whether the cores work while the file system does. An archive of many small files and then large ones (Xcode's are like that) is limited
// by the file system first and by the cores afterwards; where writers wait for the files they've finished, each half waits for the other,
// and the run takes as long as both together. CPU time, instructions, and every other row here are the same either way: until
// 2027-01-01 no row showed that an M3 Ultra left three quarters of its cores idle for two thirds of Xcode's extraction.
//
// So a row times three things in turn: the files without the work, the work without the files, and both together, and says how much
// longer both take than the longer of the two: 100% is perfect, and 200% is one after the other if they're equally long. It's a ratio of
// times taken within a second of each other, so it compares between Macs and days, which times don't. Other programs' load moves it by half
// (92 to 159% on a Mac with four builds running), so it has no threshold: read it on a quiet Mac. What it stands for has a test that
// counts: `WaitingFilesTests`, where sources go on while no file can be made.

/// Both together, in percent of the longer of the two alone.
let overLonger = BenchmarkMetric.custom("Over the longer half (%)", polarity: .prefersSmaller, useScalingFactor: false)
/// The mean share of the Mac's cores that were busy for both together.
let coresBusy = BenchmarkMetric.custom("Cores busy (%)", polarity: .prefersLarger, useScalingFactor: false)
/// What the files take on the disk, in KB (`st_blocks`).
let onDisk = BenchmarkMetric.custom("On the disk (KB)", polarity: .prefersSmaller, useScalingFactor: false)

/// Files from memory whose contents take work to make, as a decoder's do.
struct WorkingSource: ContentSource, Sendable {
    let tree: Tree
    /// Rounds of work for each 8 bytes: 0 for none.
    let rounds: Int
    private let sink = Counted()

    final class Counted: Sendable { let value = Atomic<UInt64>(0) }

    init(_ tree: Tree, rounds: Int) {
        self.tree = tree
        self.rounds = rounds
    }

    /// Work on `bytes` that nothing can leave out.
    @inline(never)
    func work(on bytes: RawSpan) {
        guard rounds > 0 else { return }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for offset in stride(from: 0, through: bytes.byteCount - 8, by: 8) {
            hash ^= unsafe bytes.unsafeLoadUnaligned(fromByteOffset: offset, as: UInt64.self)
            for _ in 0..<rounds {
                hash = (hash ^ (hash >> 29)) &* 1_099_511_628_211
            }
        }
        sink.value.wrappingAdd(hash, ordering: .relaxed)
    }

    func write(_ contents: Range<Int>, to output: inout FileOutput) async throws(EntryError<Never>) {
        unsafe work(on: RawSpan(_unsafeStart: tree.contents.baseAddress! + contents.lowerBound, byteCount: contents.count))
        try await tree.source.write(contents, to: &output)
    }

    func release(_ contents: Range<Int>) {}
}

extension Tree {
    /// `small` files of 1–4 KB in folders of 20, then `large` ones of 3 MB.
    static func smallThenLarge(small: Int, large: Int) -> Tree {
        Tree { builder in
            var generator = SplitMix64(seed: 2_027)
            let text = SampleBytes.text(4 << 20, seed: 1)
            for index in 0..<small {
                if index % 20 == 0 { builder.directory("small\(index / 20)") }
                let size = 1_024 + Int(generator.next() % 3_072), start = Int(generator.next() % UInt64(text.count - 4_096))
                builder.file("small\(index / 20)/file\(index).h", Array(text[start..<start + size]))
            }
            builder.directory("large")
            for index in 0..<large {
                let start = index * 997
                builder.file("large/file\(index)", Array(text[start..<start + 3_000_000]))
            }
        }
    }
}

enum OverlapTrees {
    /// Enough small files for about a quarter of a second of the file system's time.
    static let xcodeOrder = Lazy { Tree.smallThenLarge(small: 7_000, large: 40) }
}

func registerOverlap(teardown: @escaping Benchmark.BenchmarkTeardownHook) {
    for cores in MeasuredCores.allCases where cores != .one {
        for (name, storage) in [("plain", Storage.plain), ("LZBITMAP", .compressed(.compressing(.lzbitmap)))] {
            Benchmark("Overlap-small-files-then-large-\(name)\(cores.suffix)", configuration: .init(
                metrics: [.wallClock, .cpuTotal, .mallocCountTotal, overLonger, coresBusy], maxIterations: 2, setup: { _ = OverlapTrees.xcodeOrder.value }, teardown: teardown
            )) { (benchmark: Benchmark) async throws in
                let tree = OverlapTrees.xcodeOrder.value, settings = ExtractionSettings(resources: cores.resources)
                let paths = Output.paths(3 * benchmark.scaledIterations.count, "overlap")
                // As much work as keeps the writers busy for about as long as the files take: a fifth of a second each.
                let source = WorkingSource(tree, rounds: 24)
                var longer = 0.0, both = 0.0, busy = 0.0
                for index in benchmark.scaledIterations {
                    let files = try await seconds { try await extract(tree, from: WorkingSource(tree, rounds: 0), into: paths[3 * index], options: settings, storage: storage) }
                    let work = await seconds { await workAlone(tree, source, tasks: settings.writers) }
                    let before = processorSeconds()
                    benchmark.startMeasurement()
                    let together = try await seconds { try await extract(tree, from: source, into: paths[3 * index + 1], options: settings, storage: storage) }
                    benchmark.stopMeasurement()
                    busy += (processorSeconds() - before) / together / Double(SystemResources.current.cores)
                    longer += max(files, work)
                    both += together
                }
                benchmark.measurement(overLonger, Int(100 * both / longer))
                benchmark.measurement(coresBusy, Int(100 * busy / Double(max(1, benchmark.scaledIterations.count))))
            }
        }
    }
    // What small files take when they're stored compressed, and how long that takes: by where it saves a block, by `aa extract`'s rules,
    // and plain.
    for (name, storage) in [("saving-blocks", Storage.compressed(.compressing(.lzbitmap))), ("as-aa", .compressed(.appleArchive)), ("plain", .plain)] {
        Benchmark("Small-files-stored-\(name)", configuration: .init(
            metrics: [.wallClock, .cpuTotal, .instructions, onDisk], maxIterations: 3, setup: { _ = Trees.small2k.value }, teardown: teardown
        )) { (benchmark: Benchmark) async throws in
            let tree = Trees.small2k.value, paths = Output.paths(benchmark.scaledIterations.count, "stored")
            benchmark.startMeasurement()
            for index in benchmark.scaledIterations {
                try await extract(tree, into: paths[index], storage: storage)
            }
            benchmark.stopMeasurement()
            benchmark.measurement(onDisk, blocks(under: paths[0].string) / 2)
        }
    }
}

private func seconds(_ body: () async throws -> Void) async rethrows -> Double {
    let start = ContinuousClock.now
    try await body()
    return (ContinuousClock.now - start) / .seconds(1)
}

/// The work of every file, by as many tasks as an extraction has writers, and nothing written.
private func workAlone(_ tree: Tree, _ source: WorkingSource, tasks: Int) async {
    let next = Atomic<Int>(0)
    await withDiscardingTaskGroup { group in
        for _ in 0..<tasks {
            group.addTask {
                while true {
                    let index = next.wrappingAdd(1, ordering: .relaxed).oldValue
                    guard index < tree.entries.count else { return }
                    let entry = tree.entries[index]
                    guard entry.kind == .file else { continue }
                    unsafe source.work(on: RawSpan(_unsafeStart: tree.contents.baseAddress! + entry.data.lowerBound, byteCount: entry.data.count))
                }
            }
        }
    }
}

/// The process's CPU time so far, in seconds.
private func processorSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

/// The 512-byte units everything under `path` takes.
private func blocks(under path: String) -> Int {
    var total = 0
    guard let paths = FileManager.default.enumerator(atPath: path) else { return 0 }
    for case let item as String in paths {
        var info = stat()
        if lstat("\(path)/\(item)", &info) == 0 { total += Int(info.st_blocks) }
    }
    return total
}
