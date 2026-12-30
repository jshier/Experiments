import CFuzzCoverage
import Darwin
import Foundation
import Synchronization

/// Runs a target in processes of its own, starts another when one ends, and keeps what was wrong.
public struct Supervisor {
    public struct Options: Sendable {
        /// Seconds for each target; what's found is reduced after them.
        public var seconds = 60.0
        public var runs: Int?
        public var workers = 2
        public var seed: UInt64 = 1
        /// Where findings are kept, in a folder for each target.
        public var folder: String
        /// The program that has the `worker` command, and the sanitizer it was built with.
        public var program: String
        /// How long an input may take before it hangs.
        public var hangSeconds = 20.0
        public var reducingSeconds = 20.0
        /// After so many crashes a target is given up; a hang counts as ten.
        public var mostCrashes = 200
        /// A worker with more memory is stopped.
        public var mostMemory = 2 << 30

        public init(folder: String, program: String) {
            self.folder = folder
            self.program = program
        }
    }

    public struct Report: Sendable {
        public var runs = 0, edges = 0, corpusCount = 0, crashes = 0
        /// Races reported between accesses that Swift's runtime orders, or makes itself (``isTheRuntimes(_:_:)``).
        public var runtimeRaces = 0
        public var seconds = 0.0
        public var findings: [(finding: Finding, path: String)] = []
        /// Why it ended before its time, if it did.
        public var trouble: String?
    }

    let options: Options

    public init(_ options: Options) { self.options = options }

    /// Set by Ctrl-C and the like: a run ends early, with what it has, and leaves no process and no folder.
    private static let isInterrupted = Atomic(false)

    public static func interrupt() { isInterrupted.store(true, ordering: .relaxed) }

    // MARK: A run

    public func run(_ target: FuzzTarget, note: (String) -> Void) throws(FuzzFailure) -> Report {
        // Its own folder, by this process: removed at the end.
        let folder = "\(options.folder)/run-\(getpid())"
        try Files.makeFolder("\(folder)/corpus")
        try Files.makeFolder("\(folder)/findings")
        defer { removeTree(folder) }
        var report = Report()
        var found: [String: Finding] = [:]
        var crashed: [UInt64] = [], cost = 0
        let start = uptime()
        let end = start + UInt64(options.seconds * 1e9)
        var workers: [Running] = []
        for index in 0..<options.workers { try workers.append(launch(target, index, folder, page: SharedPage(path: "\(folder)/shared-\(index)", creates: true))) }
        defer { for worker in workers { worker.stop() } }

        while !workers.allSatisfy(\.isDone) {
            usleep(20000)
            let isOver = options.runs == nil && uptime() >= end
            for (index, worker) in workers.enumerated() where !worker.isDone {
                if isOver || report.trouble != nil { worker.page.header.pointee.stop = 1 }
                let ending = check(worker)
                switch ending {
                case .running: continue
                case .ended: workers[index].isDone = true
                case let .failed(kind):
                    let input = worker.page.input
                    let finding = finding(kind, worker, input)
                    if finding.isTheRuntimes {
                        report.runtimeRaces += 1
                        worker.page.header.pointee.runs += 1
                        if worker.page.header.pointee.stop != 0 { workers[index].isDone = true } else { workers[index] = try launch(target, index, folder, page: worker.page) }
                        continue
                    }
                    report.crashes += 1
                    if found.updateValue(finding, forKey: finding.signature) == nil { note("\(target.name): \(finding.kind): \(finding.title)") }
                    crashed.append(hash(input))
                    try Files.write(Array(crashed.map { String($0, radix: 16) + "\n" }.joined().utf8), to: "\(folder)/skipped")
                    worker.page.header.pointee.runs += 1
                    // (Most of the time goes to starting again.)
                    cost += kind == "hang" ? 10 : 1
                    if cost >= options.mostCrashes { report.trouble = "stopped after \(report.crashes) crashes" }
                    if worker.page.header.pointee.stop != 0 {
                        workers[index].isDone = true
                    } else {
                        workers[index] = try launch(target, index, folder, page: worker.page)
                    }
                case let .broken(reason):
                    throw FuzzFailure("\(target.name): \(reason)")
                }
            }
            if Self.isInterrupted.load(ordering: .relaxed) { report.trouble = "interrupted" }
            if freeByteCount(options.folder) < 10 << 30 { report.trouble = "stopped: less than 10 GB free on the disk" }
        }
        report.seconds = Double(uptime() - start) / 1e9
        if report.runtimeRaces > 0 { note("\(target.name): started again \(report.runtimeRaces) times after races of Swift's runtime with itself") }
        report.runs = workers.reduce(0) { $0 + Int($1.page.header.pointee.runs) }
        report.edges = workers.map { Int($0.page.header.pointee.edges) }.max() ?? 0
        report.corpusCount = workers.map { Int($0.page.header.pointee.corpusCount) }.max() ?? 0

        for name in Files.names(in: "\(folder)/findings") where name.hasSuffix(".signature") {
            let place = "\(folder)/findings/" + name.dropLast(".signature".count)
            guard let input = Files.read(place + ".input"), let text = Files.read(place + ".text") else { continue }
            let lines = String(decoding: text, as: UTF8.self).split(separator: "\n", maxSplits: 1).map(String.init)
            let finding = Finding(kind: lines.first ?? "wrong", message: (lines.last ?? "").trimmingCharacters(in: .newlines), input: input)
            if found.updateValue(finding, forKey: finding.signature) == nil { note("\(target.name): \(finding.kind): \(finding.title)") }
        }
        for finding in found.values.sorted(by: { $0.name < $1.name }) {
            let reduced = try reduce(finding, target, folder)
            try report.findings.append((reduced, keep(reduced, target)))
        }
        return report
    }

    /// Runs one input, and says what's wrong with it.
    public func examine(_ input: [UInt8], _ target: FuzzTarget) throws(FuzzFailure) -> Finding? {
        let folder = "\(options.folder)/run-\(getpid())"
        try Files.makeFolder("\(folder)/findings")
        defer { removeTree(folder) }
        return try examine(input, target, folder, page: SharedPage(path: "\(folder)/shared-0", creates: true))
    }

    // MARK: Workers

    private struct Running {
        var process: Process
        var page: SharedPage
        var log: String
        var launched = uptime()
        var isDone = false

        func stop() {
            guard process.isRunning else { return }
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }

    private enum Ending {
        case running, ended
        case failed(String)
        case broken(String)
    }

    private func launch(_ target: FuzzTarget, _ index: Int, _ folder: String, page: SharedPage, input: String? = nil) throws(FuzzFailure) -> Running {
        let log = "\(folder)/log-\(index)"
        let own = "\(folder)/worker-\(index)"
        try Files.write([], to: log)
        try Files.makeFolder(own)
        page.header.pointee.runStart = 0
        page.header.pointee.isReady = 0
        let process = Process()
        // Whatever an archive's names say, nothing is written but in the run's folder; and there's no network.
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        // (Its real path, which is what's compared: `/var` is a link, and Foundation leaves it.)
        guard let real = realpath(folder, nil) else { throw FuzzFailure("can't resolve \(folder)") }
        defer { free(real) }
        let root = String(cString: real)
        let profile = "(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (subpath (param \"ROOT\")) (subpath \"/dev\"))"
        process.arguments = ["-D", "ROOT=\(root)", "-p", profile, options.program, "worker", target.name, "--folder", root, "--index", "\(index)", "--seed", "\(options.seed)"]
            + (options.runs.map { ["--runs", "\($0)"] } ?? []) + (input.map { ["--input", $0] } ?? [])
        var environment = ProcessInfo.processInfo.environment
        environment["TMPDIR"] = own
        environment["ASAN_OPTIONS"] = "abort_on_error=1:symbolize=0:quarantine_size_mb=32:allocator_may_return_null=1:detect_leaks=0"
        environment["TSAN_OPTIONS"] = "halt_on_error=1:abort_on_error=1:symbolize=0:report_signal_unsafe=0"
        environment["UBSAN_OPTIONS"] = "halt_on_error=1:abort_on_error=1:symbolize=0"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        do {
            process.standardError = try FileHandle(forWritingTo: URL(filePath: log))
            try process.run()
        } catch {
            throw FuzzFailure("can't start \(options.program): \(error)")
        }
        return Running(process: process, page: page, log: log)
    }

    /// Whether a worker still runs as it should; one that doesn't is stopped.
    private func check(_ worker: Running) -> Ending {
        let header = worker.page.header, process = worker.process
        if process.isRunning {
            let start = header.pointee.runStart, now = uptime()
            if start != 0, now > start, Double(now - start) > options.hangSeconds * 1e9 {
                // (Its handler prints where it is.)
                kill(process.processIdentifier, SIGABRT)
                for _ in 0..<100 where process.isRunning { usleep(20000) }
                worker.stop()
                return .failed("hang")
            }
            if start == 0, header.pointee.isReady == 0, Double(now - worker.launched) > 300e9 {
                worker.stop()
                return .broken("a worker didn't get ready within 5 minutes")
            }
            if fuzz_footprint(process.processIdentifier) > UInt64(options.mostMemory) {
                worker.stop()
                return .failed("memory")
            }
            return .running
        }
        if process.terminationReason == .exit, process.terminationStatus == 0 { return .ended }
        // Not while an input was running: the harness's own trouble.
        guard header.pointee.runStart != 0 else {
            return .broken("a worker ended with \(process.terminationStatus) between inputs:\n" + String(decoding: (Files.read(worker.log) ?? []).suffix(3000), as: UTF8.self))
        }
        let status = process.terminationReason == .uncaughtSignal ? 128 + process.terminationStatus : process.terminationStatus
        let kind = switch status {
        case 128 + SIGTRAP, 128 + SIGILL: "trap"
        case 128 + SIGABRT: "abort"
        case 128 + SIGSEGV, 128 + SIGBUS: "bad-access"
        default: "exit-\(status)"
        }
        return .failed(kind)
    }

    // MARK: What was found

    /// What a worker's end says: its sanitizer's title, and the first function on the stack that isn't the system's or the harness's.
    private func finding(_ kind: String, _ worker: Running, _ input: [UInt8]) -> Finding {
        let log = String(decoding: (Files.read(worker.log) ?? []).prefix(1 << 20), as: UTF8.self)
        let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
        var kind = kind
        for name in ["AddressSanitizer", "ThreadSanitizer", "UndefinedBehaviorSanitizer"] {
            guard let line = lines.first(where: { $0.contains(name + ": ") }), let title = line.range(of: name + ": ") else { continue }
            kind = line[title.upperBound...].prefix { $0 != "(" && $0 != "\n" }.split(separator: " ").prefix(name == "ThreadSanitizer" ? 2 : 1).joined(separator: "-")
            break
        }
        let program = URL(filePath: options.program).lastPathComponent
        var places: [String] = [], addresses: [String] = []
        if let title = lines.lastIndex(where: { $0.hasPrefix("fuzz: stack of a signal") }) {
            for line in lines[(title + 1)...] {
                // `3   fuzz   0x0000000104c1a2b4 $s4fuzz… + 120`
                let words = line.split(separator: " ", omittingEmptySubsequences: true)
                guard words.count >= 4, words[1] == program else { continue }
                addresses.append(String(words[2]))
                let name = Self.demangled(words[3...].prefix { $0 != "+" }.joined(separator: " "))
                if !["print_stack", "__sanitizer", "FuzzCore.", "FuzzTargets."].contains(where: name.contains) { places.append(name) }
            }
        }
        var message = (kind == "memory" ? "more than \(options.mostMemory >> 20) MB" : places.first ?? "") + (kind == "hang" ? " after \(Int(options.hangSeconds)) s" : "")
        if message.isEmpty { message = "no stack of ours" }
        let base = lines.first { $0.hasPrefix("fuzz: loaded at ") }.map { $0.dropFirst("fuzz: loaded at ".count) }
        let text = lines.filter { !$0.hasPrefix("fuzz: loaded") }.prefix(120).joined(separator: "\n")
        let isRace = log.contains("ThreadSanitizer: data race")
        let accesses = isRace ? base.map { Self.racingPlaces(lines, base: $0, program: program) } ?? [] : []
        let racing = Self.symbolicated(accesses, options.program, base.map(String.init))
        var finding = Finding(
            kind: kind, message: message, details: text + "\n" + racing + Self.symbolicated(addresses, options.program, base.map(String.init)), input: input
        )
        finding.isTheRuntimes = isRace && Self.isTheRuntimes(log, racing)
        return finding
    }

    /// Where the two accesses of a race are, which ThreadSanitizer gives as offsets from the program's preferred address (4 GB).
    private static func racingPlaces(_ lines: [Substring], base: Substring, program: String) -> [String] {
        guard let base = UInt64(base.dropFirst(2), radix: 16) else { return [] }
        return lines.indices.dropLast().filter { lines[$0].contains(" of size ") && lines[$0].contains(" by ") }.compactMap { index in
            guard let start = lines[index + 1].range(of: "(\(program):arm64+0x"), let offset = UInt64(lines[index + 1][start.upperBound...].prefix(while: \.isHexDigit), radix: 16),
                  offset >= 1 << 32 else { return nil }
            return "0x" + String(base + offset - 1 << 32, radix: 16)
        }
    }

    /// Whether a data race is one that ThreadSanitizer sees in Swift's own library, which isn't built with it:
    /// - A continuation's result, written by `resume(returning:)` and read by the task that it wakes: the runtime orders them, unseen, when the task hadn't
    ///   waited yet.
    /// - The count of the empty array that all arrays without room share, which `append(addingCapacity:initializingWith:)` writes (0 over 0) for no elements.
    private static func isTheRuntimes(_ log: String, _ places: String) -> Bool {
        if places.contains("ontinuation<") && places.contains(".resume<>(returning:)") { return true }
        guard let empty = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_swiftEmptyArrayStorage") else { return false }
        let count = String(UInt(bitPattern: empty) + 16, radix: 16)
        return log.contains(" of size 8 at 0x\(String(repeating: "0", count: max(0, 12 - count.count)))\(count) by ")
    }

    private static func demangled(_ name: String) -> String {
        guard let text = swift_demangle(name, name.utf8.count, nil, nil, 0) else { return name }
        defer { free(text) }
        return String(cString: text)
    }

    /// The stack with its files, lines, and inlined functions, as `atos` has them.
    private static func symbolicated(_ addresses: [String], _ program: String, _ base: String?) -> String {
        guard let base, !addresses.isEmpty else { return "" }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = ["atos", "-i", "-o", program, "-l", base] + addresses.prefix(12)
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let text = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return "\nWith what was inlined:\n" + String(decoding: text, as: UTF8.self)
    }

    private func examine(_ input: [UInt8], _ target: FuzzTarget, _ folder: String, page: SharedPage) throws(FuzzFailure) -> Finding? {
        let place = "\(folder)/input"
        try Files.write(input, to: place)
        for name in Files.names(in: "\(folder)/findings") { unlink("\(folder)/findings/\(name)") }
        let worker = try launch(target, 0, folder, page: page, input: place)
        while true {
            switch check(worker) {
            case .running: usleep(2000)
            case .ended:
                guard let text = Files.read("\(folder)/findings/once") else { return nil }
                let lines = String(decoding: text, as: UTF8.self).split(separator: "\n", maxSplits: 1).map(String.init)
                return Finding(kind: lines.first ?? "wrong", message: (lines.last ?? "").trimmingCharacters(in: .newlines), input: input)
            case let .failed(kind): return finding(kind, worker, input)
            case let .broken(reason): throw FuzzFailure(reason)
            }
        }
    }

    /// Takes away of an input what its failure doesn't need, for as long as there's time.
    private func reduce(_ finding: Finding, _ target: FuzzTarget, _ folder: String) throws(FuzzFailure) -> Finding {
        let end = Self.isInterrupted.load(ordering: .relaxed) ? 0 : uptime() + UInt64(options.reducingSeconds * 1e9)
        let page = try SharedPage(path: "\(folder)/shared-0", creates: true)
        guard uptime() < end else { return finding }
        guard let again = try examine(finding.input, target, folder, page: page), again.signature == finding.signature else {
            var finding = finding
            finding.details += "\nIt didn't fail when it was run again, alone."
            return finding
        }
        var best = again
        var size = max(1, best.input.count / 2)
        while uptime() < end {
            var at = 0, isSmaller = false
            while at < best.input.count, uptime() < end {
                var input = best.input
                input.removeSubrange(at..<min(input.count, at + size))
                if !input.isEmpty, let same = try examine(input, target, folder, page: page), same.signature == finding.signature {
                    best = same
                    isSmaller = true
                } else {
                    at += size
                }
            }
            if size == 1, !isSmaller { break }
            size = max(1, size / 2)
        }
        return best
    }

    private func keep(_ finding: Finding, _ target: FuzzTarget) throws(FuzzFailure) -> String {
        let folder = "\(options.folder)/\(target.name)"
        try Files.makeFolder(folder)
        let place = "\(folder)/\(finding.name)"
        try Files.write(finding.input, to: place + ".input")
        try Files.write(Array("\(finding.kind): \(finding.message)\n\(finding.details)\n".utf8), to: place + ".txt")
        return place + ".input"
    }

    private func freeByteCount(_ folder: String) -> Int {
        var information = statfs()
        guard statfs(folder, &information) == 0 else { return .max }
        return Int(information.f_bavail) * Int(information.f_bsize)
    }
}

public extension Worker {
    /// ``runOnce(_:)`` of a file, its answer left where the parent looks for it.
    mutating func runFile(_ path: String, folder: String) throws(FuzzFailure) {
        guard let input = Files.read(path) else { throw FuzzFailure("can't read \(path)") }
        guard let finding = try runOnce(input) else { return }
        try Files.write(Array("\(finding.kind)\n\(finding.message)\n".utf8), to: "\(folder)/findings/once")
    }
}

/// A file's bytes, for `--replay`.
public func inputFile(_ path: String) -> [UInt8]? { Files.read(path) }
