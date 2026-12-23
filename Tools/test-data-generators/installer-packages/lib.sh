# shellcheck shell=bash
# Shared by make-packages.sh and make-large.sh. The caller has set `here`, `out`, and sourced testdata.sh.
# shellcheck disable=SC2154 # out, here, and started are the caller's.

export TZ=UTC LC_ALL=C
# Set at all, even to 0, pkgbuild and ditto would leave extended attributes out.
unset COPYFILE_DISABLE
umask 022
stamp=202001021304.05

# data FILE SEED BYTES: bytes that compress somewhat, the same on every run.
data() {
    perl -e '
        my ($seed, $length) = @ARGV; my $state = ($seed * 2654435761) % 4294967295 || 1; my $out = "";
        sub n { $state ^= ($state << 13) & 0xffffffff; $state ^= $state >> 17; $state ^= ($state << 5) & 0xffffffff; $state }
        my @words = map { join "", map { chr(97 + n() % 26) } 1 .. 3 + n() % 8 } 1 .. 512;
        $out .= $words[n() % @words] . (n() % 10 ? " " : chr(n() % 256)) while length $out < $length;
        print substr($out, 0, $length)' "$2" "$3" > "$1"
}
times() { find "$1" -exec touch -h -t "$stamp" {} +; }

# record NAME: NAME.pkg's expansion by pkgutil in expanded/NAME, its manifest, and its lines of tree.tsv. Run after
# the package is built.
record() {
    local name="$1"
    pkgutil --expand-full "$out/$name.pkg" "$out/expanded/$name"
    python3 -I "$here/../../../Disk/Fixtures/archive-coverage/manifest.py" "$out/expanded/$name" "$out/manifests/$name.json" \
        --now-after "$started" --ignore com.apple.provenance --ignore com.apple.PackageKit.PayloadEncoding
    "$here/../../tree-manifest" --label "$name.pkg" "$out/expanded/$name" >> "$out/tree.tsv"
}
