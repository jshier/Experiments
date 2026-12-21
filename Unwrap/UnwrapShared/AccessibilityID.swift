// Compiled into the app and its UI tests (UnwrapShared's folder belongs to both targets): the identifiers the views
// set and the tests' screens query, written once.

/// Accessibility identifiers of the app's views, by window.
enum AccessibilityID {
    /// The window a plain launch shows.
    enum Launch {
        /// The half that expands archives (dropped on it, or chosen with its button).
        static let expand = "launch.expand"
        /// The half that opens an archive in the inspector.
        static let inspect = "launch.inspect"
    }

    /// An inspector's window.
    enum Inspector {
        static let map = "inspector.map"
        /// The pan probe's report (launched with `-MapPanProbe YES`): how long the last pan followed the pointer.
        static let panProbe = "inspector.panProbe"
        /// The pan probe's report of where the map is: its origin, "x,y".
        static let originProbe = "inspector.originProbe"
        /// The toolbar's button back to where the map opened: enabled while zoomed.
        static let enclosingFolder = "inspector.enclosingFolder"
        static let outline = "inspector.outline"
        static let outlineToggle = "inspector.outlineToggle"
        static let extract = "inspector.extract"
        /// The status line: items and their size, then matches while searching (one element, its label the line).
        static let status = "inspector.status"
    }

    /// The prompt for a password or key (the progress window's rows and the inspector's window).
    enum Credential {
        static let field = "credential.field"
    }
}
