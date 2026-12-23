#!/usr/bin/perl
# make-data.pl KIND BYTES SEED OUTPUT: a file of exactly BYTES bytes from a fixed seed. `text`: words drawn with a
# skewed distribution, lines and paragraphs. `binary`: records, runs, repeats of earlier bytes, and noise, with every
# byte value and many 0x90 bytes (Reduce's escape).
use strict;
use warnings;

my ($kind, $size, $seed, $path) = @ARGV;
die "usage: make-data.pl text|binary BYTES SEED OUTPUT\n" unless defined $path;
my $state = $seed & 0xffffffff || 1;
# xorshift32: the same numbers from any Perl.
sub next_number {
    $state ^= ($state << 13) & 0xffffffff;
    $state ^= $state >> 17;
    $state ^= ($state << 5) & 0xffffffff;
    return $state;
}
sub below { return next_number() % $_[0] }

open my $out, '>:raw', $path or die "make-data: $path: $!\n";
my $made = '';
my $written = 0;
if ($kind eq 'text') {
    my @letters = split //, 'eeeeetttaaaooiinnsshhrrdlcumwfgypbvkjxqz';
    my @words = map { join '', map { $letters[below(scalar @letters)] } 1 .. 1 + below(9) } 1 .. 4000;
    while (length($made) < $size) {
        my $rank = below(below(below(4000) + 1) + 1);
        $made .= $words[$rank];
        my $end = below(100);
        $made .= $end < 2 ? ".\n\n" : $end < 9 ? ",\n" : $end < 14 ? '. ' : ' ';
    }
} elsif ($kind eq 'binary') {
    while (length($made) < $size) {
        my $choice = below(100);
        if ($choice < 30) {
            $made .= pack 'N n n C', length($made), below(16), below(1000), 0x90 for 1 .. 1 + below(40);
        } elsif ($choice < 45) {
            $made .= chr(below(2) ? 0 : below(256)) x (1 + below(600));
        } elsif ($choice < 75 && length($made) > 16) {
            my $back = 1 + below(length($made) < 9000 ? length($made) : 9000);
            my $count = 3 + below(120);
            $count = $back if $count > $back;
            $made .= substr($made, length($made) - $back, $count);
        } else {
            $made .= pack 'C*', map { below(256) } 1 .. 1 + below(200);
        }
    }
} else {
    die "make-data: unknown kind '$kind'\n";
}
print {$out} substr($made, 0, $size) or die "make-data: $path: $!\n";
close $out or die "make-data: $path: $!\n";
