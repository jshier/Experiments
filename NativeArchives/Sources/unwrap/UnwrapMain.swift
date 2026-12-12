// `unwrap`: the command is UnwrapCommand's, shared with the copy the Unwrap app embeds. Not `@main extension Unwrap {}`
// (Swift 6.4.4 crashes in IRGen on `@main` for an async command imported from another module), and not a top-level
// `await Unwrap.main()` in a main.swift (it resolves to argument-parser's synchronous `main()`, which refuses an async
// command): an async function, where the async overload wins.
import UnwrapCommand

@main
enum UnwrapMain {
    static func main() async {
        await Unwrap.main()
    }
}
