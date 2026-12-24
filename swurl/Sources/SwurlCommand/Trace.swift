import Bytes
import Darwin
import SwurlCore

/// What's shown of a transfer while it runs, as curl shows it: with `-v`, the heads and that there was data; with `--trace` and
/// `--trace-ascii`, all of it, as numbers and as text.
///
/// (`@unchecked`: what changes is one transfer's, which one thread makes: the numbers are only set in what ``numbered(_:)`` gives it.)
final class Trace: SentBodyObserver, @unchecked Sendable {
    enum Style { case plain, hexadecimal, ascii }

    let style: Style
    /// `--trace-time`.
    let showsTime: Bool
    /// `--trace-ids`.
    let showsIDs: Bool
    private let descriptor: Int32
    /// Whose lines these are, from 0; the connection -1 until there's one.
    private var transferNumber = -1
    var connectionNumber = -1

    init(_ style: Style, showsTime: Bool, showsIDs: Bool = false, descriptor: Int32) {
        self.style = style
        self.showsTime = showsTime
        self.showsIDs = showsIDs
        self.descriptor = descriptor
    }

    /// The one for a transfer: itself, unless its lines say whose they are.
    func numbered(_ transfer: Int) -> Trace {
        guard showsIDs else { return self }
        let trace = Trace(style, showsTime: showsTime, showsIDs: true, descriptor: descriptor)
        trace.transferNumber = transfer
        return trace
    }

    /// `* …`
    func note(_ text: String) {
        var line = start()
        line.append(ascii: "* ")
        line.append(contentsOf: text.utf8)
        line.append(ascii: "\n")
        writeAll(descriptor, line)
    }

    /// A head, or a part of one.
    func head(_ bytes: RawSpan, isSent: Bool) {
        let time = start()
        var text: [UInt8] = []
        guard style == .plain || !isSent else {
            // The request's as one, the response's line by line: so curl has them.
            dump("=> Send header", bytes, time, &text)
            writeAll(descriptor, text)
            return
        }
        text.reserveCapacity(bytes.byteCount * 2)
        forEachLine(bytes) { line in
            guard style == .plain else { return dump("<= Recv header", line, time, &text) }
            text.append(contentsOf: time)
            text.append(ascii: isSent ? "> " : "< ")
            text.append(copying: line)
        }
        writeAll(descriptor, text)
    }

    /// Some of a response's body.
    func received(_ bytes: RawSpan) {
        guard style != .plain, !bytes.isEmpty else { return }
        var text: [UInt8] = []
        dump("<= Recv data", bytes, start(), &text)
        writeAll(descriptor, text)
    }

    /// `{ [13 bytes data]`: what `-v` says once of a body.
    func summarize(_ byteCount: Int, isSent: Bool) {
        guard style == .plain else { return }
        var text = start()
        text.append(contentsOf: "\(isSent ? "}" : "{") [\(byteCount) bytes data]\n".utf8)
        writeAll(descriptor, text)
    }

    func willSendBody(_ bytes: RawSpan) {
        guard style != .plain, !bytes.isEmpty else { return }
        var text: [UInt8] = []
        dump("=> Send data", bytes, start(), &text)
        writeAll(descriptor, text)
    }

    // MARK: As text

    /// What each line begins with: the time and `[0-0] `, if they're asked for.
    private func start() -> [UInt8] {
        guard showsIDs, transferNumber >= 0 else { return time() }
        return time() + "[\(transferNumber)-\(connectionNumber < 0 ? "x" : "\(connectionNumber)")] ".utf8
    }

    /// `HH:MM:SS.ffffff ` with `--trace-time`.
    private func time() -> [UInt8] {
        guard showsTime else { return [] }
        var now = timeval()
        // Unsafe: C functions that fill in what they're given. Safe: all are this frame's.
        _ = unsafe gettimeofday(&now, nil)
        var parts = unsafe tm(), text: [UInt8] = []
        _ = unsafe localtime_r(&now.tv_sec, &parts)
        for (part, end) in unsafe [(parts.tm_hour, ":"), (parts.tm_min, ":"), (parts.tm_sec, ".")] { text.append(contentsOf: Self.padded(Int(part), 2, base: 10) + end.utf8) }
        return text + Self.padded(Int(now.tv_usec), 6, base: 10) + [UInt8(ascii: " ")]
    }

    private static func padded(_ number: Int, _ count: Int, base: Int) -> [UInt8] {
        let digits = [UInt8](String(number, radix: base).utf8)
        return [UInt8](repeating: UInt8(ascii: "0"), count: max(count - digits.count, 0)) + digits
    }

    /// A stretch of bytes under its title: 16 a line with their numbers, or 64, and a new line where the bytes have one.
    private func dump(_ title: String, _ bytes: RawSpan, _ time: [UInt8], _ text: inout [UInt8]) {
        text.append(contentsOf: time)
        text.append(contentsOf: "\(title), \(bytes.byteCount) bytes (0x\(String(bytes.byteCount, radix: 16)))\n".utf8)
        let width = style == .ascii ? 64 : 16
        func isLineEnd(_ offset: Int) -> Bool {
            offset + 1 < bytes.byteCount && bytes.byte(at: offset) == 0x0D && bytes.byte(at: offset + 1) == 0x0A
        }
        var start = 0
        while start < bytes.byteCount {
            text.append(contentsOf: Self.padded(start, 4, base: 16))
            text.append(ascii: ": ")
            let end = min(start + width, bytes.byteCount)
            var next = end
            if style == .hexadecimal {
                for offset in start..<end { text.append(contentsOf: Self.padded(Int(bytes.byte(at: offset)), 2, base: 16) + [UInt8(ascii: " ")]) }
                for _ in end..<(start + width) { text.append(ascii: "   ") }
            }
            for offset in start..<end {
                if style == .ascii, isLineEnd(offset) {
                    next = offset + 2
                    break
                }
                let byte = bytes.byte(at: offset)
                text.append(0x20..<0x7F ~= byte ? byte : UInt8(ascii: "."))
                // (So that a line of exactly the width has no empty one after it.)
                if style == .ascii, isLineEnd(offset + 1) {
                    next = offset + 3
                    break
                }
            }
            text.append(ascii: "\n")
            start = next
        }
    }
}

/// Each line of `bytes`, its end included.
func forEachLine(_ bytes: RawSpan, _ body: (RawSpan) -> Void) {
    var start = 0
    while start < bytes.byteCount {
        let end = bytes.firstByteOffset(where: { $0.matching(0x0A) }, from: start).map { $0 &+ 1 } ?? bytes.byteCount
        body(bytes.extracting(start..<end))
        start = end
    }
}
