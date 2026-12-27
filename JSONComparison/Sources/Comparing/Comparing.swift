import Darwin
public import Foundation

// What both comparisons share: texts, contestants, the clock, and the table.

/// One way to do one job. `run` returns 0 if the text was refused.
public struct Contestant {
    public let job: String, name: String
    public let run: (borrowing Text) -> UInt64

    public init(job: String, name: String, run: @escaping (borrowing Text) -> UInt64) { (self.job, self.name, self.run) = (job, name, run) }

    /// One that writes a value: `open` makes it from the text, once, and `write` writes it, into memory it keeps if it can, and returns how many bytes it wrote.
    ///
    /// Its speed is by the bytes that the first contestant of the job writes, so that spelling a number longer isn't faster.
    public init<Value>(job: String, name: String, open: @escaping (borrowing Text) throws -> Value, write: @escaping (Value) throws -> Int) {
        var values: [String: Value] = [:]
        self.init(job: job, name: name) { text in
            if let value = values[text.name] { return (try? write(value)).map(UInt64.init) ?? 0 }
            do { values[text.name] = try open(text) } catch { fputs("\(name), \(text.name): \(error)\n", stderr) }
            return 1
        }
    }
}

/// A text with 64 bytes after it that may be read (simdjson's padding), and room for what a job writes.
public struct Text: ~Copyable {
    public let name: String
    public let memory: UnsafeMutableRawPointer, output: UnsafeMutableRawPointer
    public let count: Int
    public let data: Data

    init(name: String, _ data: Data) {
        self.name = name
        self.data = data
        count = data.count
        memory = .allocate(byteCount: data.count + 64, alignment: 64)
        output = .allocate(byteCount: data.count * 2 + 64, alignment: 64)
        memset(memory, 0, data.count + 64)
        data.withUnsafeBytes { memory.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    }

    deinit {
        memory.deallocate()
        output.deallocate()
    }

    public var pointer: UnsafePointer<UInt8> { UnsafePointer(memory.assumingMemoryBound(to: UInt8.self)) }

    public var span: RawSpan {
        @_lifetime(borrow self) get {
            // The memory lives as long as `self`.
            let span = RawSpan(_unsafeStart: memory, byteCount: count)
            return _overrideLifetime(span, borrowing: self)
        }
    }
}

let testData = URL(filePath: #filePath).appending(path: "../../../../TestData").standardizedFileURL

/// A text of the corpus, or a file, by its path.
public func load(_ name: String, others: [String: String] = [:]) throws -> Text {
    if let text = others[name] { return Text(name: name, Data(text.utf8)) }
    let isVaried = name.hasSuffix("shuffled") || name == "varied"
    let file = name.contains(".json") ? URL(filePath: name) : testData.appending(path: (isVaried ? "json-varied/" : "json-corpus/jsonexamples/") + name + ".json")
    return try Text(name: file.deletingPathExtension().lastPathComponent, Data(contentsOf: file))
}

/// Reads the command line, runs the contestants on `usual` texts or those named there, and prints a table for each job.
///
/// - Parameter others: Texts that aren't files, by name.
public func compare(_ contestants: [Contestant], usual: [String], others: [String: String] = [:]) throws {
    var jobs: Set<String> = [], names: [String] = [], only: Set<String> = [], rounds = 15, isTable = true
    var arguments = CommandLine.arguments.dropFirst()
    while let argument = arguments.popFirst() {
        switch argument {
        case "--job": jobs.insert(arguments.popFirst() ?? "")
        case "--only": only.formUnion((arguments.popFirst() ?? "").split(separator: ",").map(String.init))
        case "--rounds": rounds = Int(arguments.popFirst() ?? "") ?? rounds
        case "--tsv": isTable = false
        case "--help":
            print("""
            Usage: compare [--job JOB]… [--only PARSER,…] [--rounds N] [--tsv] [TEXT…]
            Reads each text of TestData/json-corpus/jsonexamples and TestData/json-varied (all of the usual ones, or those named; a path works too) with every parser, in
            turn, N times (15), and prints GB/s of the fastest round.
            Jobs: \(Set(contestants.map(\.job)).sorted().joined(separator: ", ")).
            """)
            exit(0)
        default: names.append(argument)
        }
    }

    var written: [String: UInt64] = [:]
    let chosen = contestants.filter { (jobs.isEmpty ? !$0.job.hasPrefix("write") : jobs.contains($0.job)) && (only.isEmpty || only.contains($0.name)) }
    var rows: [(text: String, count: Int, speeds: [Double?])] = [], isWriting = Set<String>()
    for job in chosen.map(\.job) where job.hasPrefix("write") { isWriting.insert(job) }
    precondition(isWriting.isEmpty || Set(chosen.map(\.job)).count == 1, "Writing is compared by itself: --job write")

    for name in names.isEmpty ? usual : names {
        let text = try load(name, others: others)
        // Each turn reads 256 KB or one text: long enough for the clock.
        let repetitions = max(1, (256 << 10) / text.count)
        var best = [UInt64](repeating: .max, count: chosen.count), isRefused = [Bool](repeating: false, count: chosen.count)
        for round in 0...rounds {
            // (Another one first each round, so that none always follows the same one.)
            for turn in chosen.indices {
                let index = (turn + round) % chosen.count, run = chosen[index].run
                guard !isRefused[index] else { continue }
                let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                var result: UInt64 = 0
                for _ in 0..<repetitions { result = run(text) }
                let time = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start
                isRefused[index] = result == 0
                // (The first round warms up.)
                if round > 0 { best[index] = min(best[index], time) }
            }
        }
        if !isWriting.isEmpty {
            for index in chosen.indices { written[chosen[index].name] = chosen[index].run(text) }
            let count = Int(written[chosen[0].name] ?? 0)
            // (Numbers' spelling may differ by a few bytes. Much more is another text.)
            for (name, other) in written where abs(Double(other) / Double(count) - 1) > 0.02 { print("\(text.name): \(name) writes \(other) bytes, not \(count)") }
            rows.append((text.name, count, chosen.indices.map { isRefused[$0] ? nil : Double(count * repetitions) / Double(best[$0]) }))
            continue
        }
        rows.append((text.name, text.count, chosen.indices.map { isRefused[$0] ? nil : Double(text.count * repetitions) / Double(best[$0]) }))
    }

    func format(_ speed: Double?) -> String { speed.map { String(format: $0 < 1 ? "%.3f" : "%.2f", $0) } ?? "refused" }

    func mean(_ column: Int) -> String {
        let speeds = rows.compactMap { $0.speeds[column] }
        guard speeds.count == rows.count else { return "-" }
        var sum = 0.0
        for speed in speeds { sum += log(speed) }
        return format(exp(sum / Double(speeds.count)))
    }

    var printed: Set<String> = []
    for job in chosen.map(\.job) where printed.insert(job).inserted {
        let columns = chosen.indices.filter { chosen[$0].job == job }
        var cells: [[String]] = [[job, "KB"] + columns.map { chosen[$0].name }]
        for row in rows { cells.append([row.text, String(format: "%.1f", Double(row.count) / 1000)] + columns.map { format(row.speeds[$0]) }) }
        cells.append(["geometric mean", ""] + columns.map(mean))
        if isTable {
            let widths = cells[0].indices.map { column in cells.map { $0[column].count }.max() ?? 0 }
            for row in cells {
                var line = row[0].padding(toLength: widths[0], withPad: " ", startingAt: 0)
                for column in 1..<row.count { line += "  " + String(repeating: " ", count: widths[column] - row[column].count) + row[column] }
                print(line)
            }
            print()
        } else {
            for row in cells { print(row.joined(separator: "\t")) }
        }
    }
}
