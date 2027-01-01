public import CReferences
import Darwin
public import Foundation

// What both comparisons share: texts, contestants, the clock, and the table.

/// One way to do one job. `run` returns 0 if the text was refused.
public struct Contestant {
    public let job: String, name: String
    public let run: (borrowing Text) -> UInt64
    /// Everything that it reads in a text, or that it writes, read back: compared with the others' of the job before any is timed. `nil` if it was refused.
    let digest: ((borrowing Text) -> json_digest?)?
    /// Whether it reads numbers as a double beside the nearest one now and then, by design: then they may be as many places off as there are values.
    private(set) var isRounding = false
    /// Whether it reads `-0` as the integer 0, which has no sign: then the sum of all numbers' bits may be a sign bit off.
    private(set) var isDroppingZeroSigns = false
    private(set) var refusals: [String: String] = [:]

    public init(job: String, name: String, run: @escaping (borrowing Text) -> UInt64, digest: ((borrowing Text) -> json_digest?)? = nil) {
        (self.job, self.name, self.run, self.digest) = (job, name, run, digest)
    }

    /// One in C, whose digest comes from another function of its library.
    public init(job: String, name: String, _ run: @escaping (UnsafePointer<UInt8>?, Int) -> UInt64, _ digest: @escaping (UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<json_digest>?) -> UInt64) {
        self.init(job: job, name: name, run: { run($0.pointer, $0.count) }, digest: { text in json_digest { digest(text.pointer, text.count, $0) } })
    }

    /// The same, known not to read each number as the nearest double.
    public func rounding() -> Contestant {
        var copy = self
        copy.isRounding = true
        return copy
    }

    /// The same, known to read `-0` as the integer 0.
    public func droppingZeroSigns() -> Contestant {
        var copy = self
        copy.isDroppingZeroSigns = true
        return copy
    }

    /// The same, known to refuse these texts. (Any other refusal is an error, and so is reading one of these.)
    public func refusing(_ texts: [String], because reason: String) -> Contestant {
        var copy = self
        for text in texts { copy.refusals[text] = reason }
        return copy
    }

    /// One that writes a value: `open` makes it from the text, once, and `write` writes it, into memory it keeps if it can, and returns how many bytes it wrote.
    ///
    /// Its speed is by the bytes that the first contestant of the job writes, so that spelling a number longer isn't faster.
    ///
    /// - Parameters:
    ///   - output: What `write` wrote last of a value (its bytes, how many it returned), which yyjson reads back for the comparison.
    ///   - omitsNulls: Whether members that are `null` are left out of the comparison: for types, of which some libraries write what's `nil` and others don't.
    public init<Value>(job: String, name: String, open: @escaping (borrowing Text) throws -> Value, write: @escaping (Value) throws -> Int, output: @escaping (Value, Int) throws -> [UInt8], omitsNulls: Bool = false) {
        var values: [String: Value] = [:]
        self.init(job: job, name: name, run: { text in
            if let value = values[text.name] { return (try? write(value)).map(UInt64.init) ?? 0 }
            do { values[text.name] = try open(text) } catch { fputs("\(name), \(text.name): \(error)\n", stderr) }
            return 1
        }, digest: { text in
            guard let value = try? values[text.name] ?? open(text), let count = try? write(value), count > 0, let bytes = try? output(value, count) else { return nil }
            return json_digest { yyjson_reference_digest_written(bytes, bytes.count, omitsNulls, $0) }
        })
    }
}

/// What a C function wrote last, for `output`.
public func bytes(_ memory: UnsafePointer<UInt8>?, _ count: Int) -> [UInt8] { [UInt8](UnsafeBufferPointer(start: memory, count: count)) }

public extension json_digest {
    /// What `add` makes of an empty one; `nil` if it returns 0.
    init?(_ add: (UnsafeMutablePointer<json_digest>) -> UInt64) {
        self.init()
        guard add(&self) != 0 else { return nil }
    }

    mutating func add(_ text: String) {
        var text = text
        text.withUTF8 { json_digest_text(&self, $0.baseAddress, $0.count) }
    }

    /// Everything in a Swift value: strings, numbers, and booleans, each array and dictionary itself, and nothing for what's `nil`. (Typed.hpp and digest.rs do the same.)
    mutating func add(everythingIn value: Any) {
        switch value {
        case let value as String: add(value)
        case let value as Int: json_digest_integer(&self, Int64(value))
        case let value as Double: json_digest_number(&self, value)
        case let value as Bool: json_digest_other(&self, value ? 1 : 0)
        case let value as [Double]:
            // (Most of canada, and a mirror of each would take seconds.)
            json_digest_other(&self, 0)
            for number in value { json_digest_number(&self, number) }
        default:
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .collection || mirror.displayStyle == .dictionary { json_digest_other(&self, 0) }
            for child in mirror.children { add(everythingIn: child.value) }
        }
    }
}

private func fail(_ message: String) -> Never {
    fputs("compare: \(message)\n", stderr)
    exit(1)
}

/// A double's sign: what `-0` and 0 differ by.
private let signBit: UInt64 = 1 << 63

/// Runs every contestant of a job once on a text, and ends the program if they don't all read (or write) the same.
///
/// - Parameter isCounted: Whether what `run` returns is the same for all too, and not each library's own.
private func check(_ contestants: [Contestant], on text: borrowing Text, isCounted: Bool) {
    var counted: (name: String, count: UInt64)?, read: (name: String, digest: json_digest)?
    for contestant in contestants {
        let place = "\(contestant.job), \(text.name): \(contestant.name)", isWriting = contestant.job.hasPrefix("write")
        // (A writer's first run reads what it will write.)
        let count = contestant.run(text)
        if let reason = contestant.refusals[text.name] {
            guard count == 0 else { fail("\(place) was expected to refuse it: \(reason)") }
            continue
        }
        guard count != 0 else { fail("\(place) refuses it") }
        if isCounted, !isWriting {
            if let counted, counted.count != count, !(contestant.isDroppingZeroSigns && count == counted.count ^ signBit) { fail("\(place) gives \(count), \(counted.name) \(counted.count)") }
            counted = counted ?? (contestant.name, count)
        }
        guard let make = contestant.digest else { continue }
        guard let digest = make(text) else { fail("\(place): what it made can't be read") }
        guard let first = read else {
            // (The one that all the others are held against reads exactly.)
            precondition(!contestant.isRounding)
            read = (contestant.name, digest)
            continue
        }
        guard digest.values == first.digest.values else { fail("\(place) has \(digest.values) values, \(first.name) \(first.digest.values)") }
        guard digest.text == first.digest.text else { fail("\(place) and \(first.name) have other strings") }
        let distance = Int64(bitPattern: digest.numbers &- first.digest.numbers)
        guard distance != 0 else { continue }
        if contestant.isDroppingZeroSigns, distance == .min {
            fputs("\(place) loses the sign of -0, by design\n", stderr)
            continue
        }
        guard contestant.isRounding, distance.magnitude <= digest.values else { fail("\(place) and \(first.name) have other numbers: \(distance) places in all") }
        fputs("\(place) reads some numbers as the double beside the nearest, by design: \(distance) places in all, of \(digest.values) values\n", stderr)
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
/// Before a text is timed, all contestants of the job (those that `--only` leaves out too) have to agree on it, or the program ends with exit code 1.
///
/// - Parameters:
///   - others: Texts that aren't files, by name.
///   - counted: The jobs in which `run` returns the same number for everybody.
///   - notes: What has to be said of a job's table, printed over it: who does more or less than the others.
public func compare(_ contestants: [Contestant], usual: [String], others: [String: String] = [:], counted: Set<String> = [], notes: [String: String] = [:]) throws {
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
            turn, N times (15), and prints GB/s of the fastest round. All of a job's parsers have to agree on a text before it's timed.
            Jobs: \(Set(contestants.map(\.job)).sorted().joined(separator: ", ")).
            """)
            exit(0)
        default: names.append(argument)
        }
    }

    for job in jobs where !contestants.contains(where: { $0.job == job }) { fail("no job \(job)") }
    for name in only where !contestants.contains(where: { $0.name == name }) { fail("no contestant \(name)") }

    var written: [String: UInt64] = [:]
    let chosen = contestants.filter { (jobs.isEmpty ? !$0.job.hasPrefix("write") : jobs.contains($0.job)) && (only.isEmpty || only.contains($0.name)) }
    var rows: [(text: String, count: Int, speeds: [Double?])] = [], isWriting = Set<String>()
    for job in chosen.map(\.job) where job.hasPrefix("write") { isWriting.insert(job) }
    precondition(isWriting.isEmpty || Set(chosen.map(\.job)).count == 1, "Writing is compared by itself: --job write")

    for name in names.isEmpty ? usual : names {
        let text = try load(name, others: others)
        for job in Set(chosen.map(\.job)).sorted() { check(contestants.filter { $0.job == job }, on: text, isCounted: counted.contains(job)) }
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
            // (That it says the same has been checked: these are longer spellings of numbers and characters.)
            for (name, other) in written.sorted(by: { $0.key < $1.key }) where abs(Double(other) / Double(count) - 1) > 0.02 {
                fputs("\(text.name): \(name) writes \(other) bytes, not \(count)\n", stderr)
            }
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
        if let note = notes[job] { print("\(isTable ? "" : "# ")\(job): \(note)") }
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
