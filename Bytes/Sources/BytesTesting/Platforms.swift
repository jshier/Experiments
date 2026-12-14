import BytesTestSupport
public import Testing

// References only Apple's platforms have (CoreFoundation's encodings, CommonCrypto, Security, Compression): tests
// comparing with one run there and show as skipped elsewhere (Linux), with the comparison's body under
// `#if canImport(…)` so it compiles everywhere.

public extension Trait where Self == ConditionTrait {
    /// Runs only where Apple's frameworks are (``hasAppleFrameworks``): a comparison with `reference`, one of them.
    ///
    /// - Parameter reference: What the test compares with, for the skip's reason ("CommonCrypto's PBKDF2").
    static func appleReference(_ reference: String) -> Self {
        .enabled(if: hasAppleFrameworks, "compares with \(reference), which only Apple's platforms have")
    }

    /// Runs only where every one of `tools` is installed (``ExternalTool/locate(_:)`` finds it): a test that makes
    /// fixtures with, or compares with, a reference tool. Apple's own (`aa`, `ditto`, `xar`, `hdiutil`) exist only on
    /// its platforms; others (`zip`, `bsdtar`, `xz`, `openssl`) on Linux too, in `Tools/linux`'s image.
    ///
    /// - Parameter tools: The tools' file names (`"ditto"`), not paths: callers run what ``ExternalTool/locate(_:)``
    ///   returns.
    static func tools(_ tools: String...) -> Self {
        let missing = tools.filter { ExternalTool.locate($0) == nil }
        return .enabled(if: missing.isEmpty, "needs \(missing.joined(separator: ", ")), which this system lacks")
    }

    /// Runs only where the system itself has every one of `tools` (``ExternalTool/systemTool(_:)`` finds it, never
    /// Homebrew's): a test comparing with what the OS ships (`ditto`, `aa`, `unzip`).
    ///
    /// - Parameter tools: The tools' file names, not paths: callers run what ``ExternalTool/systemTool(_:)`` returns.
    static func systemTools(_ tools: String...) -> Self {
        let missing = tools.filter { ExternalTool.systemTool($0) == nil }
        return .enabled(if: missing.isEmpty, "needs the system's \(missing.joined(separator: ", ")), which it lacks")
    }
}
