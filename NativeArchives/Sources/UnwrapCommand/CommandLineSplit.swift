/// The command line split at its first `--` before argument-parser sees it: what precedes goes to `parseAsRoot`, what
/// follows is the selectors (`NativeArchives/ARCHITECTURE.md`, "Inspection: `unwrap`'s command line").
///
/// argument-parser 1.8.2 parses `@Argument(parsing: .postTerminator)` after another positional array in release builds,
/// but a debug-only validator traps on the shape. The fork's branch this builds on has the fix (`ARCHITECTURE.md`, "The
/// argument-parser branch"), not used yet; the split follows argument-parser's own rules:
///
/// 1. Only the arguments after the program's name; no split when the first is `---completion` (completion requests
///    use `--` themselves).
/// 2. The terminator is the first argument that is exactly the two bytes `--` (`--opt=--`, `-p--`, `---` aren't).
/// 3. Everything after it is selectors, as given, later `--`s included.
/// 4. The part before it goes to `parseAsRoot`: an option left without its value fails there ("Missing value"), as
///    `--password -- x` does natively.
/// 5. A subcommand without selectors takes them as more archives (its own `validate()`).
/// 6. Nothing in the command tree parses differently natively: no `.unconditional` options, `.remaining`,
///    `.upToNextOption`, `.captureForPassthrough`, or `.allUnrecognized`.
/// 7. Help can't show the selectors: each subcommand's usage and discussion describe them.
package struct CommandLineSplit: Sendable, Equatable {
    /// What argument-parser parses.
    package var arguments: [String]
    /// What followed the first `--`.
    package var selectors: [String]

    /// Splits `arguments` (the command line without the program's name).
    package init(_ arguments: [String]) {
        if arguments.first == "---completion" {
            self.arguments = arguments
            selectors = []
            return
        }
        // Compared by bytes: `==` on `String` would also match canonically equivalent text, and `--` has none.
        guard let terminator = arguments.firstIndex(where: { $0.utf8.elementsEqual("--".utf8) }) else {
            self.arguments = arguments
            selectors = []
            return
        }
        self.arguments = Array(arguments[..<terminator])
        selectors = Array(arguments[(terminator + 1)...])
    }

    /// Whether the arguments name the default subcommand, `expand`, as the subcommand: the first argument before `--`.
    var namesExpand: Bool { arguments.first == Unwrap.Expand.configuration.commandName }

    /// The options given before `first` (the default subcommand's first archive, named like a subcommand): what the
    /// trap's hint moves after the subcommand's name.
    func options(before first: String) -> [String] {
        guard let index = arguments.firstIndex(of: first) else { return [] }
        return Array(arguments[..<index])
    }
}

/// What the split gives the commands: bound around argument-parser's parse (validation runs inside it, before anything
/// could set the commands' properties afterwards), so nothing process-wide is shared and tests parse in parallel.
/// `nil` outside a binding (argument-parser's own entry points, if something calls them directly): no selectors, and
/// no trap, whose check needs the command line as given.
enum CommandLineContext {
    @TaskLocal static var bound: CommandLineSplit?

    /// The bound split, or an empty one.
    static var split: CommandLineSplit { bound ?? CommandLineSplit([]) }

    /// `body` with `arguments` split and bound; `body` gets what argument-parser parses.
    static func withSplit<R>(_ arguments: [String], _ body: ([String]) throws -> R) rethrows -> R {
        let split = CommandLineSplit(arguments)
        return try $bound.withValue(split) { try body(split.arguments) }
    }
}

/// A subcommand's selectors: the arguments after `--`, taken from ``CommandLineContext`` when argument-parser decodes the
/// command (it decodes properties that aren't its own wrappers through `init(from:)`, and asks them for no arguments).
@propertyWrapper
package struct Selectors: Decodable, Sendable {
    package var wrappedValue: [String]

    package init() {
        wrappedValue = CommandLineContext.split.selectors
    }

    package init(from decoder: any Decoder) throws {
        self.init()
    }
}
