import BytesAsync
import Disk
import Native7z
import NativeArchives
import NativeRar
import Testing
import UnwrapCommand

/// `ArchiveOptions.decoders` (`unwrap --decoders`) reaches every format that decodes in parallel, and only when
/// it's set: unset, each keeps its own default.
struct DecoderCountTests {
    @Test func unsetKeepsEachFormatsDefault() {
        let options = ArchiveOptions()
        #expect(options.decoders == nil)
        #expect(options.rarOptions.maxDecoders == nil)
        #expect(options.sevenZipOptions.maxDecoders == nil)
        #expect(options.verificationWorkers == SystemResources.current.cores)
    }

    /// A described machine reaches Disk's widths and every format's own choices; what's set by hand wins.
    @Test func resourcesReachEachFormat() {
        let m5Max = SystemResources(
            coreLevels: [.init(.performance, count: 6, clusterCores: 6), .init(.performance, count: 12, clusterCores: 6, speed: 0.7)],
            memory: 64 << 30, storage: .init(writeRate: 3e9)
        )
        var options = ArchiveOptions(resources: m5Max)
        #expect(options.disk.writers == 18 && options.disk.fileSystemWidth == 4 && options.disk.passWidth == 6)
        #expect(options.disk.duplicates == .fail)
        #expect(options.read.resources == m5Max)
        #expect(options.verificationWorkers == 18)
        #expect(options.sevenZipOptions.resources == m5Max && options.rarOptions.resources == m5Max)
        #expect(options.sevenZipOptions.decodingMemory == m5Max.decodedChunkMemory)
        #expect(options.rarOptions.decoderMemory == m5Max.dictionaryMemory)
        #expect(options.sevenZipOptions.disk.writers == 18 && options.rarOptions.disk.writers == 18)
        options.decoders = 2
        options.disk.writers = 3
        #expect(options.verificationWorkers == 2 && options.rarOptions.maxDecoders == 2 && options.rarOptions.disk.writers == 3)

        #expect(ContentOptions(resources: m5Max).resources == m5Max)
    }

    /// An extraction takes the volume's speed from what the process has seen, unless the caller described it; Apple's
    /// formats' own description likewise.
    @Test func whatTheProcessSawOfTheVolumeIsUsed() {
        let seen = SystemResources.Storage(writeRate: 1e9), given = SystemResources.Storage(writeRate: 3e9)
        var system = SystemResources.current
        #expect(system.storage == nil)
        let filled = ArchiveOptions(resources: system).writing(at: seen)
        #expect(filled.resources.storage == seen && filled.read.resources.storage == seen)
        #expect(filled.sevenZipOptions.resources.storage == seen && filled.rarOptions.resources.storage == seen)
        #expect(ArchiveOptions(resources: system).writing(at: nil).resources.storage == nil)
        system.storage = given
        let kept = ArchiveOptions(resources: system).writing(at: seen)
        #expect(kept.resources.storage == given && kept.read.resources.storage == given)
    }

    /// `unwrap`'s widths keep the description's unless they're given.
    @Test func writeTuningKeepsTheDescriptions() throws {
        let one = SystemResources(coreLevels: [.init(.performance, count: 1)], memory: 1 << 30)
        func disk(_ arguments: [String]) throws -> ExtractionSettings {
            var options = ArchiveOptions(resources: one)
            try WriteTuning.parse(arguments).apply(to: &options)
            return options.disk
        }
        let unset = try disk([])
        #expect(unset.writers == 1 && unset.fileSystemWidth == 2 && unset.passWidth == 2)
        let set = try disk(["--writers", "7", "--file-system-width", "3", "--pass-width", "4"])
        #expect(set.writers == 7 && set.fileSystemWidth == 3 && set.passWidth == 4)
    }

    @Test(arguments: [1, 3])
    func explicitCountReachesEachFormat(_ count: Int) {
        var options = ArchiveOptions()
        options.decoders = count
        options.disk.writers = 5
        #expect(options.rarOptions.maxDecoders == count)
        #expect(options.sevenZipOptions.maxDecoders == count)
        #expect(options.verificationWorkers == count)
        // The rest still comes across.
        #expect(options.rarOptions.disk.writers == 5)
        #expect(options.sevenZipOptions.disk.writers == 5)
    }

    /// `unwrap` refuses thread counts past its bound (an `Int.max` once trapped in a product derived from it) and below 1,
    /// and takes the bound itself.
    @Test func threadCountsAreBounded() throws {
        for option in ["--decoders", "--writers"] {
            for value in ["9223372036854775807", "4097", "0", "-9223372036854775808"] {
                #expect(throws: (any Error).self, "\(option) \(value)") { _ = try Unwrap.parsed(["extract", "-d", "out", option, value, "x.rar"]) }
            }
            _ = try Unwrap.parsed(["extract", "-d", "out", option, "4096", "x.rar"])
        }
    }
}
