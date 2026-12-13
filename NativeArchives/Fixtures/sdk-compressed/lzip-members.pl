#!/usr/bin/perl
# lzip-members.pl [MEMBER_BYTES]: stdin as lzip (version 1) on stdout, one member per MEMBER_BYTES of input (default:
# one member for everything), without `lzip` or `plzip`: each member's LZMA data is Homebrew's
# `xz --format=raw --lzma1=preset=6` (an 8 MiB dictionary, lc 3, lp 0, pb 2, the end marker), wrapped in lzip's header
# ("LZIP", version 1, the dictionary's size code) and trailer (CRC-32, data size, member size). Splitting at a fixed
# size is what plzip does. `xz --format=lzip -dc` decodes the result.
use strict;
use warnings;
use Compress::Zlib qw(crc32);
use File::Temp qw(tempfile);

my $member_bytes = $ARGV[0] // 0;
die "lzip-members: MEMBER_BYTES must be a number\n" unless $member_bytes =~ /^\d+$/;
binmode STDIN;
binmode STDOUT;
my $input = do { local $/; <STDIN> };
$member_bytes = length($input) || 1 if $member_bytes == 0;

# 8 MiB = 2^23: the size code's low 5 bits are the power of two, its high 3 bits a fraction to subtract (none).
my $dictionary_code = 23;

for (my $start = 0; $start < length($input) || $start == 0; $start += $member_bytes) {
    my $chunk = substr($input, $start, $member_bytes);
    my ($handle, $path) = tempfile(UNLINK => 1);
    binmode $handle;
    print {$handle} $chunk;
    close $handle or die "lzip-members: $!\n";
    open(my $xz, '-|', 'xz', '--format=raw', '--lzma1=preset=6', '-c', $path) or die "lzip-members: xz: $!\n";
    binmode $xz;
    my $lzma = do { local $/; <$xz> };
    close $xz or die "lzip-members: xz failed\n";
    my $member_size = 6 + length($lzma) + 20;
    print "LZIP", pack("C", 1), pack("C", $dictionary_code), $lzma,
        pack("V", crc32($chunk)), pack("Q<", length $chunk), pack("Q<", $member_size);
    last if length($input) == 0;
}
