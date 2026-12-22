import Benchmark
import Bytes
import BytesAsync
import BytesCompression
import BytesCrypto
import BytesTestSupport
import Foundation

// Pipelines: compression and encryption composed, as a server sending HTTP-compressed bodies over TLS does, and back.
// (BytesCrypto's own rows, the AEADs and TLS records alone among them, moved to Bytes' CryptoBenchmarks on 2026-12-21.)

/// A sample, the pipelines that send and receive it, and their buffers.
final class PipelineFixture {
    let input: [UInt8]
    var wire: [UInt8]
    var plain: [UInt8]
    var middle: [UInt8]
    var deflateSend: Pipeline<DeflateEncoder, TLSRecordSealer>
    var deflateReceive: Pipeline<TLSRecordOpener, DeflateDecoder>
    var brotliSend: Pipeline<BrotliEncoder, TLSRecordSealer>
    var brotliReceive: Pipeline<TLSRecordOpener, BrotliDecoder>
    var deflateAlone = DeflateEncoder(format: .raw, level: 1)
    var sealerAlone: TLSRecordSealer
    var openerAlone: TLSRecordOpener
    var inflateAlone = DeflateDecoder(format: .raw)
    /// The streams to receive: each sender's first, records numbered from 0.
    let deflateWire: [UInt8]
    let brotliWire: [UInt8]

    init(_ sample: Fixtures.Sample) {
        let keys = TLSKeySchedule.applicationKeys(sharedSecret: [UInt8](repeating: 3, count: 32).span.bytes).server
        input = sample.bytes
        wire = [UInt8](repeating: 0, count: input.count * 2 + (1 << 20))
        plain = [UInt8](repeating: 0, count: input.count + (1 << 20))
        middle = [UInt8](repeating: 0, count: input.count * 2 + (1 << 20))
        deflateSend = DeflateEncoder(format: .raw, level: 1).then(TLSRecordSealer(keys: keys))
        deflateReceive = TLSRecordOpener(keys: keys).then(DeflateDecoder(format: .raw))
        brotliSend = BrotliEncoder(quality: 5, windowBits: 18).then(TLSRecordSealer(keys: keys))
        brotliReceive = TLSRecordOpener(keys: keys).then(BrotliDecoder())
        sealerAlone = TLSRecordSealer(keys: keys)
        openerAlone = TLSRecordOpener(keys: keys)
        // (The count first: in `wire.prefix(send(into: &wire))`, `wire` is read before the send writes, so the prefix
        // is of the old, empty array.)
        let deflateCount = pipelineSend(&deflateSend, input, into: &wire)
        deflateWire = Array(wire.prefix(deflateCount))
        let brotliCount = pipelineSend(&brotliSend, input, into: &wire)
        brotliWire = Array(wire.prefix(brotliCount))
    }

    /// Whether `count` bytes were received and are the input.
    func received(_ count: Int) -> Bool {
        count == input.count && plain.prefix(input.count).elementsEqual(input)
    }
}

/// Compress-then-seal and open-then-decompress pipelines over web assets: a flush per 16 KB of input sent,
/// 64 KB pieces received. Each iteration is one whole stream through pipelines built once and reset.
func registerPipelineBenchmarks() {
    for sample in Fixtures.samples where sample.name == "Main.js" || sample.name == "JSON" {
        let configuration = Fixtures.configuration(forByteCount: sample.byteCount)
        let fixture = Lazy { PipelineFixture(sample) }
        register("Pipeline deflate 1 + TLS send \(sample.label): Bytes", configuration: configuration, fixture, check: { f, count in
            sendRoundTrips(count, &f.deflateSend, &f.deflateReceive, input: f.input, wire: &f.wire, plain: &f.plain)
        }) { f in
            pipelineSend(&f.deflateSend, f.input, into: &f.wire)
        }
        register("Pipeline TLS + inflate receive \(sample.label): Bytes", configuration: configuration, fixture, check: { $0.received($1) }) { f in
            f.deflateReceive.first.reset(sequence: 0)
            return pipelineReceive(&f.deflateReceive, f.deflateWire, into: &f.plain)
        }
        // The same work as two passes through a buffer of the whole stream, no pipeline: its overhead.
        register("Two passes deflate 1, then TLS send \(sample.label): Bytes", configuration: configuration, fixture, check: { $1 > 0 }) { f in
            let compressed = pipelineSend(&f.deflateAlone, f.input, into: &f.middle)
            return pipelineSend(&f.sealerAlone, f.middle, count: compressed, into: &f.wire)
        }
        register("Two passes TLS, then inflate receive \(sample.label): Bytes", configuration: configuration, fixture, check: { $0.received($1) }) { f in
            f.openerAlone.reset(sequence: 0)
            let opened = pipelineReceive(&f.openerAlone, f.deflateWire, into: &f.middle)
            return pipelineReceive(&f.inflateAlone, f.middle, count: opened, into: &f.plain)
        }
        register("Pipeline brotli 5 + TLS send \(sample.label): Bytes", configuration: configuration, fixture, check: { f, count in
            sendRoundTrips(count, &f.brotliSend, &f.brotliReceive, input: f.input, wire: &f.wire, plain: &f.plain)
        }) { f in
            pipelineSend(&f.brotliSend, f.input, into: &f.wire)
        }
        register("Pipeline TLS + brotli receive \(sample.label): Bytes", configuration: configuration, fixture, check: { $0.received($1) }) { f in
            f.brotliReceive.first.reset(sequence: 0)
            return pipelineReceive(&f.brotliReceive, f.brotliWire, into: &f.plain)
        }

        // SocketStream's senders: 256 KB batches, each flushed. Brotli at quality 1 with a 256 KB window, and the
        // parallel DEFLATE encoder on the performance cores in 64 KB chunks, with a buffer of a batch and a chunk.
        guard sample.name == "Main.js" else { continue }
        let consumer = Lazy { ConsumerPipelineFixture(sample) }
        register("Pipeline brotli 1 window 18 + TLS send \(sample.label): Bytes, 256 KB batches", configuration: configuration, consumer, check: {
            f, count in sendRoundTrips(count, &f.brotliSend, &f.brotliReceive, input: f.input, wire: &f.wire, plain: &f.plain, batch: 256 << 10)
        }) { f in
            pipelineSend(&f.brotliSend, f.input, batch: 256 << 10, into: &f.wire)
        }
        register(
            "Pipeline parallel deflate 1 (\(performanceCores) lanes, 64 KB chunks) + TLS send \(sample.label): Bytes, 256 KB batches",
            configuration: configuration, consumer, check: { f, count in
                sendRoundTrips(count, &f.parallelSend, &f.deflateReceive, input: f.input, wire: &f.wire, plain: &f.plain, batch: 256 << 10)
            }
        ) { f in
            pipelineSend(&f.parallelSend, f.input, batch: 256 << 10, into: &f.wire)
        }
    }
}

/// SocketStream's sending pipelines, and receivers for checking them.
final class ConsumerPipelineFixture {
    let input: [UInt8]
    var wire: [UInt8]
    var plain: [UInt8]
    var brotliSend: Pipeline<BrotliEncoder, TLSRecordSealer>
    var parallelSend: Pipeline<ParallelDeflateEncoder, TLSRecordSealer>
    var brotliReceive: Pipeline<TLSRecordOpener, BrotliDecoder>
    var deflateReceive: Pipeline<TLSRecordOpener, DeflateDecoder>

    init(_ sample: Fixtures.Sample) {
        let keys = TLSKeySchedule.applicationKeys(sharedSecret: [UInt8](repeating: 3, count: 32).span.bytes).server
        input = sample.bytes
        wire = [UInt8](repeating: 0, count: input.count * 2 + (1 << 20))
        plain = [UInt8](repeating: 0, count: input.count + (1 << 20))
        brotliSend = BrotliEncoder(quality: 1, windowBits: 18).then(TLSRecordSealer(keys: keys))
        parallelSend = ParallelDeflateEncoder(format: .raw, level: 1, chunkSize: 64 << 10, lanes: performanceCores)
            .then(TLSRecordSealer(keys: keys), bufferCapacity: (256 << 10) + (64 << 10))
        brotliReceive = TLSRecordOpener(keys: keys).then(BrotliDecoder())
        deflateReceive = TLSRecordOpener(keys: keys).then(DeflateDecoder(format: .raw))
    }
}

/// For a send's setup check: whether a stream sent again by `send` is `count` bytes (the measured run's size) and opens
/// and decodes, through `receive` from the sender's sequence number, back to `input`.
func sendRoundTrips<Encoder: ResettableByteTransform & ~Copyable, Decoder: ResettableByteTransform & ~Copyable>(
    _ count: Int, _ send: inout Pipeline<Encoder, TLSRecordSealer>, _ receive: inout Pipeline<TLSRecordOpener, Decoder>,
    input: [UInt8], wire: inout [UInt8], plain: inout [UInt8], batch: Int = 16_384
) -> Bool where Encoder.Failure == BytesError, Decoder.Failure == BytesError {
    let start = send.second.recordProtection.sequence
    let sent = pipelineSend(&send, input, batch: batch, into: &wire)
    let stream = Array(wire.prefix(sent))
    receive.first.reset(sequence: start)
    let received = pipelineReceive(&receive, stream, into: &plain)
    return sent == count && received == input.count && plain.prefix(received).elementsEqual(input)
}

/// One stream through a sending pipeline, a flush per 16 KB of input (`input`'s first `count` bytes): returns
/// the bytes out.
@inline(__always)
func pipelineSend<P: ResettableByteTransform & ~Copyable>(
    _ pipeline: inout P, _ input: [UInt8], count: Int? = nil, batch: Int = 16_384, into output: inout [UInt8]
) -> Int where P.Failure == BytesError {
    pipeline.reset()
    let total = count ?? input.count
    return output.withOutputRawSpan { span in
        var offset = 0
        repeat {
            let end = min(offset + batch, total)
            let flush: TransformFlush = end == total ? .finish : .flush
            while true {
                let progress = try! pipeline.transform(input.span.bytes.extracting(offset..<end), into: &span, flush: flush)
                offset += progress.consumed
                precondition(progress.status != .needsOutput, "The output holds the whole stream")
                if progress.status == .finished || (progress.status == .needsInput && offset == end) { break }
            }
        } while offset < total
        return span.byteCount
    }
}

/// One stream through a receiving pipeline (`input`'s first `count` bytes), in 64 KB pieces as reads would
/// deliver it: returns the bytes out. Reset first; a TLS opener's sequence is the caller's to set.
@inline(__always)
func pipelineReceive<P: ResettableByteTransform & ~Copyable>(
    _ pipeline: inout P, _ input: [UInt8], count: Int? = nil, into output: inout [UInt8]
) -> Int where P.Failure == BytesError {
    pipeline.reset()
    let total = count ?? input.count
    return output.withOutputRawSpan { span in
        var offset = 0
        while true {
            let end = min(offset + (64 << 10), total)
            let finishing = end == total
            let progress = try! pipeline.transform(input.span.bytes.extracting(offset..<end), into: &span, flush: finishing ? .finish : .none)
            offset += progress.consumed
            precondition(progress.status != .needsOutput, "The output holds the whole stream")
            // A decoder finishes; an opener at the input's end has nothing more to do.
            if progress.status == .finished || (finishing && offset == total) { break }
        }
        return span.byteCount
    }
}

// MARK: - Allocation gates

/// The pipelines allocate nothing once made. Zero thresholds in `Thresholds/` (the AEADs', TLS records', and hashes'
/// gates are Bytes' CryptoBenchmarks'):
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:Pipeline.*'
func registerPipelineAllocationBenchmarks() {
    let configuration = Fixtures.allocationConfiguration

    let pipeline = Lazy { PipelineFixture(Fixtures.Sample(name: "gate", bytes: Fixtures.gateContent())) }
    register("Allocations:Pipeline_deflate_TLS_send", configuration: configuration, pipeline, check: { f, count in
        sendRoundTrips(count, &f.deflateSend, &f.deflateReceive, input: f.input, wire: &f.wire, plain: &f.plain)
    }) { f in
        pipelineSend(&f.deflateSend, f.input, into: &f.wire)
    }
    register("Allocations:Pipeline_TLS_inflate_receive", configuration: configuration, pipeline, check: { $0.received($1) }) { f in
        f.deflateReceive.first.reset(sequence: 0)
        return pipelineReceive(&f.deflateReceive, f.deflateWire, into: &f.plain)
    }
}

// MARK: - Offloaded stages

/// A stage run on a Dispatch queue (`offloaded(to:)`), fed 64 KB pieces, its output into a buffer of the whole stream.
final class OffloadedFixture {
    let input: [UInt8]
    var stage: OffloadedTransform<DeflateEncoder>
    /// The output: raw memory, as the async forms can't borrow an array across a suspension. Allocated once, freed by
    /// `deinit`.
    let buffer: UnsafeMutableRawBufferPointer

    init(_ sample: Fixtures.Sample) {
        input = sample.bytes
        stage = DeflateEncoder(format: .raw, level: 1).offloaded(to: DispatchQueue(label: "offloaded"))
        buffer = .allocate(byteCount: DeflateEncoder.maximumCompressedSize(forByteCount: input.count, format: .raw), alignment: 64)
    }

    deinit { buffer.deallocate() }
}

/// Compresses the input through the offloaded stage in 64 KB pieces, finishing with the last: the bytes written.
func offloadedEncode(_ f: OffloadedFixture) async -> Int {
    f.stage.base.reset()
    let input = f.input, buffer = f.buffer
    var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
    var offset = 0
    while true {
        let end = min(offset + (64 << 10), input.count)
        let progress = try! await f.stage.transform(input.span.bytes.extracting(offset..<end), into: &span, flush: end == input.count ? .finish : .none)
        offset += progress.consumed
        if progress.status == .finished { break }
    }
    return span.finalize(for: buffer)
}

/// DEFLATE level 1 on a Dispatch queue: two hops per 64 KB piece on top of "Deflate 1 Main.js: Bytes, streaming 64 KB"'s
/// work (which writes into a reused window instead of one buffer).
func registerOffloadedBenchmarks() {
    guard let sample = Fixtures.samples.first(where: { $0.name == "Main.js" }) else { return }
    let fixture = Lazy { OffloadedFixture(sample) }
    Benchmark("Offloaded deflate 1 \(sample.label): Bytes, 64 KB pieces", configuration: Fixtures.largeConfiguration) { (benchmark: Benchmark) async in
        let f = fixture.value
        for _ in benchmark.scaledIterations {
            await blackHole(offloadedEncode(f))
        }
    } setup: {
        let f = fixture.value
        let count = await offloadedEncode(f)
        let output = Array(UnsafeRawBufferPointer(rebasing: f.buffer[..<count]))
        precondition(Fixtures.inflates(output[...], to: f.input), "Offloaded deflate: wrong result")
    }
}
