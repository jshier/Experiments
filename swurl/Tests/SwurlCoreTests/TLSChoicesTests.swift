import SwurlCore
import Testing

@Suite struct TLSChoicesTests {
    /// What `openssl ciphers -s -tls1_2` (4.1.1) gives, without the ciphers swurl doesn't have: `e` for ECDSA and `r` for RSA, with `A` for
    /// AES-256-GCM, `a` for AES-128-GCM, and `C` for ChaCha20-Poly1305.
    @Test(arguments: [
        ("ALL", "eA rA eC rC ea ra"), ("DEFAULT", "eA rA eC rC ea ra"), ("HIGH", "eA rA eC rC ea ra"), ("ECDHE+AESGCM", "eA rA ea ra"), ("AES128:DEFAULT", "ea ra"),
        ("ALL:!CHACHA20:-AES256:+AES128", "ea ra"), ("CHACHA20:AESGCM:@STRENGTH", "eC rC eA rA ea ra"), ("ALL:-AES:AES128", "eC rC ea ra"), ("ALL:!AES:AES128", "eC rC"),
        ("aRSA+CHACHA20,AES128 ECDSA", "rC ea ra eA eC"), ("ALL:+aRSA", "eA eC ea rA rC ra"), ("ECDHE-RSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256", "ra"),
        ("DEFAULT:@SECLEVEL=2", "eA rA eC rC ea ra"), ("aECDSA:!AES128", "eA eC"), ("MEDIUM:ECDHE+ECDSA", "eA eC ea"), ("ALL:DEFAULT:-AESGCM", "eC rC"), ("AESGCM:DEFAULT", "eA rA ea ra"),
        ("TLSv1.2:!aRSA", "eA eC ea"), ("EECDH+CHACHA20:EECDH+AES128", "eC rC ea ra"), ("kRSA", ""), ("SHA384", ""), ("AES256:-ALL:CHACHA20", "eC rC"), ("aesgcm", "eA rA ea ra"),
        ("+AES128:ALL", "eA rA eC rC ea ra"), ("COMPLEMENTOFALL:ECDHE", "eA rA eC rC ea ra"), ("AES:foo:!bar", "eA rA ea ra"), ("ALL:-aRSA:-AES256:aRSA", "eC ea rA rC ra"),
        ("", ""), (":", ""), ("!", ""), ("ALL:!ALL", ""),
    ])
    func ciphers(_ list: String, _ expected: String) {
        let names: [UInt16: String] = [0xC02B: "ea", 0xC02C: "eA", 0xC02F: "ra", 0xC030: "rA", 0xCCA8: "rC", 0xCCA9: "eC"]
        #expect((TLSChoices.cipherNumbers([UInt8](list.utf8)) ?? []).map { names[$0] ?? "?" }.joined(separator: " ") == expected)
    }
}
