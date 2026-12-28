import Benchmark
import Bytes
import BytesBenchmarkFixtures
import BytesCrypto
import BytesTestSupport
import BytesTLS

// BytesTLS's client: a whole handshake, records received and sent, and the gates (the fixtures are BytesBenchmarkFixtures', in Bytes).

func registerTLSClientBenchmarks() {
    let p256 = Lazy { TLSClientFixture(.p256) }
    let rsa = Lazy { TLSClientFixture(.rsa2048) }
    let hybrid = Lazy { TLSClientFixture(.p256, group: .x25519MLKEM768) }
    register("TLS client handshake (X25519, P-256): Bytes", p256) { $0.handshakeByteCount() }
    register("TLS client handshake (X25519MLKEM768, P-256): Bytes", hybrid) { $0.handshakeByteCount() }
    register("TLS client handshake (X25519, RSA-2048): Bytes", rsa) { $0.handshakeByteCount() }
    register("TLS client receive 4 MB AES-128-GCM: Bytes", configuration: Fixtures.largeConfiguration, p256, check: { f, count in
        count == f.plaintext.count && f.output.prefix(count).elementsEqual(f.plaintext)
    }) { $0.receiveAll() }
    register("TLS client send 4 MB AES-128-GCM: Bytes", configuration: Fixtures.largeConfiguration, p256, check: { f, count in
        count == f.plaintext.count / TLSClientFixture.recordByteCount * TLSClientFixture.sealedRecordByteCount
    }) { $0.sendAll() }
    // The gates: a record allocates nothing either way; a handshake as much as it does today.
    register("Allocations:TLS_client_records", configuration: Fixtures.allocationConfiguration, p256) { $0.receiveAll() + $0.sendAll() }
    register("Allocations:TLS_client_handshake", configuration: Fixtures.countConfiguration(mallocs: 2, syscalls: 0), p256) { $0.handshakeByteCount() }
    // One more: ML-KEM's private key, expanded.
    register("Allocations:TLS_client_handshake_hybrid", configuration: Fixtures.countConfiguration(mallocs: 3, syscalls: 0), hybrid) { $0.handshakeByteCount() }
    let tls12 = Lazy { TLS12ClientFixture() }
    register("TLS 1.2 client handshake (X25519, P-256): Bytes", tls12) { $0.handshakeByteCount() }
    register("TLS 1.2 client receive 4 MB AES-128-GCM: Bytes", configuration: Fixtures.largeConfiguration, tls12, check: { f, count in
        count == f.plaintext.count && f.output.prefix(count).elementsEqual(f.plaintext)
    }) { $0.receiveAll() }
    register("TLS 1.2 client send 4 MB AES-128-GCM: Bytes", configuration: Fixtures.largeConfiguration, tls12, check: { f, count in
        count == f.plaintext.count + f.plaintext.count / TLSClientFixture.recordByteCount * 29
    }) { $0.sendAll() }
    register("Allocations:TLS12_client_records", configuration: Fixtures.allocationConfiguration, tls12) { $0.receiveAll() + $0.sendAll() }
    register("Allocations:TLS12_client_handshake", configuration: Fixtures.countConfiguration(mallocs: 2, syscalls: 0), tls12) { $0.handshakeByteCount() }
}
