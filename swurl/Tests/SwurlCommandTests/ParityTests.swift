import BytesTesting
import Testing

/// swurl beside brew's curl, over one table of command lines (``Parity``): the same requests, output, messages, files, connections,
/// and exit codes. Everything stays on this machine's loopback interface.
@Suite(.enabled(if: ParityPrograms.curl != nil, "needs brew's curl"), .enabled(if: ParityPrograms.swurl != nil, "needs swurl, built beside the tests"))
struct ParityTests {
    @Test(arguments: Parity.commandLines + Parity.urls) func commandLines(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.requests + Parity.uploads) func requests(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.redirects) func redirects(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.framing + Parity.codings) func responses(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.reviewed) func reviewed(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.connectionUse) func connections(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.outputs) func outputs(_ parity: Parity) throws { try parity.check() }

    @Test func everyExceptionIsACase() {
        let cases = [Parity.commandLines, Parity.urls, Parity.requests, Parity.uploads, Parity.redirects, Parity.framing, Parity.codings, Parity.connectionUse, Parity.outputs, Parity.reviewed]
        let names = cases.joined().map(\.name)
        // Names are how exceptions find their cases.
        #expect(Set(names).count == names.count)
        #expect(Set(Parity.exceptions.flatMap(\.names)).subtracting(names).isEmpty)
    }
}

/// Cases that take real time (deadlines, the wait between tries): `BULK_TESTS=1`.
@Suite(.bulk, .enabled(if: ParityPrograms.curl != nil, "needs brew's curl"), .enabled(if: ParityPrograms.swurl != nil, "needs swurl, built beside the tests"))
struct ParityBulkTests {
    @Test(arguments: Parity.timed) func timed(_ parity: Parity) throws { try parity.check() }
}
