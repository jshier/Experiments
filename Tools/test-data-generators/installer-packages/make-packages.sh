#!/bin/bash
# make-packages.sh OUTPUT_DIR: installer packages from pkgbuild and productbuild, every payload form, with what
# `pkgutil --expand-full` makes of each, for the package inspection and extraction tests.
#
#   NAME.pkg             gzip          pkgbuild's default payload (gzipped cpio)
#                        legacy        --compression legacy
#                        latest-12     --compression latest --min-os-version 12.0
#                        latest-27     --compression latest --min-os-version 27.0 (pbzx or pbze payload)
#                        large, large-latest
#                                      --large-payload --min-os-version 12.0 (which it needs), with the default compression and with
#                                      latest
#                        scripts       a payload and preinstall and postinstall scripts
#                        scripts-only  --nopayload with scripts
#                        empty         --nopayload without scripts
#                        links         symbolic (relative, absolute, dangling) and hard links
#                        attributes    extended attributes, one of them on a hard-linked file
#                        product-1, product-3, product-100
#                                      productbuild over 1, 3, and 100 tiny components
#                        twins         two components whose files have the same inode numbers in their cpio, hard links in each
#   components/          the component packages the products were built from
#   roots/, scripts/     what was packaged
#   expanded/NAME/       `pkgutil --expand-full NAME.pkg`
#   manifests/NAME.json  that tree in manifest.py's format (DiskTestSupport's TreeManifest)
#   tree.tsv             Tools/tree-manifest of each expanded tree, labelled NAME.pkg
#   forms.tsv            NAME, part, the first four bytes of each Payload and Scripts in the XAR (hex)
#
# Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../lib/testdata.sh"
out="${1:?usage: make-packages.sh OUTPUT_DIR}"
in_testdata "$out"
mkdir -p "$out"
for tool in pkgbuild productbuild pkgutil xar python3; do
    command -v "$tool" > /dev/null || { echo "make-packages: needs $tool" >&2; exit 2; }
done
source "$here/lib.sh"
# shellcheck disable=SC2034 # lib.sh's record reads it.
started="$(date +%s)"
mkdir -p "$out/roots" "$out/scripts" "$out/components" "$out/expanded" "$out/manifests"
: > "$out/tree.tsv"

# The common root: nested folders, sizes around chunk ends, an executable, a read-only file.
root="$out/roots/basic"
mkdir -p "$root/usr/local/share/probe/deep/er/est" "$root/usr/local/bin" "$root/Applications/Probe.app/Contents/MacOS"
data "$root/usr/local/share/probe/big" 1 3145728
data "$root/usr/local/share/probe/medium" 2 65537
: > "$root/usr/local/share/probe/empty"
data "$root/usr/local/share/probe/deep/er/est/one" 3 1
data "$root/usr/local/share/probe/café ünïcode" 4 100
data "$root/usr/local/bin/tool" 5 40000
chmod 755 "$root/usr/local/bin/tool"
data "$root/usr/local/share/probe/read-only" 6 512
chmod 444 "$root/usr/local/share/probe/read-only"
data "$root/Applications/Probe.app/Contents/MacOS/Probe" 7 200000
chmod 755 "$root/Applications/Probe.app/Contents/MacOS/Probe"
for i in $(seq 1 40); do data "$root/usr/local/share/probe/f$i" $((100 + i)) $((i * 517)); done
times "$root"

mkdir -p "$out/scripts/both"
printf '#!/bin/sh\n# preinstall\nexit 0\n' > "$out/scripts/both/preinstall"
printf '#!/bin/sh\n# postinstall\nexit 0\n' > "$out/scripts/both/postinstall"
data "$out/scripts/both/helper.dat" 8 5000
chmod 755 "$out/scripts/both/preinstall" "$out/scripts/both/postinstall"
times "$out/scripts/both"

# build NAME OUTPUT ROOT|- ARGS...: one component.
build() {
    local name="$1" file="$2" root="$3"
    shift 3
    local args=(--identifier "com.example.$name" --version 1.0)
    if [[ "$root" != - ]]; then args+=(--root "$root" --install-location /); fi
    pkgbuild --quiet "${args[@]}" "$@" "$file" > /dev/null
}

build gzip "$out/gzip.pkg" "$root"
build legacy "$out/legacy.pkg" "$root" --compression legacy
build latest-12 "$out/latest-12.pkg" "$root" --compression latest --min-os-version 12.0
build latest-27 "$out/latest-27.pkg" "$root" --compression latest --min-os-version 27.0
build large "$out/large.pkg" "$root" --large-payload --min-os-version 12.0
build large-latest "$out/large-latest.pkg" "$root" --large-payload --compression latest --min-os-version 12.0
build scripts "$out/scripts.pkg" "$root" --scripts "$out/scripts/both"
build scripts-only "$out/scripts-only.pkg" - --nopayload --scripts "$out/scripts/both"
build empty "$out/empty.pkg" - --nopayload

links="$out/roots/links"
mkdir -p "$links/a" "$links/b"
data "$links/a/target" 9 10000
ln "$links/a/target" "$links/b/hard"
ln "$links/a/target" "$links/a/hard-again"
ln -s ../a/target "$links/b/relative"
ln -s /usr/bin/true "$links/b/absolute"
ln -s nowhere "$links/b/dangling"
ln -s a "$links/folder"
times "$links"
build links "$out/links.pkg" "$links"

attributes="$out/roots/attributes"
mkdir -p "$attributes/dir"
data "$attributes/dir/file" 10 3000
data "$attributes/dir/linked" 11 3000
ln "$attributes/dir/linked" "$attributes/dir/linked-too"
data "$attributes/dir/forked" 12 100
xattr -w com.example.one "first value" "$attributes/dir/file"
xattr -w com.example.two "$(printf 'x%.0s' $(seq 1 3000))" "$attributes/dir/file"
xattr -w com.example.linked "on a hard link" "$attributes/dir/linked"
xattr -w com.apple.ResourceFork "fork bytes" "$attributes/dir/forked"
xattr -w com.example.folder "on a folder" "$attributes/dir"
times "$attributes"
build attributes "$out/attributes.pkg" "$attributes"

# product NAME COMPONENT...
product() {
    local name="$1" component args=()
    shift
    for component in "$@"; do args+=(--package "$component"); done
    productbuild --quiet "${args[@]}" "$out/$name.pkg" > /dev/null
}

# tiny NAME SEED: a component with one small file and one hard link to it.
tiny() {
    local folder="$out/roots/$1"
    mkdir -p "$folder/usr/local/$1"
    data "$folder/usr/local/$1/f" "$2" 300
    ln "$folder/usr/local/$1/f" "$folder/usr/local/$1/g"
    times "$folder"
    build "$1" "$out/components/$1.pkg" "$folder"
}

build one "$out/components/one.pkg" "$root"
build two "$out/components/two.pkg" "$links" --scripts "$out/scripts/both"
build three "$out/components/three.pkg" "$attributes" --compression latest --min-os-version 12.0
product product-1 "$out/components/one.pkg"
product product-3 "$out/components/one.pkg" "$out/components/two.pkg" "$out/components/three.pkg"

many=()
for i in $(seq 1 100); do
    name=$(printf 'tiny%03d' "$i")
    tiny "$name" $((200 + i))
    many+=("$out/components/$name.pkg")
done
product product-100 "${many[@]}"

tiny twin-a 401
tiny twin-b 402
product twins "$out/components/twin-a.pkg" "$out/components/twin-b.pkg"

: > "$out/forms.tsv"
for name in gzip legacy latest-12 latest-27 large large-latest scripts scripts-only empty links attributes product-1 \
    product-3 product-100 twins; do
    record "$name"
    mkdir -p "$out/raw/$name"
    (cd "$out/raw/$name" && xar -xf "$out/$name.pkg")
    (cd "$out/raw/$name" && find . -type f \( -name '*Payload*' -o -name Scripts -o -path '*LargeSegmentedPayload*' \) | sort | while read -r part; do
        printf '%s\t%s\t%s\n' "$name" "${part#./}" "$(head -c 4 "$part" | xxd -p)"
    done) >> "$out/forms.tsv"
done
echo "make-packages: done" >&2
