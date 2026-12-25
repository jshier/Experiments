internal import Darwin

/// Why there's no run: ping's line about it, and its exit code.
package struct PingFailure: Error, Equatable {
    package let message: String
    package let exitCode: Int32

    /// - Parameter systemError: What the system said, which goes after the message.
    init(_ message: String, _ exitCode: Int32 = EX_USAGE, systemError: Int32 = 0) {
        self.message = systemError == 0 ? message : "\(message): \(Self.text(systemError))"
        self.exitCode = exitCode
    }

    static func notPermitted(_ message: String) -> Self { Self(message, EX_NOPERM, systemError: EPERM) }

    /// A call that failed just now.
    static func system(_ message: String, _ exitCode: Int32 = EX_OSERR) -> Self { Self(message, exitCode, systemError: errno) }

    static func text(_ error: Int32) -> String {
        // Unsafe: C's text for the number. Safe: it ends in a zero, and is copied.
        unsafe String(cString: strerror(error))
    }
}
