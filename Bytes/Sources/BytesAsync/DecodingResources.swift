// How many decoders, and how much memory, decoding can use on a described machine. The rule (measured:
// NativeArchives/RESULTS.md, "The sweeps behind the rules"): decoders help until together they outrun whatever takes their output in
// order. With nothing in order that's every core; writing, it's the ratio of the writes' rate to one core's decoding
// rate. Both sides of a ratio of two things a core does scale with the core, so it carries from an M1 to an Ultra; a
// disk's rate doesn't, and comes from `SystemResources.storage`.

/// Where decoded bytes go, which decides how many decoders can keep busy.
public enum DecodedOutput: Sendable, Hashable, CaseIterable {
    /// Checked, listed, or handed over, in no order that costs anything: verifying, listing. Also decoders that write
    /// their own output (decrypting to a file).
    case memory
    /// Written as a tree of files, several at once.
    case files
    /// Written as one file, whose writes go one at a time.
    case oneFile
}

public extension SystemResources {
    /// What the cores do together, in cores of the fastest level: ``cores(matching:)``'s other way round.
    var capacity: Double { coreLevels.reduce(0) { $0 + Double($1.count) * $1.speed } }

    /// Bytes a second one stream of large writes takes from a core where the disk keeps up (8.2–8.5 GB/s on an M3
    /// Ultra), in the same units as decoding rates: that machine's performance core.
    internal static let coreWriteRate = 8.5e9

    /// The decoders that can keep busy decoding at `rate` into `output`: at least 1, at most every core.
    ///
    /// - Parameter rate: Decoded bytes a second for one of an M3 Ultra's performance cores.
    func decoders(decodingAt rate: Double, into output: DecodedOutput) -> Int {
        precondition(rate > 0, "a decoder that decodes nothing")
        let busy: Int
        switch output {
        case .memory: return cores
        // A fifth more than keeps up: units vary, and one short costs more than one over.
        case .oneFile: busy = cores(matching: 1.2 * Self.coreWriteRate / rate)
        // Twice: several files are written at once, and small files' decoding comes in bursts.
        case .files: busy = cores(matching: 2 * Self.coreWriteRate / rate)
        }
        guard let storage else { return busy }
        // A slower disk needs fewer. Twice what an M3 Ultra's cores would need: an M1's are slower, the disk isn't. Only
        // ever fewer: a disk faster than a core's writes changes nothing.
        return min(busy, cores(matching: 2 * storage.writeRate / rate))
    }

    /// The decoders that can keep busy when one task takes their output in order at `consumerRate` (a checksum over the
    /// whole stream), each decoding at `rate`: both a core's, so their ratio holds on any.
    func decoders(decodingAt rate: Double, consumedInOrderAt consumerRate: Double) -> Int {
        precondition(rate > 0, "a decoder that decodes nothing")
        return cores(matching: 1.2 * consumerRate / rate)
    }

    /// The decoders for an archive whose streams decode apart from each other, by methods that vary by stream (7z's
    /// folders, RAR's streams): every core, unless the disk is slow. The methods are taken for the slowest (PPMd, 50 MB/s
    /// a core, to LZMA's 150), as a count too low costs time.
    func archiveDecoders(into output: DecodedOutput) -> Int {
        decoders(decodingAt: 0.05e9, into: output)
    }

    /// As many, where each takes `bytes` of a `budget` for its dictionary or model: if the budget won't run them all at
    /// once, only what it runs or the performance cores, the more of them. More would wait in line for it, and an
    /// efficiency core's turn holds its share longest: 7z folders of 64 MiB dictionaries in 1 GiB took 1,026 ms with an
    /// M3 Ultra's 24 performance cores and 1,109 with all 32.
    func archiveDecoders(into output: DecodedOutput, each bytes: Int, within budget: Int) -> Int {
        let count = archiveDecoders(into: output)
        return bytes > 0 ? min(count, max(performanceCores, budget / bytes)) : count
    }

    /// The least a decoder should take at a time of `bytes` of output that can be cut in many places, when `decoders` share it: at least 1.
    ///
    /// All of them are done when the last unit is, and the worst case is the slowest core starting one as the others run out. The unit is
    /// what that core decodes in a third of the time they need together, so it depends on how many cores there are and how unlike: a 42nd of
    /// the output on an M1 (4 performance cores and 4 efficiency ones), a 24th on 8 equal cores, a 204th on an M3 Ultra. (Measured on an M1 Max,
    /// whose is a 66th: finer ones take the same time, a 40th 6% longer, a 10th 14%, an 8th 39%.)
    func decodingUnit(of bytes: Int, decoders: Int) -> Int {
        var left = max(1, decoders), together = 0.0, slowest = 1.0
        for level in coreLevels where left > 0 {
            let count = min(left, level.count)
            together += Double(count) * level.speed
            slowest = min(slowest, level.speed)
            left -= count
        }
        return max(1, Int(Double(max(0, bytes)) * slowest / (3 * together)))
    }

    /// Bytes of decoded chunks such an archive's decoders may have waiting for the writers: 32 MiB a performance core,
    /// at least 256 MiB, and at most a sixteenth of the memory.
    var decodedChunkMemory: Int {
        memoryBudget(max(256 << 20, performanceCores &* (32 << 20)), share: 16, floor: 256 << 20)
    }

    /// Bytes its decoders' dictionaries and models may take at once: 32 MiB a core, at least 1 GiB, and at most a
    /// sixteenth of the memory (256 MiB where that's less). A stream needing more than all of it decodes alone. Twice as
    /// much was 3% slower on an M3 Ultra (7z folders with 64 MiB dictionaries), for 600 MB more.
    var dictionaryMemory: Int {
        memoryBudget(max(1 << 30, cores &* (32 << 20)), share: 16, floor: 256 << 20)
    }

    /// Bytes decoders may take together where each needs a whole unit of its stream at once, as large blocks handed on in order do: 64 MiB a core, at least 1 GiB, and at
    /// most an eighth of the memory (512 MiB where that's less).
    var wholeUnitMemory: Int {
        memoryBudget(max(1 << 30, cores &* (64 << 20)), share: 8, floor: 512 << 20)
    }

    /// `wanted` bytes, or a `share`th of the memory where that's less, but at least `floor` (or `wanted`, if less still).
    func memoryBudget(_ wanted: Int, share: Int, floor: Int) -> Int {
        min(wanted, max(floor, memory / share))
    }
}
