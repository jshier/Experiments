/// Reads a command line as `getopt_long` does, for tools that replace one written with it.
///
/// ```swift
/// var reader = CommandLineReader(arguments, [.init("count", "c", .required), .init(nil, "q")])
/// while let item = reader.next() {
///     switch item {
///     case let .option(option, value): …
///     case let .operand(text): …
///     case let .unreadable(message): …
///     }
/// }
/// ```
///
/// swift-argument-parser reads command lines in other ways: it knows no unique beginnings of names (`--cou 4`), takes a value joined to a letter only when the letter
/// comes first (`-qc4`), and has its own messages. So such a tool writes out what this reads as `--name=value`, and gives the parser that.
public struct CommandLineReader {
    /// Whether an option takes a value.
    public enum Value: Equatable, Sendable {
        case none
        case required
        /// Only joined to it: `--debug=2`, never `--debug 2`.
        case optional
    }

    public struct Option: Sendable {
        /// Without its `--`; `nil` for a letter alone.
        public let name: String?
        public let letter: Character?
        public let value: Value

        public init(_ name: String?, _ letter: Character? = nil, _ value: Value = .none) {
            self.name = name
            self.letter = letter
            self.value = value
        }

        /// Whether they do the same: two names of one option aren't two options.
        fileprivate func isSame(as other: Option) -> Bool { letter != nil && letter == other.letter && value == other.value }
    }

    public enum Item {
        /// An option, with its value where it has one.
        case option(Option, String?)
        case operand(String)
        /// `getopt`'s line about what it can't read. (The next item is as if it hadn't been there.)
        case unreadable(String)
    }

    private let options: [Option]
    private let stopsAtOperand: Bool
    private var arguments: ArraySlice<String>
    /// An argument of letters, and what's left of it.
    private var argument = ""
    private var letters: Substring = ""
    private var onlyOperands = false

    /// - Parameters:
    ///   - arguments: Those of the command line, without the program's name.
    ///   - options: What it knows. Of two with the same letter, the first is given.
    ///   - stopsAtOperand: Whether options end at the first operand, which is what `POSIXLY_CORRECT` in the environment asks for. Otherwise they may come after it.
    public init(_ arguments: [String], _ options: [Option], stopsAtOperand: Bool = false) {
        self.arguments = arguments[...]
        self.options = options
        self.stopsAtOperand = stopsAtOperand
    }

    public mutating func next() -> Item? {
        if let letter = letters.popFirst() { return readLetter(letter) }
        guard let argument = arguments.popFirst() else { return nil }
        guard !onlyOperands, argument.utf8.first == UInt8(ascii: "-"), argument.utf8.count > 1 else {
            if stopsAtOperand { onlyOperands = true }
            return .operand(argument)
        }
        if argument == "--" {
            onlyOperands = true
            return next()
        }
        if argument.hasPrefix("--") { return readName(argument) }
        self.argument = argument
        letters = argument.dropFirst()
        return next()
    }

    private mutating func readName(_ argument: String) -> Item {
        let parts = argument.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false), name = parts[0]
        let value = parts.count > 1 ? String(parts[1]) : nil
        var found = options.first { $0.name.map { $0 == name } ?? false }
        if found == nil {
            let matches = options.filter { $0.name?.hasPrefix(name) ?? false }
            guard matches.count < 2 || matches.allSatisfy({ $0.isSame(as: matches[0]) }) else { return .unreadable("option `--\(name)' is ambiguous") }
            found = matches.first
        }
        guard let found else { return .unreadable("unrecognized option `\(argument)'") }
        switch found.value {
        case .none:
            guard value == nil else { return .unreadable("option `--\(name)' doesn't allow an argument") }
            return .option(found, nil)
        case .required:
            guard let value = value ?? arguments.popFirst() else { return .unreadable("option `\(argument)' requires an argument") }
            return .option(found, value)
        case .optional: return .option(found, value)
        }
    }

    private mutating func readLetter(_ letter: Character) -> Item {
        guard let found = options.first(where: { $0.letter == letter }) else {
            guard letter == "-", letters.isEmpty else { return .unreadable("invalid option -- \(letter)") }
            // A `-` after other letters ends the options, and its argument is the first operand after them.
            onlyOperands = true
            return .operand(argument)
        }
        guard found.value == .required else { return .option(found, nil) }
        defer { letters = "" }
        guard let value = letters.isEmpty ? arguments.popFirst() : String(letters) else { return .unreadable("option requires an argument -- \(letter)") }
        return .option(found, value)
    }
}
