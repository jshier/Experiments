import ComposableArchitecture
import Foundation
import IssueReporting
import NativeArchives
import System

/// Tells archives apart: the boundary between the app feature and the file system, which has to be asked (two paths to one
/// folder, a set's volumes, a volume's rules for case), so tests control it.
public protocol ArchiveIdentifier: Sendable {
    /// What tells each of `archives` from the others: equal for URLs of one archive (the same file, or volumes of one set).
    func identities(of archives: [URL]) async -> [URL: String]
}

public extension FeatureEnvironmentValues {
    @FeatureEnvironmentEntry(
        liveValue: LiveArchiveIdentifier(),
        previewValue: LiveArchiveIdentifier()
    )
    var archiveIdentifier: any ArchiveIdentifier = UnimplementedArchiveIdentifier()
}

/// The disk's answer (NativeArchives' `ArchiveVolumeSet`), never asked on the main actor.
public struct LiveArchiveIdentifier: ArchiveIdentifier {
    public init() {}

    @concurrent
    public func identities(of archives: [URL]) async -> [URL: String] {
        let identities = await ArchiveVolumeSet.identities(of: archives.map { FilePath($0.path(percentEncoded: false)) })
        return Dictionary(zip(archives, identities)) { first, _ in first }
    }
}

struct UnimplementedArchiveIdentifier: ArchiveIdentifier {
    func identities(of archives: [URL]) async -> [URL: String] {
        reportIssue("UnimplementedArchiveIdentifier.\(#function)")
        return [:]
    }
}
