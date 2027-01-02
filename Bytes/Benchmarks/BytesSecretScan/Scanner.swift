#if canImport(Darwin)
import Bytes
import BytesCommandLine
import Darwin
import Foundation

// What's left of a secret in memory once what used it is over (`Tools/ct-check`'s counterpart for leftovers): an operation runs on a thread of
// its own with a secret it's given, everything it made is dropped, and all of the process's memory (heap, freed blocks, the thread's stack
// as it was left) is searched for the secret and what's derived from it. The secrets, and for a connection the server's side of it, are
// made by another process, and come here masked, so that what's found is the operation's doing.

/// What a program looks for leftovers of: `SecretScan` has Bytes' operations, and a package that uses Bytes has a program of its own for its own.
public protocol ScannedOperation: CaseIterable, RawRepresentable, Sendable where RawValue == String {
    /// Makes the secrets, and what the operation is given, in another process.
    func prepare(_ preparation: inout Preparation) throws
    /// Runs with what the other process made, on a thread of its own; `reach` names a phase and has memory scanned there. At the end it's scanned too.
    func perform(_ inputs: [[UInt8]], _ reach: (String) -> Void)
}

/// What an operation is given, and what's to be looked for afterwards.
public struct Preparation {
    private var lines: [String] = []

    /// A secret, and its name in what's printed.
    ///
    /// - Parameter isHeld: A connection needs it while it lasts: it may be there in the phase `connected`.
    public mutating func add(_ name: String, _ bytes: some Collection<UInt8>, isHeld: Bool = false) {
        var bytes = Array(bytes)
        while bytes.count % 8 != 0 {
            bytes.append(0)
        }
        lines.append("\(isHeld ? "held" : "secret")\t\(name)\t" + Self.hex(Self.masked(bytes)))
    }

    /// A value's own memory: a key schedule, a keyed hash's state.
    public mutating func add<Value: BitwiseCopyable>(_ name: String, of value: Value, isHeld: Bool = false) {
        withUnsafeBytes(of: value) { bytes in add(name, Array(bytes), isHeld: isHeld) }
    }

    /// One of `perform`'s inputs: a secret goes there masked (``masked(_:)``), and is unmasked by the operation.
    public mutating func input(_ bytes: [UInt8]) { lines.append("input\t" + Self.hex(bytes)) }

    /// Another for the first input.
    public mutating func replaceFirstInput(_ bytes: [UInt8]) { lines[0] = "input\t" + Self.hex(bytes) }

    private static func hex(_ bytes: [UInt8]) -> String {
        var text: [UInt8] = []
        text.append(asciiHexadecimalOf: bytes.span.bytes, uppercase: false)
        return String(decoding: text, as: UTF8.self)
    }

    /// Bytes as they're handed on, or those read back.
    public static func masked(_ bytes: [UInt8]) -> [UInt8] {
        bytes.indices.map { bytes[$0] ^ UInt8(truncatingIfNeeded: Needles.mask >> (8 * ($0 % 8))) }
    }

    fileprivate func write() {
        for line in lines {
            print(line)
        }
    }
}

/// The program around the operations.
public struct SecretScanner<Operation: ScannedOperation> {
    private var operations: [Operation] = []
    private var strict = false
    private var addresses = false
    /// Only given by the program to itself.
    private var prepare: Operation?

    /// Does what the arguments say, and ends the program.
    public static func main() throws -> Never {
        var command = SecretScanner()
        // Read without swift-argument-parser, as CryptoTiming's.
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
                    exit(0)
                }
            case let .unreadable(message): refuse(message)
            }
        }
        try command.run()
    }

    private static var usage: String {
        """
        Finds what an operation leaves of its secrets in memory.
        usage: \(ProcessInfo.processInfo.processName) [--strict] [--addresses] [OPERATION...]
        Prints operation, phase, secret, place, and how many 8-byte words of it are there, tab-separated. Exits 1 if there's anything on the heap,
        or with --strict on the stack the library used. ("caller": copies in the frame of this program that called it.)
          OPERATION      all by default: \(Operation.allCases.map(\.rawValue).joined(separator: ", "))
          --strict       count what's left on dead stacks as a failure too
          --addresses    list addresses; on the stack, the distance from its end
        """
    }

    private static func operation(_ name: String) -> Operation {
        guard let operation = Operation(rawValue: name) else { refuse("'\(name)' isn't an operation") }
        return operation
    }

    private static func refuse(_ message: String) -> Never {
        FileHandle.standardError.write(Data("Error: \(message)\n\(usage)\n".utf8))
        exit(64)
    }

    private func run() throws -> Never {
        if let prepare {
            var preparation = Preparation()
            try prepare.prepare(&preparation)
            preparation.write()
            exit(0)
        }
        if operations.count == 1 { try exit(Self.scan(operations[0], strict: strict, addresses: addresses) ? 0 : 1) }
        // Each in a process of its own.
        var isClean = true
        for operation in operations.isEmpty ? Array(Operation.allCases) : operations {
            let process = Process()
            process.executableURL = Bundle.main.executableURL
            process.arguments = [operation.rawValue] + (strict ? ["--strict"] : []) + (addresses ? ["--addresses"] : [])
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus != 0 { isClean = false }
        }
        exit(isClean ? 0 : 1)
    }

    private static func scan(_ operation: Operation, strict: Bool, addresses: Bool) throws -> Bool {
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

    private static func unhex(_ text: Substring) -> [UInt8] {
        let digits = Array(text.utf8).map { $0 < 0x3A ? $0 - 0x30 : $0 - 0x57 }
        return stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
    }

    private struct Phase {
        let name: String
        let stackEnd: UInt
        let found: [Residue: [UInt]]
    }

    /// An operation on its thread, which waits at each phase.
    private final class Running: @unchecked Sendable {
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

    /// Runs `operation` on a thread whose stack stays as the operation left it, and scans at each of its phases.
    private static func run(_ operation: Operation, _ inputs: [[UInt8]], _ needles: Needles) -> [Phase] {
        let running = Running(operation, inputs)
        let thread = Thread {
            running.stackEnd = UInt(bitPattern: pthread_get_stackaddr_np(pthread_self()))
            running.operation.perform(running.inputs) { running.reach($0) }
            running.reach("over")
        }
        thread.stackSize = 8 << 20
        thread.start()
        var phases: [Phase] = []
        while true {
            running.reached.wait()
            phases.append(Phase(name: running.phase, stackEnd: running.stackEnd, found: ProcessScan.run(needles)))
            if running.phase == "over" { return phases }
            running.resume.signal()
        }
    }
}
#endif
