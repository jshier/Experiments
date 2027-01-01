import Contestants
import Testing

/// Every implementation decapsulates to the same secret, and encapsulates one BoringSSL finds in its ciphertext.
@Suite struct MLKEMTests {
    @Test func secretsAgree() {
        let contest = MLKEMContest()
        for implementation in MLKEMContest.implementations {
            contest.poison()
            _ = contest.run(implementation, .decapsulate)
            #expect(contest.lastSecret == contest.expectedSecret, "\(implementation.rawValue)")
            contest.poison()
            _ = contest.run(implementation, .encapsulate)
            #expect(contest.openLastCiphertext() == contest.lastSecret, "\(implementation.rawValue)")
            _ = contest.run(implementation, .generate)
        }
    }
}
