import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Synchronization
import Testing

/// Extended attributes in Apple Archive entries (`XAT`), which come after the file's data: a file whole in one buffer
/// waits for them, so its writer sets them; others get them after the writers. The same tree either way, wherever the
/// data and the attributes cross segments.
@Suite(.diskLifetimes) struct AttributesAfterDataTests {
    struct File {
        var path: String
        var data: [UInt8]
        var attributes: [(name: String, value: [UInt8])]
        var cluster: UInt64?
    }

    /// Files of 0 to 40,000 bytes with attributes of 0 to 60,000, whose ends fall anywhere in a 16 KiB segment; every
    /// seventh with a second name.
    static func files() -> [File] {
        var files: [File] = []
        let sizes = [0, 1, 700, 5_000, 16_000, 40_000], values = [0, 3, 400, 15_000, 60_000]
        for (number, size) in (sizes + sizes.reversed() + sizes).enumerated() {
            for (index, value) in values.enumerated() {
                let seed = UInt64(files.count + 1)
                var attributes = [(name: "com.example.v", value: testBytes(value, seed: seed, compressible: false))]
                if index % 2 == 1 { attributes.append((name: "com.example.second", value: Array("n\(seed)".utf8))) }
                let data = testBytes(size, seed: seed, compressible: number % 2 == 0)
                let cluster = files.count % 7 == 3 ? seed : nil
                files.append(File(path: "f\(files.count)", data: data, attributes: attributes, cluster: cluster))
            }
            files.append(File(path: "f\(files.count)", data: testBytes(size, seed: 99, compressible: true), attributes: [], cluster: nil))
        }
        return files
    }

    static func stream(_ files: [File]) -> [UInt8] {
        var stream = ArchiveStreamWriter()
        for file in files {
            stream.file(file.path, file.data, mode: 0o640, cluster: file.cluster, attributes: file.attributes)
        }
        for file in files where file.cluster != nil {
            stream.file("second-" + file.path, [], mode: 0o640, cluster: file.cluster)
        }
        return stream.bytes
    }

    static func check(_ tree: [String: TreeItem], _ files: [File], selecting: (String) -> Bool = { _ in true }) {
        var expected = 0
        for file in files {
            for path in [file.path] + (file.cluster == nil ? [] : ["second-" + file.path]) where selecting(path) {
                expected += 1
                guard let item = tree[path] else {
                    Issue.record("\(path) missing")
                    continue
                }
                #expect(item.contents == file.data && item.mode == 0o640, "\(path): \(item)")
                let attributes = Dictionary(uniqueKeysWithValues: file.attributes.map { ($0.name, $0.value) })
                #expect(item.attributes == attributes, "\(path): \(item)")
            }
        }
        #expect(tree.count == expected)
    }

    /// With the fewest buffers that run (one decoder, one writer, none extra) and with more, in `aea`'s smallest segments
    /// and in ones that hold everything: nothing waits forever, every buffer comes back.
    @Test(.needs(.extendedAttributes), .systemTools("aea"), .ownThreads(timeLimit: .minutes(5)), arguments: ["1k", "64k"], [(1, 1, 0), (4, 3, 2)])
    func everyFileHasItsAttributes(_ blockSize: String, _ counts: (decoders: Int, writers: Int, extra: Int)) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = Self.files()
        let raw = directory.path("a.aar")
        try Data(Self.stream(files)).write(to: raw)
        let keys = try SharedFixtures.keys.get()
        let archive = try AEAArchive(url: makeAEA(raw, keys: keys, in: directory, compression: "lzfse", blockSize: blockSize), signingKey: keys.signingKey)
        defer { archive.close() }
        for compresses in [false, true] {
            var options = AEAExtractionOptions()
            options.diskCompression = compresses ? .compressed(.lzfse) : .none
            options.read.decodeThreads = counts.decoders
            options.read.extraBuffers = counts.extra
            options.disk.writers = counts.writers
            let out = directory.path("out-\(compresses)")
            let statistics = try await archive.extract(to: FilePath(out.path), options: options)
            #expect(statistics.failures.isEmpty && statistics.unreleasedBuffers == 0)
            try Self.check(readTree(out, including: [.contents, .attributes]), files)
        }
    }

    /// Some entries refused, among them files whose other name is selected (made for it later, from the second walk).
    @Test(.needs(.extendedAttributes), .ownThreads(timeLimit: .minutes(5)), arguments: [1, 4])
    func filtered(_ writers: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = Self.files()
        let raw = directory.path("a.aar")
        try Data(Self.stream(files)).write(to: raw)
        let archive = try AppleArchiveFile(path: FilePath(raw.path))
        defer { archive.close() }
        let refused = Set(files.enumerated().filter { $0.offset % 3 == 0 }.map(\.element.path))
        let filter = RecordingFilter { name, _, _ in !refused.contains(name) }
        var options = AEAExtractionOptions()
        options.disk.writers = writers
        options.filter = filter
        let out = directory.path("out")
        let statistics = try await archive.extract(to: FilePath(out.path), options: options)
        #expect(statistics.failures.isEmpty && statistics.unreleasedBuffers == 0, "\(statistics.failures)")
        try Self.check(readTree(out, including: [.contents, .attributes]), files) { !refused.contains($0) }
    }

    /// An archive cut within a file's attributes, while the file waits for them: an error, and the extraction ends.
    @Test(.ownThreads(timeLimit: .minutes(5)), arguments: [1, 5_000, 14_000]) func cutInTheAttributes(_ missing: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var stream = ArchiveStreamWriter()
        stream.file("whole", [1, 2, 3], attributes: [(name: "com.example.v", value: [1])])
        stream.file("cut", testBytes(2_000, seed: 1, compressible: true), attributes: [(name: "com.example.v", value: testBytes(15_000, seed: 1, compressible: false))])
        let raw = directory.path("a.aar")
        try Data(stream.bytes.dropLast(missing)).write(to: raw)
        let archive = try AppleArchiveFile(path: FilePath(raw.path))
        defer { archive.close() }
        // The buffer the file waited in comes back all the same.
        let unreleased = Mutex<Int?>(nil)
        var options = AEAExtractionOptions()
        options.read.onEnd = { count in unreleased.withLock { $0 = count } }
        await #expect(throws: (any Error).self) { try await archive.extract(to: FilePath(directory.path("out").path), options: options) }
        #expect(unreleased.withLock { $0 } == 0)
    }
}
