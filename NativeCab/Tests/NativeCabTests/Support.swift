import Bytes
import BytesTestSupport
import CabinetTestArchives
import Disk
import DiskTestSupport
import Foundation
import NativeCab
import Testing

/// Data with matches near and far, and a place to write cabinets and extract them.
enum Samples {
    static func data(_ count: Int, seed: UInt64 = 1, calls: Bool = false) -> [UInt8] {
        var random = SplitMix64(seed: seed)
        var data: [UInt8] = []
        data.reserveCapacity(count + 400)
        while data.count < count {
            let step = random.next()
            switch step % 4 {
            case 0:
                for _ in 0..<(step >> 8 % 60) {
                    data.append(UInt8(truncatingIfNeeded: random.next()))
                }
            case 1:
                if calls { data += [0xE8, UInt8(truncatingIfNeeded: step >> 8), UInt8(truncatingIfNeeded: step >> 16), 0, 0] }
                data += Array("the quick brown fox \(step >> 50)".utf8)
            default:
                guard data.count > 10 else { continue }
                let distance = 1 + Int((step >> 8) % UInt64(step & 64 == 0 ? data.count : min(data.count, 100)))
                for _ in 0..<(2 + (step >> 40) % 40) {
                    data.append(data[data.count - distance])
                }
            }
        }
        return Array(data[..<count])
    }
}

/// A directory with cabinets in it.
struct Workplace {
    let directory: TemporaryDirectory

    init() throws {
        directory = try TemporaryDirectory()
    }

    func remove() { directory.remove() }

    func path(_ name: String) -> FilePath {
        FilePath(directory.url.appending(path: name).path(percentEncoded: false))
    }

    @discardableResult
    func write(_ bytes: [UInt8], as name: String = "a.cab") throws -> FilePath {
        let url = directory.url.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: url)
        return path(name)
    }

    /// Small chunks, few buffers, failures recorded: what the engine's limits meet in small cabinets.
    static func options(writers: Int = 4, buffers: Int = 3) -> CabinetExtractionOptions {
        var options = CabinetExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        options.disk.writers = writers
        options.chunkSize = 32768
        options.decodingMemory = buffers * 32768
        return options
    }

    /// Extracts the archive at `path` into a new directory: what's there, and what failed.
    func extract(
        _ path: FilePath, options: CabinetExtractionOptions = options()
    ) async throws -> (tree: [String: TreeItem], failures: [CabinetExtractionFailure]) {
        let out = directory.url.appending(path: "out-\(UUID().uuidString)")
        let summary = try await CabinetArchive(path: path).extract(to: FilePath(out.path(percentEncoded: false)), options: options)
        return try (readTree(out, including: [.contents, .modification]), summary.failures)
    }

    /// Each entry's contents as `readContents` gives them.
    static func contents(_ archive: CabinetArchive, _ indices: [Int], range: Range<Int>? = nil) throws -> [Int: [UInt8]] {
        var all: [Int: [UInt8]] = [:], current = -1
        let stopped = try archive.readContents(at: indices, range: range) { index in
            current = index
            #expect(all.updateValue([], forKey: index) == nil)
            return .continue
        } piece: { piece in
            all[current]! += [UInt8](copying: piece)
            return .continue
        } end: { index, _ in
            #expect(index == current)
            return .continue
        }
        #expect(!stopped)
        return all
    }

    /// Checks a cabinet every way it's read: extracted, verified, and its contents, against `data` by folder.
    func check(_ path: FilePath, files: [TestCabinet.File], data: [[UInt8]], options: CabinetExtractionOptions = options()) async throws {
        func expected(_ file: TestCabinet.File) -> [UInt8] { Array(data[file.folder][file.offset..<(file.offset + file.size)]) }
        let archive = try CabinetArchive(path: path)
        #expect(archive.entries.map(\.path) == files.map { String(decoding: $0.name, as: UTF8.self) })
        #expect(archive.entries.map(\.size) == files.map(\.size))
        let (tree, failures) = try await extract(path, options: options)
        #expect(failures.isEmpty)
        #expect(tree.count { $0.value.kind == .file } == files.count)
        for file in files {
            let name = String(decoding: file.name, as: UTF8.self)
            #expect(tree[name]?.contents == expected(file), "\(name)")
        }
        #expect(try await archive.verify().isEmpty)
        let contents = try Self.contents(archive, Array(files.indices))
        for (index, file) in files.enumerated() {
            #expect(contents[index] == expected(file))
        }
    }
}
