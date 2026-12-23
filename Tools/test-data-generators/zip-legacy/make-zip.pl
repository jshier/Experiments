#!/usr/bin/perl
# make-zip.pl ZIPWRITE OUTPUT.zip NAME METHOD FILE [NAME METHOD FILE]...: a ZIP archive with one entry a triple, each
# compressed by zipwrite. METHOD is `shrink`, `reduce1`..`reduce4`, or `implode-WINDOW-TREES` (WINDOW 4k or 8k, TREES 2
# or 3, the third coding literals). Times are fixed (2000-01-02 03:04:06, the DOS field), no extra fields.
use strict;
use warnings;
use Compress::Zlib qw(crc32);

my ($zipwrite, $output, @entries) = @ARGV;
die "usage: make-zip.pl ZIPWRITE OUTPUT.zip NAME METHOD FILE...\n" unless @entries && @entries % 3 == 0;
my $time = (3 << 11) | (4 << 5) | 3;
my $date = ((2000 - 1980) << 9) | (1 << 5) | 2;
my ($body, $directory, $count) = ('', '', 0);
while (my ($name, $method, $file) = splice @entries, 0, 3) {
    open my $in, '<:raw', $file or die "make-zip: $file: $!\n";
    my $data = do { local $/; <$in> };
    close $in;
    my ($number, $flags, @arguments) = (0, 0);
    if ($method eq 'shrink') {
        ($number, @arguments) = (1, 'shrink');
    } elsif ($method =~ /^reduce([1-4])$/) {
        ($number, @arguments) = (1 + $1, $method);
    } elsif ($method =~ /^implode-([48])k-([23])$/) {
        my ($large, $literal) = ($1 == 8 ? 1 : 0, $2 == 3 ? 1 : 0);
        ($number, $flags, @arguments) = (6, ($large << 1) | ($literal << 2), 'implode', $large, $literal);
    } else {
        die "make-zip: unknown method '$method'\n";
    }
    my $stream = do {
        my $child = open(my $pipe, '-|') // die "make-zip: fork: $!\n";
        if (!$child) {
            open STDIN, '<:raw', $file or die "make-zip: $file: $!\n";
            exec $zipwrite, @arguments or die "make-zip: $zipwrite: $!\n";
        }
        binmode $pipe;
        local $/;
        my $bytes = <$pipe> // '';
        close $pipe or die "make-zip: zipwrite @arguments failed on $file\n";
        $bytes;
    };
    my $offset = length $body;
    my @common = ($flags, $number, $time, $date, crc32($data), length($stream), length($data), length($name), 0);
    $body .= pack('V v v v v v V V V v v', 0x04034b50, 10, @common) . $name . $stream;
    $directory .= pack('V v v v v v v V V V v v v v v V V', 0x02014b50, 20, 10, @common, 0, 0, 0, 0, $offset) . $name;
    $count++;
}
open my $out, '>:raw', $output or die "make-zip: $output: $!\n";
print {$out} $body, $directory,
    pack('V v v v v V V v', 0x06054b50, 0, 0, $count, $count, length($directory), length($body), 0)
    or die "make-zip: $output: $!\n";
close $out or die "make-zip: $output: $!\n";
