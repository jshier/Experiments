import AppKit
import Foundation
import NativeAEA

/// The Finder and the app's settings.
struct LiveWorkspace: Workspace {
    /// The `UserDefaults` key the Settings toggle writes.
    static let revealsExpandedItemsKey = "RevealsExpandedItems"
    /// The `UserDefaults` key the Settings picker for how expanded files are stored writes (a `DiskCompressionMode`'s
    /// raw value).
    static let diskCompressionKey = "DiskCompression"

    var revealsExpandedItems: Bool {
        UserDefaults.standard.bool(forKey: Self.revealsExpandedItemsKey)
    }

    /// How expanded files are stored: the setting, or as the archive asks (Archive Utility's way) if it's unset or
    /// unknown.
    static var diskCompression: DiskCompressionMode {
        UserDefaults.standard.string(forKey: diskCompressionKey).flatMap(DiskCompressionMode.init(rawValue:)) ?? .archived
    }

    func reveal(_ url: URL) async {
        await MainActor.run {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}
