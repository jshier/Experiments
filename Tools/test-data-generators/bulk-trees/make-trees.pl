#!/usr/bin/perl
# make-trees.pl OUTPUT_DIR: what the large archives in the other sets expand to, by each format's reference tool, as `tree.tsv` (the lines
# of Tools/tree-manifest, labelled with the archive's path in TestData): what NativeArchives' ArchiveBulkTests expects. Sets that make their
# own archives with a reference beside them (zip-legacy, tar-sparse, …) have a tree.tsv of their own.
#
# Each archive is extracted into a directory File::Temp makes in OUTPUT_DIR and takes away again as soon as it's listed, four archives at a
# time (what a package keeps from its owner, `etc/shadow`, made readable first), so about 15 GB is needed at once. An archive that isn't there (its set wasn't fetched) is left out, and said.
use strict;
use warnings;
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Temp;

my $output = shift or die "usage: make-trees.pl OUTPUT_DIR\n";
my $root = abs_path(dirname(__FILE__) . '/../../..');
my $data = "$root/TestData";
my $unrar = "$data/rar-references/unrar";
my $bsdcpio = '/opt/homebrew/opt/libarchive/bin/bsdcpio';
my $bsdtar = '/opt/homebrew/opt/libarchive/bin/bsdtar';

# Commands run in the empty directory: $1 is the archive.
my %tools = (
    unrar => "'$unrar' x -y -inul -p- \"\$1\"",
    '7zz' => '7zz x -y -bso0 -bsp0 -snld20 "$1"',
    ditto => 'ditto -x -k "$1" .',
    cpgz => 'ditto -x "$1" .',
    aa => 'aa extract -i "$1" -d .',
    bsdtar => "'$bsdtar' -xf \"\$1\"",
    lha => "'$data/lha-large/lha' xq \"\$1\"",
    cabextract => 'cabextract -q "$1"',
    'dpkg-deb' => 'dpkg-deb -R "$1" out && find out -mindepth 1 -maxdepth 1 -exec mv {} . \; && rmdir out',
    rpm => "rpm2cpio \"\$1\" | '$bsdcpio' -idm --quiet",
);
my @archives = (
    ['unrar', map { "rar-corpora/$_" } (
        'zenodo-rar4/code4bench.rar', 'zenodo-rar5-multivolume/sg2.part01.rar', 'zenodo-rar5-solid/local3b_kf5_15_utm_vtk.rar', 'zenodo-rar4-howfar/howfar.rar',
        'zenodo-rar4-prec/prec_asc.rar', 'zenodo-rar4-wav-volumes/wfs_reverb_m2.wav.part1.rar', 'zenodo-rar4/MITgcm_c67k.rar', 'zenodo-rar4-ppmd/S3.rar',
        'zenodo-rar4-executables/LIAM2Suite-0.12.0-win64.rar', 'zenodo-rar4-wav/stereo.wav.rar', 'zenodo-rar4-wav/surround.wav.rar',
        'zenodo-rar20/TMM040C2.RP -TMM040C1.b2.rar', 'zenodo-rar20/tmm030a1-tmm025a2.rar',
    )],
    ['7zz', 'native7z-formats/big.7z', 'native7z-large/vtk.7z'],
    ['ditto', 'sdk-shaped/sdk-ditto.zip', 'sdk-shaped/sdk-zip-ry.zip'],
    ['cpgz', 'sdk-shaped/sdk.cpgz'],
    ['aa', 'sdk-shaped/sdk.aar'],
    ['bsdtar', 'sdk-shaped/sdk.tar.gz', 'sdk-compressed/sdk.tar'],
    ['lha', map { "lha-large/$_.lzh" } qw(silesia-lh1 silesia-lh5 silesia-lh6 silesia-lh7 small-lh5)],
    ['cabextract', map { "cabinet-large/$_.cab" } qw(lzx mszip quantum small-10000 folders)],
);
# The same tree otherwise: sdk.tar's lines again under each name. (sdk.7z too: 7-Zip writes a link's `a//b` as `a/b` when it extracts it.)
my @same = map { "sdk-compressed/sdk.tar.$_" } qw(br bz2 lz lz4 lzfse lzma xz Z zst);
push @same, 'sdk-compressed/sdk-members.tar.lz', 'sdk-shaped/sdk.7z';
for my $package (glob "'$data/linux-packages-real-downloads/*.deb' '$data/linux-packages-real-downloads/*.rpm'") {
    my $name = $package =~ s/^\Q$data\E\///r;
    # Names that differ only in case (xt_connmark.h, xt_CONNMARK.h) can't both be on this volume: dpkg-deb overwrites one, unwrap refuses.
    next if $name =~ /linux-headers/;
    push @archives, [$name =~ /deb$/ ? 'dpkg-deb' : 'rpm', $name];
}

my @work;
for my $group (@archives) {
    my ($tool, @names) = @$group;
    for my $name (@names) {
        if (-f "$data/$name") { push @work, [$tool, $name] } else { print STDERR "make-trees: no $name: left out\n" }
    }
}
my (%running, $failed);
sub reap {
    my $pid = wait;
    print STDERR "make-trees: $running{$pid} failed\n" and $failed = 1 if $?;
    delete $running{$pid};
}
for my $index (0 .. $#work) {
    reap() while keys %running >= 4;
    my ($tool, $name) = @{ $work[$index] };
    my $pid = fork // die "fork: $!";
    if ($pid) { $running{$pid} = $name; next }
    my $place = File::Temp->newdir(DIR => $output, TEMPLATE => 'tree.XXXXXX');
    my $code = system('/bin/bash', '-c', "set -o pipefail; cd \"\$0\" && { $tools{$tool}; } > /dev/null && chmod -R u+rwX .", "$place", "$data/$name");
    $code ||= system("'$root/Tools/tree-manifest' --label '$name' '$place' > '$output/part-$index.tsv'");
    undef $place;
    exit($code ? 1 : 0);
}
reap() while keys %running;
die "make-trees: not every archive was extracted\n" if $failed;

open my $out, '>', "$output/tree.tsv" or die "$output/tree.tsv: $!";
for my $index (0 .. $#work) {
    open my $part, '<', "$output/part-$index.tsv" or die $!;
    my @lines = <$part>;
    print $out @lines;
    next unless $work[$index][1] eq 'sdk-compressed/sdk.tar';
    for my $name (grep { -f "$data/$_" } @same) { print $out map { s/^[^\t]*/$name/r } @lines }
}
close $out or die $!;
unlink "$output/part-$_.tsv" for 0 .. $#work;
