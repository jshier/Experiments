import Contestants
import Testing

/// Every implementation of each cipher and key derivation gives the same bytes; every AEAD opens BoringSSL's sealing.
@Suite struct CipherTests {
    @Test(arguments: [128, 192, 256], [0, 1, 15, 16, 17, 255, 256, 257, 1024, 4099, 1 << 20])
    func counterModeAgrees(_ bits: Int, _ size: Int) {
        let contest = AESCTRContest(keyBits: bits, size: size)
        _ = contest.run(.boringSSL)
        let reference = contest.ciphertext
        for implementation in contest.implementations {
            contest.output.poison()
            _ = contest.run(implementation)
            #expect(contest.ciphertext == reference, "AES-\(bits)-CTR \(size): \(implementation.rawValue)")
        }
        for implementation in AESCTRContest.keyKeepers {
            contest.output.poison()
            _ = contest.runKeyKept(implementation)
            #expect(contest.ciphertext == reference, "AES-\(bits)-CTR \(size), key kept: \(implementation.rawValue)")
        }
    }

    /// CommonCrypto's kept cryptor runs on: its second message is the second half of twice the message, and the others' the first one again.
    @Test func keptCryptorsRunOn() {
        let contest = AESCTRContest(keyBits: 128, size: 1024), twice = AESCTRContest(keyBits: 128, size: 2048)
        _ = twice.run(.boringSSL)
        // The keystream is the ciphertext with the message taken out again.
        let messages = (seededBytes(1024, seed: 41), seededBytes(2048, seed: 41))
        let keystream = zip(twice.ciphertext, messages.1).map { $0 ^ $1 }
        for implementation in AESCTRContest.keyKeepers {
            for (index, start) in [0, implementation == .commonCrypto ? 1024 : 0].enumerated() {
                _ = contest.runKeyKept(implementation)
                #expect(contest.ciphertext == zip(messages.0, keystream[start...]).map { $0 ^ $1 }, "\(implementation.rawValue), message \(index)")
            }
        }
    }

    @Test(arguments: [128, 192, 256], [16, 64, 240, 256, 1024, 4112, 1 << 20])
    func cbcDecryptionAgrees(_ bits: Int, _ size: Int) {
        let contest = AESCBCContest(keyBits: bits, size: size)
        for implementation in contest.implementations {
            contest.output.poison()
            _ = contest.run(implementation)
            #expect(contest.decrypted == contest.expectedPlaintext, "AES-\(bits)-CBC \(size): \(implementation.rawValue)")
        }
    }

    @Test(arguments: [128, 256, nil])
    func headerProtectionAgrees(_ aesKeyBits: Int?) {
        let contest = HeaderProtectionContest(aesKeyBits: aesKeyBits)
        _ = contest.run(.boringSSL)
        let reference = contest.mask
        for implementation in contest.implementations {
            contest.output.poison()
            _ = contest.run(implementation)
            #expect(contest.mask == reference, "\(contest.suite) header protection: \(implementation.rawValue)")
        }
    }

    @Test(arguments: AEADAlgorithm.allCases, [0, 1, 16, 64, 255, 1350, 1373, 16384, 1 << 20])
    func aeadsAgree(_ algorithm: AEADAlgorithm, _ size: Int) {
        let contest = AEADContest(algorithm, size: size)
        for implementation in AEADContest.implementations {
            contest.resetPlaintext()
            contest.tag.poison()
            _ = contest.seal(implementation)
            #expect(contest.sealedOutput == contest.reference, "\(algorithm.rawValue) seal \(size): \(implementation.rawValue)")
            #expect(contest.open(implementation) == 1, "\(algorithm.rawValue) open \(size): \(implementation.rawValue)")
            #expect(contest.openedOutput == contest.expectedPlaintext, "\(algorithm.rawValue) opened \(size): \(implementation.rawValue)")
        }
    }

    @Test(arguments: [(1024, 1, 1), (1024, 3, 1), (1024, 3, 2)])
    func scryptAgrees(_ cost: Int, _ parallelism: Int, _ lanes: Int) {
        let contest = ScryptContest(cost: cost, parallelism: parallelism, lanes: lanes)
        _ = contest.run(.boringSSL)
        let reference = contest.key
        for implementation in contest.implementations {
            contest.output.poison()
            _ = contest.run(implementation)
            #expect(contest.key == reference, "scrypt \(cost) \(parallelism) \(lanes): \(implementation.rawValue)")
        }
        contest.output.poison()
        _ = contest.runMemoryKept()
        #expect(contest.key == reference, "scrypt \(cost) \(parallelism) \(lanes), memory kept")
    }
}

/// The curves: every library derives the same public key and shared secret, and every signature verifies with ours.
@Suite struct CurveTests {
    @Test(arguments: CurveName.allCases)
    func curvesAgree(_ curve: CurveName) {
        let contest = CurveContest(curve)
        contest.recording = true
        // Each result's buffer poisoned first: one that records nothing can't pass on the last one's bytes.
        for implementation in CurveContest.implementations(.publicKey) {
            contest.output.poison()
            _ = contest.run(implementation, .publicKey)
            #expect(contest.recorded == contest.expectedPublicKey, "\(curve.rawValue) public key: \(implementation.rawValue)")
        }
        for implementation in CurveContest.implementations(.ecdh) {
            contest.output.poison()
            _ = contest.run(implementation, .ecdh)
            #expect(contest.recorded == contest.expectedSecret, "\(curve.rawValue) ECDH: \(implementation.rawValue)")
            for operation in [CurveOperation.signDigest, .signMessage] {
                contest.output.poison()
                _ = contest.run(implementation, operation)
                let signature = contest.recorded
                #expect(contest.ourVerification(of: signature, der: CurveContest.signsInDER(implementation)), "\(curve.rawValue) \(operation.rawValue): \(implementation.rawValue)")
            }
            // Verification and key generation run their own checks (preconditions).
            for operation in [CurveOperation.verifyDigest, .verifyMessage, .keyGeneration] {
                _ = contest.run(implementation, operation)
            }
        }
    }

    @Test func x25519Agrees() {
        let contest = X25519Contest()
        contest.recording = true
        for operation in X25519Operation.allCases {
            for implementation in X25519Contest.implementations {
                contest.output.poison()
                _ = contest.run(implementation, operation)
                #expect(contest.recorded == contest.expected(operation), "X25519 \(operation.rawValue): \(implementation.rawValue)")
            }
        }
    }

    @Test func ed25519Agrees() {
        let contest = Ed25519Contest()
        for implementation in Ed25519Contest.implementations {
            contest.output.poison()
            _ = contest.run(implementation, .sign)
            #expect(contest.ourVerification(of: contest.recorded), "Ed25519 sign: \(implementation.rawValue)")
            if implementation == .bytes || implementation == .boringSSL || implementation == .awsLC {
                #expect(contest.recorded == contest.expectedSignature, "Ed25519 sign (deterministic): \(implementation.rawValue)")
            }
            #expect(contest.run(implementation, .verify) == 1, "Ed25519 verify: \(implementation.rawValue)")
        }
    }
}

/// RSA, HPKE, X.509, and key parsing.
@Suite struct PublicKeyTests {
    @Test(arguments: [2048, 3072, 4096])
    func rsaAgrees(_ bits: Int) {
        let contest = RSAContest(bits: bits)
        for implementation in RSAContest.implementations {
            for operation in RSAOperation.allCases {
                #expect(contest.run(implementation, operation) == 1, "RSA-\(bits) \(operation.rawValue): \(implementation.rawValue)")
            }
        }
        contest.damage()
        for implementation in RSAContest.implementations {
            for operation in [RSAOperation.verifyPKCS1, .verifyPSS, .parseAndVerify] {
                #expect(contest.run(implementation, operation) == 0, "RSA-\(bits) damaged \(operation.rawValue): \(implementation.rawValue)")
            }
        }
    }

    @Test func hpkeAgrees() {
        let contest = HPKEContest()
        for implementation in contest.implementations {
            _ = contest.seal(implementation)
            contest.output.poison()
            _ = contest.open(implementation)
            #expect(contest.openedPlaintext == contest.expectedPlaintext, "HPKE open: \(implementation.rawValue)")
        }
    }

    @Test(arguments: ["Apple Root CA - G3", "ACCVRAIZ1"])
    func x509Agrees(_ name: String) throws {
        let contest = try X509Contest(name)
        for implementation in contest.parseImplementations {
            _ = contest.parse(implementation)
        }
        for implementation in contest.verifyImplementations {
            #expect(contest.verify(implementation) == 1, "\(name) self-signature: \(implementation.rawValue)")
        }
    }

    @Test func keysParse() {
        let contest = KeyParsingContest()
        let reference = contest.parseDER(.bytes)
        for implementation in contest.derImplementations where implementation != .boringSSL {
            #expect(contest.parseDER(implementation) == reference, "DER: \(implementation.rawValue)")
        }
        #expect(contest.parseDER(.boringSSL) == 1)
        for implementation in contest.pemImplementations {
            #expect(contest.parsePEM(implementation) == reference, "PEM: \(implementation.rawValue)")
        }
    }
}
