/// Keeps the failure of an option's value as it was thrown. A parser that converts values in closures (swift-argument-parser's `transform:`) wraps it in its own
/// error, and tells of it in its own words.
///
/// ```swift
/// @Option(transform: ValueFailures.recording { text throws(UsageError) in try count(text) }) var count: Int?
/// …
/// try ValueFailures.first(as: UsageError.self, in: { try Options.parse(arguments) }) { error in UsageError(Options.message(for: error)) }
/// ```
public enum ValueFailures {
    private final class Record: Sendable {
        @TaskLocal static var current: Record?
        // Unsafe: written without a lock. Safe: only the thread that made the record parses with it.
        nonisolated(unsafe) var failure: any Error?
    }

    /// A value's conversion, for the parser.
    public static func recording<Value, Failure: Error>(_ convert: @escaping @Sendable (String) throws(Failure) -> Value) -> @Sendable (String) throws -> Value {
        { text in
            do throws(Failure) {
                return try convert(text)
            } catch {
                if let record = Record.current, unsafe record.failure == nil { unsafe record.failure = error }
                throw error
            }
        }
    }

    /// Parses, and throws the first failure of a value.
    ///
    /// - Parameter other: Makes a failure of an error that isn't one.
    public static func first<Result, Failure: Error>(as _: Failure.Type, in parse: () throws -> Result, otherwise other: (any Error) -> Failure) throws(Failure) -> Result {
        let record = Record()
        do {
            return try Record.$current.withValue(record) { try parse() }
        } catch {
            throw unsafe record.failure as? Failure ?? other(error)
        }
    }
}
