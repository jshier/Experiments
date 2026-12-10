#!/bin/bash
# Makes the rar-samples set in OUTPUT_DIR (default: TestData/rar-samples): 1,208 small RAR samples (47 MB) from 13
# projects' test suites and DEF CON 31's two small archives, laid out SET/FILE as MANIFEST.tsv lists them (the archives
# over 50 MB, for benchmarks, are the rar-corpora set), with what the reference unrar makes of each. Needs
# `Tools/test-data fetch rar-samples-downloads rar-references` first. It writes only inside the repository's TestData/.
#
# The samples: those published as they are are cloned (`cp -c`) from rar-samples-downloads; the others are derived as
# MANIFEST.tsv's URL column says: `uudecode:URL` (libarchive's .uu fixtures, kept in libarchive-test-uu/),
# `uudecode+uncompress:URL` (one .Z.uu), `c-array:URL#DEFINE_TEST(NAME)` (byte arrays in libarchive's test sources,
# derive.pl), and `xor160:URL#key=PATH` (ClamAV's XOR-obfuscated test files, with the 160-byte key in its
# xor_testfile.py, derive.pl). Every file is checked against MANIFEST.tsv's SHA-256, and the tree must hold nothing else.
#
# Beside the sample sets:
#   MANIFEST.tsv                 set, file, url (or how it was derived), sha256, bytes; one row per sample.
#   CLASSIFICATION.md            what each set and sample is (format, methods, flags; lsar, 7zz, and bsdtar results).
#   libarchive-test-intents.tsv  what libarchive's own tests expect of each of its fixtures.
#   passwords.tsv                archive, password (header row first): the passwords the projects' tests use, every
#                                volume of a set listed; an archive whose entries have different passwords has a row
#                                for each (libarchive's rar4/rar5_encrypted, node-unrar-js's FileEncByName).
#   reference/unrar-t.tsv        unrar 7.30's verdict on every sample (reference.pl): archive, password ("-" for none,
#                                then a row for each in passwords.tsv), exit (unrar's status, or "timeout"), verdict
#                                (its name: ok, warning, fatal, crc, open, no-files, bad-password, bad-archive, …),
#                                details (the listing's "Details:", e.g. "RAR 5, solid, volume 2"), messages (unrar's
#                                stderr lines, then the other lines it printed (not test progress), each once, joined
#                                by " | ").
#   reference/unrar-files.tsv    every entry `unrar lt` lists in each sample (that volume only), per password: archive,
#                                password, name, type, size, packed, mtime (UTC), attributes, checksum ("CRC32:…",
#                                "BLAKE2:…", or a split piece's "Pack-CRC32:…"/"Pack-BLAKE2:…"), host, compression,
#                                flags, target (links), test (the entry's `unrar t` result: ok, unverified (no checksum
#                                stored), failed, or "-" when unrar didn't test it: services, directories, entries it
#                                never reached).
# Both TSVs have a header row and escape backslash, tab, CR, and newline in fields as \\, \t, \r, \n.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
downloads="$TESTDATA_ROOT/rar-samples-downloads"
unrar="$TESTDATA_ROOT/rar-references/unrar"
[[ -d "$downloads/sources" ]] || { echo "make-samples: run Tools/test-data fetch rar-samples-downloads first" >&2; exit 2; }
[[ -x "$unrar" ]] || { echo "make-samples: run Tools/test-data fetch rar-references first" >&2; exit 2; }
manifest="$here/MANIFEST.tsv"
out="${1:-$TESTDATA_ROOT/rar-samples}"
work="$out/.work"
for path in "$out" "$work" "$work/stdout" "$work/stderr" "$work/derived.Z" "$out/reference" \
    "$out/reference/unrar-t.tsv" "$out/reference/unrar-files.tsv"; do
    in_testdata "$path"
done
mkdir -p "$work" "$out/reference"

# The downloaded file of URL (DOWNLOADS' fourth field onwards, which may hold spaces), as a path.
downloaded() {
    local file
    file="$(perl -sne 'my @f = split " ", $_, 4; if (@f == 4 && $f[1] eq $url) { chomp $f[3]; print $f[3]; exit }' \
        -- -url="$1" "$here/downloads.txt")"
    [[ -n "$file" && -f "$downloads/$file" ]] || { echo "make-samples: no download of $1" >&2; exit 1; }
    echo "$downloads/$file"
}

# 1. The samples as published: each of their sets' directories, cloned.
for set in $(perl -F'\t' -ane 'print "$F[0]\n" if $. > 1 && $F[2] =~ m{^https?://} && !$seen{$F[0]}++' "$manifest"); do
    in_testdata "$out/$set"
    cp -c -R "$downloads/$set" "$out/$set"
done

# 2. The derived ones.
derived=0
while IFS=$'\t' read -r set file url _; do
    target="$out/$set/$file"
    in_testdata "$target"
    mkdir -p "$(dirname "$target")"
    # Each source looked up first (an assignment fails the script when the lookup fails; an argument wouldn't).
    case "$url" in
        uudecode:*)
            input="$(downloaded "${url#uudecode:}")"
            uudecode -o "$target" "$input" ;;
        uudecode+uncompress:*)
            input="$(downloaded "${url#uudecode+uncompress:}")"
            uudecode -o "$work/derived.Z" "$input"
            uncompress -c "$work/derived.Z" > "$target"
            rm -f "$work/derived.Z" ;;
        c-array:*)
            source_url="${url#c-array:}"
            test="${source_url#*#DEFINE_TEST(}"
            input="$(downloaded "${source_url%%#*}")"
            perl "$here/derive.pl" c-array "$input" "${test%)}" > "$target" ;;
        xor160:*)
            source_url="${url#xor160:}"
            # The key file's path is relative to the repository at the source's commit (raw.githubusercontent.com's
            # first four path components).
            key_url="$(perl -e 'print $ARGV[0] =~ s{^(https://raw\.githubusercontent\.com/[^/]+/[^/]+/[^/]+/).*}{$1}r' \
                "$source_url")${source_url#*#key=}"
            key="$(downloaded "$key_url")"
            input="$(downloaded "${source_url%%#*}")"
            perl "$here/derive.pl" xor160 "$key" "$input" > "$target" ;;
        *)
            echo "make-samples: don't know how to make $set/$file from '$url'" >&2
            exit 1 ;;
    esac
    chmod 644 "$target"
    derived=$((derived + 1))
done < <(perl -F'\t' -ane 'print if $. > 1 && $F[2] !~ m{^https?://}' "$manifest")

# 3. Exactly the files MANIFEST.tsv lists, each with its SHA-256 (nothing else: no stray file, no link).
perl -MFile::Find -MDigest::SHA -e '
    my ($root, $manifest) = @ARGV;
    open(my $m, "<", $manifest) or die "make-samples: $manifest: $!\n";
    <$m>;
    my %want = map { chomp; my @f = split /\t/; ("$f[0]/$f[1]" => $f[3]) } <$m>;
    my $bad = 0;
    find({ no_chdir => 1, wanted => sub {
        my $rel = substr($File::Find::name, length($root) + 1);
        return if $rel eq "" || $rel =~ m{^(\.work|reference)(/|$)};
        if (-l $File::Find::name) { print STDERR "make-samples: $rel is a link\n"; $bad++; return }
        return if -d _;
        my $sum = delete $want{$rel};
        if (!defined $sum) { print STDERR "make-samples: $rel isn\x27t in MANIFEST.tsv\n"; $bad++ }
        elsif (Digest::SHA->new(256)->addfile($File::Find::name, "b")->hexdigest ne $sum) {
            print STDERR "make-samples: $rel doesn\x27t match its SHA-256\n"; $bad++;
        }
    } }, $root);
    print STDERR "make-samples: $_ is missing\n" for sort keys %want;
    exit(($bad || %want) ? 1 : 0);' "$out" "$manifest"

# 4. The documents, then unrar's verdicts.
for doc in MANIFEST.tsv CLASSIFICATION.md libarchive-test-intents.tsv passwords.tsv; do
    in_testdata "$out/$doc"
    cp "$here/$doc" "$out/$doc"
done
echo "make-samples: $derived samples derived; running unrar on every sample" >&2
perl "$here/reference.pl" "$unrar" "$out" "$manifest" "$here/passwords.tsv" "$out/reference/unrar-t.tsv" \
    "$out/reference/unrar-files.tsv" "$work"
rmdir "$work"
echo "make-samples: $(($(wc -l < "$out/reference/unrar-t.tsv") - 1)) verdicts," \
    "$(($(wc -l < "$out/reference/unrar-files.tsv") - 1)) entries" >&2
