#!/usr/bin/perl
# Writes PPMd's inputs into a directory, the same on every machine (Perl's own generator, a fixed seed):
#     make-inputs.pl DIR
#   text.txt     200 KB of sentences from 4,000 made-up words, common ones more often, with numbers and lines
#   binary.bin   200 KB of 24-byte records: a tag, a counter, noise, and high bytes that change slowly, with runs of zeros
#   large.txt    9 MB of the same kind of text from 30,000 words: 7-Zip uses 256 MB of memory only for more than 8 MB
#   one.txt      a byte
#   tiny-0.txt … tiny-7.txt   5 KB of text each
use strict;
use warnings;

my $dir = shift or die "usage: make-inputs.pl DIR\n";
srand(20261229);

sub words {
    my ($count) = @_;
    my @syllables = qw(ka lo mi ter ran do ve sil un bre pha st ing er ou qui na the or ant el is go wen);
    return map { join '', map { $syllables[int rand @syllables] } 0 .. int rand 4 } 1 .. $count;
}

sub text {
    my ($size, @words) = @_;
    my $text = '';
    while (length $text < $size) {
        # Squared twice: the first words are common, the last rare.
        my @sentence = map { rand() < 0.02 ? int rand 100_000 : $words[int(@words * rand() ** 4)] } 0 .. 3 + int rand 15;
        $text .= ucfirst(join ' ', @sentence) . (rand() < 0.2 ? ".\n" : '. ');
    }
    return substr $text, 0, $size;
}

sub binary {
    my ($size) = @_;
    my ($binary, $counter, $slow) = ('', 0, 0xE0);
    while (length $binary < $size) {
        $slow = ($slow + 1) & 0xFF if rand() < 0.01;
        $binary .= pack 'a4 V v C C V x8', (qw(HEAD DATA TAIL))[int rand 3], $counter++, int rand 65536, $slow, 0xFF - $slow, int(rand() ** 6 * 2 ** 32);
        $binary .= "\0" x int rand 200 if rand() < 0.02;
    }
    return substr $binary, 0, $size;
}

my %files = (
    'text.txt' => text(200_000, words(4000)),
    'binary.bin' => binary(200_000),
    'large.txt' => text(9_000_000, words(30_000)),
    'one.txt' => 'x',
    map { ("tiny-$_.txt" => text(5000, words(300))) } 0 .. 7,
);
for my $name (sort keys %files) {
    open my $file, '>:raw', "$dir/$name" or die "$dir/$name: $!\n";
    print $file $files{$name};
    close $file or die "$dir/$name: $!\n";
}
