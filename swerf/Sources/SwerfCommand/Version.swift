/// `swerf`'s version: literals, so `--version` costs a launch nothing. `mise run version` prints and changes them (`Tools/release-cli`), and building a
/// release fails if the program says another version than this file.
package enum SwerfVersion {
    /// MAJOR.MINOR.PATCH.
    package static let version = "1.0.0"
    /// The build number, rising with every release.
    package static let build = "1"
}
