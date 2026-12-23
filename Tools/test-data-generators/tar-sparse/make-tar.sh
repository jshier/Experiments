#!/bin/bash
# make-tar.sh OUTPUT_DIR: tar archives of sparse files, for the sparse-tar walkers' and extraction's tests.
#
#   tree/            the files archived (holes punched, so they take little room), and the two hard links
#   huge/            files of 9 and 10 GB, nearly all hole
#   tree.json, huge.json
#                    their manifests (manifest.py's format, which DiskTestSupport's TreeManifest reads)
#   tree.tsv, huge.tsv
#                    each file's size and the data pieces written in it (offset:length)
#   gnu.tar          gtar -S, GNU's format (type S headers)
#   pax00.tar, pax01.tar, pax10.tar
#                    gtar -S, pax, sparse versions 0.0, 0.1, 1.0
#   bsdtar.tar       /usr/bin/tar (pax; its own sparse map)
#   pax10.tar.gz, gnu.tar.zst
#   huge-gnu.tar, huge-pax10.tar, huge-bsdtar.tar
#   hostile/         wrong maps made by hostile.pl, with hostile/manifest.tsv
#   tree.tsv         Tools/tree-manifest of what each archive expands to (tree/, or expected/ for the right ones in
#                    hostile/), for the bulk expansion tests
#   readers.tsv      archive, tool, verdict: whether gtar, bsdtar, and 7zz give every file's bytes (`ok`, `wrong`,
#                    `fails`); for hostile/, whether the tool refuses the archive (`refuses`, `accepts`)
#
# Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../lib/testdata.sh"
manifest="$here/../../../Disk/Fixtures/archive-coverage/manifest.py"
out="${1:?usage: make-tar.sh OUTPUT_DIR}"
in_testdata "$out"
mkdir -p "$out"
for tool in gtar 7zz zstd python3; do
    command -v "$tool" > /dev/null || { echo "make-tar: needs $tool (brew install gnu-tar sevenzip zstd python)" >&2; exit 2; }
done
export TZ=UTC LC_ALL=C COPYFILE_DISABLE=1
umask 022

perl "$here/make-tree.pl" "$out/tree" "$out/tree.tsv"
perl "$here/make-tree.pl" "$out/huge" "$out/huge.tsv" huge
python3 -I "$manifest" "$out/tree" "$out/tree.json" --ignore com.apple.provenance
python3 -I "$manifest" "$out/huge" "$out/huge.json" --ignore com.apple.provenance

# Fixed order, owners, and times; no atime or ctime in pax headers, which would differ on every run.
fixed=(--sort=name --owner=0 --group=0 --numeric-owner --mtime=@1577934245)
posix=(--format=posix "--pax-option=exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime")
(
    cd "$out/tree"
    gtar "${fixed[@]}" --format=gnu -S --hole-detection=raw -cf ../gnu.tar ./*
    for version in 0.0 0.1 1.0; do
        gtar "${fixed[@]}" "${posix[@]}" -S --hole-detection=raw --sparse-version="$version" -cf "../pax${version/./}.tar" ./*
    done
    /usr/bin/tar --uid 0 --gid 0 --no-xattrs --no-mac-metadata --no-acls --no-fflags -cf ../bsdtar.tar ./*
)
(
    cd "$out/huge"
    gtar "${fixed[@]}" --format=gnu -S --hole-detection=seek -cf ../huge-gnu.tar ./*
    gtar "${fixed[@]}" "${posix[@]}" -S --hole-detection=seek --sparse-version=1.0 -cf ../huge-pax10.tar ./*
    /usr/bin/tar --uid 0 --gid 0 --no-xattrs --no-mac-metadata --no-acls --no-fflags -cf ../huge-bsdtar.tar ./*
)
gzip -9nc "$out/pax10.tar" > "$out/pax10.tar.gz"
zstd -q -19 -c "$out/gnu.tar" > "$out/gnu.tar.zst"
gzip -dc "$out/pax10.tar.gz" | cmp - "$out/pax10.tar"
zstd -q -dc "$out/gnu.tar.zst" | cmp - "$out/gnu.tar"
perl "$here/hostile.pl" "$out/hostile"

(
    cd "$out"
    : > readers.tsv
    # Every regular file's bytes to stdout, in the tree's order, against the tree's own. Links have no bytes of their own.
    names=()
    while IFS=$'\t' read -r name _; do names+=("$name"); done < tree.tsv
    for archive in gnu.tar pax00.tar pax01.tar pax10.tar bsdtar.tar; do
        for tool in gtar bsdtar 7zz; do
            verdict=ok
            for name in "${names[@]}"; do
                wanted="$(shasum -a 256 < "tree/$name")"
                case "$tool" in
                    gtar) got="$(gtar -xOf "$archive" --occurrence "./$name" 2> /dev/null | shasum -a 256)" || verdict=fails ;;
                    bsdtar) got="$(bsdtar -xOf "$archive" "./$name" 2> /dev/null | shasum -a 256)" || verdict=fails ;;
                    7zz) got="$(7zz e -so "$archive" "./$name" 2> /dev/null | shasum -a 256)" || verdict=fails ;;
                esac
                # A hard link's name may hold the data and the other none: an empty answer for a linked file isn't wrong.
                [[ "$got" == "$wanted" || "$name" == pieces-4 || "$name" == holes-everywhere ]] || { [[ "$verdict" == fails ]] || verdict=wrong; }
                [[ "$verdict" == ok ]] || break
            done
            printf '%s\t%s\t%s\n' "$archive" "$tool" "$verdict" >> readers.tsv
        done
    done
    while IFS=$'\t' read -r archive _; do
        for tool in gtar bsdtar 7zz; do
            verdict=accepts
            case "$tool" in
                gtar) gtimeout 20 gtar -tf "hostile/$archive" > /dev/null 2>&1 || verdict=refuses ;;
                bsdtar) gtimeout 20 bsdtar -tf "hostile/$archive" > /dev/null 2>&1 || verdict=refuses ;;
                7zz) gtimeout 20 7zz l "hostile/$archive" > /dev/null 2>&1 || verdict=refuses ;;
            esac
            printf 'hostile/%s\t%s\t%s\n' "$archive" "$tool" "$verdict" >> readers.tsv
        done
    done < hostile/manifest.tsv
)
# tree.tsv: what each archive should expand to, for the bulk expansion tests. The sparse archives expand to tree/
# itself; the hostile files' right ones to what macOS's tar extracts (gtar leaves off a last hole without a piece after it, so the file is short). The files over 8 GB are left out.
tree_manifest="$here/../../tree-manifest"
: > "$out/tree.tsv"
for archive in gnu.tar pax00.tar pax01.tar pax10.tar bsdtar.tar pax10.tar.gz gnu.tar.zst; do
    "$tree_manifest" --label "$archive" "$out/tree" >> "$out/tree.tsv"
done
for encoding in gnu pax00 pax01 pax10; do
    in_testdata "$out/expected/$encoding-ok"
    mkdir -p "$out/expected/$encoding-ok"
    /usr/bin/tar -xf "$out/hostile/$encoding-ok.tar" -C "$out/expected/$encoding-ok"
    "$tree_manifest" --label "hostile/$encoding-ok.tar" "$out/expected/$encoding-ok" >> "$out/tree.tsv"
done
echo "make-tar: done" >&2
