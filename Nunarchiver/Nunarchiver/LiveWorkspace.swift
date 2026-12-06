import AppKit
import Foundation
import NativeAEA

/// What the Settings window chose for expansions, read as each one starts (``LiveArchiveExpander``).
public struct ExpansionSettings: Equatable, Sendable {
    /// How expanded files are stored.
    public var diskCompression: DiskCompressionMode
    /// Whether expanded items are left without the archive's quarantine (`nunarchive --no-quarantine`): Gatekeeper then
    /// doesn't check apps and scripts from a downloaded archive when they're first opened.
    public var ignoresQuarantine: Bool

    /// Archive Utility's way: the archive's compression, and its quarantine on everything.
    public init(diskCompression: DiskCompressionMode = .archived, ignoresQuarantine: Bool = false) {
        self.diskCompression = diskCompression
        self.ignoresQuarantine = ignoresQuarantine
    }
}

/// The Finder and the app's settings.
struct LiveWorkspace: Workspace {
    /// The `UserDefaults` key the Settings toggle writes.
    static let revealsExpandedItemsKey = "RevealsExpandedItems"
    /// The `UserDefaults` key the Settings picker for how expanded files are stored writes (a `DiskCompressionMode`'s
    /// raw value).
    static let diskCompressionKey = "DiskCompression"
    /// The `UserDefaults` key the Settings toggle for leaving out the archive's quarantine writes.
    static let ignoresQuarantineKey = "IgnoresQuarantine"

    var revealsExpandedItems: Bool {
        UserDefaults.standard.bool(forKey: Self.revealsExpandedItemsKey)
    }

    /// The settings for the next expansion. Unset or unknown values are Archive Utility's: the archive's compression,
    /// and its quarantine copied.
    static var expansionSettings: ExpansionSettings {
        let defaults = UserDefaults.standard
        return ExpansionSettings(
            diskCompression: defaults.string(forKey: diskCompressionKey).flatMap(DiskCompressionMode.init(rawValue:)) ?? .archived,
            ignoresQuarantine: defaults.bool(forKey: ignoresQuarantineKey)
        )
    }

    func reveal(_ url: URL) async {
        await MainActor.run {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}
