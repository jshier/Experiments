import CFuzzCoverage
import Darwin

/// Why something in the harness, not in a target, went wrong.
public struct FuzzFailure: Error, CustomStringConvertible {
    public var description: String

    public init(_ description: String) { self.description = description }
}

/// A file that a worker and its parent both map: the input being run, with ``FuzzShared`` before it. It outlives the worker.
final class SharedPage {
    static let inputCapacity = 4 << 20
    private static let headerByteCount = 16384

    private let memory: UnsafeMutableRawPointer
    let header: UnsafeMutablePointer<FuzzShared>

    init(path: String, creates: Bool) throws(FuzzFailure) {
        let descriptor = open(path, creates ? O_RDWR | O_CREAT | O_TRUNC : O_RDWR, 0o600)
        guard descriptor >= 0 else { throw FuzzFailure("can't open \(path): \(String(cString: strerror(errno)))") }
        defer { close(descriptor) }
        let byteCount = Self.headerByteCount + Self.inputCapacity
        guard !creates || ftruncate(descriptor, off_t(byteCount)) == 0 else { throw FuzzFailure("can't size \(path)") }
        guard let memory = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_SHARED, descriptor, 0), memory != MAP_FAILED else { throw FuzzFailure("can't map \(path)") }
        self.memory = memory
        header = memory.bindMemory(to: FuzzShared.self, capacity: 1)
    }

    deinit { munmap(memory, Self.headerByteCount + Self.inputCapacity) }

    /// The input being run, or the last one.
    var input: [UInt8] {
        get {
            let count = min(Int(header.pointee.inputByteCount), Self.inputCapacity)
            return [UInt8](UnsafeRawBufferPointer(start: memory + Self.headerByteCount, count: count))
        }
        set {
            newValue.withUnsafeBytes { bytes in
                let count = min(bytes.count, Self.inputCapacity)
                if count > 0 { (memory + Self.headerByteCount).copyMemory(from: bytes.baseAddress!, byteCount: count) }
                header.pointee.inputByteCount = UInt64(count)
            }
        }
    }
}

/// A time that goes on while the machine is awake, in nanoseconds.
func uptime() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

/// FNV-1a: names files, and tells inputs apart.
func hash(_ bytes: some Sequence<UInt8>) -> UInt64 { bytes.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 } }

/// A folder's names, sorted; none for one that can't be read.
public func folderNames(_ folder: String) -> [String] { Files.names(in: folder) }

enum Files {
    static func read(_ path: String) -> [UInt8]? {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var information = stat()
        guard fstat(descriptor, &information) == 0, information.st_mode & S_IFMT == S_IFREG, information.st_size < 1 << 30 else { return nil }
        let count = Int(information.st_size)
        return [UInt8](unsafeUninitializedCapacity: count) { buffer, filled in
            filled = count == 0 ? 0 : max(0, Darwin.read(descriptor, buffer.baseAddress, count))
        }
    }

    static func write(_ bytes: some Sequence<UInt8>, to path: String) throws(FuzzFailure) {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard descriptor >= 0 else { throw FuzzFailure("can't write \(path): \(String(cString: strerror(errno)))") }
        defer { close(descriptor) }
        let bytes = Array(bytes)
        guard bytes.isEmpty || Darwin.write(descriptor, bytes, bytes.count) == bytes.count else { throw FuzzFailure("can't write \(path)") }
    }

    /// A folder's names, sorted.
    static func names(in folder: String) -> [String] {
        guard let directory = opendir(folder) else { return [] }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            // (Not a copy of `d_name`: an entry ends where its name does.)
            let start = UnsafeRawPointer(entry) + MemoryLayout<dirent>.offset(of: \.d_name)!
            let name = String(decoding: UnsafeRawBufferPointer(start: start, count: Int(entry.pointee.d_namlen)), as: UTF8.self)
            if name != ".", name != ".." { names.append(name) }
        }
        return names.sorted()
    }

    static func makeFolder(_ path: String) throws(FuzzFailure) {
        if mkdir(path, 0o755) == 0 || errno == EEXIST { return }
        guard errno == ENOENT, let slash = path.lastIndex(of: "/"), slash != path.startIndex else { throw FuzzFailure("can't make \(path): \(String(cString: strerror(errno)))") }
        try makeFolder(String(path[..<slash]))
        guard mkdir(path, 0o755) == 0 || errno == EEXIST else { throw FuzzFailure("can't make \(path)") }
    }
}
