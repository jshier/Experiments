import Bytes
import Synchronization

/// What a key log was given.
package final class LoggedLines: Sendable {
    private let text = Mutex<[UInt8]>([])

    package init() {}

    /// For `TLSClientConfiguration.keyLog`.
    package var log: @Sendable (RawSpan) -> Void { { line in self.text.withLock { $0 += [UInt8](copying: line) } } }

    /// The lines: a secret's label, the connection's random, and the secret in digits.
    package var lines: [String] {
        let text = text.withLock { String(decoding: $0, as: UTF8.self) }
        precondition(text.isEmpty || text.hasSuffix("\n"), "A line without its end")
        return text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
    }
}
