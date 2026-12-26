internal import Bytes
internal import BytesCrypto
internal import BytesSockets
internal import Darwin

/// What's sent, over and over: one piece of memory, small enough to stay in the cache, many times in each call.
///
/// The kernel copies every byte of it each time, as it does iperf3's block; only what it copies from is always at hand.
@safe
final class Payload {
    static let pieceByteCount = 32 << 10, largestCall = 1 << 20

    private let bytes: UnsafeMutableRawPointer
    private let vectors: UnsafeMutablePointer<iovec>
    private let vectorCount = largestCall / pieceByteCount

    init(repeats: Bool) {
        // Unsafe: memory by its address, freed by `deinit`. Safe: every byte and every vector is set here, a vector to the piece's bytes.
        unsafe bytes = UnsafeMutableRawPointer.allocate(byteCount: Self.pieceByteCount, alignment: 16384)
        unsafe vectors = UnsafeMutablePointer<iovec>.allocate(capacity: vectorCount)
        var room = unsafe MutableRawSpan(_unsafeStart: bytes, byteCount: Self.pieceByteCount)
        Self.fill(&room, repeats: repeats)
        for index in 0..<vectorCount { unsafe (vectors + index).initialize(to: iovec(iov_base: bytes, iov_len: Self.pieceByteCount)) }
    }

    deinit {
        // Unsafe: frees what `init` made. Safe: nothing else has it.
        unsafe bytes.deallocate()
        unsafe vectors.deallocate()
    }

    /// Random bytes, or `--repeating-payload`'s digits.
    static func fill(_ room: inout MutableRawSpan, repeats: Bool) {
        if repeats {
            for index in 0..<room.byteCount { room.storeBytes(of: 0x30 + UInt8(truncatingIfNeeded: index % 10), toByteOffset: index, as: UInt8.self) }
        } else {
            // Unsafe: the system fills the span's bytes. Safe: it's told how many there are.
            room.withUnsafeMutableBytes { unsafe arc4random_buf($0.baseAddress!, $0.count) }
        }
    }

    /// Writes `count` bytes to a socket, at most ``largestCall``.
    @inline(__always)
    func write(_ count: Int, to descriptor: Int32) -> Int {
        // Unsafe: `writev` reads the vectors' bytes, of which the last is shortened for this call. Safe: none is longer than the piece, and it's
        // told how many there are.
        if count <= Self.pieceByteCount { return unsafe Darwin.write(descriptor, bytes, count) }
        let pieces = (count &+ Self.pieceByteCount &- 1) / Self.pieceByteCount, rest = count &- (pieces &- 1) &* Self.pieceByteCount
        unsafe vectors[pieces &- 1].iov_len = rest
        defer { unsafe vectors[pieces &- 1].iov_len = Self.pieceByteCount }
        return unsafe writev(descriptor, vectors, Int32(pieces))
    }
}

/// A file the size of the largest call, without a name: what `-Z` sends from.
struct UnnamedFile: ~Copyable {
    let descriptor: Int32

    init?(repeats: Bool) {
        // Unsafe: `mkstemp` writes the name it chose over the pattern's end. Safe: the array is the pattern with the zero after it.
        var name = [CChar]((unsafe getenv("TMPDIR").map { unsafe String(cString: $0) } ?? "/tmp").utf8.map(CChar.init(bitPattern:))) + "/swerf.XXXXXX".utf8CString
        descriptor = unsafe mkstemp(&name)
        guard descriptor >= 0 else { return nil }
        unsafe unlink(&name)
        var bytes = [UInt8](repeating: 0, count: Payload.largestCall)
        var span = bytes.mutableSpan
        var room = span.mutableBytes
        Payload.fill(&room, repeats: repeats)
        var written = 0
        while written < bytes.count {
            // Unsafe: `write` reads the array. Safe: it's told what's left of it.
            let count = bytes.withUnsafeBytes { unsafe write(descriptor, $0.baseAddress! + written, $0.count - written) }
            guard count > 0 else { return nil }
            written += count
        }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }
}

extension TransferWorker {
    /// The most calls for one stream before the others have their turn, and the end is looked for: with tiny blocks it isn't the bytes that take the time.
    private static var turnCallCount: Int { 64 }

    /// Where a stream's bytes come from.
    private enum Source {
        /// The same ones, from memory.
        case memory
        /// The same ones, from a file that's only in memory: `-Z`.
        case unnamedFile(Int32)
        /// `-F`, by `sendfile`.
        case file
        /// `-F` with what can't be mapped: a pipe, a terminal.
        case pipe
    }

    func sendBytes() {
        let payload = Payload(repeats: plan.repeatsPayload), unnamed = plan.isZeroCopy ? UnnamedFile(repeats: plan.repeatsPayload) : nil
        let unnamedDescriptor: Int32 = switch unnamed {
        case let .some(file): file.descriptor
        case .none: -1
        }
        let block = plan.blockByteCount, isPaced = plan.rate > 0
        // The largest call: a block, or as many as fit.
        let callByteCount = plan.gathersBlocks ? max(Payload.largestCall / block, 1) * block : block
        // Without a rate, what's taken from the budget at a time.
        let turnBlockCount = max(Payload.largestCall / block, 1)
        let pacing = isPaced ? Pacing(bitsPerSecond: plan.rate, start: plan.start, blockByteCount: block, burst: plan.burst, maximumBatch: turnBlockCount) : nil
        var states = streams.map { _ in SendingState() }
        let sources: [Source] = streams.map { stream in
            guard stream.file >= 0 else { return unnamedDescriptor >= 0 ? .unnamedFile(unnamedDescriptor) : .memory }
            var status = stat()
            // Unsafe: fills the structure. Safe: it's one of its own type.
            return unsafe fstat(stream.file, &status) == 0 && status.st_mode & S_IFMT == S_IFREG ? .file : .pipe
        }
        // (Only for pipes: a block read, and how much of it is left.)
        var pipeBuffers = [[UInt8]](repeating: [], count: streams.count)
        var unfinishedCount = streams.count
        // (What a pipe has is waited for: the thread must be free to end.)
        for index in streams.indices { if case .pipe = sources[index] { states[index].awaitsFile = true } }

        while !control.isStopping, unfinishedCount > 0 {
            let time = isPaced ? now() : 0
            var next = UInt64.max
            for index in streams.indices where !states[index].isBlocked && !states[index].awaitsFile && !states[index].isFinished {
                guard states[index].due <= time else {
                    next = min(next, states[index].due)
                    continue
                }
                var state = states[index], isSpent = false
                let stream = streams[index]
                if state.pending == 0 {
                    let wanted = pacing.map { $0.batch(at: time, after: state.byteCount) } ?? turnBlockCount
                    state.pending = control.claim(wanted) &* block
                    isSpent = state.pending == 0
                    state.isFinished = isSpent
                }
                var callCount = 0
                sending: while state.pending > 0, callCount < Self.turnCallCount {
                    callCount &+= 1
                    // (A call that was cut short is made up for, so that the next ones are whole blocks again.)
                    let cut = state.pending % block, wanted = min(cut > 0 && !plan.gathersBlocks ? cut : callByteCount, state.pending)
                    let count: Int, isAtEnd: Bool
                    switch sources[index] {
                    case .memory: (count, isAtEnd) = (payload.write(wanted, to: stream.descriptor), false)
                    case let .unnamedFile(file): (count, isAtEnd) = Self.sendFile(file, from: 0, min(wanted, Payload.largestCall), to: stream.descriptor)
                    case .file: (count, isAtEnd) = Self.sendFile(stream.file, from: state.fileOffset, wanted, to: stream.descriptor)
                    case .pipe:
                        guard !pipeBuffers[index].isEmpty || state.isReadable else {
                            state.awaitsFile = true
                            break sending
                        }
                        state.isReadable = false
                        (count, isAtEnd) = Self.sendPipe(stream.file, &pipeBuffers[index], min(block, state.pending), to: stream.descriptor)
                    }
                    if count > 0 {
                        state.byteCount &+= count
                        state.pending &-= count
                        state.fileOffset &+= Int64(count)
                        stream.counters.setByteCount(state.byteCount)
                    }
                    if isAtEnd {
                        state.isFinished = true
                        break
                    }
                    if count < wanted, count >= 0 || errno == EAGAIN, state.pending > 0 {
                        if case .pipe = sources[index], count > 0 { continue }
                        state.isBlocked = true
                        queue.watchWritingOnce(stream.descriptor)
                        break
                    }
                    if count < 0, !Self.isPassing(errno) {
                        stream.counters.setFailure(errno)
                        control.tellFailure()
                        // (The others send its share, and all of a block that went in part.)
                        control.giveBack((state.pending &+ block &- 1) / block)
                        state.isFinished = true
                        break
                    }
                }
                if state.isFinished {
                    unfinishedCount -= 1
                    // The other end counts whole blocks, unless it's told that nothing follows (and iperf3's server drops what it hasn't read when the test ends).
                    if !isSpent || !plan.keepsStreamsOpen { shutdown(stream.descriptor, SHUT_WR) }
                } else if !state.isBlocked, !state.awaitsFile {
                    state.due = state.pending > 0 ? time : pacing?.due(after: state.byteCount) ?? 0
                    next = min(next, state.due)
                }
                states[index] = state
            }
            guard unfinishedCount > 0 else { continue }
            // (Those that can go on don't keep the ones waiting that can again: the queue is asked every time.)
            if next <= time, !states.contains(where: { $0.isBlocked || $0.awaitsFile }) { continue }
            let deadline = next == .max ? Deadline.none : Deadline(time: next), awaitsFiles = states.contains { $0.awaitsFile }
            var count = queue.wait(until: awaitsFiles ? Deadline(time: 0) : deadline)
            if awaitsFiles, count == 0 {
                waitForFiles(&states, deadline)
                count = queue.wait(until: Deadline(time: 0))
            }
            for index in 0..<count {
                if case let .writable(descriptor)? = queue.event(at: index), let index = self.index(of: descriptor) { states[index].isBlocked = false }
            }
        }
        if unfinishedCount == 0 { control.finishWorker() }
    }

    /// Waits until a file that's waited for has something, or the queue. (`kevent` alone hears nothing of what's written to a named pipe.)
    private func waitForFiles(_ states: inout [SendingState], _ deadline: Deadline) {
        let waiting = states.indices.filter { states[$0].awaitsFile }
        let areReadable = waitUntilReadable(waiting.map { streams[$0].file } + [queue.pollDescriptor], deadline)
        for (isReadable, index) in zip(areReadable, waiting) where isReadable {
            states[index].awaitsFile = false
            states[index].isReadable = true
        }
    }

    /// - Returns: How many bytes went, or -1 with `errno`; and whether the file ended.
    private static func sendFile(_ file: Int32, from offset: Int64, _ byteCount: Int, to descriptor: Int32) -> (Int, isAtEnd: Bool) {
        var count = off_t(byteCount)
        // Unsafe: `sendfile` reads and writes the count. Safe: a value of its type. What went before an error is in it.
        let result = unsafe sendfile(file, descriptor, offset, &count, nil, 0)
        guard count == 0 else { return (Int(count), false) }
        return result == 0 ? (0, true) : (-1, false)
    }

    /// Sends what's left of the block that was read, or of the next.
    private static func sendPipe(_ file: Int32, _ buffer: inout [UInt8], _ byteCount: Int, to descriptor: Int32) -> (Int, isAtEnd: Bool) {
        if buffer.isEmpty {
            // Unsafe: `read` fills the array's room. Safe: it's told its size, and the array takes as many as came.
            buffer = unsafe [UInt8](unsafeUninitializedCapacity: byteCount) { room, count in count = max(unsafe read(file, room.baseAddress!, byteCount), 0) }
            if buffer.isEmpty { return (0, true) }
        }
        // Unsafe: `write` reads the array. Safe: it's told its size.
        let count = buffer.withUnsafeBytes { unsafe write(descriptor, $0.baseAddress!, $0.count) }
        if count > 0 { buffer.removeFirst(count) }
        return (count, false)
    }
}
