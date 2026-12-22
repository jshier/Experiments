public import DiskTestSupport
public import Testing

public extension Trait where Self == ConditionTrait {
    /// Runs only where the disk the tests are on (DiskTestSupport's `TestDisk.current`) has every one of `capabilities`
    /// (`TestCapability`), else shows as skipped saying which it lacks: for a test with nothing to check without them.
    /// One that has says what it expects with `TestDisk.kept(_:_:)` and `spelling(_:of:)` instead, and runs everywhere.
    ///
    /// ```swift
    /// @Test(.needs(.extendedAttributes, .fileFlags)) func restoresMetadata() throws { … }
    /// ```
    ///
    /// - Parameter capabilities: What the test needs.
    static func needs(_ capabilities: TestCapability...) -> Self {
        let missing = capabilities.filter { !$0.isAvailable }
        return .enabled(
            if: missing.isEmpty, "needs \(missing.map(\.description).joined(separator: ", ")), which this disk or platform lacks"
        )
    }
}
