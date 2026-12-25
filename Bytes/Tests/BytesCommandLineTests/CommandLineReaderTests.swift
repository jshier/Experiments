import BytesCommandLine
import Testing

struct CommandLineReaderTests {
    private static let options: [CommandLineReader.Option] = [
        .init("count", "c", .required), .init("quiet", "q"), .init("debug", "d", .optional), .init("apple-time"), .init("apple-print"), .init(nil, "s", .required),
        .init("rate", "r", .required), .init("ratio", "r", .required),
    ]

    private static func read(_ line: String, stopsAtOperand: Bool = false) -> [String] {
        var reader = CommandLineReader(line.split(separator: " ").map(String.init), options, stopsAtOperand: stopsAtOperand), items: [String] = []
        while let item = reader.next() {
            switch item {
            case let .option(option, value): items.append("\(option.name ?? option.letter.map { String($0) }!)\(value.map { "=\($0)" } ?? "")")
            case let .operand(text): items.append("(\(text))")
            case let .unreadable(message): items.append("!\(message)")
            }
        }
        return items
    }

    /// What Darwin's `getopt_long` gives for each.
    private static let lines: [(String, [String])] = [
        ("-c4 -q host", ["count=4", "quiet", "(host)"]), ("-qc4 host", ["quiet", "count=4", "(host)"]), ("-qc 4", ["quiet", "count=4"]), ("host -q", ["(host)", "quiet"]),
        ("-q -- -q --count", ["quiet", "(-q)", "(--count)"]), ("- -q", ["(-)", "quiet"]), ("--count=4 --count 5 --cou 6", ["count=4", "count=5", "count=6"]), ("--count=", ["count="]),
        ("-c -q", ["count=-q"]), ("--debug --debug=2 -d 3 -dq", ["debug", "debug=2", "debug", "(3)", "debug", "quiet"]), ("--apple-t", ["apple-time"]), ("--rat 4", ["rate=4"]),
        ("--apple h", ["!option `--apple' is ambiguous", "(h)"]), ("--nope=3", ["!unrecognized option `--nope=3'"]), ("--quiet=3", ["!option `--quiet' doesn't allow an argument"]),
        ("-qZs9", ["quiet", "!invalid option -- Z", "s=9"]), ("-s", ["!option requires an argument -- s"]), ("--count", ["!option `--count' requires an argument"]), ("", []),
        ("-q- -q host", ["quiet", "(-q-)", "(-q)", "(host)"]), ("-q-d", ["quiet", "!invalid option -- -", "debug"]), ("-c- host", ["count=-", "(host)"]),
    ]

    @Test(arguments: lines) func items(_ line: String, _ expected: [String]) {
        #expect(Self.read(line) == expected)
    }

    @Test func `options end at an operand when asked to`() {
        #expect(Self.read("-q host -q -- x", stopsAtOperand: true) == ["quiet", "(host)", "(-q)", "(--)", "(x)"])
    }
}
