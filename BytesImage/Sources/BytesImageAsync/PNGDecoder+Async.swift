//
//  PNGDecoder+Async.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

public import Bytes
public import BytesAsync
public import BytesImage
public import Dispatch

/// A decoder that a call has for itself, for a closure on another thread.
///
/// Unsafe: a pointer, valid until the call returns, and used by one thread at a time.
@unsafe
private struct LentDecoder: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<PNGDecoder>
}

public extension PNGDecoder {
    /// Creates a decoder with as many lanes as pay on a machine: its performance cores, up to 12. More than that wait for the one that unfilters. (On an M3 Ultra
    /// photos take 11% less time with 12 than with 8, everything else the same within 3%, for 2 to 12% more CPU time.)
    ///
    /// That's for one image at a time, soon. Who decodes many images side by side does best with a decoder of one lane for each.
    ///
    /// - Parameters:
    ///   - resources: The machine.
    ///   - maximumPixelCount: The most pixels an image may have.
    ///   - maximumRowByteCount: The most bytes a row may have in the file, unpacked.
    ///   - verifiesChecksums: Whether to check the file's checksums.
    init(resources: SystemResources, maximumPixelCount: Int = 1 << 28, maximumRowByteCount: Int = 1 << 26, verifiesChecksums: Bool = true) {
        self.init(
            maximumPixelCount: maximumPixelCount, maximumRowByteCount: maximumRowByteCount, verifiesChecksums: verifiesChecksums,
            lanes: min(12, max(1, resources.performanceCores))
        )
    }

    /// Decodes a file's image as `decode(_:as:in:orientation:into:rowByteCount:)` does, on `queue`: the calling task is suspended until it's done, and its thread is free
    /// meanwhile.
    ///
    /// ```swift
    /// var decoder = PNGDecoder(lanes: 4)
    /// let info = try await decoder.decode(file, into: &pixels, on: .global(qos: .userInitiated))
    /// ```
    ///
    /// With several lanes the others are Dispatch's too, not the threads that tasks run on: they wait for each other.
    ///
    /// - Parameters:
    ///   - file: The whole file.
    ///   - format: How to write pixels.
    ///   - space: The color space to write them in; `nil` for the file's own.
    ///   - orientation: How to turn and mirror them, as `PNGInfo.orientation(of:)` says.
    ///   - output: Where to: the first row at its start.
    ///   - rowByteCount: From a row to the next, if they're padded.
    ///   - queue: Where to run.
    /// - Returns: What the file says of its image.
    /// - Throws: `.failed` as `decode(_:as:in:orientation:into:rowByteCount:)` throws; `.cancelled` if the task is cancelled before the image is complete, within a few rows,
    ///   or a few pieces with several lanes. `decodedRowCount` says how many rows there are then: none that are sure with several lanes.
    @discardableResult
    nonisolated(nonsending) mutating func decode(
        _ file: RawSpan, as format: PixelFormat = .rgba8, in space: ColorSpace? = nil, orientation: Orientation = .up, into output: inout MutableRawSpan,
        rowByteCount: Int? = nil, on queue: DispatchQueue
    ) async throws(CancellableError<BytesError>) -> PNGInfo {
        // Unsafe: pointers that outlive their closures. Safe: decoder and output are `inout` for all of this call, so they stay where they are, and nobody else
        // uses them; the closure that does is awaited.
        let decoder = withUnsafeMutablePointer(to: &self) { unsafe LentDecoder(pointer: $0) }
        let target = output.withUnsafeMutableBytes { unsafe LentMutableBytes(buffer: $0) }
        let signal = StopSignal()
        // Unsafe: the file lent to the closure on `queue`. Safe: it's awaited.
        let result = await unsafe file.withLentBytesAsync { source in
            await withTaskCancellationHandler {
                await perform(on: queue) { () -> Result<PNGInfo, CancellableError<BytesError>> in
                    // Unsafe: what's lent. Safe: this closure's alone until it returns.
                    var pixels = unsafe MutableRawSpan(_unsafeBytes: target.buffer)
                    do throws(BytesError) {
                        return try unsafe .success(decoder.pointer.pointee.decode(
                            source.span, as: format, in: space, orientation: orientation, into: &pixels, rowByteCount: rowByteCount, stopping: signal
                        ))
                    } catch {
                        return .failure(signal.isStopped ? .cancelled : .failed(error))
                    }
                }
            } onCancel: {
                signal.stop()
            }
        }
        return try result.get()
    }
}
