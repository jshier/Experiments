internal import BytesSockets
internal import Darwin

/// Where received bytes go: one piece of memory, several times in each call, so that it stays in the cache; or, for a file, one large piece.
@safe
private final class Basin {
    static let pieceByteCount = 64 << 10, pieceCount = 8
    static let byteCount = pieceByteCount * pieceCount

    let bytes: UnsafeMutableRawPointer
    private let vectors: UnsafeMutablePointer<iovec>

    init(keepsAll: Bool) {
        // Unsafe: memory by its address, freed by `deinit`. Safe: every vector is set here, to bytes that are there.
        unsafe bytes = UnsafeMutableRawPointer.allocate(byteCount: keepsAll ? Self.byteCount : Self.pieceByteCount, alignment: 16384)
        unsafe vectors = UnsafeMutablePointer<iovec>.allocate(capacity: Self.pieceCount)
        for index in 0..<Self.pieceCount {
            unsafe (vectors + index).initialize(to: iovec(iov_base: keepsAll ? bytes + index * Self.pieceByteCount : bytes, iov_len: Self.pieceByteCount))
        }
    }

    deinit {
        // Unsafe: frees what `init` made. Safe: nothing else has it.
        unsafe bytes.deallocate()
        unsafe vectors.deallocate()
    }

    @inline(__always)
    func receive(from descriptor: Int32) -> Int {
        // Unsafe: `readv` writes to the vectors' bytes. Safe: it's told how many vectors there are, and each says how many bytes it has.
        unsafe readv(descriptor, vectors, Int32(Self.pieceCount))
    }
}

extension TransferWorker {
    func receiveBytes() {
        let basin = Basin(keepsAll: streams.contains { $0.file >= 0 })
        var byteCounts = [Int](repeating: 0, count: streams.count)
        receive { index in
            let stream = streams[index]
            var taken = 0
            defer { if taken > 0 { stream.counters.setLastTime(now()) } }
            // (The last time, all there is, which is no more than the socket's buffer has room for.)
            let limit = control.isStopping ? 32 << 20 : Payload.largestCall
            while taken < limit {
                let count = basin.receive(from: stream.descriptor)
                if count > 0 {
                    taken &+= count
                    byteCounts[index] &+= count
                    stream.counters.setByteCount(byteCounts[index])
                    control.didReceive(count)
                    if stream.file >= 0 { unsafe write(basin.bytes, count, to: stream.file) }
                    if count == Basin.byteCount { continue }
                    return taken
                }
                if count < 0, Self.isPassing(errno) { return taken }
                // The other end is done, or gone.
                if count < 0 {
                    stream.counters.setFailure(errno)
                    control.tellFailure()
                }
                return nil
            }
            return taken
        }
    }

    private func write(_ bytes: UnsafeMutableRawPointer, _ count: Int, to file: Int32) {
        var written = 0
        while written < count {
            // Unsafe: `write` reads what was received. Safe: the basin has that many bytes.
            let result = unsafe Darwin.write(file, bytes + written, count - written)
            if result > 0 {
                written += result
                continue
            }
            // A pipe that's full is waited for, but not when the test is over. (As iperf3: a file that takes no more doesn't end it.)
            guard result < 0, errno == EAGAIN || errno == EINTR else { return }
            while waitUntilReady(file, for: Int16(POLLOUT), Deadline(after: 50_000_000, from: now())) == 0 { if control.isStopping { return } }
        }
    }
}
