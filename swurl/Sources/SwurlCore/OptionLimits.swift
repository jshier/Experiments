internal import BytesSockets

extension Deadline {
    /// What an option gives for something, from `start` on: `nil` is no limit.
    static func limit(_ duration: Duration?, from start: UInt64) -> Self { duration.map { Self(after: $0.wholeNanoseconds, from: start) } ?? .none }

    /// By when a peer must have answered that a WebSocket or a WebTransport session is closed: in five seconds, unless its caller says something else.
    static func closing(_ given: Deadline?) -> Self { given ?? .in(.seconds(5)) }
}
