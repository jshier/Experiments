/// `unwrap`'s version: the Unwrap app's (its Xcode project's `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`). The one
/// place both builds of the tool take it from (the package's `unwrap` and the copy the app embeds compile this file
/// alike): literals, so `--version` costs a launch nothing. `mise run version` (Unwrap/mise.toml) writes it with the
/// project's settings and fails when the two disagree, as archiving does.
public enum UnwrapVersion {
    /// MAJOR.MINOR.PATCH.
    public static let version = "1.3.2"
    /// The build number, rising with every release.
    public static let build = "10"
}
