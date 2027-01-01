//
//  PNGEncoder+Async.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

public import Bytes
public import BytesAsync
public import BytesImage
public import Dispatch

/// An encoder and a buffer that a call has for itself, for a closure on another thread.
///
/// Unsafe: pointers, valid until the call returns, and used by one thread at a time.
@unsafe
private struct LentEncoder: @unchecked Sendable {
    let encoder: UnsafeMutablePointer<PNGEncoder>
    let output: UnsafeMutablePointer<ByteBuffer>
}

public extension PNGEncoder {
    /// Creates an encoder with a lane for each of a machine's performance cores.
    ///
    /// That's for one image at a time, soon. Who encodes many images side by side does best with an encoder of one lane for each.
    ///
    /// - Parameters:
    ///   - resources: The machine.
    ///   - compression: How much work goes into a smaller file.
    ///   - reductions: What may be left out.
    ///   - bandByteCount: About how many bytes of rows one lane encodes at a time. The files differ by it, so it doesn't follow the machine: with 24 lanes an image of 6 MB of
    ///     pixels takes 4 to 17% less time in bands of 128 KB.
    init(resources: SystemResources, _ compression: Compression = .level(6), reductions: Reductions = [], bandByteCount: Int = 256 << 10) {
        self.init(compression, reductions: reductions, lanes: max(1, resources.performanceCores), bandByteCount: bandByteCount)
    }

    /// Encodes an image as `encode(_:width:height:as:in:rowByteCount:appendingTo:)` does, on `queue`: the calling task is suspended until it's done, and its thread is free meanwhile.
    ///
    /// ```swift
    /// var encoder = PNGEncoder(.fast, lanes: 4)
    /// try await encoder.encode(pixels, width: 640, height: 480, appendingTo: &file, on: .global(qos: .userInitiated))
    /// ```
    ///
    /// With several lanes the others are Dispatch's too, not the threads that tasks run on: they wait for each other.
    ///
    /// - Parameters:
    ///   - pixels: The rows from the first on.
    ///   - width: Pixels in a row.
    ///   - height: Rows.
    ///   - layout: How the pixels are in memory.
    ///   - space: What the colors mean, or `nil`.
    ///   - rowByteCount: From a row to the next, if they're padded.
    ///   - buffer: Where to append the file. It has a part of it after an error.
    ///   - queue: Where to run.
    /// - Throws: `.failed` as `encode(_:width:height:as:in:rowByteCount:appendingTo:)` throws; `.cancelled` if the task is cancelled before the image is complete. Each lane first finishes compressing the band it's at: a few
    ///   milliseconds, at the highest levels some 15, but as many seconds as a band of 64 MB takes.
    nonisolated(nonsending) mutating func encode(
        _ pixels: RawSpan, width: Int, height: Int, as layout: PixelLayout = .rgba8, in space: ColorSpace? = nil, rowByteCount: Int? = nil,
        appendingTo buffer: inout ByteBuffer, on queue: DispatchQueue
    ) async throws(CancellableError<BytesError>) {
        // Unsafe: pointers that outlive their closures. Safe: encoder and buffer are `inout` for all of this call, so they stay where they are, and nobody else
        // uses them; the closure that does is awaited.
        let encoder = withUnsafeMutablePointer(to: &self) { unsafe $0 }
        let output = withUnsafeMutablePointer(to: &buffer) { unsafe $0 }
        let lent = unsafe LentEncoder(encoder: encoder, output: output)
        let signal = StopSignal()
        // Unsafe: the pixels lent to the closure on `queue`. Safe: it's awaited.
        let result = await unsafe pixels.withLentBytesAsync { source in
            await withTaskCancellationHandler {
                await perform(on: queue) { () -> Result<Void, CancellableError<BytesError>> in
                    do throws(BytesError) {
                        // Unsafe: what's lent. Safe: this closure's alone until it returns.
                        try unsafe lent.encoder.pointee.encode(
                            source.span, width: width, height: height, as: layout, in: space, rowByteCount: rowByteCount, appendingTo: &lent.output.pointee, stopping: signal
                        )
                        return .success(())
                    } catch {
                        return .failure(signal.isStopped ? .cancelled : .failed(error))
                    }
                }
            } onCancel: {
                signal.stop()
            }
        }
        try result.get()
    }
}
