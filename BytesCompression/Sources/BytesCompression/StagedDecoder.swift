internal import Bytes

/// A decoder that stages its input (``InputStaging``) and so takes all it's given: what's the same in each around its own loop, ``decodeStaged(_:inputEnded:into:)``. Their
/// `decompress(_:into:)` and `finish(_:into:)` are ``decode(_:inputEnded:into:)`` without and with the input's end.
protocol StagedDecoder: ~Copyable {
    /// A call threw, and nothing was reset since: the state a failing call leaves mustn't be decoded from (it can give bytes that aren't the stream's).
    var failed: Bool { get set }

    /// Decodes from `input` into `output` until one of them runs out or the stream ends.
    ///
    /// - Returns: How many of `input`'s bytes were staged, and why it returned.
    mutating func decodeStaged(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> (consumed: Int, status: TransformStatus)
}

extension StagedDecoder where Self: ~Copyable {
    /// ``decodeStaged(_:inputEnded:into:)`` with what it produced counted, ``BytesError/invalidValue`` thrown by every call after one that threw, and an ended input that isn't enough an error.
    ///
    /// - Throws: As ``decodeStaged(_:inputEnded:into:)``; ``BytesError/insufficientData`` for a stream cut short.
    @inline(__always)
    mutating func decode(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        guard !failed else { throw .invalidValue }
        let before = output.byteCount
        do throws(BytesError) {
            let (consumed, status) = try decodeStaged(input, inputEnded: inputEnded, into: &output)
            guard !inputEnded || status != .needsInput else { throw .insufficientData }
            return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
        } catch {
            failed = true
            throw error
        }
    }
}
