import Bytes
import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Dispatch
import Foundation
import NativeArchives
import Synchronization
import Testing

/// `ArchiveOptions.decoders` (`unwrap test --decoders`) reaches the formats that check files one by one: with one, the
/// verification stays in its own task; with several, or none given, it has child tasks.
@Suite(.diskLifetimes) struct VerificationWorkerTests {
    /// Runs tasks' jobs, child tasks' too, and remembers which tasks they were.
    final class TaskCounter: TaskExecutor {
        private let queue = DispatchQueue(label: "TaskCounter", attributes: .concurrent)
        private let tasks = Mutex<Set<String>>([])

        var count: Int { tasks.withLock { $0.count } }

        func enqueue(_ job: consuming ExecutorJob) {
            // Its task's ID.
            let job = UnownedJob(job), id = job.description
            tasks.withLock { _ = $0.insert(id) }
            queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
        }
    }

    static let contents = (0..<4).map { [UInt8](repeating: UInt8($0 + 1), count: 1 << 20) }

    /// An LHA archive (level 0 headers) of `contents`, stored.
    static func lha() -> [UInt8] {
        var bytes: [UInt8] = []
        for (index, file) in contents.enumerated() {
            var header = Array("-lh0-".utf8)
            header.append(UInt32(file.count), as: Byte4.self, .littleEndian)
            header.append(UInt32(file.count), as: Byte4.self, .littleEndian)
            header += [0, 0, 0x21, 0x28, 0x20, 0, 2] + Array("f\(index)".utf8)
            header.append(CRC16ARC.checksum(file.span), as: Byte2.self, .littleEndian)
            bytes += [UInt8(header.count), header.reduce(0, &+)] + header + file
        }
        return bytes + [0]
    }

    /// A classic StuffIt archive of `contents`, stored data forks.
    static func stuffIt() -> [UInt8] {
        var body: [UInt8] = []
        for (index, file) in contents.enumerated() {
            var header: [UInt8] = [0, 0, 2] + Array("f\(index)".utf8)
            header += [UInt8](repeating: 0, count: 88 - header.count)
            header.append(UInt32(file.count), as: Byte4.self, .bigEndian)
            header.append(0 as UInt32, as: Byte4.self, .bigEndian)
            header.append(UInt32(file.count), as: Byte4.self, .bigEndian)
            header.append(0 as UInt16, as: Byte2.self, .bigEndian)
            header.append(CRC16ARC.checksum(file.span), as: Byte2.self, .bigEndian)
            header += [UInt8](repeating: 0, count: 6)
            header.append(CRC16ARC.checksum(header.span), as: Byte2.self, .bigEndian)
            body += header + file
        }
        var bytes = Array("SIT!".utf8)
        bytes.append(UInt16(contents.count), as: Byte2.self, .bigEndian)
        bytes.append(UInt32(22 + body.count), as: Byte4.self, .bigEndian)
        return bytes + Array("rLau".utf8) + [1] + [UInt8](repeating: 0, count: 7) + body
    }

    static func check(_ name: String, in directory: TemporaryDirectory) async throws {
        let archive = try Archive.open(FilePath(directory.path(name).path(percentEncoded: false)))
        defer { archive.close() }
        for (decoders, isAlone) in [(1, true), (4, false), (nil, false)] as [(Int?, Bool)] {
            // A machine of four cores, whatever this one has.
            var options = ArchiveOptions(resources: SystemResources(coreLevels: [.init(.performance, count: 4)], memory: 1 << 30))
            options.decoders = decoders
            let counter = TaskCounter()
            let given = options
            let failures = try await Task(executorPreference: counter) { () async throws in try await archive.verify(options: given) }.value
            #expect(failures.isEmpty, "\(name)")
            #expect((counter.count == 1) == isAlone, "\(name), \(decoders.map(String.init) ?? "no") decoders: \(counter.count) tasks")
        }
    }

    @Test(arguments: ["a.lzh", "a.sit"]) func decodersReachWhatWeMake(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "VerificationWorkerTests")
        defer { directory.remove() }
        try Data(name == "a.lzh" ? Self.lha() : Self.stuffIt()).write(to: directory.path(name))
        try await Self.check(name, in: directory)
    }

    @Test(.systemTools("bsdtar"), arguments: ["xar", "zip"]) func decodersReachWhatBsdtarMakes(format: String) async throws {
        let directory = try TemporaryDirectory(prefix: "VerificationWorkerTests")
        defer { directory.remove() }
        for (index, file) in Self.contents.enumerated() {
            try Data(file).write(to: directory.path("f\(index)"))
        }
        let files = Self.contents.indices.map { "f\($0)" }
        try ExternalTool.run(#require(ExternalTool.systemTool("bsdtar")), ["-cf", "a.\(format)", "--format", format] + files, in: directory.url)
        try await Self.check("a.\(format)", in: directory)
    }
}
