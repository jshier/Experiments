import ArgumentParser
import ArgumentParserMacros
import Darwin
import Foundation
import FuzzCore
import FuzzTargets

/// Tools/fuzz builds this with a sanitizer and coverage, and runs it.
@DirectParsing
@main
struct Fuzz: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "fuzz", abstract: "Fuzzes this repository's decoders and parsers.", subcommands: [Run.self, Work.self], defaultSubcommand: Run.self)
}

@DirectParsing
struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "run", abstract: "Runs targets, or lists them.")

    @Option(help: "Seconds for each target.") var time = 60.0
    @Option(help: "Runs for each worker, instead of a time.") var runs: Int?
    @Option(help: "Processes at a time.") var workers = 2
    @Option(help: "Where the changes to inputs start. With one worker, --runs, and a target on one thread, a run repeats exactly.") var seed: UInt64 = 1
    @Option(help: "Seconds after which an input hangs.") var hang = 20.0
    @Option(help: "Seconds for making each finding's input smaller.") var reduce = 20.0
    @Option(help: "Crashes after which a target is given up; a hang counts as ten.") var crashes = 200
    @Option(help: "Where findings are kept.") var folder: String
    @Flag(help: "List the targets.") var list = false
    @Flag(help: "Run them all.") var all = false
    @Flag(help: "With --all: only those with several threads.") var parallel = false
    @Option(help: "Run a finding's input again. Its folder's name is its target, if none is given.") var replay: String?
    @Argument(help: "Targets; NAME* for all that begin so.") var targets: [String] = []

    func validate() throws {
        guard time >= 0, time.isFinite, hang > 0, reduce >= 0, workers > 0, workers <= 64, crashes > 0, runs ?? 1 > 0 else { throw ValidationError("a number out of range") }
        guard list || all || replay != nil || !targets.isEmpty else { throw ValidationError("name targets, or --all, or --list") }
    }

    func run() throws {
        // (A table's rows as they come, in a pipe too.)
        setvbuf(stdout, nil, _IOLBF, 0)
        if list {
            for target in Targets.all where !target.isPlanted { print(target.name + (target.isParallel ? "\tparallel" : "")) }
            return
        }
        for number in [SIGINT, SIGTERM, SIGHUP] { signal(number) { _ in Supervisor.interrupt() } }
        var options = Supervisor.Options(folder: folder, program: Bundle.main.executablePath ?? CommandLine.arguments[0])
        options.seconds = time
        options.runs = runs
        options.workers = workers
        options.seed = seed
        options.hangSeconds = hang
        options.mostCrashes = crashes
        options.reducingSeconds = reduce
        let supervisor = Supervisor(options)
        do {
            if let replay {
                try again(replay, supervisor)
            } else {
                try go(supervisor)
            }
        } catch let failure as FuzzFailure {
            fputs("error: \(failure)\n", stderr)
            throw ExitCode(2)
        }
    }

    private func again(_ path: String, _ supervisor: Supervisor) throws {
        let name = targets.first ?? URL(filePath: path).deletingLastPathComponent().lastPathComponent
        guard let target = Targets.named(name).first else { throw FuzzFailure("no target \(name): name it after the file") }
        guard let input = inputFile(path) else { throw FuzzFailure("can't read \(path)") }
        guard let finding = try supervisor.examine(input, target) else { return print("\(name)\tok") }
        print("\(name)\t\(finding.kind)\t\(finding.message)\n\(finding.details)")
        throw ExitCode(1)
    }

    private func go(_ supervisor: Supervisor) throws {
        var chosen: [FuzzTarget] = all ? Targets.all.filter { !$0.isPlanted && (!parallel || $0.isParallel) } : []
        for name in targets {
            let some = Targets.named(name)
            guard !some.isEmpty else { throw FuzzFailure("no target \(name) (--list has them)") }
            chosen += some
        }
        print("target\truns\truns/s\tedges\tcorpus\tcrashes\tfindings")
        var isClean = true
        for target in chosen {
            let report = try supervisor.run(target) { fputs("\($0)\n", stderr) }
            let rate = report.seconds > 0 ? Double(report.runs) / report.seconds : 0
            print("\(target.name)\t\(report.runs)\t\(Int(rate))\t\(report.edges)\t\(report.corpusCount)\t\(report.crashes)\t\(report.findings.count)")
            if !report.findings.isEmpty { isClean = false }
            for (finding, path) in report.findings { print("  \(finding.kind)\t\(finding.title)\t\(path)") }
            if let trouble = report.trouble { fputs("\(target.name): \(trouble)\n", stderr) }
            if report.trouble == "interrupted" { throw ExitCode(130) }
        }
        if !isClean { throw ExitCode(1) }
    }
}

/// The process that runs inputs: started by the other command.
@DirectParsing
struct Work: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "worker", shouldDisplay: false)

    @Argument var target: String
    @Option var folder: String
    @Option var index = 0
    @Option var seed: UInt64 = 1
    @Option var runs: Int?
    @Option var input: String?

    func run() throws {
        guard let target = Targets.named(target).first else { throw ExitCode(2) }
        var worker = try Worker(Worker.Options(target: target, seed: seed, index: index, runs: runs, folder: folder))
        if let input { try worker.runFile(input, folder: folder) } else { try worker.run() }
        // (Without waiting for what a target's threads still do.)
        Darwin.exit(0)
    }
}
