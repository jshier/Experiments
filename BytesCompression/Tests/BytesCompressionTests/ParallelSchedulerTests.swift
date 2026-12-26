import Bytes
import BytesAsync
import BytesCompression
import BytesCompressionAsync
import BytesReferenceCodecs
import BytesTesting
import BytesTestSupport
import Dispatch
import Synchronization
import Testing
#if canImport(Glibc)
import Glibc // `sched_yield`
#endif

/// Holds chunk 0's compression until `needed` workers have registered as waiting for a slot (each holds a chunk whose
/// slot's earlier chunk, chunk 0 or one after it, is undelivered), then lets it go, after stopping the batch if asked:
/// the call then delivers, fails, or stops with workers parked. Counts every registration. No clocks: the hooks' own
/// signals.
final class ParkGate: Sendable {
    let needed: Int
    let stops: Bool
    let registrations = Atomic(0)
    /// The batch to stop, set before it runs.
    let batch = Mutex<ChunkBatch?>(nil)
    private let release = DispatchSemaphore(value: 0)

    init(needed: Int, stops: Bool = false) {
        self.needed = needed
        self.stops = stops
    }

    var parks: Int { registrations.load(ordering: .relaxed) }

    func willCompress(_ chunk: Int) {
        if chunk == 0 { release.wait() }
    }

    func didRegister(_ worker: Int) {
        guard registrations.add(1, ordering: .relaxed).newValue == needed else { return }
        if stops { batch.withLock { $0?.stop() } }
        release.signal()
    }

    var hooks: ChunkSchedulerHooks {
        ChunkSchedulerHooks(willCompress: { self.willCompress($0) }, didRegister: { self.didRegister($0) })
    }
}

/// Delays from a hook: 0–199 `sched_yield`s a third of the time, varying with a counter and a seed (no clocks).
final class Jitter: Sendable {
    let seed: UInt64
    let tick = Atomic(0)

    init(seed: UInt64) {
        self.seed = seed
    }

    func yields(for value: Int) {
        let t = UInt64(truncatingIfNeeded: tick.wrappingAdd(1, ordering: .relaxed).oldValue &+ value)
        var h = (t ^ seed) &* 0x9E37_79B9_7F4A_7C15
        h ^= h >> 29
        guard h % 3 == 0 else { return }
        for _ in 0..<Int(h % 200) {
            sched_yield()
        }
    }
}

/// A batch to stop from a hook (set before it runs).
final class HeldBatch: Sendable {
    let batch = Mutex<ChunkBatch?>(nil)

    func stop() {
        batch.withLock { $0?.stop() }
    }
}

/// The parallel encoders' scheduler (`ChunkScheduler`) with workers parked: chunk 0 held (`ParkGate`) until every
/// other worker waits for a slot, then delivered, failed, or stopped. After every call nothing is registered and no
/// semaphore keeps a signal (`schedulerIsQuiescent`): each registration was signalled exactly once.
///
/// 2 MB in 32 KB chunks is 64 chunks, more than the slots (`lanes + max(2, lanes / 2)`) plus the other workers' chunks
/// that wait, so every worker but chunk 0's parks.
@Suite(.enabled(if: Machine.cores > 1, "parks one worker while another runs"))
struct ParallelSchedulerTests {
    /// Workers that are parked at once: `concurrentPerform` runs no more than there are cores, and the gate would wait for the rest forever.
    static let lanes = min(8, Machine.cores), manyLanes = min(12, Machine.cores)

    /// Text-like input that compresses: `count` bytes.
    static func input(_ count: Int, seed: UInt64 = 7) -> [UInt8] {
        var rng = SplitMix64(seed: seed)
        var bytes = [UInt8](repeating: 0, count: count)
        for i in bytes.indices {
            bytes[i] = UInt8(0x61 + (i / 7) % 13) ^ UInt8(truncatingIfNeeded: rng.next() & 0x3)
        }
        return bytes
    }

    static func encode(_ encoder: inout ParallelBrotliEncoder, _ data: [UInt8]) throws(BytesError) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: encoder.maximumCompressedSize(forByteCount: data.count))
        let produced = try output.withOutputRawSpan { span throws(BytesError) in
            try encoder.compressAll(data.span.bytes, into: &span)
            return span.byteCount
        }
        return Array(output[..<produced])
    }

    /// Runs a batch of `encoder`'s over `data`, stopped by `stopping` (which gets it before it runs).
    static func stoppedBatch(
        _ encoder: inout ParallelDeflateEncoder, _ data: [UInt8], stopping: (ChunkBatch) -> Void
    ) throws -> ChunkDelivery {
        var output = [UInt8](repeating: 0, count: encoder.maximumCompressedSize(forByteCount: data.count))
        var delivery = ChunkDelivery()
        _ = try output.withOutputRawSpan { span throws(BytesError) in
            let job = try encoder.begin(byteCount: data.count, into: &span)
            _ = data.span.bytes.withLentBytes { source in
                span.withLentFreeCapacity { target in
                    let batch = encoder.batch(job, input: source, output: target)
                    stopping(batch)
                    delivery = batch.run()
                    return delivery.produced
                }
            }
            return 0
        }
        return delivery
    }

    /// Parked workers are woken in turn as chunk 0 and those after it are delivered: the stream is a plain call's, in
    /// every form, for DEFLATE and Brotli. (Eight of the encoder's own workers have to run at once, on threads a full suite's
    /// synchronous tests may hold for over two minutes: half a second alone.)
    @Test(.ownThreads(timeLimit: .minutes(6)))
    func deliversWithWorkersParked() async throws {
        let data = Self.input(2 << 20)
        var reference = ParallelDeflateEncoder(format: .gzip, level: 1, chunkSize: 32 << 10, lanes: Self.lanes)
        let expected = try parallelEncodeAll(&reference, data)
        #expect(zlibDecompress(expected, format: .gzip) == .decoded(data))
        var encoder = ParallelDeflateEncoder(format: .gzip, level: 1, chunkSize: 32 << 10, lanes: Self.lanes)
        var output = [UInt8](repeating: 0, count: expected.count + 1024)
        let pointer = output.withUnsafeMutableBytes { $0 }
        for form in 0..<3 {
            let gate = ParkGate(needed: Self.lanes - 1)
            encoder.schedulerHooks = gate.hooks
            var span = OutputRawSpan(buffer: pointer, initializedCount: 0)
            switch form {
            case 0: try encoder.compressAll(data.span.bytes, into: &span)
            case 1: try await encoder.compressAllConcurrently(data.span.bytes, into: &span)
            default: try await encoder.compressAll(data.span.bytes, into: &span, on: DispatchQueue(label: "test"))
            }
            #expect(Array(output[..<span.finalize(for: pointer)]) == expected, "form \(form)")
            #expect(gate.parks >= Self.lanes - 1, "form \(form)")
            let quiescent = encoder.schedulerIsQuiescent
            #expect(quiescent, "form \(form)")
        }

        var brotliReference = ParallelBrotliEncoder(quality: 1, chunkSize: 32 << 10, historySize: 32 << 10, lanes: Self.lanes)
        let brotliExpected = try Self.encode(&brotliReference, data)
        #expect(googleBrotliDecompress(brotliExpected) == .decoded(data))
        var brotli = ParallelBrotliEncoder(quality: 1, chunkSize: 32 << 10, historySize: 32 << 10, lanes: Self.lanes)
        let gate = ParkGate(needed: Self.lanes - 1)
        brotli.schedulerHooks = gate.hooks
        #expect(try Self.encode(&brotli, data) == brotliExpected)
        #expect(gate.parks >= Self.lanes - 1)
        let quiescent = brotli.schedulerIsQuiescent
        #expect(quiescent)
    }

    /// Output too small for chunk 0 while every other worker is parked: the failure wakes them all, the call throws,
    /// and the encoder's next call gives the whole stream. Cuts later in the stream too, and Brotli's.
    @Test(.timeLimit(.minutes(2)))
    func outputTooSmallWithWorkersParked() throws {
        let data = Self.input(2 << 20)
        var reference = ParallelDeflateEncoder(format: .gzip, level: 1, chunkSize: 32 << 10, lanes: Self.lanes)
        let expected = try parallelEncodeAll(&reference, data)
        var encoder = ParallelDeflateEncoder(format: .gzip, level: 1, chunkSize: 32 << 10, lanes: Self.lanes)
        for capacity in [12, 100, expected.count / 3, expected.count - 9] {
            let gate = ParkGate(needed: Self.lanes - 1)
            encoder.schedulerHooks = gate.hooks
            var output = [UInt8](repeating: 0, count: capacity)
            output.withUnsafeMutableBytes { buffer in
                var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
                #expect(throws: BytesError.insufficientCapacity) { try encoder.compressAll(data.span.bytes, into: &span) }
                _ = span.finalize(for: buffer)
            }
            #expect(gate.parks >= Self.lanes - 1, "capacity \(capacity)")
            let quiescent = encoder.schedulerIsQuiescent
            #expect(quiescent, "capacity \(capacity)")
        }
        encoder.schedulerHooks = ChunkSchedulerHooks()
        #expect(try parallelEncodeAll(&encoder, data) == expected)

        var brotli = ParallelBrotliEncoder(quality: 1, chunkSize: 32 << 10, lanes: Self.lanes)
        let gate = ParkGate(needed: Self.lanes - 1)
        brotli.schedulerHooks = gate.hooks
        var output = [UInt8](repeating: 0, count: 100)
        output.withUnsafeMutableBytes { buffer in
            var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
            #expect(throws: BytesError.insufficientCapacity) { try brotli.compressAll(data.span.bytes, into: &span) }
            _ = span.finalize(for: buffer)
        }
        #expect(gate.parks >= Self.lanes - 1)
        let quiescent = brotli.schedulerIsQuiescent
        #expect(quiescent)
    }

    /// A batch stopped while every worker but chunk 0's is parked: the parked ones are woken by the deliveries of the
    /// chunks they wait for (taken before the stop, so delivered), the batch ends, and the encoder works after.
    @Test(.timeLimit(.minutes(2)))
    func stoppedWithWorkersParked() throws {
        let data = Self.input(2 << 20)
        var encoder = ParallelDeflateEncoder(format: .gzip, level: 1, chunkSize: 32 << 10, lanes: Self.lanes)
        let gate = ParkGate(needed: Self.lanes - 1, stops: true)
        encoder.schedulerHooks = gate.hooks
        let delivery = try Self.stoppedBatch(&encoder, data) { batch in gate.batch.withLock { $0 = batch } }
        #expect(delivery.cancelled && !delivery.failed)
        #expect(gate.parks >= Self.lanes - 1)
        let quiescent = encoder.schedulerIsQuiescent
        #expect(quiescent)
        encoder.schedulerHooks = ChunkSchedulerHooks()
        var fresh = ParallelDeflateEncoder(format: .gzip, level: 1, chunkSize: 32 << 10, lanes: Self.lanes)
        #expect(try parallelEncodeAll(&encoder, data) == parallelEncodeAll(&fresh, data))
    }

    /// Jittered: on up to 12 lanes, chunk 0 held until the others wait, chunks and registrations delayed by varying numbers of
    /// yields, and a delay between clearing a registration and signalling it; every call the plain stream, quiescent.
    @Test(.timeLimit(.minutes(2)))
    func jitteredWithWorkersParked() throws {
        let data = Self.input(2 << 20, seed: 11)
        var reference = ParallelDeflateEncoder(format: .raw, level: 1, chunkSize: 32 << 10, lanes: Self.manyLanes)
        let expected = try parallelEncodeAll(&reference, data)
        var encoder = ParallelDeflateEncoder(format: .raw, level: 1, chunkSize: 32 << 10, lanes: Self.manyLanes)
        for round in 0..<4 {
            let gate = ParkGate(needed: Self.manyLanes - 1)
            let jitter = Jitter(seed: UInt64(round))
            encoder.schedulerHooks = ChunkSchedulerHooks(
                willCompress: { chunk in
                    jitter.yields(for: chunk)
                    gate.willCompress(chunk)
                },
                didRegister: { worker in
                    jitter.yields(for: worker)
                    gate.didRegister(worker)
                },
                willSignal: { worker in jitter.yields(for: worker) }
            )
            #expect(try parallelEncodeAll(&encoder, data) == expected, "round \(round)")
            #expect(gate.parks >= Self.manyLanes - 1, "round \(round)")
            let quiescent = encoder.schedulerIsQuiescent
            #expect(quiescent, "round \(round)")
        }
    }
}

/// The 2026-12-20 review's stress probe: random sizes, lane counts 2–32, a slow chunk that moves, delays at every hook
/// (between registering and waiting, between clearing a registration and signalling it), and each call delivering,
/// failing for room, stopped at a varying chunk, or run as a task group; after each, the stream checked and the
/// scheduler quiescent.
@Suite(.bulk) struct ParallelSchedulerBulkTests {
    @Test(.ownThreads(timeLimit: .minutes(10)))
    func stress() async throws {
        let base = ParallelSchedulerTests.input(3 << 20, seed: 3)
        var rng = SplitMix64(seed: 99)
        for lanes in [2, 3, 5, 8, 13, 16, 24, 32] {
            var encoder = ParallelDeflateEncoder(format: .gzip, level: 1, chunkSize: 32 << 10, lanes: lanes)
            var reference = ParallelDeflateEncoder(format: .gzip, level: 1, chunkSize: 32 << 10, lanes: lanes)
            for _ in 0..<40 {
                let size = Int.random(in: (lanes * (96 << 10))...min(3 << 20, lanes * (128 << 10)), using: &rng)
                let data = Array(base[..<size])
                let expected = try parallelEncodeAll(&reference, data)
                let slow = Int.random(in: 0..<(lanes + 2), using: &rng)
                let stopAt = Int.random(in: -1..<12, using: &rng)
                let jitter = Jitter(seed: rng.next())
                let held = HeldBatch()
                let operation = Int.random(in: 0..<4, using: &rng)
                encoder.schedulerHooks = ChunkSchedulerHooks(
                    willCompress: { chunk in
                        if operation == 2 && chunk == stopAt { held.stop() }
                        if chunk == slow {
                            for _ in 0..<2000 {
                                sched_yield()
                            }
                        }
                        jitter.yields(for: chunk)
                    },
                    didRegister: { worker in jitter.yields(for: worker) },
                    willSignal: { worker in jitter.yields(for: worker) }
                )
                switch operation {
                case 0:
                    #expect(try parallelEncodeAll(&encoder, data) == expected, "\(lanes) lanes")
                case 1:
                    var output = [UInt8](repeating: 0, count: Int.random(in: 1..<expected.count, using: &rng))
                    output.withUnsafeMutableBytes { buffer in
                        var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
                        #expect(throws: BytesError.insufficientCapacity) { try encoder.compressAll(data.span.bytes, into: &span) }
                        _ = span.finalize(for: buffer)
                    }
                case 2:
                    let delivery = try ParallelSchedulerTests.stoppedBatch(&encoder, data) { batch in
                        if stopAt < 0 { batch.stop() }
                        held.batch.withLock { $0 = batch }
                    }
                    #expect(!delivery.failed, "\(lanes) lanes")
                default:
                    var output = [UInt8](repeating: 0, count: expected.count + 64)
                    let pointer = output.withUnsafeMutableBytes { $0 }
                    var span = OutputRawSpan(buffer: pointer, initializedCount: 0)
                    try await encoder.compressAllConcurrently(data.span.bytes, into: &span)
                    #expect(Array(output[..<span.finalize(for: pointer)]) == expected, "\(lanes) lanes, task group")
                }
                let quiescent = encoder.schedulerIsQuiescent
                #expect(quiescent, "\(lanes) lanes, operation \(operation)")
            }
        }
    }
}
