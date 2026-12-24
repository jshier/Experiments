import Contestants
import Testing

/// Every library's P-521 and RSA signing rows do the work they claim: the same public key and shared secret as ours,
/// signatures our verifier accepts, and verification rows that accept.
@Suite struct SignatureTests {
    @Test func p521RowsAgree() {
        let contest = P521Contest()
        contest.recording = true
        for operation in P521Contest.operations {
            for implementation in P521Contest.implementations(operation) {
                let result = contest.run(implementation, operation)
                switch operation {
                case .publicKey: #expect(contest.recorded == contest.expectedPublicKey, "\(implementation)")
                case .ecdh: #expect(contest.recorded == contest.expectedSecret, "\(implementation)")
                case .signDigest:
                    #expect(contest.ourVerification(of: contest.recorded, der: implementation == .security), "\(implementation)")
                default: _ = result // The verification rows check their answer with a precondition.
                }
            }
        }
    }

    @Test(arguments: [2048, 3072])
    func rsaSigningRowsVerify(bits: Int) {
        let contest = RSASignContest(bits: bits)
        for operation in RSASignOperation.allCases {
            for implementation in [Implementation.bytes, .security, .boringSSL, .swiftCrypto] {
                #expect(contest.ourVerification(of: contest.signature(implementation, operation), operation), "\(implementation) \(operation)")
            }
        }
    }
}
