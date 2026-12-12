// The `unwrap` command-line tool the app embeds (Contents/Helpers/unwrap): NativeArchives' UnwrapCommand, the same
// command as the package's `unwrap` executable. Not `@main extension Unwrap {}` (Swift 6.4.4 crashes in IRGen on `@main`
// for an async command imported from another module), and not a top-level `await Unwrap.main()` (it resolves to
// argument-parser's synchronous `main()`, which refuses an async command): an async function, where the async overload
// wins.
import UnwrapCommand

@main
enum UnwrapMain {
    static func main() async {
        await Unwrap.main()
    }
}
