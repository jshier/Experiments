import Bytes
import BytesCrypto

// A connection's secrets for whoever is to read its packets (Wireshark): lines in NSS's format, as OpenSSL and the browsers write them. Nothing here is done,
// and no secret copied, unless there's a log.

/// A line of a key log.
enum TLSKeyLog {
    /// Gives `log` the line `LABEL CLIENT_RANDOM SECRET`, the last two in hexadecimal digits, with its end, and clears it.
    static func write(_ label: StaticString, _ clientRandom: InlineArray<32, UInt8>, _ secret: RawSpan, to log: (RawSpan) -> Void) {
        // The longest: 31 letters, 64 digits, 96, two blanks, and the line's end.
        var line = InlineArray<200, UInt8>(repeating: 0)
        defer { secureZero(&line) }
        var count = 0
        do {
            var span = line.mutableSpan
            var writer = AlignedBytesWriter(&span)
            do throws(BytesError) {
                try writer.write(label)
                try writer.write(" ")
                try writer.write(hexadecimal: clientRandom.span.bytes)
                try writer.write(" ")
                try writer.write(hexadecimal: secret)
                try writer.write("\n")
            } catch { return } // (There's room.)
            count = writer.byteCount
        }
        log(line.span.bytes.extracting(first: count))
    }
}

extension TLSClientHandshake {
    /// Gives the key log a line, if there's one. (Asked first, as a secret that's passed is a copy.)
    func logSecret(_ label: StaticString, _ secret: @autoclosure () -> TLSSecret?) {
        guard let log = work.value.configuration.keyLog, var secret = secret() else { return }
        TLSKeyLog.write(label, clientRandom, secret.bytes, to: log)
        secret.clear()
    }

    /// The same for TLS 1.2's master secret, which all of a connection's keys are made from.
    func logMasterSecret12() {
        guard let log = work.value.configuration.keyLog, secrets.value.masterSecret12 != nil else { return }
        TLSKeyLog.write("CLIENT_RANDOM", clientRandom, secrets.value.masterSecret12!.storage.span.bytes, to: log)
    }
}
