import BytesTestSupport

/// Inputs several tests read and none changes, made once per test process: `aa`, `aea`, and `openssl` runs, and megabytes of test
/// bytes, are most of what those tests cost.
enum SharedFixtures {
    /// One key pair for the tests that sign with any key.
    static let keys = TemporaryDirectory.fixture { try SigningKeys(in: $0) }
}
