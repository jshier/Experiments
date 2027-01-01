import AppKit
import Disk
import Foundation
import NativeAEA
import UniformTypeIdentifiers

/// What the Settings window chose for expansions, read as each one starts (``LiveArchiveExpander``).
public struct ExpansionSettings: Equatable, Sendable {
    /// How expanded files are stored.
    public var diskCompression: DiskCompressionMode
    /// Whether expanded items are left without the archive's quarantine (`unwrap --no-quarantine`): Gatekeeper then
    /// doesn't check apps and scripts from a downloaded archive when they're first opened.
    public var ignoresQuarantine: Bool
    /// Whether expanded items are dated when they're expanded, not as their archive says (`unwrap --no-dates`): a little faster for many
    /// small files.
    public var ignoresDates: Bool

    /// Archive Utility's way: the archive's compression and dates, and its quarantine on everything.
    public init(diskCompression: DiskCompressionMode = .archived, ignoresQuarantine: Bool = false, ignoresDates: Bool = false) {
        self.diskCompression = diskCompression
        self.ignoresQuarantine = ignoresQuarantine
        self.ignoresDates = ignoresDates
    }
}

/// What opening an archive from the Finder does (double-clicking it, `open`, dropping it on the Dock icon): the
/// Settings picker. The launch window's buttons and the File menu ask for one or the other whatever this says.
public enum OpenAction: String, CaseIterable, Sendable {
    /// Expand it beside itself, as Archive Utility does (the default).
    case expand
    /// Open it in the inspector.
    case inspect
}

/// The Finder and the app's settings.
struct LiveWorkspace: Workspace {
    /// The `UserDefaults` key the Settings toggle writes.
    static let revealsExpandedItemsKey = "RevealsExpandedItems"
    /// The `UserDefaults` key the Settings picker for opening archives writes (an `OpenAction`'s raw value).
    static let openActionKey = "OpenAction"
    /// The `UserDefaults` key the Settings picker for how expanded files are stored writes (a `DiskCompressionMode`'s
    /// raw value).
    static let diskCompressionKey = "DiskCompression"
    /// The `UserDefaults` key the Settings toggle for leaving out the archive's quarantine writes.
    static let ignoresQuarantineKey = "IgnoresQuarantine"
    /// The `UserDefaults` key the Settings toggle for not keeping the archive's dates writes.
    static let ignoresDatesKey = "IgnoresDates"

    var revealsExpandedItems: Bool {
        UserDefaults.standard.bool(forKey: Self.revealsExpandedItemsKey)
    }

    /// Unset or unknown: expand, as Archive Utility does.
    var openAction: OpenAction {
        UserDefaults.standard.string(forKey: Self.openActionKey).flatMap(OpenAction.init(rawValue:)) ?? .expand
    }

    /// The settings for the next expansion. Unset or unknown values are Archive Utility's: the archive's compression and dates,
    /// and its quarantine copied.
    static var expansionSettings: ExpansionSettings {
        let defaults = UserDefaults.standard
        return ExpansionSettings(
            diskCompression: defaults.string(forKey: diskCompressionKey).flatMap(DiskCompressionMode.init(rawValue:)) ?? .archived,
            ignoresQuarantine: defaults.bool(forKey: ignoresQuarantineKey),
            ignoresDates: defaults.bool(forKey: ignoresDatesKey)
        )
    }

    /// Off the main actor (AppKit takes this call on any thread): it looks the file up and asks the Finder.
    @concurrent
    func reveal(_ url: URL) async {
        MainThreadCalls.note("revealing an item")
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// The panel's types, looked up in Launch Services' database off the main actor.
    @concurrent
    private static func archiveTypes() async -> [UTType] {
        AppDelegate.archiveTypes
    }

    /// The open panel, titled for `action`, for the archive types Unwrap reads; the app comes forward for it.
    @MainActor
    func chooseArchives(for action: OpenAction) async -> [URL] {
        AppDelegate.comeForward()
        let types = await Self.archiveTypes()
        let panel = NSOpenPanel()
        switch action {
        case .expand:
            panel.title = String(localized: .expandPanelTitle)
            panel.prompt = String(localized: .expandPanelButton)
        case .inspect:
            panel.title = String(localized: .inspectPanelTitle)
            panel.prompt = String(localized: .inspectPanelButton)
        }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = types
        return await withCheckedContinuation { continuation in
            panel.begin { response in
                continuation.resume(returning: response == .OK ? panel.urls : [])
            }
        }
    }
}
