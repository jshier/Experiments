#if canImport(Darwin)
import BytesCommandLine
import Darwin
import Foundation

// What's left of a secret in memory once what used it is over (`Tools/ct-check`'s counterpart for leftovers): an operation runs on a thread of
// its own with a secret it's given, everything it made is dropped, and all of the process's memory (heap, freed blocks, the thread's stack
// as it was left) is searched for the secret and what's derived from it. The secrets, and for a connection the server's side of it, are
// made by another process, and come here masked, so that what's found is the operation's doing.

@main
struct SecretScan {
    // Read without swift-argument-parser, as CryptoTiming's.
    static let usage = """
    Finds what an operation leaves of its secrets in memory.
    usage: SecretScan [--strict] [--addresses] [OPERATION...]
    Prints operation, phase, secret, place, and how many 8-byte words of it are there, tab-separated. Exits 1 if there's anything on the heap,
    or with --strict on the stack the library used. ("caller": copies in the frame of this program that called it.)
      OPERATION      all by default: \(Operation.allCases.map(\.rawValue).joined(separator: ", "))
      --strict       count what's left on dead stacks as a failure too
      --addresses    list addresses; on the stack, the distance from its end
    """

    var operations: [Operation] = []
    var strict = false
    var addresses = false
    /// Only given by this program to itself.
    var prepare: Operation?

    static func main() throws {
        var command = SecretScan()
        var reader = CommandLineReader(
            Array(CommandLine.arguments.dropFirst()), [.init("strict"), .init("addresses"), .init("prepare", nil, .required), .init("help", "h")]
        )
        while let item = reader.next() {
            switch item {
            case let .operand(name): command.operations.append(operation(name))
            case let .option(option, value):
                switch option.name {
                case "strict": command.strict = true
                case "addresses": command.addresses = true
                case "prepare": command.prepare = operation(value ?? "")
                default:
                    print(usage)
                    return
                }
            case let .unreadable(message): refuse(message)
            }
        }
        try command.run()
    }

    private static func operation(_ name: String) -> Operation {
        guard let operation = Operation(rawValue: name) else { refuse("'\(name)' isn't an operation") }
        return operation
    }

    private static func refuse(_ message: String) -> Never {
        FileHandle.standardError.write(Data("Error: \(message)\n\(usage)\n".utf8))
        exit(64)
    }

    func run() throws {
        if let prepare { return try Preparation(prepare).write() }
        if operations.count == 1 { try exit(Self.scan(operations[0], strict: strict, addresses: addresses) ? 0 : 1) }
        // Each in a process of its own.
        var isClean = true
        for operation in operations.isEmpty ? Operation.allCases : operations {
            let process = Process()
            process.executableURL = Bundle.main.executableURL
            process.arguments = [operation.rawValue] + (strict ? ["--strict"] : []) + (addresses ? ["--addresses"] : [])
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus != 0 { isClean = false }
        }
        exit(isClean ? 0 : 1)
    }

    static func scan(_ operation: Operation, strict: Bool, addresses: Bool) throws -> Bool {
        let process = Process(), pipe = Pipe()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--prepare", operation.rawValue]
        process.standardOutput = pipe
        try process.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { exit(2) }
        var needles = Needles(), inputs: [[UInt8]] = []
        // Which phase each secret has to be gone by: "held" ones may be there while the connection is.
        var isHeld: [Bool] = []
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            if fields[0] == "input" {
                inputs.append(unhex(fields[1]))
            } else {
                needles.add(String(fields[1]), masked: unhex(fields[2]))
                while isHeld.count < needles.names.count {
                    isHeld.append(fields[0] == "held")
                }
            }
        }
        var isClean = true
        for phase in run(operation, inputs, needles) {
            var rows: [String] = []
            for (residue, places) in phase.found.sorted(by: { ($0.key.name, $0.key.place.rawValue) < ($1.key.name, $1.key.place.rawValue) }) {
                let isExpected = phase.name == "connected" && isHeld[residue.name]
                if !isExpected, strict && residue.place != .caller || residue.place == .heap || residue.place == .other { isClean = false }
                let list = addresses ? "\t" + places.map { [.stack, .caller].contains(residue.place) ? "-\(phase.stackEnd - $0)" : String($0, radix: 16) }.joined(separator: " ") : ""
                rows.append("\(operation.rawValue)\t\(phase.name)\t\(needles.names[residue.name])\t\(residue.place.rawValue)\t\(places.count)\(isExpected ? "\theld" : "")\(list)")
            }
            print(rows.isEmpty ? "\(operation.rawValue)\t\(phase.name)\t-\t-\t0" : rows.joined(separator: "\n"))
        }
        return isClean
    }

    static func unhex(_ text: Substring) -> [UInt8] {
        let digits = Array(text.utf8).map { $0 < 0x3A ? $0 - 0x30 : $0 - 0x57 }
        return stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
    }

    struct Phase {
        let name: String
        let stackEnd: UInt
        let found: [Residue: [UInt]]
    }

    /// Runs `operation` on a thread whose stack stays as the operation left it, and scans at each of its phases.
    static func run(_ operation: Operation, _ inputs: [[UInt8]], _ needles: Needles) -> [Phase] {
        final class Box: @unchecked Sendable {
            let operation: Operation, inputs: [[UInt8]]
            var phase = "", stackEnd: UInt = 0
            let reached = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            init(_ operation: Operation, _ inputs: [[UInt8]]) { (self.operation, self.inputs) = (operation, inputs) }

            func reach(_ name: String) {
                phase = name
                reached.signal()
                resume.wait()
            }
        }
        let box = Box(operation, inputs)
        let thread = Thread {
            box.stackEnd = UInt(bitPattern: pthread_get_stackaddr_np(pthread_self()))
            box.operation.perform(box.inputs) { box.reach($0) }
            box.reach("over")
        }
        thread.stackSize = 8 << 20
        thread.start()
        var phases: [Phase] = []
        while true {
            box.reached.wait()
            phases.append(Phase(name: box.phase, stackEnd: box.stackEnd, found: ProcessScan.run(needles)))
            if box.phase == "over" { return phases }
            box.resume.signal()
        }
    }
}
#else
@main
enum SecretScan {
    static func main() { print("SecretScan looks through memory as only macOS lets it.") }
}
#endif
