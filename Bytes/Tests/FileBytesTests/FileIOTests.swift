import BytesTestSupport
import FileBytes
import Foundation
import Testing

/// (A class: its folder goes with it, when a test ends.)
final class FileIOTests {
    let folder: TemporaryDirectory

    init() throws { folder = try TemporaryDirectory(prefix: "FileBytesTests") }

    deinit { folder.remove() }

    private func path(_ name: String) -> [UInt8] { Array((folder.url.path + "/" + name).utf8) }

    private func mode(_ path: [UInt8]) -> mode_t {
        var status = stat()
        _ = unsafe FileIO.withPath(path) { unsafe lstat($0, &status) }
        return status.st_mode
    }

    private func entries() throws -> Set<String> {
        var names: Set<String> = []
        try FileIO.forEachEntry(of: Array(folder.url.path.utf8)) { name in
            names.insert(String(decoding: (0..<name.byteCount).map { name.unsafeLoad(fromByteOffset: $0, as: UInt8.self) }, as: UTF8.self))
            return true
        }
        return names
    }

    @Test(arguments: [0, 1, 16383, 16384, 16385, 100_000]) func `A file reads whole, and to its limit`(count: Int) throws {
        let bytes = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31) }, file = path("file")
        try FileIO.replace(file, with: bytes.span.bytes)
        #expect(try FileIO.contents(of: file) == bytes)
        #expect(try FileIO.contents(of: file, limit: count) == bytes)
        guard count > 0 else { return }
        let descriptor = try FileDescriptorOwner(opening: file, O_RDONLY)
        // What was there stays, and isn't counted.
        var read: [UInt8] = [1, 2]
        #expect(throws: FileError.limitExceeded) { try FileIO.readAll(descriptor.descriptor, limit: count - 1, into: &read) }
        #expect(read == [1, 2] + bytes.dropLast())
    }

    @Test func `A file without an end is read no further than the limit`() {
        #expect(throws: FileError.limitExceeded) { _ = try FileIO.contents(of: Array("/dev/zero".utf8), limit: 1 << 20) }
    }

    @Test func `A long line ends the reading, with the lines before it`() throws {
        let file = path("lines")
        try FileIO.replace(file, with: Array("one\ntwo\nthree and more".utf8).span.bytes)
        let descriptor = try FileDescriptorOwner(opening: file, O_RDONLY)
        var read: [UInt8] = []
        #expect(throws: FileError.lineTooLong) { try FileIO.readAll(descriptor.descriptor, maximumLineByteCount: 10, into: &read) }
        #expect(read == Array("one\ntwo\n".utf8))
    }

    @Test func `A file's identity tells its size, and changes when it does`() throws {
        let file = path("file")
        #expect(FileIO.identity(file) == nil && FileIO.identity(Array(folder.url.path.utf8)) == nil)
        let bytes = [UInt8](repeating: 1, count: 12345)
        try FileIO.replace(file, with: bytes.span.bytes)
        let first = FileIO.identity(file)
        #expect(first?.byteCount == 12345 && first == FileIO.identity(file))
        let opened = try FileDescriptorOwner(opening: file, O_RDONLY), same = FileIO.identity(opened.descriptor), version = FileIO.version(opened.descriptor, openedAt: file)
        #expect(same == first && version != nil && version == FileIO.version(file))
        let nothing: [UInt8] = []
        try FileIO.replace(file, with: nothing.span.bytes)
        #expect(FileIO.identity(file)?.byteCount == 0 && FileIO.identity(file) != first)
    }

    @Test func `A folder is another when a name comes or goes`() throws {
        let inner = path("folder"), file = inner + Array("/file".utf8)
        #expect(FileIO.version(inner) == nil)
        try FileManager.default.createDirectory(atPath: String(decoding: inner, as: UTF8.self), withIntermediateDirectories: false)
        let empty = FileIO.version(inner)
        #expect(empty != nil && FileIO.identity(inner) == nil)
        try FileIO.replace(file, with: RawSpan())
        let full = FileIO.version(inner)
        #expect(full != empty)
        try FileManager.default.removeItem(atPath: String(decoding: file, as: UTF8.self))
        #expect(FileIO.version(inner) != full)
    }

    @Test func `A file is another when it's written over in place and its time put back, or can't be read any more`() throws {
        let file = path("file")
        try FileIO.replace(file, with: [1, 2].span.bytes)
        let first = FileIO.version(file), identity = FileIO.identity(file)
        #expect(first == FileIO.version(file))
        var status = stat()
        #expect(unsafe FileIO.withPath(file) { unsafe stat($0, &status) } == 0)
        let descriptor = try FileDescriptorOwner(opening: file, O_WRONLY)
        #expect(FileIO.writeAll(descriptor.descriptor, [3, 4].span.bytes) == 0)
        #if canImport(Darwin)
        let times = [status.st_atimespec, status.st_mtimespec]
        #else
        let times = [status.st_atim, status.st_mtim]
        #endif
        #expect(unsafe futimens(descriptor.descriptor, times) == 0)
        let second = FileIO.version(file)
        #expect(FileIO.identity(file) == identity && second != first)
        #expect(fchmod(descriptor.descriptor, 0) == 0)
        #expect(FileIO.version(file) != second)
    }

    @Test func `A pipe is the same until another has its name`() throws {
        let named = path("pipe")
        func make() { #expect(unsafe FileIO.withPath(named) { unsafe mkfifo($0, 0o600) } == 0) }
        make()
        // (Open for both, so that nobody waits.)
        let first = try FileDescriptorOwner(opening: named, O_RDWR), version = FileIO.version(first.descriptor, openedAt: named)
        #expect(FileIO.writeAll(first.descriptor, [1].span.bytes) == 0)
        #expect(version != nil && version == FileIO.version(named))
        try FileManager.default.removeItem(atPath: String(decoding: named, as: UTF8.self))
        #expect(FileIO.version(named) == nil)
        make()
        #expect(FileIO.version(named) != nil && FileIO.version(named) != version)

        // One without a name of its own.
        var ends: [Int32] = [0, 0]
        #expect(unsafe pipe(&ends) == 0)
        let reader = FileDescriptorOwner(owning: ends[0]), writer = FileDescriptorOwner(owning: ends[1]), name = Array("/dev/fd/\(ends[0])".utf8)
        let opened = try FileDescriptorOwner(opening: name, O_RDONLY), unnamed = FileIO.version(opened.descriptor, openedAt: name)
        #expect(FileIO.writeAll(writer.descriptor, [1].span.bytes) == 0)
        #expect(unnamed != nil && unnamed == FileIO.version(name))
        _ = reader.descriptor
    }

    @Test func `Failures say why`() {
        #expect(throws: FileError.system(ENOENT)) { _ = try FileIO.contents(of: path("nothing")) }
        #expect(throws: FileError.system(ENOENT)) { _ = try FileIO.contents(of: path("a") + [0]) }
        #expect(throws: FileError.isDirectory) { _ = try FileIO.contents(of: Array(folder.url.path.utf8)) }
        #expect(throws: FileError.system(ENOENT)) { try FileIO.forEachEntry(of: path("nothing")) { _ in true } }
        #expect(FileIO.writeAll(-1, [1].span.bytes) == EBADF)
    }

    @Test func `A descriptor closes at the end of its life, a borrowed one doesn't`() throws {
        // A pipe's reader sees the end once its only writer is closed.
        var ends: [Int32] = [0, 0]
        #expect(unsafe pipe(&ends) == 0)
        let reader = FileDescriptorOwner(owning: ends[0])
        do { _ = FileDescriptorOwner(borrowing: ends[1]) }
        #expect(FileIO.writeAll(ends[1], ([7] as [UInt8]).span.bytes) == 0)
        do { _ = FileDescriptorOwner(owning: ends[1]) }
        var read: [UInt8] = []
        try FileIO.readAll(reader.descriptor, into: &read)
        #expect(read == [7])
    }

    @Test(.timeLimit(.minutes(1))) func `A pipe that doesn't block gets everything`() throws {
        var ends: [Int32] = [0, 0]
        #expect(unsafe pipe(&ends) == 0)
        #expect(fcntl(ends[1], F_SETFL, O_NONBLOCK) == 0)
        // More than any pipe holds.
        let bytes = (0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        let reading = try Reader(ends[0])
        let failure = FileIO.writeAll(ends[1], bytes.span.bytes)
        close(ends[1])
        #expect(failure == 0)
        #expect(reading.wait() == bytes)
    }

    @Test func `A replaced file keeps its permissions, and nothing is left beside it`() throws {
        let file = path("jar")
        try FileIO.replace(file, with: Array("old".utf8).span.bytes)
        #expect(unsafe FileIO.withPath(file) { unsafe chmod($0, 0o640) } == 0)
        let before = FileIO.identity(file)
        #expect(before != nil && before == FileIO.identity(file))
        try FileIO.replace(file, with: Array("newer".utf8).span.bytes)
        #expect(try FileIO.contents(of: file) == Array("newer".utf8))
        #expect(mode(file) == S_IFREG | 0o640)
        #expect(FileIO.identity(file) != before)
        #expect(try entries() == [".", "..", "jar"])
    }

    @Test func `A link is replaced, and what it led to stays`() throws {
        let target = path("target"), link = path("link")
        try FileIO.replace(target, with: Array("target".utf8).span.bytes)
        #expect(unsafe FileIO.withPath(target) { to in unsafe FileIO.withPath(link) { unsafe symlink(to, $0) } } == 0)
        try FileIO.replace(link, with: Array("mine".utf8).span.bytes)
        #expect(mode(link) & S_IFMT == S_IFREG)
        #expect(try FileIO.contents(of: target) == Array("target".utf8))
    }

    @Test func `What isn't a regular file is written to`() throws {
        try FileIO.replace(Array("/dev/null".utf8), with: [1, 2].span.bytes)
        #expect(FileIO.exists(Array("/dev/null".utf8)) && FileIO.identity(Array("/dev/null".utf8)) == nil)
        let null = try FileDescriptorOwner(opening: Array("/dev/null".utf8), O_RDONLY)
        #expect(!FileIO.isRegular(null.descriptor))
        // A folder can't be replaced.
        #expect(throws: FileError.system(EISDIR)) { try FileIO.replace(Array(folder.url.path.utf8), with: [1].span.bytes) }
        #expect(try entries() == [".", ".."])
    }
}

/// Reads a descriptor to its end on a thread of its own.
private final class Reader: @unchecked Sendable {
    // (`@unchecked`: the thread writes `bytes`, and `wait()` joins it before reading them.)
    private var bytes: [UInt8] = [], thread: pthread_t?
    private let descriptor: Int32

    init(_ descriptor: Int32) throws {
        self.descriptor = descriptor
        let context = unsafe Unmanaged.passRetained(self).toOpaque()
        #if canImport(Darwin)
        var thread: pthread_t?
        #else
        var thread = pthread_t()
        #endif
        let result = unsafe pthread_create(&thread, nil, { context in
            // (Glibc's may be nil, by its type.)
            let context: UnsafeMutableRawPointer? = unsafe context
            let reader = unsafe Unmanaged<Reader>.fromOpaque(context!).takeRetainedValue()
            let owner = FileDescriptorOwner(owning: reader.descriptor)
            try? FileIO.readAll(owner.descriptor, into: &reader.bytes)
            return nil
        }, context)
        try #require(result == 0)
        unsafe self.thread = thread
    }

    func wait() -> [UInt8] {
        unsafe pthread_join(thread!, nil)
        return bytes
    }
}
