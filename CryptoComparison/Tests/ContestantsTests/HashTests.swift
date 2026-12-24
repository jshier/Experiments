import Contestants
import Testing

/// Every implementation of each hash, HMAC, HKDF, and PBKDF2 row gives the same bytes. The output is poisoned before
/// each run, so one that writes nothing can't pass on the reference's bytes.
@Suite struct HashTests {
    @Test(arguments: HashAlgorithm.allCases, [0, 1, 55, 56, 64, 1000, 1 << 20])
    func hashesAgree(_ algorithm: HashAlgorithm, _ size: Int) {
        let contest = HashContest(algorithm, size: size)
        _ = contest.run(.boringSSL)
        let reference = contest.digest
        for implementation in contest.implementations {
            contest.output.poison()
            _ = contest.run(implementation)
            #expect(contest.digest == reference, "\(algorithm.rawValue) \(size): \(implementation.rawValue)")
        }
    }

    @Test(arguments: HashAlgorithm.allCases, [0, 64, 129, 1 << 20])
    func macsAgree(_ algorithm: HashAlgorithm, _ size: Int) {
        let contest = HMACContest(algorithm, size: size)
        _ = contest.run(.boringSSL)
        let reference = contest.tag
        for implementation in contest.implementations {
            contest.output.poison()
            _ = contest.run(implementation)
            #expect(contest.tag == reference, "HMAC-\(algorithm.rawValue) \(size): \(implementation.rawValue)")
        }
    }

    @Test func hkdfAgrees() {
        let contest = HKDFContest()
        _ = contest.run(.boringSSL)
        let reference = contest.key
        for implementation in contest.implementations {
            contest.output.poison()
            _ = contest.run(implementation)
            #expect(contest.key == reference, "\(implementation.rawValue)")
        }
    }

    @Test(arguments: [(HashAlgorithm.sha1, 66), (.sha1, 20), (.sha256, 32), (.sha256, 70)])
    func pbkdf2Agrees(_ algorithm: HashAlgorithm, _ count: Int) {
        let contest = PBKDF2Contest(algorithm, iterations: 100, outputByteCount: count)
        _ = contest.run(.boringSSL)
        let reference = contest.key
        for implementation in contest.implementations {
            contest.output.poison()
            _ = contest.run(implementation)
            #expect(contest.key == reference, "\(algorithm.rawValue) \(count): \(implementation.rawValue)")
        }
    }
}

/// SHA-3, SHAKE, and MD5: every implementation against Bytes' (whose SHA-3 is checked against FIPS 202's examples and a
/// reference in BytesCryptoTests); SHAKE against CryptoKit's SHA-3 isn't possible, so its rows check only that they write.
@Suite struct OtherHashTests {
    @Test(arguments: OtherHashAlgorithm.allCases, [0, 1, 71, 72, 135, 136, 1000, 1 << 20])
    func hashesAgree(_ algorithm: OtherHashAlgorithm, _ size: Int) {
        let contest = OtherHashContest(algorithm, size: size)
        contest.output.poison()
        _ = contest.run(.bytes)
        let reference = contest.digest
        #expect(reference != [UInt8](repeating: 0xA5, count: algorithm.digestByteCount))
        for implementation in algorithm.implementations {
            contest.output.poison()
            _ = contest.run(implementation)
            #expect(contest.digest == reference, "\(algorithm.rawValue) \(size): \(implementation.rawValue)")
        }
    }
}
