public import DiskTestSupport
public import Testing

public extension Trait where Self == ConditionTrait {
    /// Runs only where the platform has every one of `capabilities` (DiskTestSupport's `TestCapability`), else shows as
    /// skipped saying which it lacks: a test that sets up or checks extended attributes, file flags, ACLs, APFS
    /// compression, creation times, or disk images.
    ///
    /// ```swift
    /// @Test(.needs(.extendedAttributes, .fileFlags)) func restoresMetadata() throws { … }
    /// ```
    ///
    /// - Parameter capabilities: What the test needs.
    static func needs(_ capabilities: TestCapability...) -> Self {
        let missing = capabilities.filter { !$0.isAvailable }
        return .enabled(
            if: missing.isEmpty, "needs \(missing.map(\.description).joined(separator: ", ")), which this platform lacks"
        )
    }
}
