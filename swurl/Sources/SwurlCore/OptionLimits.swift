internal import BytesSockets

extension Deadline {
    /// What an option gives for something, from `start` on: 0 is no limit, as in curl's options.
    static func limit(_ nanoseconds: UInt64, from start: UInt64) -> Self { nanoseconds == 0 ? .none : Self(after: nanoseconds, from: start) }
}
