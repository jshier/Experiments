#!/bin/bash
# make-certificates.sh OUTPUT_DIR: certificate chains made with OpenSSL, one per rule a TLS client's validation has, for
# BytesTLS's CertificateVerifier.
#
#   NAME.store.pem    what the client trusts
#   NAME.chain.pem    what the server sends, its own certificate first
#   cases.tsv         case, host, time (seconds since 1970), the verdict expected of CertificateVerifier (`ok` or a
#                     CertificateError case), OpenSSL's (`ok` or its error number), OpenSSL's sentence, and, where the two
#                     differ on whether the chain is good, why
#   keys.tsv          private keys as OpenSSL writes them: name, the algorithm, the password (empty for none), the public key's DER in hex
#   keys/NAME.pem     each
#
# OpenSSL's verdict is `openssl verify -x509_strict -partial_chain -auth_level 2 -purpose sslserver` with the host: curl's
# settings (partial chains, level 2), and strict. A case whose verdicts differ without a reason, or agree with one, fails
# the script. Keys are new each time; names, times, and serial numbers are fixed. Needs OpenSSL 3.4 or later
# (`-not_before`).
#
# Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../lib/testdata.sh"
out="${1:?usage: make-certificates.sh OUTPUT_DIR}"
in_testdata "$out"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
export LC_ALL=C TZ=UTC
work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
cd "$work"
printf '[req]\ndistinguished_name = dn\n[dn]\n' > openssl.cnf
export OPENSSL_CONF="$work/openssl.cnf"

now=1798761600 # 2027-01-01
from=20260101000000Z to=20360101000000Z hash=sha256
serial=1000

for name in root root2 old a b c d e f g h leaf other; do
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$name.key"
done
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-384 -out p384.key
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-521 -out p521.key
openssl genpkey -algorithm ED25519 -out ed25519.key
openssl genpkey -algorithm ED448 -out ed448.key
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out rsa.key
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out rsa2.key
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:1024 -out rsa1024.key
openssl genpkey -algorithm RSA-PSS -pkeyopt rsa_keygen_bits:2048 -out psskey.key
# (Of more than two primes, which a verifier doesn't see: two of 4,096 bits would take a minute to find.)
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:8192 -pkeyopt rsa_keygen_primes:5 -out rsa8192.key
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4104 -pkeyopt rsa_keygen_primes:4 -out rsa4104.key
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:8200 -pkeyopt rsa_keygen_primes:5 -out rsa8200.key
for key in *.key; do openssl pkey -in "$key" -pubout -out "${key%.key}.pub"; done

ids=$'subjectKeyIdentifier = hash\nauthorityKeyIdentifier = keyid:always\n'
usage=$'keyUsage = critical, keyCertSign, cRLSign\n'
server=$'basicConstraints = critical, CA:FALSE\nkeyUsage = critical, digitalSignature\nextendedKeyUsage = serverAuth\n'
san=$'subjectAltName = DNS:example.com, DNS:www.example.com\n'

# authority [BASIC [EXTRA]]: a CA's extensions.
authority() { printf 'basicConstraints = %s\n%s%s%b' "${1:-critical, CA:TRUE}" "$usage" "$ids" "${2:-}"; }
# certificate NAME KEY SUBJECT ISSUER EXTENSIONS [OPTION...]: NAME.pem, valid $from to $to, its signature over $hash.
# ISSUER is NAME:KEY, or `self`.
certificate() {
    local name="$1" key="$2" subject="$3" issuer="$4" extensions="$5" sign=()
    shift 5
    serial=$((serial + 1))
    local signer=(-CA "${issuer%:*}.pem" -CAkey "${issuer#*:}.key" -force_pubkey "$key.pub")
    [[ "$issuer" != self ]] || signer=(-key "$key.key")
    [[ -z "$hash" ]] || sign=("-$hash")
    printf '%s' "$extensions" > "$name.ext"
    openssl x509 -new -subj "$subject" "${signer[@]}" -set_serial "$serial" -not_before "$from" -not_after "$to" \
        ${sign[@]+"${sign[@]}"} "$@" -extfile "$name.ext" -out "$name.pem" 2> errors.txt \
        || { echo "make-certificates: $name" >&2; cat errors.txt >&2; exit 1; }
}

printf 'case\thost\ttime\texpected\topenssl\tsentence\tdifference\n' > "$out/cases.tsv"
failed=0
# check CASE STORE CHAIN EXPECTED [DIFFERENCE [HOST [TIME]]]: STORE and CHAIN are names separated by spaces.
check() {
    local name="$1" expected="$4" difference="${5:-}" host="${6:-www.example.com}" time="${7:-$now}" file verdict sentence=""
    local store="$out/$name.store.pem" chain="$out/$name.chain.pem" identity untrusted=() agree=no
    : > "$store"
    : > "$chain"
    : > rest.pem
    for file in $2; do cat "$file.pem" >> "$store"; done
    for file in $3; do cat "$file.pem" >> "$chain"; done
    for file in $(echo "$3" | cut -s -d" " -f2-); do cat "$file.pem" >> rest.pem; done
    identity=(-verify_hostname "$host")
    [[ ! "$host" =~ ^[0-9.]+$ && "$host" != *:* ]] || identity=(-verify_ip "$host")
    [[ ! -s rest.pem ]] || untrusted=(-untrusted rest.pem)
    if openssl verify -x509_strict -partial_chain -auth_level 2 -purpose sslserver -attime "$time" -no-CApath -no-CAstore \
        -CAfile "$store" ${untrusted[@]+"${untrusted[@]}"} "${identity[@]}" "${3%% *}.pem" > verdict.txt 2>&1; then
        verdict=ok
    else
        verdict="$(perl -ne 'if (/^error (\d+) at/) { print $1; exit }' verdict.txt)"
        sentence="$(perl -ne 'if (/^error \d+ at \d+ depth lookup: (.*)/) { print $1; exit }' verdict.txt)"
        verdict="${verdict:-unreadable}"
    fi
    if [[ "$expected" == ok && "$verdict" == ok ]] || [[ "$expected" != ok && "$verdict" != ok ]]; then agree=yes; fi
    if [[ $agree == yes && -n "$difference" ]] || [[ $agree == no && -z "$difference" ]]; then
        echo "make-certificates: $name: expected $expected, OpenSSL $verdict ($sentence), difference: ${difference:-none given}" >&2
        failed=1
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$host" "$time" "$expected" "$verdict" "$sentence" "$difference" >> "$out/cases.tsv"
}

# The plain chain: root > a > leaf.
certificate root root "/O=Test/CN=Root" self "$(authority)"
certificate a a "/O=Test/CN=A" root:root "$(authority)"
certificate leaf leaf "/CN=www.example.com" a:a "$server$ids$san"
check valid root "leaf a" ok
check valid-direct a leaf ok # The intermediate itself trusted: a partial chain, as in curl.
check valid-with-root root "leaf a root" ok
check valid-case root "leaf a" ok "" WWW.Example.COM

# Signature algorithms: the issuer's key and hash.
for row in p384:sha384 p384:sha256 root:sha512 rsa:sha256 rsa:sha384 rsa:sha512; do
    key="${row%:*}" digest="${row#*:}"
    hash="$digest" certificate "r-$key-$digest" "$key" "/O=Test/CN=Root $row" self "$(authority)"
    hash="$digest" certificate "l-$key-$digest" leaf "/CN=www.example.com" "r-$key-$digest:$key" "$server$ids$san"
    check "valid-$key-$digest" "r-$key-$digest" "l-$key-$digest" ok
done
for digest in sha256 sha384 sha512; do
    hash="$digest" certificate "l-pss-$digest" p384 "/CN=www.example.com" r-rsa-sha256:rsa "$server$ids$san" \
        -sigopt rsa_padding_mode:pss -sigopt rsa_pss_saltlen:-1
    check "valid-pss-$digest" r-rsa-sha256 "l-pss-$digest" ok
done
certificate r-psskey psskey "/O=Test/CN=PSS Root" self "$(authority)"
certificate l-psskey rsa2 "/CN=www.example.com" r-psskey:psskey "$server$ids$san"
check valid-pss-key r-psskey l-psskey ok

# RSA keys of more than 4,096 bits: an authority's, by both paddings, and a server's; and one past the largest there are here.
for bits in 4104 8192 8200; do
    hash=sha512 certificate "r-rsa$bits" "rsa$bits" "/O=Test/CN=Root $bits" self "$(authority)"
    certificate "l-rsa$bits" leaf "/CN=www.example.com" "r-rsa$bits:rsa$bits" "$server$ids$san"
    hash=sha384 certificate "l-rsa$bits-pss" leaf "/CN=www.example.com" "r-rsa$bits:rsa$bits" "$server$ids$san" -sigopt rsa_padding_mode:pss -sigopt rsa_pss_saltlen:-1
    certificate "s-rsa$bits" "rsa$bits" "/CN=www.example.com" a:a "$server$ids$san"
done
for bits in 4104 8192; do
    check "valid-rsa-$bits" "r-rsa$bits" "l-rsa$bits" ok
    check "valid-rsa-$bits-pss" "r-rsa$bits" "l-rsa$bits-pss" ok
    check "valid-rsa-$bits-server" root "s-rsa$bits a" ok
done
check unsupported-rsa-8200 r-rsa8200 l-rsa8200 unsupportedAlgorithm "RSA of 8,192 bits at most; OpenSSL takes twice as many"
check unsupported-rsa-8200-server root "s-rsa8200 a" unsupportedAlgorithm "RSA of 8,192 bits at most; OpenSSL takes twice as many"

# Order, extra certificates, and other paths.
certificate b b "/O=Test/CN=B" a:a "$(authority)"
certificate c c "/O=Test/CN=C" b:b "$(authority)"
certificate leaf-c leaf "/CN=www.example.com" c:c "$server$ids$san"
certificate other other "/O=Test/CN=Other" self "$(authority)"
certificate old old "/O=Test/CN=Old Root" self "$(authority)"
certificate a-old a "/O=Test/CN=A" old:old "$(authority)"
to=20260601000000Z certificate a-expired a "/O=Test/CN=A" root:root "$(authority)"
certificate root-old root "/O=Test/CN=Root" old:old "$(authority)"
certificate loop-a a "/O=Test/CN=A" b:b "$(authority)"
check valid-long root "leaf-c c b a" ok
check valid-any-order root "leaf-c a b c" ok
check valid-extra root "leaf-c other a leaf b other c" ok
check valid-cross-signed root "leaf a-old a" ok "OpenSSL takes the first issuer sent and doesn't come back"
check valid-cross-expired root "leaf a-expired a" ok
check valid-cross-root root "leaf a root-old" ok
check valid-cross-root-old old "leaf a root-old" ok
check loop other "leaf loop-a b" unableToGetLocalIssuer

# Issuers that aren't there, or aren't trusted.
certificate self leaf "/CN=www.example.com" self "$server$ids$san"
certificate self-ca leaf "/CN=www.example.com" self "$(authority "" "$san")"
check no-intermediate root leaf unableToGetLocalIssuer
check no-root other "leaf a" unableToGetLocalIssuer
check untrusted-root other "leaf a root" selfSignedInChain
check self-signed root self selfSigned
check self-signed-trusted self self ok
check self-signed-trusted-host self self hostNameMismatch "" other.example
check leaf-trusted leaf "leaf a" ok

# Times: the first and last seconds are inside (RFC 5280, 4.1.2.5).
to=20260601000000Z certificate leaf-expired leaf "/CN=www.example.com" a:a "$server$ids$san"
from=20280101000000Z certificate leaf-early leaf "/CN=www.example.com" a:a "$server$ids$san"
from=20280101000000Z certificate a-early a "/O=Test/CN=A" root:root "$(authority)"
to=20260601000000Z certificate root-expired root "/O=Test/CN=Root" self "$(authority)"
to=20260601000000Z certificate self-expired leaf "/CN=www.example.com" self "$server$ids$san"
from=19700101000000Z to=20750101000000Z certificate leaf-ages leaf "/CN=www.example.com" a:a "$server$ids$san"
check expired root "leaf-expired a" expired
check expired-intermediate root "leaf a-expired" expired
check expired-root root-expired "leaf a" expired
check expired-self-signed root self-expired selfSigned
check expired-self-signed-trusted self-expired self-expired expired
check early root "leaf-early a" notYetValid
check early-intermediate root "leaf a-early" notYetValid
check valid-generalized-time root "leaf-ages a" ok
check valid-first-second root "leaf a" ok "" www.example.com 1767225600
check early-by-a-second root "leaf a" notYetValid "" www.example.com 1767225599
check expired-by-a-second root "leaf a" expired "" www.example.com 2082758401
check valid-last-second root "leaf a" ok "" www.example.com 2082758400

# Hosts. named NAME SAN...: a leaf with those names.
named() { certificate "$1" leaf "/CN=www.example.com" a:a "$server$ids"$'subjectAltName = '"$2"$'\n'; }
named wild "DNS:*.example.com"
named wild-top "DNS:*.com"
named wild-part "DNS:w*.example.com"
named wild-middle "DNS:www.*.com"
named dotted "DNS:www.example.com."
named address "IP:192.0.2.1, IP:2001:db8::1"
named address-name "DNS:192.0.2.1"
certificate no-names leaf "/CN=www.example.com" a:a "$server$ids"
certificate critical-names leaf "/" a:a "$server$ids"$'subjectAltName = critical, DNS:www.example.com\n'
check host-other root "leaf a" hostNameMismatch "" www.example.org
check host-under root "leaf a" hostNameMismatch "" a.www.example.com
check host-wildcard root "wild a" ok
check host-wildcard-two root "wild a" hostNameMismatch "" a.b.example.com
check host-wildcard-none root "wild a" hostNameMismatch "" example.com
check host-wildcard-top root "wild-top a" hostNameMismatch "" example.com
check host-wildcard-part root "wild-part a" hostNameMismatch "RFC 9525 allows only a whole label; OpenSSL takes a part of one"
check host-wildcard-middle root "wild-middle a" hostNameMismatch
check host-common-name root "no-names a" hostNameMismatch
check host-critical-names root "critical-names a" ok
check host-dotted-certificate root "dotted a" hostNameMismatch
check host-ipv4 root "address a" ok "" 192.0.2.1
check host-ipv6 root "address a" ok "" 2001:DB8:0::1
check host-ipv4-other root "address a" hostNameMismatch "" 192.0.2.2
check host-ipv4-name root "address-name a" hostNameMismatch "" 192.0.2.1
check host-ipv4-wildcard root "wild a" hostNameMismatch "" 192.0.2.1

# Issuers' constraints. chain NAME EXTENSIONS: NAME, an intermediate with them, and NAME-leaf under it.
under() { certificate "$1-leaf" leaf "/CN=www.example.com" "$1:b" "$server$ids${2:-$san}"; }
chain() { certificate "$1" b "/O=Test/CN=$1" root:root "$2"; under "$1" "${3:-}"; }
certificate pathlen0 b "/O=Test/CN=Path 0" root:root "$(authority "critical, CA:TRUE, pathlen:0")"
under pathlen0
certificate pathlen0-c c "/O=Test/CN=C" pathlen0:b "$(authority)"
certificate pathlen0-c-leaf leaf "/CN=www.example.com" pathlen0-c:c "$server$ids$san"
certificate pathlen0-self c "/O=Test/CN=Path 0" pathlen0:b "$(authority)"
certificate pathlen0-self-leaf leaf "/CN=www.example.com" pathlen0-self:c "$server$ids$san"
certificate root-pathlen0 root "/O=Test/CN=Root" self "$(authority "critical, CA:TRUE, pathlen:0")"
check valid-path-length root "pathlen0-leaf pathlen0" ok
check valid-path-length-self-issued root "pathlen0-self-leaf pathlen0-self pathlen0" ok
check path-length root "pathlen0-c-leaf pathlen0-c pathlen0" pathLengthExceeded
check path-length-root root-pathlen0 "leaf a" pathLengthExceeded
chain not-ca "$server$ids"
chain no-basic "$usage$ids"
chain no-sign $'basicConstraints = critical, CA:TRUE\nkeyUsage = critical, cRLSign\n'"$ids"
chain loose "$(authority CA:TRUE)"
chain no-usage $'basicConstraints = critical, CA:TRUE\n'"$ids"
check not-ca root "not-ca-leaf not-ca" notCertificateAuthority
check no-basic-constraints root "no-basic-leaf no-basic" notCertificateAuthority
check no-certificate-sign root "no-sign-leaf no-sign" notCertificateAuthority
check valid-noncritical-basic-constraints root "loose-leaf loose" ok
check valid-no-key-usage root "no-usage-leaf no-usage" ok "no key usage: OpenSSL's strict mode wants one"

# Purposes.
leafWith() { certificate "$1" leaf "/CN=www.example.com" a:a "$ids$san$2"; }
leafWith client $'basicConstraints = critical, CA:FALSE\nkeyUsage = critical, digitalSignature\nextendedKeyUsage = clientAuth\n'
leafWith any $'basicConstraints = critical, CA:FALSE\nkeyUsage = critical, digitalSignature\nextendedKeyUsage = anyExtendedKeyUsage\n'
leafWith plain ''
leafWith agreement $'keyUsage = critical, keyAgreement\nextendedKeyUsage = serverAuth\n'
chain client-ca "$(authority "" "extendedKeyUsage = clientAuth\n")"
chain server-ca "$(authority "" "extendedKeyUsage = clientAuth, serverAuth\n")"
check purpose-client root "client a" wrongPurpose
check purpose-any root "any a" wrongPurpose
check valid-no-purpose root "plain a" ok
check purpose-key-agreement root "agreement a" wrongPurpose "TLS 1.3's server signs; OpenSSL's purpose is for older versions too"
check purpose-intermediate root "client-ca-leaf client-ca" wrongPurpose
check valid-purpose-intermediate root "server-ca-leaf server-ca" ok

# Critical extensions.
leafWith critical "${server}1.2.3.4 = critical, ASN1:NULL"$'\n'
leafWith noncritical "${server}1.2.3.4 = ASN1:NULL"$'\n'
chain critical-ca "$(authority "" "1.2.3.4 = critical, ASN1:NULL\n")"
chain policies-ca "$(authority "" "certificatePolicies = critical, 2.5.29.32.0\n")"
check critical-extension root "critical a" unsupportedCriticalExtension
check valid-unknown-extension root "noncritical a" ok
check critical-extension-intermediate root "critical-ca-leaf critical-ca" unsupportedCriticalExtension
check critical-policies-intermediate root "policies-ca-leaf policies-ca" ok
chain policy-constraints-ca "$(authority "" "certificatePolicies = 2.5.29.32.0\npolicyConstraints = critical, requireExplicitPolicy:0\n")"
chain inhibit-any-ca "$(authority "" "certificatePolicies = 2.5.29.32.0\ninhibitAnyPolicy = critical, 0\n")"
check critical-policy-constraints root "policy-constraints-ca-leaf policy-constraints-ca" ok
check critical-inhibit-any-policy root "inhibit-any-ca-leaf inhibit-any-ca" ok
leafWith false-written $'basicConstraints = critical, DER:30:03:01:01:00\nkeyUsage = critical, digitalSignature\nextendedKeyUsage = serverAuth\n'
check valid-false-written root "false-written a" ok

# Name constraints. constrained NAME CONSTRAINTS [NAMES]
constrained() { chain "$1" "$(authority "" "nameConstraints = $2\n")" "${3:+subjectAltName = $3$'\n'}"; }
constrained nc-permitted "critical, permitted;DNS:example.com"
constrained nc-permitted-other "critical, permitted;DNS:example.org"
constrained nc-permitted-label "critical, permitted;DNS:ample.com"
constrained nc-excluded "critical, excluded;DNS:example.com"
constrained nc-excluded-other "critical, excluded;DNS:example.org"
constrained nc-excluded-wild "critical, excluded;DNS:secret.example.com" "DNS:*.example.com"
constrained nc-address "critical, permitted;IP:192.0.2.0/255.255.255.0" "IP:192.0.2.1"
constrained nc-address-other "critical, permitted;IP:198.51.100.0/255.255.255.0" "IP:192.0.2.1"
constrained nc-address-excluded "critical, excluded;IP:0.0.0.0/0.0.0.0" "IP:192.0.2.1"
constrained nc-second "critical, permitted;DNS:example.com" "DNS:www.example.com, DNS:www.example.org"
constrained nc-noncritical "permitted;DNS:example.org"
constrained nc-directory "critical, permitted;dirName:directory"$'\n[directory]\nCN = www.example.com\n'
constrained nc-directory-other "critical, permitted;dirName:directory"$'\n[directory]\nCN = www.example.org\n'
constrained nc-directory-excluded "critical, excluded;dirName:directory"$'\n[directory]\nCN = WWW.example.com\n'
constrained nc-email "critical, permitted;email:example.com"
constrained nc-email-other "critical, permitted;email:example.com" "DNS:www.example.com, email:a@sub.example.com"
constrained nc-uri "critical, permitted;URI:.example.com" "DNS:www.example.com, URI:https://sub.example.com/"
constrained nc-uri-other "critical, permitted;URI:.example.com" "DNS:www.example.com, URI:https://example.com/"
constrained nc-registered "critical, permitted;RID:1.2.3.4"
constrained nc-registered-other "critical, permitted;RID:1.2.3.4" "DNS:www.example.com, RID:1.2.3.4"
certificate nc-permitted-c c "/O=Test/CN=C" nc-permitted-other:b "$(authority)"
certificate nc-permitted-c-leaf leaf "/CN=www.example.com" nc-permitted-c:c "$server$ids$san"
violation=nameConstraintViolation
check valid-name-permitted root "nc-permitted-leaf nc-permitted" ok
check name-not-permitted root "nc-permitted-other-leaf nc-permitted-other" $violation
check name-not-permitted-label root "nc-permitted-label-leaf nc-permitted-label" $violation
check name-not-permitted-above root "nc-permitted-c-leaf nc-permitted-c nc-permitted-other" $violation
check name-excluded root "nc-excluded-leaf nc-excluded" $violation
check valid-name-excluded-other root "nc-excluded-other-leaf nc-excluded-other" ok
check name-excluded-wildcard root "nc-excluded-wild-leaf nc-excluded-wild" $violation "the wildcard is for the excluded name too"
check valid-address-permitted root "nc-address-leaf nc-address" ok "" 192.0.2.1
check address-not-permitted root "nc-address-other-leaf nc-address-other" $violation "" 192.0.2.1
check address-excluded root "nc-address-excluded-leaf nc-address-excluded" $violation "" 192.0.2.1
check name-second-not-permitted root "nc-second-leaf nc-second" $violation
check name-not-permitted-noncritical root "nc-noncritical-leaf nc-noncritical" $violation
check name-constraint-directory root "nc-directory-leaf nc-directory" ok
check directory-not-permitted root "nc-directory-other-leaf nc-directory-other" $violation
check directory-excluded root "nc-directory-excluded-leaf nc-directory-excluded" $violation
check name-constraint-email root "nc-email-leaf nc-email" ok
check email-not-permitted root "nc-email-other-leaf nc-email-other" $violation
check name-constraint-uri root "nc-uri-leaf nc-uri" ok
check uri-not-permitted root "nc-uri-other-leaf nc-uri-other" $violation
check name-constraint-registered root "nc-registered-leaf nc-registered" ok
check name-constraint-registered-used root "nc-registered-other-leaf nc-registered-other" unsupportedCriticalExtension

# Weak and unsupported keys and hashes.
certificate rsa1024-ca rsa1024 "/O=Test/CN=Weak" root:root "$(authority)"
certificate rsa1024-ca-leaf leaf "/CN=www.example.com" rsa1024-ca:rsa1024 "$server$ids$san"
certificate rsa1024-leaf rsa1024 "/CN=www.example.com" a:a "$server$ids$san"
hash=sha1 certificate sha1-leaf leaf "/CN=www.example.com" a:a "$server$ids$san"
hash=sha224 certificate sha224-leaf leaf "/CN=www.example.com" a:a "$server$ids$san"
hash=sha1 certificate root-sha1 root "/O=Test/CN=Root" self "$(authority)"
hash=sha1 certificate a-rsa-sha1 a "/O=Test/CN=A" r-rsa-sha256:rsa "$(authority)"
certificate p521-leaf p521 "/CN=www.example.com" a:a "$server$ids$san"
certificate ed25519-ca ed25519 "/O=Test/CN=Ed" root:root "$(authority)"
hash="" certificate ed25519-ca-leaf leaf "/CN=www.example.com" ed25519-ca:ed25519 "$server$ids$san"
certificate ed448-ca ed448 "/O=Test/CN=Ed" root:root "$(authority)"
hash="" certificate ed448-ca-leaf leaf "/CN=www.example.com" ed448-ca:ed448 "$server$ids$san"
check weak-key root "rsa1024-leaf a" weakKey
check weak-key-intermediate root "rsa1024-ca-leaf rsa1024-ca" weakKey
check weak-hash root "sha1-leaf a" weakHash
check weak-hash-sha224 root "sha224-leaf a" weakHash "SHA-224 is refused as TLS 1.3 does; OpenSSL's level 2 takes it"
check weak-hash-intermediate r-rsa-sha256 "leaf a-rsa-sha1" weakHash
check valid-weak-hash-root root-sha1 "leaf a" ok # A root's own signature isn't looked at.
openssl req -x509 -x509v1 -key root.key -subj "/O=Test/CN=Root" -not_before "$from" -not_after "$to" -out root-v1.pem
openssl req -x509 -x509v1 -key a.key -subj "/O=Test/CN=A" -CA root.pem -CAkey root.key -not_before "$from" -not_after "$to" -out a-v1.pem 2> /dev/null
check valid-version-1-root root-v1 "leaf a" ok "version 1, from before basic constraints: OpenSSL's strict mode wants them"
check version-1-intermediate root "leaf a-v1" notCertificateAuthority
check valid-p521 root "p521-leaf a" ok
check valid-ed25519-intermediate root "ed25519-ca-leaf ed25519-ca" ok
check unsupported-key-intermediate root "ed448-ca-leaf ed448-ca" unsupportedAlgorithm "Ed448 isn't implemented"

# Signatures by another key: an issuer of the right name without key identifiers, and a signature changed.
noids=$'basicConstraints = critical, CA:TRUE\n'"$usage"
certificate anon a "/O=Test/CN=Anon" root:root "$noids"
certificate anon-other other "/O=Test/CN=Anon" root:root "$noids"
certificate anon-leaf leaf "/CN=www.example.com" anon:a "$server$san"$'authorityKeyIdentifier = none\n'
certificate root-other other "/O=Test/CN=Root" self "$(authority)"
damaged() {
    openssl x509 -in "$1.pem" -outform DER | perl -0777 -pe 'substr($_, -3, 1) = chr(ord(substr($_, -3, 1)) ^ 1)' \
        | openssl x509 -inform DER -out "$1-damaged.pem"
}
damaged leaf
damaged a
check signature-other-key root "anon-leaf anon-other" signatureFailure
check valid-same-name root "anon-leaf anon-other anon" ok "OpenSSL's strict mode wants key identifiers"
check signature-damaged root "leaf-damaged a" signatureFailure
check signature-damaged-intermediate root "leaf a-damaged" signatureFailure
check root-other-key root-other "leaf a" unableToGetLocalIssuer

# A path of nine certificates, the root included, and one of eight.
issuer=root:root rest=""
for key in b c d e f g h; do
    certificate "long-$key" "$key" "/O=Test/CN=Long $key" "$issuer" "$(authority)"
    issuer="long-$key:$key" rest="long-$key $rest"
    certificate "long-$key-leaf" leaf "/CN=www.example.com" "$issuer" "$server$ids$san"
    [[ $key != g ]] || check valid-eight root "long-g-leaf $rest" ok
done
check too-long root "long-h-leaf $rest" chainTooLong "eight certificates at most; OpenSSL allows a hundred"

# Private keys in every form, for PrivateKeyPEM.
mkdir -p "$out/keys"
printf 'name\talgorithm\tpassword\tpublicKey\n' > "$out/keys.tsv"
# written NAME KEY PASSWORD COMMAND...: a key's file, by an openssl command that writes it to standard output.
written() {
    local name="$1" key="$2" password="$3"
    shift 3
    openssl "$@" > "$out/keys/$name.pem" 2> /dev/null
    printf '%s\t%s\t%s\t%s\n' "$name" "$key" "$password" "$(openssl pkey -in "$key.key" -pubout -outform DER | xxd -p | tr -d '\n')" >> "$out/keys.tsv"
}
for key in leaf p384 p521 ed25519 rsa; do
    written "$key-pkcs8" $key "" pkey -in $key.key
    [[ $key == ed25519 ]] || written "$key-traditional" $key "" pkey -in $key.key -traditional
    written "$key-encrypted" $key "a pass word" pkcs8 -topk8 -in $key.key -v2 aes-256-cbc -passout "pass:a pass word"
done
for cipher in aes-128-cbc aes-192-cbc aes-256-cbc; do
    for prf in hmacWithSHA1 hmacWithSHA256 hmacWithSHA384 hmacWithSHA512; do
        written "$cipher-$prf" leaf secret pkcs8 -topk8 -in leaf.key -v2 $cipher -v2prf $prf -iter 7 -passout pass:secret
    done
    written "$cipher-scrypt" leaf secret pkcs8 -topk8 -in leaf.key -v2 $cipher -scrypt -scrypt_N 16 -scrypt_r 8 -scrypt_p 1 -passout pass:secret
    written "$cipher-old" leaf secret ec -in leaf.key -$cipher -passout pass:secret
    written "$cipher-old-rsa" rsa secret rsa -in rsa.key -traditional -$cipher -passout pass:secret
done

[[ $failed == 0 ]] || exit 1
echo "make-certificates: $(($(wc -l < "$out/cases.tsv") - 1)) cases with $(openssl version)" >&2
