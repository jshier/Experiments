internal import Synchronization

/// How far a request is, for who shows it: counts to look at whenever it's convenient, from any thread.
///
/// ```swift
/// let progress = TransferProgress()
/// async let answer = client.response(to: url, progress: progress)
/// // … on each of a display's frames:
/// bar.fraction = progress.fractionReceived
/// ```
///
/// It has one request at a time, of an ``AsyncClient``. Nobody is told when a count changes; they change each time the client has dealt with all that had come. A redirect, or a request that's made
/// again, begins anew.
public final class TransferProgress: Sendable {
    private let received = Atomic(0), expected = Atomic(-1), sent = Atomic(0), expectedToSend = Atomic(-1)

    public init() {}

    /// The response's body's bytes that have come, as they were sent: before they're decoded, if it's compressed.
    public var receivedByteCount: Int { received.load(ordering: .relaxed) }
    /// How many there will be; `nil` where the server didn't say, or hasn't yet.
    public var expectedByteCount: Int? { Self.known(expected) }
    /// The request's body's bytes that have gone out.
    public var sentByteCount: Int { sent.load(ordering: .relaxed) }
    /// How many there will be; `nil` for a body whose size isn't known, and before it begins.
    public var expectedByteCountToSend: Int? { Self.known(expectedToSend) }

    /// How much of the response's body has come, 0 through 1; `nil` where its size isn't known.
    public var fractionReceived: Double? { Self.fraction(receivedByteCount, of: expectedByteCount) }
    /// The same of the request's.
    public var fractionSent: Double? { Self.fraction(sentByteCount, of: expectedByteCountToSend) }

    private static func known(_ count: borrowing Atomic<Int>) -> Int? {
        let count = count.load(ordering: .relaxed)
        return count < 0 ? nil : count
    }

    private static func fraction(_ count: Int, of all: Int?) -> Double? { all.map { $0 == 0 ? 1 : min(Double(count) / Double($0), 1) } }

    /// (One thread writes: each count is right by itself, which is all that's promised.)
    func update(_ info: borrowing TransferInfo) {
        received.store(info.downloaded, ordering: .relaxed)
        expected.store(info.expectedDownload, ordering: .relaxed)
        sent.store(info.uploaded, ordering: .relaxed)
        expectedToSend.store(info.expectedUpload, ordering: .relaxed)
    }
}
