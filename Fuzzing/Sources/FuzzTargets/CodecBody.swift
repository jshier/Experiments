import Bytes
import BytesCompression
import Darwin
import FuzzCore

/// What comes before a codec's stream in a fuzzer's input: which of its parameters, how it's cut up, and its size.
struct CodecHeader {
    static let byteCount = 8

    /// Which coding, window, or properties: the codec's own to read.
    var variant: Int
    /// Whether ``size`` is given to the decoder.
    var statesSize: Bool
    /// What the sizes of steps are made from.
    var cuts: UInt64
    var size: Int

    init?(_ input: RawSpan) {
        guard input.byteCount >= Self.byteCount else { return nil }
        variant = Int(input.unsafeLoad(fromByteOffset: 0, as: UInt8.self))
        statesSize = input.unsafeLoad(fromByteOffset: 1, as: UInt8.self) & 1 != 0
        cuts = UInt64(input.unsafeLoadUnaligned(fromByteOffset: 2, as: UInt16.self))
        size = Int(min(input.unsafeLoadUnaligned(fromByteOffset: 4, as: UInt32.self), UInt32(CodecBody.mostOutput)))
    }

    static func bytes(variant: Int = 0, size: Int?, cuts: UInt16 = 0) -> [UInt8] {
        let size = UInt32(clamping: size ?? 0), stated: UInt8 = size == 0 ? 0 : 1
        return [UInt8(variant), stated, UInt8(cuts & 0xFF), UInt8(cuts >> 8)] + (0..<4).map { UInt8(truncatingIfNeeded: size >> (8 * $0)) }
    }
}

/// How one way of decoding ended.
enum Decoded: Equatable {
    case bytes([UInt8])
    case failed(BytesError)
    /// More than ``CodecBody/mostOutput``: not compared.
    case tooLong
}

enum CodecBody {
    /// An input's output counts up to here.
    static let mostOutput = 1 << 20

    /// `count` bytes from malloc, filled with something that no decoder writes by chance, for `body`; AddressSanitizer sees whoever leaves them.
    static func withRoom<Result>(_ count: Int, filler: UInt8, _ body: (UnsafeMutableRawBufferPointer) -> Result) -> Result {
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: count, alignment: 1)
        defer { room.deallocate() }
        // (Not all of a megabyte for each input.)
        memset(room.baseAddress!, Int32(filler), min(count, 4096))
        return body(room)
    }

    /// `input` in memory of its exact size.
    static func withCopy<Result>(_ input: RawSpan, _ body: (RawSpan) -> Result) -> Result {
        let copy = UnsafeMutableRawBufferPointer.allocate(byteCount: input.byteCount, alignment: 1)
        defer { copy.deallocate() }
        input.withUnsafeBytes { copy.copyMemory(from: $0) }
        return body(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(copy)))
    }

    /// Decodes in one call into `capacity` bytes of room.
    static func whole(capacity: Int, filler: UInt8, _ decode: (inout OutputRawSpan) throws(BytesError) -> Void) -> Decoded {
        withRoom(capacity, filler: filler) { room in
            var output = OutputRawSpan(buffer: room, initializedCount: 0)
            do throws(BytesError) {
                try decode(&output)
            } catch {
                return .failed(error)
            }
            return .bytes(output.bytes.withUnsafeBytes { Array($0) })
        }
    }

    /// The sizes of steps: small and odd ones as often as large ones.
    static func size(_ random: inout Mutator.Random) -> Int { [1, 2, 3, 5, 7, 13, 61, 255, 1000, 4097, 20011, 65551][random.below(12)] }

    /// Decodes a step at a time: the input comes in pieces of odd sizes, and the output has room for odd sizes.
    ///
    /// - Returns: What it decoded, and what's wrong with how the decoder got there, if anything is.
    static func steps<Transform: ByteTransform & ~Copyable>(
        _ transform: inout Transform, _ input: RawSpan, unit: Int, cuts: UInt64
    ) -> (Decoded, wrong: String?) where Transform.Failure == BytesError {
        var random = Mutator.Random(seed: cuts)
        // One pattern for all of it, or another size for each call.
        let steady: (Int, Int)? = cuts % 3 == 0 ? (size(&random), size(&random)) : nil
        var output: [UInt8] = []
        var consumed = 0, available = 0, idle = 0
        while true {
            let step = steady?.0 ?? size(&random)
            // (A megabyte a byte at a time would take minutes.)
            available = min(input.byteCount, available + max(step, input.byteCount >> 10))
            let flush: TransformFlush = available == input.byteCount ? .finish : .none
            while true {
                let least = Transform.minimumOutputCapacity
                let room = max(steady?.1 ?? size(&random), least, output.count >> 8)
                let result = withCopy(input.extracting(consumed..<available)) { piece in
                    withRoom(room, filler: 0x5A) { room -> Result<TransformProgress, BytesError> in
                        var span = OutputRawSpan(buffer: room, initializedCount: 0)
                        do throws(BytesError) {
                            let progress = try transform.transform(piece, into: &span, flush: flush)
                            span.bytes.withUnsafeBytes { output.append(contentsOf: $0) }
                            guard span.byteCount == progress.produced, progress.consumed >= 0, progress.consumed <= piece.byteCount else { return .failure(.trailingData) }
                            return .success(progress)
                        } catch {
                            return .failure(error)
                        }
                    }
                }
                let progress: TransformProgress
                switch result {
                case let .success(some): progress = some
                case .failure(.trailingData): return (.failed(.trailingData), "progress that isn't what was consumed and produced")
                case let .failure(error): return (.failed(error), nil)
                }
                consumed += progress.consumed
                if output.count > mostOutput { return (.tooLong, nil) }
                idle = progress.consumed == 0 && progress.produced == 0 ? idle + 1 : 0
                switch progress.status {
                case .finished: return (.bytes(output), nil)
                case .needsOutput:
                    if idle > 3 { return (.failed(.invalidValue), "needsOutput without progress, with room for \(room)") }
                    continue
                case .needsInput:
                    if flush == .finish { return (.failed(.invalidValue), "needsInput at finish") }
                    if available - consumed >= unit + 1, progress.consumed == 0, progress.produced == 0 { return (.failed(.invalidValue), "needsInput with \(available - consumed) bytes there, unit \(unit)") }
                }
                break
            }
        }
    }

    /// Says how two answers differ, if they do. Which error it is may differ: it depends on what's looked at first.
    static func difference(_ a: Decoded, _ b: Decoded, _ names: String) -> String? {
        switch (a, b) {
        case (.tooLong, _), (_, .tooLong), (.failed, .failed): nil
        case let (.bytes(a), .bytes(b)):
            a == b ? nil : a.count == b.count ? "\(names): other bytes, from \(zip(a, b).enumerated().first { $1.0 != $1.1 }?.offset ?? 0) on" : "\(names): \(a.count) bytes and \(b.count)"
        case let (.bytes(a), .failed(error)): "\(names): decoded (\(a.count) bytes) and refused (\(error))"
        case let (.failed(error), .bytes(b)): "\(names): refused (\(error)) and decoded (\(b.count) bytes)"
        }
    }
}
