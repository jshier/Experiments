import Foundation

/// What the app kept under its name before 1.1, Nunarchiver, carried over once at the first launch as Unwrap: the
/// settings (in the old bundle identifier's defaults), and the sweep journal's folders (in the old name's Application
/// Support folder), so a crash of the old app still has its leftovers swept.
public enum NunarchiverMigration {
    /// The settings carried over (window frames and the open panel's state aren't).
    static let keys = [LiveWorkspace.revealsExpandedItemsKey, LiveWorkspace.diskCompressionKey, LiveWorkspace.ignoresQuarantineKey]
    /// Set once the settings were looked for, whether or not there were any.
    public static let doneKey = "MigratedFromNunarchiver"

    /// The earlier name for `name`, a bundle identifier or name ("com.jonshier.Unwrap.debug" →
    /// "com.jonshier.Nunarchiver.debug", "Unwrap Debug" → "Nunarchiver Debug"); `nil` when it has no "Unwrap".
    public static func earlierName(for name: String) -> String? {
        name.contains("Unwrap") ? name.replacing("Unwrap", with: "Nunarchiver") : nil
    }

    /// Copies the settings `old` has and `new` doesn't, once: `false` when it already ran (`doneKey` in `new`).
    @discardableResult
    public static func copySettings(from old: UserDefaults, to new: UserDefaults) -> Bool {
        guard !new.bool(forKey: doneKey) else { return false }
        for key in keys where new.object(forKey: key) == nil {
            if let value = old.object(forKey: key) { new.set(value, forKey: key) }
        }
        new.set(true, forKey: doneKey)
        return true
    }

    /// At launch, before any archive is expanded (expansions read the settings as they start).
    static func run() {
        guard let identifier = Bundle.main.bundleIdentifier, let earlier = earlierName(for: identifier),
              let old = UserDefaults(suiteName: earlier), copySettings(from: old, to: .standard),
              let name = earlierName(for: SweepJournal.appName)
        else { return }
        let journal = URL.applicationSupportDirectory.appending(path: "\(name)/Sweep Folders.json")
        if FileManager.default.fileExists(atPath: journal.path(percentEncoded: false)) {
            SweepJournal(file: journal).sweepLeftovers()
        }
    }
}
