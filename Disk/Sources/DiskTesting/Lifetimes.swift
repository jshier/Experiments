public import BytesTesting
import DiskTestSupport
public import Testing

// Disk's test traits, for every package whose tests extract through Disk: Swift Testing's side of Disk's test support,
// as Bytes' BytesTesting is of BytesTestSupport (DiskTestSupport stays free of Swift Testing, for benchmarks and the
// app's tests).

public extension Trait where Self == LifetimeChecks {
    /// Every suite that touches Disk: nothing left open under a test's temporary directories, and no Disk descriptor
    /// closed by its owner's `deinit` instead of an explicit close (`DiskLifetimes`): a test closes what it opens, at
    /// the end of its use.
    static var diskLifetimes: Self {
        .lifetimeChecked(audit: "descriptors closed at deinit") { try await DiskLifetimes.dropped(during: $0) }
    }
}
