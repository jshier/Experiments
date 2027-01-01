import BytesAsync
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Testing

/// The defaults for described machines, and what a container's large writes say of its speed.
@Suite(.diskLifetimes) struct WriteRateTests {
    private static let second = 1_000_000_000
    private static let window = 1 << 30
    private static let half = window / 2

    /// What a described machine is given to work with: a writer for each core that's for work, of whatever level (an M5 Max's 6 "Super" and
    /// 12 "Performance"), and no more; lanes and passes enough to go on beside each other, and no more than there are cores, or than a cluster has;
    /// memory for what waits that leaves nearly all of the machine's. Which numbers are fastest is measured (`DiskDefaults`, RESULTS.md),
    /// and nobody's business here.
    @Test func settingsForDescribedMachines() {
        let machines = [
            // Of one core; an M1; an M1 Max; six cores in one cluster (an M3 Pro); a virtual machine that calls each core a cluster; clusters
            // the system doesn't tell (Linux); an M5 Max; an M3 Ultra; and one nobody has made.
            SystemResources(coreLevels: [.init(.performance, count: 1)], memory: 1 << 30),
            SystemResources(coreLevels: [.init(.performance, count: 4, clusterCores: 4), .init(.efficiency, count: 4, clusterCores: 4)], memory: 8 << 30),
            SystemResources(coreLevels: [.init(.performance, count: 8, clusterCores: 4), .init(.efficiency, count: 2, clusterCores: 2)], memory: 64 << 30),
            SystemResources(coreLevels: [.init(.performance, count: 6, clusterCores: 6), .init(.efficiency, count: 6, clusterCores: 6)], memory: 18 << 30),
            SystemResources(coreLevels: [.init(.performance, count: 8, clusterCores: 1)], memory: 8 << 30),
            SystemResources(coreLevels: [.init(.performance, count: 8)], memory: 16 << 30),
            SystemResources(coreLevels: [.init(.performance, count: 6, clusterCores: 6), .init(.performance, count: 12, clusterCores: 6, speed: 0.7)], memory: 64 << 30),
            SystemResources(coreLevels: [.init(.performance, count: 24, clusterCores: 6), .init(.efficiency, count: 8, clusterCores: 4)], memory: 256 << 30),
            SystemResources(coreLevels: [.init(.performance, count: 512, clusterCores: 16)], memory: 4 << 40),
        ]
        for machine in machines {
            let settings = ExtractionSettings(resources: machine), cores = machine.coreLevels.filter { $0.kind == .performance }.reduce(0) { $0 + $1.count }
            #expect(settings.writers == cores, "\(machine.coreLevels)")
            for width in [settings.fileSystemWidth, settings.passWidth] {
                #expect(width >= 2 && width <= max(2, cores), "\(width): \(machine.coreLevels)")
                if let cluster = machine.coreLevels[0].clusterCores { #expect(width <= max(2, cluster), "\(width): \(machine.coreLevels)") }
            }
            #expect(settings.waitingBytes > 0 && settings.waitingBytes <= machine.memory / 16, "\(settings.waitingBytes) of \(machine.memory)")
        }
    }

    /// No rate before a window of bytes; then the bytes over the time writes were in flight, idle time left out.
    @Test func ratesAWindowOfWrites() throws {
        var meter = WriteRateMeter()
        meter.begin(at: 5)
        meter.end(Self.half, at: 5 + Self.second)
        #expect(meter.rate == nil)
        meter.begin(at: 100 * Self.second)
        meter.end(Self.half, at: 101 * Self.second)
        #expect(try #require(meter.rate) == Double(Self.window) / 2)
    }

    /// Writes at once share their time: four together in a second are four times one's rate, not one's.
    @Test func overlappingWritesShareTheirTime() throws {
        var meter = WriteRateMeter()
        for _ in 0..<4 {
            meter.begin(at: 0)
        }
        for index in 0..<4 {
            meter.end(Self.window / 4, at: Self.second)
            #expect((meter.rate != nil) == (index == 3))
        }
        #expect(try #require(meter.rate) == Double(Self.window))
    }

    /// The better of the last two windows stands, one that ends with writes still in flight included; a failed write
    /// adds time only.
    @Test func theBetterOfTheLastTwoRatesStands() throws {
        var meter = WriteRateMeter()
        meter.begin(at: 0)
        meter.begin(at: 0)
        meter.end(Self.window, at: Self.second)
        #expect(try #require(meter.rate) == Double(Self.window))
        meter.end(Self.window, at: 3 * Self.second)
        // The second window's was half that.
        #expect(try #require(meter.rate) == Double(Self.window))
        meter.begin(at: 10 * Self.second)
        meter.end(0, at: 13 * Self.second)
        meter.begin(at: 13 * Self.second)
        meter.end(Self.window, at: 14 * Self.second)
        // This one's was a quarter: the second's is the better now, the first's forgotten.
        #expect(try #require(meter.rate) == Double(Self.window) / 2)
    }

    /// How an extraction's files reach the disk.
    enum Shape: CaseIterable {
        /// 2 MiB, written in one job.
        case whole
        /// 4 MiB in 2 MiB pieces.
        case pieces
        /// Under the smallest write that counts.
        case small
        #if canImport(Darwin)
        /// 2 MiB of zeros, stored compressed (APFS): no plain writes.
        case compressed
        #endif

        var bytes: [UInt8] {
            switch self {
            case .whole, .pieces: SampleBytes.random(2 << 20, seed: 3)
            case .small: SampleBytes.random(1 << 19, seed: 3)
            #if canImport(Darwin)
            case .compressed: [UInt8](repeating: 0, count: 2 << 20)
            #endif
            }
        }

        var storage: Storage {
            #if canImport(Darwin)
            self == .compressed ? .compressed(.appleArchive) : .plain
            #else
            .plain
            #endif
        }
    }

    /// Extractions time their large plain writes, whole files' and pieces' alike, for the container they write to.
    @Test(arguments: Shape.allCases)
    func extractionsRateTheirContainer(_ shape: Shape) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let mebibyte = 1 << 20
        let bytes = shape.bytes
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let slots = VolumeSlots(width: 2, rateWindow: 4 * mebibyte)
        var settings = ExtractionSettings()
        settings.volumeSlots = slots
        #expect(slots.storage == nil)
        _ = try await Extraction.run(
            into: destination, source: ArraySource(Array(repeating: bytes, count: 8), pieces: [bytes, bytes]), settings: settings
        ) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            if shape == .pieces {
                let file = try await withPathAsync("large") { path async throws(DiskError) in
                    try await planner.beginLargeFile(path, size: 4 * mebibyte, first: bytes.span.bytes, minimumPieceSize: 2 * mebibyte)
                }
                try await planner.piece(-1, of: file, at: 0, count: bytes.count)
                try await planner.piece(-2, of: file, at: bytes.count, count: bytes.count)
            } else {
                for index in 0..<8 {
                    _ = try await planFile(&planner, "\(index)", index: index, size: bytes.count, storage: shape.storage)
                }
            }
        }
        #expect((slots.storage != nil) == (shape == .whole || shape == .pieces))
        if let storage = slots.storage { #expect(storage.writeRate > 0) }
    }
}
