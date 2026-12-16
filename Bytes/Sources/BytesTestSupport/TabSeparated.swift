public import Foundation

/// Tab-separated text, as the test data generators write reference tools' manifests (unrar, 7-Zip, lsar, llhttp): one
/// row a line, fields split at every tab (empty fields kept, so columns stay in place), empty lines skipped. Lines
/// starting with `#` are rows like any other (a manifest's first field is often a name, which may start with one): a
/// header, commented or not, is dropped with `droppingHeader`.
public enum TabSeparated {
    /// The rows of `text`.
    ///
    /// ```swift
    /// for row in TabSeparated.rows(text, droppingHeader: true) where row.count >= 2 { … }
    /// ```
    ///
    /// - Parameters:
    ///   - text: The text.
    ///   - droppingHeader: Whether the first line names the columns (and is left out).
    /// - Returns: Each row's fields.
    public static func rows(_ text: String, droppingHeader: Bool = false) -> [[String]] {
        text.split(separator: "\n").dropFirst(droppingHeader ? 1 : 0).map { line in
            line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        }
    }

    /// The rows of the UTF-8 file at `url`.
    ///
    /// - Parameters:
    ///   - url: The file.
    ///   - droppingHeader: Whether the first line names the columns (and is left out).
    /// - Returns: Each row's fields.
    /// - Throws: Foundation's error if the file can't be read as UTF-8.
    public static func rows(contentsOf url: URL, droppingHeader: Bool = false) throws -> [[String]] {
        try rows(String(contentsOf: url, encoding: .utf8), droppingHeader: droppingHeader)
    }
}
