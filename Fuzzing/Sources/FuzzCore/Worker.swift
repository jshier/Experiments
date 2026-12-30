import Bytes
import CFuzzCoverage
import Darwin

/// What's wrong with an input: what kind of failure, and where or what. Two inputs with the same are one finding.
public struct Finding: Sendable {
    public var kind: String
    public var message: String
    public var details = ""
    public var input: [UInt8]
    /// Whether it is a race within Swift's runtime, which nobody needs to see.
    var isTheRuntimes = false

    /// The message's first line.
    public var title: String { String(message.prefix { !$0.isNewline }) }
    /// That without digits: sizes, places, and names differ from input to input.
    var signature: String { kind + ": " + title.filter { !$0.isNumber } }
    /// The name of its files.
    var name: String {
        let digits = String(UInt32(truncatingIfNeeded: hash(signature.utf8)), radix: 16)
        return kind + "-" + String(repeating: "0", count: 8 - digits.count) + digits
    }
}

/// The process that runs inputs, one after the other.
public struct Worker {
    public struct Options {
        public var target: FuzzTarget
        public var seed: UInt64
        public var index = 0
        /// The runs left to do; `nil` for as many as there's time for.
        public var runs: Int?
        /// The run's folder, which all its workers share.
        public var folder: String

        public init(target: FuzzTarget, seed: UInt64, index: Int = 0, runs: Int? = nil, folder: String) {
            self.target = target
            self.seed = seed
            self.index = index
            self.runs = runs
            self.folder = folder
        }
    }

    private let target: FuzzTarget
    private let options: Options
    private let page: SharedPage
    private let body: FuzzTarget.Body
    private var corpus: [[UInt8]] = []
    private var loaded: Set<String> = []
    private var known: Set<String> = []
    private var skipped: Set<UInt64> = []
    private var savedCount = 0

    public init(_ options: Options) throws(FuzzFailure) {
        self.options = options
        target = options.target
        page = try SharedPage(path: "\(options.folder)/shared-\(options.index)", creates: false)
        let own = "\(options.folder)/worker-\(options.index)"
        try Files.makeFolder(own)
        // Files that an archive says are large stop here; and nothing dumps core.
        var limit = rlimit(rlim_cur: 64 << 20, rlim_max: 64 << 20)
        setrlimit(RLIMIT_FSIZE, &limit)
        signal(SIGXFSZ, SIG_IGN)
        limit = rlimit(rlim_cur: 0, rlim_max: 0)
        setrlimit(RLIMIT_CORE, &limit)
        fuzz_catch_signals()
        fputs("fuzz: loaded at 0x\(String(fuzz_load_address(), radix: 16))\n", stderr)
        body = target.makeBody(own)
    }

    /// Runs the seeds, what other workers and those before this one found, and then changed ones until there's no time or no run left.
    public mutating func run() throws(FuzzFailure) {
        for line in String(decoding: Files.read("\(options.folder)/skipped") ?? [], as: UTF8.self).split(separator: "\n") { UInt64(line, radix: 16).map { _ = skipped.insert($0) } }
        for name in Files.names(in: "\(options.folder)/findings") where name.hasSuffix(".signature") {
            known.insert(String(decoding: Files.read("\(options.folder)/findings/\(name)") ?? [], as: UTF8.self))
        }
        // (Every seed stays, for its edges are what the others are compared with; and one that finds none still has a form of its own.)
        for seed in target.seeds() where seed.count <= target.maximumInputByteCount {
            if page.header.pointee.stop != 0 { return }
            if try run(seed) != nil { corpus.append(seed) }
        }
        try load()
        if corpus.isEmpty { corpus = [[0]] }
        page.header.pointee.corpusCount = UInt64(corpus.count)
        page.header.pointee.isReady = 1

        // A worker that comes after one that crashed goes on differently, by how many inputs have crashed.
        var mutator = Mutator(
            seed: options.seed &+ UInt64(options.index) &* 0x1_0000_0001 &+ UInt64(skipped.count) &* 0x9E37_79B9, dictionary: target.dictionary,
            maximumByteCount: target.maximumInputByteCount
        )
        var count = 0
        while page.header.pointee.stop == 0 {
            if let runs = options.runs, page.header.pointee.runs >= UInt64(runs) { return }
            // Half of the time one of those found last: they lead further.
            let recent = min(corpus.count, 16)
            var input = mutator.random.below(2) == 0 ? corpus[corpus.count - 1 - mutator.random.below(recent)] : corpus[mutator.random.below(corpus.count)]
            mutator.mutate(&input, with: corpus[mutator.random.below(corpus.count)])
            if let repair = target.repair, mutator.random.below(2) == 0 { repair(&input) }
            if input.count > target.maximumInputByteCount { input.removeLast(input.count - target.maximumInputByteCount) }
            if try run(input) == true {
                corpus.append(input)
                try save(input)
            }
            count += 1
            // (Its parent was killed.)
            if count % 256 == 0, getppid() == 1 { return }
            if count % 1024 == 0 { try load() }
        }
    }

    /// Runs one input, and says by the exit status whether something is wrong with it: for the parent's reducing, and `--replay`.
    public mutating func runOnce(_ input: [UInt8]) throws(FuzzFailure) -> Finding? {
        page.header.pointee.isReady = 1
        return try judge(input)
    }

    /// Runs an input, and notes what's wrong with it.
    ///
    /// - Returns: Whether it passed new edges; `nil` for one that crashed a worker before this one, or that something is wrong with.
    private mutating func run(_ input: [UInt8]) throws(FuzzFailure) -> Bool? {
        if !skipped.isEmpty, skipped.contains(hash(input)) { return nil }
        let finding = try judge(input)
        let isNew = fuzz_take_new()
        page.header.pointee.edges = UInt64(fuzz_edges_seen())
        page.header.pointee.runs += 1
        guard let finding else { return isNew }
        if known.insert(finding.signature).inserted {
            let place = "\(options.folder)/findings/\(finding.name)"
            try Files.write(finding.input, to: place + ".input")
            try Files.write(Array("\(finding.kind)\n\(finding.message)\n".utf8), to: place + ".text")
            // (Last: the parent and the other workers go by it.)
            try Files.write(Array(finding.signature.utf8), to: place + ".signature")
        }
        return nil
    }

    private func judge(_ input: [UInt8]) throws(FuzzFailure) -> Finding? {
        page.input = input
        // Of its exact size: AddressSanitizer knows where it ends.
        let copy = UnsafeMutableRawBufferPointer.allocate(byteCount: input.count, alignment: 1)
        defer { copy.deallocate() }
        copy.copyBytes(from: input)
        let memory = fuzz_footprint(getpid())
        fuzz_reset_peak()
        let time = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        page.header.pointee.runStart = uptime()
        fuzz_record(true)
        let outcome = body(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(copy)))
        fuzz_record(false)
        page.header.pointee.runStart = 0
        let seconds = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - time) / 1e9
        let peak = max(0, Int(fuzz_peak_footprint()) - Int(memory))
        guard case let .fine(outputByteCount) = outcome else {
            guard case let .wrong(message) = outcome else { return nil }
            return Finding(kind: "wrong", message: message, input: input)
        }
        let byteCount = input.count + outputByteCount
        let mostSeconds = target.baseSeconds + Double(byteCount) * 5e-6
        if seconds > mostSeconds { return Finding(kind: "slow", message: "\(seconds) s of processor time for \(input.count) bytes in and \(outputByteCount) out", input: input) }
        if peak > target.baseMemory + 32 * byteCount { return Finding(kind: "memory", message: "\(peak >> 20) MB for \(input.count) bytes in and \(outputByteCount) out", input: input) }
        return nil
    }

    private mutating func save(_ input: [UInt8]) throws(FuzzFailure) {
        savedCount += 1
        page.header.pointee.corpusCount = UInt64(corpus.count)
        let digits = String(savedCount)
        let name = "\(options.index)-\(page.header.pointee.runs)-" + String(repeating: "0", count: max(0, 6 - digits.count)) + digits
        loaded.insert(name)
        // (Renamed, so that another worker reads it whole.)
        let place = "\(options.folder)/corpus/"
        try Files.write(input, to: place + "." + name)
        rename(place + "." + name, place + name)
    }

    /// Runs what others found since the last time.
    private mutating func load() throws(FuzzFailure) {
        for name in Files.names(in: "\(options.folder)/corpus") where !name.hasPrefix(".") && loaded.insert(name).inserted {
            guard page.header.pointee.stop == 0, let input = Files.read("\(options.folder)/corpus/\(name)") else { continue }
            if try run(input) == true { corpus.append(input) }
        }
        page.header.pointee.corpusCount = UInt64(corpus.count)
    }
}
