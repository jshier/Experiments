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
    @Test(arguments: Parity.conditions) func conditions(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.credentials) func credentials(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.configuration) func configuration(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.operations) func operations(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.signatures) func signatures(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.small) func small(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.headless) func headless(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.reviewFindings) func reviewFindings(_ parity: Parity) throws { try parity.check() }
    @Test(arguments: Parity.proxies) func proxies(_ parity: Parity) throws { try parity.check() }

    @Test(arguments: Parity.surveyed) func surveyed(_ parity: Parity) throws { try parity.check() }

    @Test(arguments: Parity.commandCases) func command(_ parity: Parity) throws { try parity.check() }

    @Test(arguments: Parity.protocols) func protocols(_ parity: Parity) throws { try parity.check() }

    @Test(arguments: Parity.webSockets) func webSockets(_ parity: Parity) throws { try parity.check() }

    @Test(arguments: Parity.parallel) func parallel(_ parity: Parity) throws { try parity.check() }

    @Test(.enabled(if: Parity.hasRealm, "needs a Kerberos realm (Tests/Servers/kerberos, by mise run test)"), arguments: Parity.negotiated)
    func negotiated(_ parity: Parity) throws { try parity.check() }

    @Test func everyExceptionIsACase() {
        let cases = [Parity.commandLines, Parity.urls, Parity.requests, Parity.uploads, Parity.redirects, Parity.framing, Parity.codings, Parity.connectionUse, Parity.outputs, Parity.reviewed,
                     Parity.conditions, Parity.credentials, Parity.configuration, Parity.proxies, Parity.operations, Parity.small, Parity.headless, Parity.signatures, Parity.reviewFindings, Parity.surveyed, Parity.commandCases, Parity.protocols, Parity.webSockets, Parity.negotiated, Parity.parallel]
        let names = cases.joined().map(\.name)
        // Names are how exceptions find their cases.
        #expect(Set(names).count == names.count)
        #expect(Set(Parity.exceptions.flatMap(\.names)).subtracting(names).isEmpty)
    }
}

/// Cases that take real time (deadlines, the wait between tries): `BULK_TESTS=1`.
@Suite(.bulk, .enabled(if: ParityPrograms.curl != nil, "needs brew's curl"), .enabled(if: ParityPrograms.swurl != nil, "needs swurl, built beside the tests"))
struct ParityBulkTests {
    @Test(arguments: Parity.timed + Parity.paced + Parity.timedParallel) func timed(_ parity: Parity) throws { try parity.check() }

    /// The whole table again through `-Z`'s engine, a transfer at a time so that they come in order.
    @Test(arguments: [Parity.commandLines, Parity.urls, Parity.requests, Parity.uploads, Parity.redirects, Parity.framing, Parity.codings, Parity.connectionUse, Parity.outputs, Parity.reviewed,
                      Parity.conditions, Parity.credentials, Parity.configuration, Parity.proxies, Parity.operations, Parity.small, Parity.headless, Parity.signatures, Parity.reviewFindings, Parity.surveyed, Parity.commandCases, Parity.protocols, Parity.webSockets])
    func throughParallel(_ table: [Parity]) throws {
        // (Speeds, a race with a server that closes, what each program makes of a file it opens twice, and tries of several files: each comes after the next file's first, and by then
        // curl has forgotten how far it was.)
        let others = ["-#", "closed without saying so", "--next with -D of the same file", "--retry -C - of two"]
        for var parity in table where !others.contains(parity.name) {
            parity.arguments = ["-Z", "--parallel-max", "1"] + parity.arguments
            try parity.check(allowsFewer: true)
        }
    }
}
