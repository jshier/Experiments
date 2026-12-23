#!/bin/bash
# fetch-chains.sh OUTPUT_DIR: the certificate chains real servers send now, for BytesTLS's CertificateVerifier.
#
#   HOST.pem     the chain as sent, the server's own certificate first
#   roots.pem    /etc/ssl/cert.pem, the roots curl trusts here
#   chains.tsv   host, the time it was fetched (seconds since 1970), OpenSSL's verdict then (`ok`, or its error number)
#
# Connects to each host once. One that doesn't answer in 10 seconds is left out, with a note. Set TLS_CHAINS_FROM to a
# directory of saved `openssl s_client -showcerts` output (HOST.out, and the time in `time`) to use that instead.
#
# Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../lib/testdata.sh"
out="${1:?usage: fetch-chains.sh OUTPUT_DIR}"
in_testdata "$out"
mkdir -p "$out"
work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
cp /etc/ssl/cert.pem "$out/roots.pem"
chmod 644 "$out/roots.pem"
printf 'host\ttime\topenssl\n' > "$out/chains.tsv"
for host in example.com www.google.com github.com www.cloudflare.com www.apple.com; do
    if [[ -n "${TLS_CHAINS_FROM:-}" ]]; then
        cp "$TLS_CHAINS_FROM/$host.out" "$work/out"
        time="$(cat "$TLS_CHAINS_FROM/time")"
    else
        time="$(date +%s)"
        gtimeout 10 openssl s_client -showcerts -connect "$host:443" -servername "$host" < /dev/null > "$work/out" 2> /dev/null || true
    fi
    # The chain, then the server's certificate again.
    perl -0777 -ne 's/^Server certificate.*//ms; print /-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----\n/gs' "$work/out" > "$work/chain"
    if [[ ! -s "$work/chain" ]]; then
        echo "fetch-chains: $host sent no certificates; left out" >&2
        continue
    fi
    cp "$work/chain" "$out/$host.pem"
    if openssl verify -x509_strict -partial_chain -auth_level 2 -purpose sslserver -attime "$time" -no-CApath -no-CAstore \
        -CAfile "$out/roots.pem" -untrusted "$work/chain" -verify_hostname "$host" "$work/chain" > "$work/verdict" 2>&1; then
        verdict=ok
    else
        verdict="$(perl -ne 'if (/^error (\d+) at/) { print $1; exit }' "$work/verdict")"
    fi
    printf '%s\t%s\t%s\n' "$host" "$time" "$verdict" >> "$out/chains.tsv"
done
