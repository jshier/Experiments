#!/bin/bash
# Builds the linux-packages set into OUTPUT_DIR (default: the repository's TestData/linux-packages, where
# `Tools/test-data fetch linux-packages` puts it): Debian packages from dpkg-deb (and hand-built `ar` members for the
# compressions dpkg-deb doesn't write), RPM packages from rpmbuild (v4 and v6, every payload compression), and `ar`
# archives from Apple's `ar` (BSD long names) and LLVM's (GNU long names, thin), each beside the tree its reference tool
# extracts (reference/NAME), made at generation time: NativeAEA's package tests compare their extractions with them.
#
#   NAME.deb       reference/NAME.deb: `dpkg-deb -R`
#   NAME.rpm       reference/NAME.rpm: `rpm2cpio | bsdcpio -idm` (rpm 6 rewrites a v6 payload as newc)
#   NAME.a         reference/NAME.a: `ar x` (BSD names) or `llvm-ar x` (GNU)
#
# Apple's `ar` only ever sees names made here: it writes outside its directory for a member named `../x`.
#
# It writes and deletes only inside the repository's TestData/: OUTPUT_DIR must be there, and the work directory is
# OUTPUT_DIR/.work (removed on exit). Needs dpkg, rpm, libarchive, and llvm from Homebrew.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/../../../Tools/lib/testdata.sh"
out="${1:-$TESTDATA_ROOT/linux-packages}"
in_testdata "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
work="$out/.work"
in_testdata "$work"
if [[ -d "$work" ]]; then chmod -R u+w "$work"; fi
rm -rf "$work"
mkdir "$work"
cleanup() {
    if [[ -d "$work" ]]; then
        chmod -R u+w "$work"
        rm -rf "$work"
    fi
}
trap cleanup EXIT
in_testdata "$out/reference"
if [[ -d "$out/reference" ]]; then chmod -R u+w "$out/reference"; fi
rm -rf "$out/reference"
mkdir "$out/reference"

# What an earlier run made: `ar r` adds to an archive that is there.
for old in "$out"/*.a "$out"/*.deb "$out"/*.rpm; do
    [[ -f "$old" ]] || continue
    in_testdata "$old"
    rm "$old"
done

export HOME="$work" SOURCE_DATE_EPOCH=1700000000 COPYFILE_DISABLE=1 TZ=UTC
umask 022
brew_prefix=$(brew --prefix 2> /dev/null || echo /opt/homebrew)
llvm_ar="$brew_prefix/opt/llvm/bin/llvm-ar"
bsdcpio="$brew_prefix/opt/libarchive/bin/bsdcpio"
for tool in dpkg-deb rpmbuild rpm2cpio "$llvm_ar" "$bsdcpio" xz zstd bzip2 gzip; do
    command -v "$tool" > /dev/null || { echo "error: missing $tool" >&2; exit 2; }
done
stamp=202001021304.05

# Bytes that compress somewhat and differ by seed: data SEED COUNT.
data() { perl -e 'srand($ARGV[0]); my $n = $ARGV[1]; my @w = map { join "", map { chr(97 + int rand 26) } 1 .. 3 + int rand 8 } 1 .. 4096; my $s = ""; $s .= $w[int rand @w] . (rand() < 0.1 ? chr(int rand 256) : " ") while length $s < $n; binmode STDOUT; print substr($s, 0, $n)' "$1" "$2"; }
times() { find "$1" -exec touch -h -t "$stamp" {} +; }

# MARK: the data tree shared by the debs

tree="$work/tree"
mkdir -p "$tree/usr/bin" "$tree/usr/share/doc/probe" "$tree/etc" "$tree/var/empty"
data 1 3000000 > "$tree/usr/share/doc/probe/big"
data 2 5000 > "$tree/usr/bin/tool"
chmod 4755 "$tree/usr/bin/tool"
ln "$tree/usr/bin/tool" "$tree/usr/bin/tool-again"
ln -s tool "$tree/usr/bin/link"
ln -s /nowhere/at/all "$tree/etc/dangling"
: > "$tree/etc/empty"
data 3 100 > "$tree/usr/share/doc/probe/$(printf 'n%.0s' $(seq 1 180))"
data 4 64 > "$tree/usr/share/doc/probe/café-ünïcode"
data 5 1000 > "$tree/etc/conf"
chmod 640 "$tree/etc/conf"
for i in $(seq 1 40); do data $((100 + i)) $((i * 517)) > "$tree/usr/share/doc/probe/f$i"; done

control="$work/control"
mkdir "$control"
cat > "$control/control" << 'EOF'
Package: probe
Version: 1.0
Architecture: all
Maintainer: nobody <nobody@example.invalid>
Description: probe
EOF
printf '#!/bin/sh\nexit 0\n' > "$control/postinst"
chmod 755 "$control/postinst"
times "$tree"
times "$control"

reference_deb() { dpkg-deb -R "$out/$1" "$out/reference/$1" > /dev/null; }

pkg="$work/pkg"
cp -Rp "$tree" "$pkg"
# `cp` doesn't keep hard links.
ln -f "$pkg/usr/bin/tool" "$pkg/usr/bin/tool-again"
cp -Rp "$control" "$pkg/DEBIAN"
times "$pkg"
for z in gzip xz zstd none; do
    dpkg-deb --root-owner-group -Z"$z" -b "$pkg" "$out/$z.deb" > /dev/null
    reference_deb "$z.deb"
done
# Several xz blocks and zstd frames, which decode in parallel.
dpkg-deb --root-owner-group -Zxz --threads-max=4 -z1 -b "$pkg" "$out/xz-threads.deb" > /dev/null
reference_deb xz-threads.deb

# Hand-built members: the compressions dpkg-deb doesn't write, and `_` members.
hand="$work/hand"
mkdir "$hand"
(cd "$control" && gtar --format=gnu --owner=0 --group=0 -cf "$hand/control.tar" ./control ./postinst)
(cd "$tree" && gtar --format=gnu --owner=0 --group=0 --sort=name -cf "$hand/data.tar" .)
printf '2.0\n' > "$hand/debian-binary"
printf 'junk\n' > "$hand/_junk"
gzip -n -9 -c "$hand/control.tar" > "$hand/control.tar.gz"
bzip2 -c "$hand/data.tar" > "$hand/data.tar.bz2"
xz --format=lzma -c "$hand/data.tar" > "$hand/data.tar.lzma"
(cd "$hand" && /usr/bin/ar rcS "$out/bz2.deb" debian-binary _junk control.tar.gz data.tar.bz2)
(cd "$hand" && /usr/bin/ar rcS "$out/lzma.deb" debian-binary control.tar data.tar.lzma)
reference_deb bz2.deb
reference_deb lzma.deb
# Data holding DEBIAN/: dpkg-deb refuses it, and so do we.
bad="$work/bad"
mkdir -p "$bad/DEBIAN"
echo data-side > "$bad/DEBIAN/control"
(cd "$bad" && gtar --format=gnu -czf "$hand/data.tar.gz" .)
(cd "$hand" && /usr/bin/ar rcS "$out/debian-in-data.deb" debian-binary control.tar.gz data.tar.gz)
if dpkg-deb -R "$out/debian-in-data.deb" "$work/refused" > /dev/null 2>&1; then
    echo "error: dpkg-deb accepted DEBIAN in data" >&2
    exit 1
fi
# A control archive without `./` (above) and a data archive with no files.
mkdir "$work/nodata"
(cd "$work/nodata" && touch -t "$stamp" . && gtar --format=gnu --owner=0 --group=0 -czf "$hand/data.tar.gz" .)
(cd "$hand" && /usr/bin/ar rcS "$out/empty.deb" debian-binary control.tar.gz data.tar.gz)
reference_deb empty.deb

# MARK: RPM

rpm_payload() {
    local mode=$1 compression=$2 name=$3 digest=${4:-8}
    cat > "$work/$name.spec" << EOF
Name: probe
Version: 1.0
Release: 1
Summary: probe
License: MIT
BuildArch: noarch
%description
probe
%install
mkdir -p %{buildroot}/opt/p %{buildroot}/var/lib/p/emptydir
cp -Rp $tree/. %{buildroot}/opt/p/
ln -f %{buildroot}/opt/p/usr/bin/tool %{buildroot}/opt/p/usr/bin/tool-again
: > %{buildroot}/opt/p/empty
: > %{buildroot}/opt/p/e1
ln %{buildroot}/opt/p/e1 %{buildroot}/opt/p/e2
%files
/opt/p/usr
/opt/p/etc
/opt/p/var
/opt/p/empty
/opt/p/e1
/opt/p/e2
%dir /var/lib/p/emptydir
%ghost /var/lib/p/ghost
EOF
    rpmbuild -bb "$work/$name.spec" --define "_rpmformat $mode" --define "_topdir $work/rpm-$name" \
        --define "_binary_payload $compression" --define "_binary_filedigest_algorithm $digest" \
        --define "use_source_date_epoch_as_buildtime 1" --define "clamp_mtime_to_source_date_epoch 1" \
        --define "__os_install_post %{nil}" > "$work/$name.log" 2>&1 || { cat "$work/$name.log" >&2; exit 1; }
    mv "$work/rpm-$name"/RPMS/noarch/*.rpm "$out/$name.rpm"
    reference_rpm "$name.rpm"
}
reference_rpm() {
    mkdir "$out/reference/$1"
    rpm2cpio "$out/$1" > "$work/payload.cpio"
    (cd "$out/reference/$1" && "$bsdcpio" -idm --quiet < "$work/payload.cpio")
}
for v in 4 6; do
    rpm_payload "$v" w9.gzdio "v$v-gzip"
    rpm_payload "$v" w6.xzdio "v$v-xz"
    rpm_payload "$v" w19.zstdio "v$v-zstd"
    rpm_payload "$v" w9.bzdio "v$v-bzip2"
    rpm_payload "$v" w6.lzdio "v$v-lzma"
    rpm_payload "$v" w.ufdio "v$v-none"
    rpm_payload "$v" w9.gzdio "v$v-sha512" 10
done

# A package with no files: a v6 payload is then only its trailer.
for v in 4 6; do
    printf 'Name: nothing\nVersion: 1\nRelease: 1\nSummary: s\nLicense: MIT\nBuildArch: noarch\n%%description\nd\n%%files\n' > "$work/nothing.spec"
    rpmbuild -bb "$work/nothing.spec" --define "_rpmformat $v" --define "_topdir $work/nothing$v" > "$work/nothing.log" 2>&1 ||
        { cat "$work/nothing.log" >&2; exit 1; }
    mv "$work/nothing$v"/RPMS/noarch/*.rpm "$out/v$v-nofiles.rpm"
done

# MARK: ar

members="$work/members"
mkdir "$members"
data 11 1000 > "$members/short.o"
data 12 777 > "$members/a_very_long_member_name_here.o"
data 13 1 > "$members/odd"
data 14 200000 > "$members/large_object_file_name.o"
printf '' > "$members/empty"
data 15 33 > "$members/has space.txt"
chmod 600 "$members/odd"
times "$members"
reference_ar() {
    mkdir "$out/reference/$1"
    (cd "$out/reference/$1" && "$2" xo "$out/$1")
    local count
    count=$(find "$out/reference/$1" -type f | wc -l | tr -d ' ')
    [[ "$count" == "$3" ]] || { echo "error: $2 made $count files of $1, not $3" >&2; exit 1; }
}
names=(short.o a_very_long_member_name_here.o odd large_object_file_name.o empty "has space.txt")
(cd "$members" && /usr/bin/ar rcS "$out/bsd.a" "${names[@]}")
(cd "$members" && "$llvm_ar" --format=gnu rc "$out/gnu.a" "${names[@]}")
(cd "$members" && "$llvm_ar" --format=gnu rcT "$out/thin.a" short.o)
reference_ar bsd.a /usr/bin/ar 6
reference_ar gnu.a "$llvm_ar" 6
echo "linux-packages: made in $out"
