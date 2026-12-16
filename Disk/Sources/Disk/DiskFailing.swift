/// A format's error that carries Disk's: a `cancelled` case and a `disk(DiskError)` case (enum cases satisfy both
/// requirements). Gives the mapping every format wrote for itself: ``init(_:)`` and ``isCancellation``.
public protocol DiskFailing: Error, Equatable {
    /// The extraction was cancelled.
    static var cancelled: Self { get }
    /// Disk failed writing or reading.
    static func disk(_ error: DiskError) -> Self
}

public extension DiskFailing {
    /// Disk's error as the format's: Disk's cancellation as the format's own, anything else wrapped.
    ///
    /// - Parameter error: Disk's error.
    @export(implementation)
    init(_ error: DiskError) {
        self = error == .cancelled ? .cancelled : .disk(error)
    }

    /// Whether this is a cancellation, the format's own or Disk's.
    @export(implementation)
    var isCancellation: Bool { self == .cancelled || self == .disk(.cancelled) }
}
