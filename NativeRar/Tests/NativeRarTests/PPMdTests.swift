import Bytes
import BytesCompression
import BytesTestSupport
import DiskTesting
import Foundation
import NativeRar
import Testing

/// RAR 2.9's PPMd: the model a file's first block asks for, read before decoding, and what the decoders' budget makes
/// of it.
@Suite(.reference, .diskLifetimes)
struct PPMdTests {
    /// The peek reads a PPMd block's flags (the top bit; `0x20`, a new model; the order in the low five bits) and
    /// `MaxMB`, as the decoder's block start does.
    @Test func peek() {
        func memory(_ bytes: [UInt8]) -> Int? { RAR4Decoder.ppmdMemory(firstPackedBytes: bytes.span.bytes) }
        // Order 6 (5 + 1), a new model of 24 + 1 MiB: RAR's default.
        #expect(memory([0xA5, 24, 0x7F, 0, 0, 0]) == 25 << 20)
        #expect(memory([0xBF, 0]) == 1 << 20)
        #expect(memory([0xFF, 255]) == 256 << 20)
        // An LZ block, a PPMd block continuing its model, order 1 (no model), too few bytes.
        #expect(memory([0x25, 24]) == nil)
        #expect(memory([0x85, 24]) == nil)
        #expect(memory([0xA0, 24]) == nil)
        #expect(memory([0xA5]) == nil)
        #expect(memory([]) == nil)
    }

    /// Samples' first files, as unrar's PPMd sizes go (`junrar`'s ppm set states them in its names): the stated model,
    /// and none for LZ data, stored data, or RAR5.
    @Test(arguments: [
        ("junrar/test/resources/com/github/junrar/ppm/legit-maxmb63.rar", 64 << 20),
        ("junrar/test/resources/com/github/junrar/ppm/preserved-maxmb0.rar", 1 << 20),
        ("junrar/test/resources/com/github/junrar/ppm/hostile-maxmb255.rar", 256 << 20),
        ("sevenzipjbinding/simple/rar/simple4.dat.5.rar", 25 << 20),
        ("junrar/test/resources/com/github/junrar/rar15-password-compressed.rar", 0),
        ("rarfile/rar5-psw.rar", 0),
    ])
    func sampleModels(_ name: String, _ expected: Int) throws {
        let archive = try RarArchive(path: Samples.path(name), password: "password")
        defer { archive.close() }
        let first = try #require(archive.entries.first { $0.kind == .file && $0.packedSize > 0 })
        #expect(archive.ppmdModel(first.index) == expected, "\(archive.ppmdModel(first.index) >> 20) MiB")
    }

    /// Streams wait for their window and their PPMd model: with a budget smaller than one stream's share, one runs at a
    /// time (verifying, through the stream workers, and through the writers), and its share counts the model. The
    /// sample's PPMd files ask for 25 MiB each (beside a window as far as the file reaches, at most 4 MiB, and the
    /// decoder's 9 MiB).
    @Test func budgetCountsTheModel() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarPPMd")
        defer { directory.remove() }
        let archive = try RarArchive(path: Samples.path("sevenzipjbinding/multiple-files/rar/archive1.zip.5.rar"))
        defer { archive.close() }
        let shares = (34 << 20)...(38 << 20)
        var options = RarExtractionOptions()
        options.decoderMemory = 1 << 20
        options.maxDecoders = 8
        options.probe = ExtractionProbe()
        #expect(try await archive.verify(options: options).isEmpty)
        #expect(shares.contains(options.probe!.largestDecoderMemory), "\(options.probe!.largestDecoderMemory)")

        // Every file through the stream workers, then the small ones through their writers (the default limit).
        for limit in [0, 8 << 20] {
            options.probe = ExtractionProbe()
            options.writerDecodedLimit = limit
            let summary = try await archive.extract(to: RobustnessTests.output(directory, "out\(limit)"), options: options)
            #expect(summary.failures.isEmpty, "\(summary.failures)")
            // The writers' own budget takes only the model for files of known size.
            #expect(options.probe!.largestDecoderMemory <= shares.upperBound, "\(options.probe!.largestDecoderMemory)")
            #expect(options.probe!.largestDecoderMemory >= 25 << 20, "\(options.probe!.largestDecoderMemory)")
        }
    }

    /// A stream whose PPMd model is larger than its share paid for (one that starts with LZ and switches to PPMd: here,
    /// every PPMd stream, its peeked model not budgeted) fails `limitExceeded` in its decoder rather than exceed
    /// `decoderMemory`, and is verified again after the others with the decoder's whole limit (257 MiB) as its share:
    /// nothing fails, and the budget held never more than one share of its streams beyond the budget at once.
    @Test(arguments: [1 << 20, 1 << 30], [1, 8])
    func modelPastItsShareIsVerifiedAgain(_ budget: Int, _ decoders: Int) async throws {
        let archive = try RarArchive(path: Samples.path("sevenzipjbinding/multiple-files/rar/archive1.zip.5.rar"))
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.decoderMemory = budget
        options.maxDecoders = decoders
        options.budgetsPeekedModel = false
        options.probe = ExtractionProbe()
        #expect(try await archive.verify(options: options).isEmpty)
        // The retries' shares: a window, the decoder, and the whole PPMd limit; one at a time.
        let largest = options.probe!.largestDecoderMemory
        #expect(largest >= 257 << 20, "\(largest)")
        #expect(largest <= max(budget, (257 + 9 + 4) << 20), "\(largest)")
    }

    /// Extraction's half: with no model budgeted (as for a stream that starts with LZ and switches to PPMd), a PPMd
    /// block asking for its model fails `limitExceeded` in the decoder, and the model asked for is taken then:
    /// - by a writer decoding a file whole (`writerDecodedLimit` past every file): its share given back, one with the
    ///   model waited for (the writers' budget), the file decoded again;
    /// - by a stream worker (`writerDecodedLimit` 0): from the workers' budget if it's free now (`tryAcquire`, never
    ///   waiting), the stream decoded again from its start. With a budget too small for it (1 MiB), the rest of the
    ///   stream is deferred to a second pass (Disk parks its files and queues them again), with the largest model.
    /// What's extracted is unrar's, byte for byte, and the budgets held a model's share at most beyond their own.
    @Test(arguments: [1 << 20, 1 << 30], [true, false])
    func modelPastItsShareIsDecodedAgain(_ budget: Int, _ byWriters: Bool) async throws {
        for name in ["sevenzipjbinding/multiple-files/rar/archive1.zip.5.rar", "sevenzipjbinding/simple/rar/simple4.dat.5.rar"] {
            let directory = try TemporaryDirectory(prefix: "NativeRarPPMdAgain")
            defer { directory.remove() }
            let archive = try RarArchive(path: Samples.path(name))
            defer { archive.close() }
            var options = RarExtractionOptions()
            options.decoderMemory = budget
            options.maxDecoders = 8
            options.writerDecodedLimit = byWriters ? .max : 0
            options.budgetsPeekedModel = false
            options.disk.stopsOnFirstFailure = false
            options.probe = ExtractionProbe()
            let summary = try await archive.extract(to: RobustnessTests.output(directory), options: options)
            let largest = options.probe!.largestDecoderMemory
            #expect(summary.failures.isEmpty, "\(name): \(summary.failures)")
            // The model asked for (archive1's and simple4's: 25 MiB) beside a window and the decoder; deferred (stream
            // workers at 1 MiB), the second pass's share: the largest model (257 MiB).
            let model = byWriters || budget > 1 << 20 ? 25 : 257
            #expect(largest >= 25 << 20 && largest <= max(budget, (model + 9 + 4) << 20), "\(name): \(largest)")
            let ours = try TreeItem.items(of: directory.path("out"))
            #expect(!ours.isEmpty)
            // Against unrar where it runs; everywhere, no failures above means every file's CRC matched.
            if OwnerRecordTests.unrarRuns {
                let reference = directory.path("unrar")
                try FileManager.default.createDirectory(at: reference, withIntermediateDirectories: true)
                _ = try ExternalTool.run(OwnerRecordTests.unrar, ["x", "-idq", Samples.path(name).string, reference.path(percentEncoded: false) + "/"])
                #expect(try ComparisonTests.contentDifferences(ours, TreeItem.items(of: reference)) == [])
            }
        }
    }
}
