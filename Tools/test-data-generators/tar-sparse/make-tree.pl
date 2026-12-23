#!/usr/bin/perl
# make-tree.pl TREE_DIR LIST.tsv [huge]: the trees tar-sparse archives, sparse files with their holes punched
# (APFS fills a hole under 16 MiB when it flushes unless it's punched), and LIST.tsv: path, size, and the data pieces
# written (offset:length, comma-separated, `-` for none). `huge` makes the tree with the files over 8 GB instead.
use strict;
use warnings;
use Fcntl qw(O_WRONLY O_CREAT O_TRUNC);
use IO::Handle;

my ($tree, $list, $huge) = @ARGV;
die "usage: make-tree.pl TREE_DIR LIST.tsv [huge]\n" unless defined $list;
use constant { BLOCK => 4096, F_PUNCHHOLE => 99 };
mkdir $tree or die "make-tree: $tree: $!\n";
open my $rows, '>', $list or die "make-tree: $list: $!\n";

# LENGTH bytes, none zero, that differ by SEED.
sub bytes {
    my ($seed, $length) = @_;
    my $state = ($seed * 2654435761) % 4294967295 || 1;
    my @unit = map {
        $state ^= ($state << 13) & 0xffffffff;
        $state ^= $state >> 17;
        $state ^= ($state << 5) & 0xffffffff;
        1 + $state % 255
    } 1 .. 997;
    my $unit = pack 'C*', @unit;
    return substr($unit x (1 + $length / 997), 0, $length);
}

# NAME of SIZE bytes holding PIECES ([offset, length] each), the rest holes.
sub make {
    my ($name, $size, @pieces) = @_;
    my $path = "$tree/$name";
    sysopen my $file, $path, O_WRONLY | O_CREAT | O_TRUNC, 0644 or die "make-tree: $path: $!\n";
    binmode $file;
    truncate $file, $size or die "make-tree: $path: truncate: $!\n";
    my $at = 0;
    my $seed = 1;
    my @gaps;
    for my $piece (@pieces) {
        my ($offset, $length) = @$piece;
        sysseek $file, $offset, 0 or die "make-tree: $path: seek: $!\n";
        my $data = bytes($seed++ + length($name) * 1000, $length);
        syswrite($file, $data) == $length or die "make-tree: $path: write: $!\n";
        push @gaps, [$at, $offset] if $offset > $at;
        $at = $offset + $length;
    }
    push @gaps, [$at, $size] if $size > $at;
    $file->sync or die "make-tree: $path: sync: $!\n";
    for my $gap (@gaps) {
        my ($from, $to) = @$gap;
        $from = int(($from + BLOCK - 1) / BLOCK) * BLOCK;
        $to = int($to / BLOCK) * BLOCK;
        next unless $to > $from;
        my $hole = pack 'L L q q', 0, 0, $from, $to - $from;
        fcntl($file, F_PUNCHHOLE, $hole) or die "make-tree: $path: punch: $!\n";
    }
    $file->sync or die "make-tree: $path: sync: $!\n";
    close $file or die "make-tree: $path: $!\n";
    print {$rows} join("\t", $name, $size, join(',', map { "$_->[0]:$_->[1]" } @pieces) || '-'), "\n";
}

# COUNT pieces of LENGTH every STRIDE bytes, from FIRST.
sub every { my ($count, $first, $stride, $length) = @_; return map { [$first + $_ * $stride, $length] } 0 .. $count - 1 }

if ($huge) {
    make('huge-end', 9 * 2**30 + 12345, [0, 4096]);
    make('huge-start', 9 * 2**30, [9 * 2**30 - 8192, 8192]);
    make('huge-pieces', 10 * 2**30, every(8, 2**30, 2**30, 65536));
} else {
    make('hole-start', 1_048_576 + 8192, [1_048_576, 8192]);
    make('hole-end', 1_048_576 + 8192, [0, 8192]);
    make('holes-everywhere', 1_048_576, every(7, 65536, 131072, 8192));
    make('all-hole', 3 * 1_048_576);
    make('all-hole-small', 4096);
    make('pieces-1', 262_144, [65536, 65536]);
    make('pieces-4', 1_048_576, every(4, 0, 262_144, 16384));
    make('pieces-25', 25 * 65536, every(25, 8192, 65536, 4096));
    make('pieces-5000', 5000 * 8192, every(5000, 0, 8192, 4096));
    make('unaligned', 300_001, [1000, 3000], [70_000, 513], [299_000, 1001]);
    make('large-hole', 40 * 1_048_576, [0, 4096], [20 * 1_048_576, 4096], [40 * 1_048_576 - 100, 100]);
    make('solid', 100_000, [0, 100_000]);
    make('empty', 0);
    link "$tree/pieces-4", "$tree/pieces-4-link" or die "make-tree: link: $!\n";
    link "$tree/holes-everywhere", "$tree/holes-everywhere-link" or die "make-tree: link: $!\n";
}
close $rows or die "make-tree: $list: $!\n";
# A fixed time on everything, the folder last.
my $time = 1577934245;
utime $time, $time, $_ for glob("$tree/*"), $tree;
