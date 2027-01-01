import CReferences
import Darwin

// What every comparison shares: contestants, the check that they agree, the rounds, the clock and the kernel's counts, and the tables.

/// One way to do a row's work.
public struct Contestant {
    public let name: String
    /// Does the work once. 0 if it was refused.
    public let run: () -> UInt64
    /// What its result is compared by: the same number from every contestant of the row. (`run`'s, unless writers may write differently.)
    public let answer: () -> UInt64
    /// Why this one can't do the row, for one that's known to refuse it: then it isn't timed, and it's an error if it doesn't refuse.
    public let refusal: String?
    /// Whether it does the row's work as the others do. One that starts from something prepared is shown but not ranked: never in bold, nor among those that are ahead or behind.
    public let isRanked: Bool
    /// Said after the row, such as how large its output is.
    public let remark: () -> String?

    public init(
        _ name: String,
        refusal: String? = nil,
        isRanked: Bool = true,
        run: @escaping () -> UInt64,
        answer: (() -> UInt64)? = nil,
        remark: @escaping () -> String? = { nil }
    ) {
        (self.name, self.refusal, self.isRanked, self.run, self.answer, self.remark) = (name, refusal, isRanked, run, answer ?? run, remark)
    }
}

/// The same work by everyone: `units` of `unit` a run, which the figures are divided by.
public struct Row {
    public let group: String, name: String, unit: String
    public let units: Int
    /// Made when the row is run.
    public let contestants: () -> [Contestant]

    public init(_ group: String, _ name: String, per unit: String, units: Int, contestants: @escaping () -> [Contestant]) {
        (self.group, self.name, self.unit, self.units, self.contestants) = (group, name, unit, units, contestants)
    }
}

/// The least of all rounds, each, for one unit of work.
struct Figures {
    var time = Double.infinity, instructions = Double.infinity, cycles = Double.infinity
    var mallocs = 0.0
}

struct Result {
    let row: Row
    var figures: [(name: String, figures: Figures?, isRanked: Bool)] = []
}

/// What `run` returned last, where the optimizer can't see that nobody reads it.
public nonisolated(unsafe) var sink: UInt64 = 0

private func fail(_ message: String) -> Never {
    fputs("http-compare: \(message)\n", stderr)
    exit(1)
}

private func measure(_ row: Row, rounds: Int, seconds: Double) -> Result {
    let contestants = row.contestants()
    // Everyone agrees with the first, or nothing is timed.
    let expected = contestants[0].answer()
    guard expected != 0 else { fail("\(row.name): \(contestants[0].name) fails") }
    for contestant in contestants.dropFirst() {
        let answer = contestant.answer()
        if contestant.refusal != nil {
            guard answer == 0 else { fail("\(row.name): \(contestant.name) was expected to refuse it") }
        } else if answer != expected {
            fail("\(row.name): \(contestant.name) gives \(answer), \(contestants[0].name) \(expected)")
        }
    }

    let racing = contestants.indices.filter { contestants[$0].refusal == nil }
    var figures = [Figures](repeating: Figures(), count: contestants.count), repetitions = [Int](repeating: 1, count: contestants.count)
    for index in racing {
        let run = contestants[index].run
        // Warm, then how often fits a turn.
        for _ in 0..<2 { sink &+= run() }
        var count = 0
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var time: UInt64 = 0
        repeat {
            sink &+= run()
            count += 1
            time = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start
        } while time < 2_000_000
        repetitions[index] = max(1, Int(seconds / Double(rounds) * 1e9 / (Double(time) / Double(count))))
        count_mallocs(1)
        sink &+= run()
        figures[index].mallocs = Double(malloc_count()) / Double(row.units)
        count_mallocs(0)
    }
    for round in 0..<rounds {
        // (Another one first each round, so that none always follows the same one.)
        for turn in racing.indices {
            let index = racing[(turn + round) % racing.count], run = contestants[index].run
            var before: (instructions: UInt64, cycles: UInt64) = (0, 0), after = before
            process_counts(&before.instructions, &before.cycles)
            let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            for _ in 0..<repetitions[index] { sink &+= run() }
            let time = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start
            process_counts(&after.instructions, &after.cycles)
            let units = Double(repetitions[index] * row.units)
            figures[index].time = min(figures[index].time, Double(time) / units)
            figures[index].instructions = min(figures[index].instructions, Double(after.instructions - before.instructions) / units)
            figures[index].cycles = min(figures[index].cycles, Double(after.cycles - before.cycles) / units)
        }
    }
    for contestant in contestants {
        if let refusal = contestant.refusal { fputs("\(row.name): \(contestant.name) not timed: \(refusal)\n", stderr) }
        if let remark = contestant.remark() { fputs("\(row.name): \(contestant.name) \(remark)\n", stderr) }
    }
    return Result(row: row, figures: contestants.indices.map { (contestants[$0].name, contestants[$0].refusal == nil ? figures[$0] : nil, contestants[$0].isRanked) })
}

private func format(_ value: Double) -> String {
    let digits = value < 10 ? 2 : value < 100 ? 1 : 0
    var text = String(Int((value * [1, 10, 100][digits]).rounded()))
    if digits > 0 {
        while text.count <= digits { text = "0" + text }
        text.insert(".", at: text.index(text.endIndex, offsetBy: -digits))
    }
    // Thousands apart.
    var whole = text.prefix { $0 != "." }, grouped = ""
    let rest = text.dropFirst(whole.count)
    while whole.count > 3 {
        grouped = "," + whole.suffix(3) + grouped
        whole = whole.dropLast(3)
    }
    return whole + grouped + rest
}

/// A Markdown table, its columns aligned: a contestant each, a cell `ns / instructions / cycles`, the least of each in bold.
private func table(_ results: [Result]) -> String {
    var names: [String] = []
    for result in results { for (name, _, _) in result.figures where !names.contains(name) { names.append(name) } }
    var cells = [["\(results[0].row.group): ns / instructions / cycles", "per"] + names]
    for result in results {
        var line = [result.row.name, result.row.unit]
        let all = result.figures.filter(\.isRanked).compactMap(\.figures)
        for name in names {
            guard let entry = result.figures.first(where: { $0.name == name }) else { line.append(""); continue }
            guard let figures = entry.figures else { line.append("refused"); continue }
            let cell = [\Figures.time, \Figures.instructions, \Figures.cycles].map { key in
                let text = format(figures[keyPath: key])
                return entry.isRanked && figures[keyPath: key] == all.map { $0[keyPath: key] }.min() ? "**\(text)**" : text
            }.joined(separator: " / ")
            line.append(figures.mallocs < 0.005 ? cell : cell + " (\(format(figures.mallocs)) mallocs)")
        }
        cells.append(line)
    }
    let widths = cells[0].indices.map { column in cells.map { $0[column].count }.max() ?? 0 }
    var lines = cells.map { row in "| " + row.indices.map { row[$0] + String(repeating: " ", count: widths[$0] - row[$0].count) }.joined(separator: " | ") + " |" }
    lines.insert("|" + widths.enumerated().map { String(repeating: "-", count: $1 + ($0 < 2 ? 2 : 1)) + ($0 < 2 ? "" : ":") }.joined(separator: "|") + "|", at: 1)
    return lines.joined(separator: "\n")
}

/// Reads the command line, runs the rows that match, and prints a table a group, then the rows where the first contestant of the first row isn't first.
public func compare(_ rows: [Row]) {
    var pattern: Regex<AnyRegexOutput>?, rounds = 15, seconds = 0.5
    var arguments = CommandLine.arguments.dropFirst()
    while let argument = arguments.popFirst() {
        switch argument {
        case "--filter":
            guard let text = arguments.popFirst(), let regex = try? Regex(text) else { fail("--filter takes a regular expression") }
            pattern = regex.ignoresCase()
        case "--rounds":
            guard let count = arguments.popFirst().flatMap(Int.init), count > 0 else { fail("--rounds takes a number") }
            rounds = count
        case "--seconds":
            guard let count = arguments.popFirst().flatMap(Double.init), count > 0 else { fail("--seconds takes a number") }
            seconds = count
        case "--list":
            for row in rows { print("\(row.group): \(row.name)") }
            exit(0)
        default:
            print("""
            Usage: http-compare [--filter RE] [--rounds N] [--seconds S] [--list]
            Does each row's work (all, or those whose "GROUP: NAME" has a match for RE) with HTTPBytes and every rival, which must agree, in turn for N rounds (15), S seconds in
            all for each (0.5), and prints the least time, instructions, and cycles of a round, and what it allocated.
            """)
            exit(argument == "--help" ? 0 : 2)
        }
    }
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)

    let chosen = rows.filter { row in pattern.map { "\(row.group): \(row.name)".firstMatch(of: $0) != nil } ?? true }
    guard !chosen.isEmpty else { fail("no such row") }
    var results: [Result] = []
    for (index, row) in chosen.enumerated() {
        results.append(measure(row, rounds: rounds, seconds: seconds))
        // A group's table as soon as it's whole.
        if index + 1 == chosen.count || chosen[index + 1].group != row.group {
            print(table(results.filter { $0.row.group == row.group }), terminator: "\n\n")
            fflush(stdout)
        }
    }

    // Each way of the first contestant's (those whose names begin with its) against the best of the others.
    let own = results[0].figures[0].name
    var behind: [String] = []
    for result in results {
        let entries = result.figures.filter(\.isRanked).compactMap { entry in entry.figures.map { (name: entry.name, figures: $0) } }
        for ours in entries where ours.name.hasPrefix(own) {
            var losses: [String] = []
            for (label, key) in [("time", \Figures.time), ("cycles", \Figures.cycles), ("instructions", \Figures.instructions)] {
                guard let best = entries.filter({ !$0.name.hasPrefix(own) }).min(by: { $0.figures[keyPath: key] < $1.figures[keyPath: key] }) else { continue }
                let ratio = ours.figures[keyPath: key] / best.figures[keyPath: key]
                if ratio > 1 { losses.append("\(label) \(format(ratio)) times \(best.name)'s") }
            }
            if !losses.isEmpty { behind.append("- \(result.row.group), \(result.row.name), \(ours.name): " + losses.joined(separator: ", ")) }
        }
    }
    print(behind.isEmpty ? "\(own) is first everywhere." : "Where \(own) isn't first:\n" + behind.joined(separator: "\n"))
}
