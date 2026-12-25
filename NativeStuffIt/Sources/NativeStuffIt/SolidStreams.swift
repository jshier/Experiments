import BytesAsync
package import BytesCrypto
package import Disk
import Synchronization

/// StuffIt X streams holding several files' forks, decoded once per extraction: Disk's writers take files in no
/// particular order, so each decoding its fork from the stream's start (or from its own last fork) decoded a stream
/// once per file. The first writer to need such a stream decodes it whole into memory; writers needing it meanwhile
/// wait for it; each fork is a slice of it; the memory goes when the stream's last file is released.
///
/// What a fork gets is what decoding it alone gives: a fork ending before a failure (or before a CRC mismatch, which
/// only the stream's end can find) is handed on unchecked, as ``ForkReader`` hands it; one past it gets the error.
/// Streams of one file, stored streams (sliced from the archive as they are), and streams past ``maximumSize`` stay
/// with each writer's ``ForkReader``; RC4-obscured streams are shared, decrypted (each fork would decrypt from the
/// stream's start). Streams held at once stay within ``maximumHeld``: one that doesn't fit is decoded alone by the fork
/// needing it, as before, and shared by a later fork if room has been freed by then.
@safe package final class SolidStreams: @unchecked Sendable {
    /// The largest stream decoded into memory: about what a stream's decoder needs anyway (Cyanide's and Iron's blocks
    /// take 5 bytes a byte), and a bound on what a hostile stated size can reserve (untouched pages aren't resident).
    static let maximumSize = 256 << 20

    /// The most memory the streams decoded and not yet released take at once: a stream lives from its first file's write
    /// to its last file's release, so files of several streams interleaved would hold them all (each up to
    /// ``maximumSize``, resident when they decode to their size).
    package static let maximumHeld = 256 << 20

    /// A stream decoded: its bytes, how many decoded before an error (all of them without one), and the error.
    @safe package struct Decoded: @unchecked Sendable {
        package let base: UnsafeMutableRawPointer?
        package let count: Int
        package let error: StuffItError?
    }

    enum Status {
        /// Not shared (one file, stored, too large), or done with: its forks decode as they did.
        case unshared
        case idle
        case decoding
        case ready(Decoded)
    }

    struct State: ~Copyable {
        var statuses: [Status]
        /// Files still to release, per stream.
        var users: [Int]
        /// Bytes of the streams decoding or decoded, not yet freed (at most ``maximumHeld``).
        var held = 0
        /// The most `held` has been.
        var peakHeld = 0
        /// Writers waiting for any stream (woken when one is ready; each checks its own again).
        var waiters = WaiterQueue<Continuation<Void, Never>>(capacity: 4)
    }

    let state: Mutex<State>
    /// This extraction's ``maximumHeld`` (smaller in tests).
    let maximumHeld: Int
    /// A fork covering each shared stream, as ``ForkReader`` decodes it; `nil` for the others.
    let wholeStreams: [StuffItFork?]

    /// The archive's StuffIt X streams that two or more files' forks share (links aren't counted: they're read while
    /// planning), among the files of `subset` (`nil`: every file; an extraction of a subset plans no others, so they'd
    /// never release a stream).
    package init(archive: StuffItArchive, maximumHeld: Int = SolidStreams.maximumHeld, subset: EntrySubset? = nil) {
        self.maximumHeld = maximumHeld
        let streamCount = archive.streams.count
        var users = [Int](repeating: 0, count: streamCount)
        var whole = [StuffItFork?](repeating: nil, count: streamCount)
        if archive.format == .stuffItX {
            let entries = archive.entries
            for position in entries.indices where !archive.records[position].isDirectory && !archive.records[position].isLink {
                if let subset, subset.membership(of: position) != .selected { continue }
                let forks = entries.forks(of: position)
                let second = Self.secondStream(forks)
                for fork in [forks.resource, second] {
                    guard let fork, fork.stream >= 0 else { continue }
                    let index = Int(fork.stream)
                    users[index] += 1
                    let stream = archive.streams[index]
                    if whole[index] == nil, fork.method != .storedX, stream.size <= Self.maximumSize {
                        whole[index] = StuffItFork(
                            size: stream.size, packedSize: fork.packedSize, method: fork.method, crc: 0, isEncrypted: fork.isEncrypted,
                            offset: 0, stream: fork.stream
                        )
                    }
                }
            }
            for index in 0..<streamCount where users[index] < 2 {
                whole[index] = nil
            }
        }
        let statuses = (0..<streamCount).map { index -> Status in whole[index] != nil ? .idle : .unshared }
        wholeStreams = whole
        state = Mutex(State(statuses: statuses, users: users))
    }

    /// A file's data fork, unless the resource fork is in the same stream (a file is one user of a stream).
    static func secondStream(_ forks: (resource: StuffItFork?, data: StuffItFork?)) -> StuffItFork? {
        guard let data = forks.data, data.stream != forks.resource?.stream else { return nil }
        return data
    }

    /// The most memory the streams held at once took.
    package var peakHeld: Int {
        state.withLock { $0.peakHeld }
    }

    /// The streams decoding or decoded and not yet released: 0 once every file using a shared stream is done (the tests'
    /// check that a stream goes with its last file, not when the source does).
    package var heldStreams: Int {
        state.withLock { state in
            state.statuses.count { status in
                switch status {
                case .decoding, .ready: true
                case .unshared, .idle: false
                }
            }
        }
    }

    /// Whether `fork` is a slice of a shared stream: decided once, so other forks (every fork of other formats) go
    /// straight to their reader.
    package func isShared(_ fork: StuffItFork) -> Bool {
        fork.stream >= 0 && wholeStreams[Int(fork.stream)] != nil
    }

    deinit {
        // Streams whose files were never all released (planned files that failed before being scheduled).
        state.withLock { state in
            for case let .ready(decoded) in state.statuses {
                // Unsafe: frees a stream's bytes. Safe: no writer runs once the source is gone.
                if let base = unsafe decoded.base { unsafe base.deallocate() }
            }
        }
    }

    /// The stream of `fork`, decoded: by this writer with `reader` if no one has started it, else once the writer that
    /// did is done; `nil` if it isn't shared (the fork decodes alone).
    package nonisolated(nonsending) func decoded(
        for fork: StuffItFork, in archive: StuffItArchive, reader: inout ForkReader, password: SecretBytes?
    ) async -> Decoded? {
        guard fork.stream >= 0 else { return nil }
        let index = Int(fork.stream)
        enum Step {
            case unshared
            case decode
            case ready(Decoded)
            case wait
        }
        while true {
            let step: Step = state.withLock { state in
                switch state.statuses[index] {
                case .unshared: return .unshared
                case .idle:
                    // Over the budget: this fork decodes alone; the stream stays idle for a later one.
                    let size = max(1, wholeStreams[index]?.size ?? 0)
                    guard size <= maximumHeld - state.held else { return .unshared }
                    state.held += size
                    state.peakHeld = max(state.peakHeld, state.held)
                    state.statuses[index] = .decoding
                    return .decode
                case .decoding: return .wait
                case let .ready(decoded): return .ready(decoded)
                }
            }
            switch step {
            case .unshared:
                return nil
            case let .ready(decoded):
                return decoded
            case .wait:
                await wait(in: state) { state, continuation in
                    if case .decoding = state.statuses[index] {
                        state.waiters.append(continuation.take()!)
                        return nil
                    }
                    return ()
                }
            case .decode:
                let decoded = await decode(index, in: archive, reader: &reader, password: password)
                let waiters = state.withLock { state in
                    state.statuses[index] = .ready(decoded)
                    return state.waiters.removeAll()
                }
                waiters.resumeAll()
                return decoded
            }
        }
    }

    /// Decodes stream `index` whole into new memory, stopping at its first error.
    nonisolated(nonsending) func decode(_ index: Int, in archive: StuffItArchive, reader: inout ForkReader, password: SecretBytes?) async -> Decoded {
        guard let whole = wholeStreams[index] else { return unsafe Decoded(base: nil, count: 0, error: .invalidHeader("a stream")) }
        // Unsafe: the stream's memory. Safe: `whole.size` bytes, filled below only up to that size; freed once, by the
        // stream's last file or the deinit.
        let base = UnsafeMutableRawPointer.allocate(byteCount: max(1, whole.size), alignment: 16)
        var count = 0
        do throws(StuffItError) {
            try await reader.decode(whole, of: "", in: archive, password: password) { (piece: RawSpan) throws(StuffItError) in
                // Cancelled: stop here (forks past this point get `.cancelled`, as they would decoding alone).
                if Task.isCancelled { throw .cancelled }
                let take = min(piece.byteCount, whole.size - count)
                // Unsafe: copies the piece. Safe: `take` bytes fit after `count` in the stream's memory.
                piece.extracting(..<take).withUnsafeBytes { unsafe (base + count).copyMemory(from: $0.baseAddress!, byteCount: take) }
                count += take
            }
            return unsafe Decoded(base: base, count: count, error: nil)
        } catch {
            return unsafe Decoded(base: base, count: count, error: error)
        }
    }

    /// A file using the streams of `forks` is done (written, skipped, or failed): a stream's memory goes with its last.
    package func release(_ forks: (resource: StuffItFork?, data: StuffItFork?)) {
        let second = Self.secondStream(forks)
        for fork in [forks.resource, second] {
            // Only shared streams count users: no lock for the others.
            guard let fork, isShared(fork) else { continue }
            let index = Int(fork.stream)
            let freed: UnsafeMutableRawPointer? = unsafe state.withLock { state in
                state.users[index] -= 1
                guard state.users[index] <= 0 else { return nil }
                guard case let .ready(decoded) = state.statuses[index] else {
                    if case .idle = state.statuses[index] { state.statuses[index] = .unshared }
                    return nil
                }
                state.statuses[index] = .unshared
                state.held -= max(1, wholeStreams[index]?.size ?? 0)
                return unsafe decoded.base
            }
            // Unsafe: frees the stream's bytes. Safe: its last file is done; no other writer holds a view of them.
            if let freed = unsafe freed { unsafe freed.deallocate() }
        }
    }
}
