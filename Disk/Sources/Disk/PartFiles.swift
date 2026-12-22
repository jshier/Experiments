#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Synchronization

/// A split file's parts, opened as they're read: what an ``InputFile`` over several files reads through.
///
/// At most ``idleLimit`` parts stay open that no read is using, the least recently used closed first. A reader going
/// front to back opens each part once; several tasks reading blocks of a few parts share their descriptors.
final class PartFiles: Sendable {
    /// Descriptors kept open between reads.
    static let idleLimit = 16

    private struct Open {
        var part: Int
        var descriptor: Int32
        /// The reads using it.
        var users: Int
        /// When it was last used, by ``State/clock``.
        var used: Int
    }

    private struct State: ~Copyable {
        var open: [Open] = []
        var clock = 0
        var isClosed = false
    }

    private let paths: [FilePath]
    /// Where each part starts, and the end.
    private let starts: [Int]
    private let state: Mutex<State>

    var count: Int { starts[starts.count - 1] }

    init(_ parts: SplitParts) {
        paths = parts.paths
        var starts = [0]
        starts.reserveCapacity(parts.sizes.count + 1)
        for size in parts.sizes {
            starts.append(starts[starts.count - 1] + size)
        }
        self.starts = starts
        var state = State()
        state.open.reserveCapacity(Self.idleLimit + 1)
        self.state = Mutex(state)
    }

    /// Closes what no read is using, now; the rest as their reads end. Reads that start later fail with `EBADF`.
    func close() {
        state.withLock { state in
            state.isClosed = true
            state.open.removeAll { open in
                guard open.users == 0 else { return false }
                Sys.close(open.descriptor)
                return true
            }
        }
    }

    deinit {
        // As `DescriptorSlot`'s: a missed `close()`, counted and made good.
        state.withLock { state in
            for open in state.open {
                DescriptorAudit.record(open.descriptor, .inputFile)
                Sys.close(open.descriptor)
            }
        }
    }

    /// Fills `buffer` from `offset` of the whole: at least one positioned read for each part it lies in.
    ///
    /// - Throws: ``DiskError/endOfFile(_:)`` naming the part that ends early (the last, for a range past the end);
    ///   ``DiskError/system(_:path:_:)`` naming the part that can't be opened or read.
    /// - Precondition: `buffer` is valid for writes for the call.
    @unsafe
    func readFully(_ buffer: UnsafeMutableRawBufferPointer, at offset: Int) throws(DiskError) {
        guard let base = buffer.baseAddress else { return }
        var done = 0
        while done < buffer.count {
            let position = offset + done
            guard position < count else { throw .endOfFile(paths[paths.count - 1].string) }
            let part = MappedParts.partIndex(containing: position, in: starts)
            let length = min(buffer.count - done, starts[part + 1] - position)
            let descriptor = try acquire(part)
            defer { release(part) }
            // Unsafe: the buffer's bytes from `done`. Safe: `length` of them, within the caller's buffer; the descriptor
            // stays open until `release`.
            try unsafe InputFile.readFully(descriptor, base + done, count: length, at: position - starts[part], path: paths[part])
            done += length
        }
    }

    /// The part's descriptor, open until ``release(_:)``.
    private func acquire(_ part: Int) throws(DiskError) -> Int32 {
        try state.withLock { state throws(DiskError) in
            guard !state.isClosed else { throw .system("read", path: paths[part].string, .badFileDescriptor) }
            state.clock += 1
            if let index = state.open.firstIndex(where: { $0.part == part }) {
                state.open[index].users += 1
                state.open[index].used = state.clock
                return state.open[index].descriptor
            }
            // Room first: the least recently used of those no read is using.
            if state.open.count >= Self.idleLimit {
                var oldest = -1
                for (index, open) in state.open.enumerated() where open.users == 0 && (oldest < 0 || open.used < state.open[oldest].used) {
                    oldest = index
                }
                if oldest >= 0 { Sys.close(state.open.remove(at: oldest).descriptor) }
            }
            // Unsafe: the path's C string, to `open`. Safe: valid for the call.
            let descriptor = unsafe paths[part].withPlatformString { unsafe Sys.openat(AT_FDCWD, $0, O_RDONLY | O_CLOEXEC) }
            guard descriptor >= 0 else { throw .system("open", path: paths[part].string, Errno(rawValue: errno)) }
            state.open.append(Open(part: part, descriptor: descriptor, users: 1, used: state.clock))
            return descriptor
        }
    }

    /// A read of `part` is done.
    private func release(_ part: Int) {
        state.withLock { state in
            guard let index = state.open.firstIndex(where: { $0.part == part }) else { return }
            state.open[index].users -= 1
            guard state.open[index].users == 0, state.isClosed || state.open.count > Self.idleLimit else { return }
            Sys.close(state.open.remove(at: index).descriptor)
        }
    }
}
