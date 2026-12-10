#!/usr/bin/perl
# derive.pl c-array FILE.c TEST: prints the first `static const uint8_t|unsigned char NAME[] = { … };` byte array inside
#   DEFINE_TEST(TEST) { … } of a libarchive test source (the archives its tests embed).
# derive.pl xor160 KEYFILE FILE.xor: prints FILE.xor XORed with the repeating key in ClamAV's xor_testfile.py (the
#   `xor_key = b'\` … `'` lines, joined).
# The output goes to stdout: the caller has checked where it writes.
use strict;
use warnings;

sub slurp { my $f = shift; open(my $h, '<:raw', $f) or die "derive.pl: $f: $!\n"; local $/; <$h> }
binmode STDOUT;
my $mode = shift // '';
if ($mode eq 'c-array') {
    my ($file, $test) = @ARGV;
    my $source = slurp($file);
    $source =~ /DEFINE_TEST\(\Q$test\E\)\s*\{(.*?)\n\}/s or die "derive.pl: no DEFINE_TEST($test) in $file\n";
    my $body = $1;
    $body =~ /static const (?:uint8_t|unsigned char) \w+\[\]\s*=\s*\{(.*?)\};/s or die "derive.pl: no byte array in $test\n";
    my $array = $1;
    $array =~ s{/\*.*?\*/}{}gs;
    $array =~ s{//[^\n]*}{}g;
    my @bytes;
    my %escapes = ('0' => 0, 'n' => 10, '\\' => 92, "'" => 39);
    for my $token (split /,/, $array) {
        $token =~ s/^\s+|\s+$//g;
        next if $token eq '';
        if ($token =~ /^0x([0-9a-fA-F]+)$/) { push @bytes, hex $1 }
        elsif ($token =~ /^'(.)'$/) { push @bytes, ord $1 }
        elsif ($token =~ /^'\\x([0-9a-fA-F]+)'$/) { push @bytes, hex $1 }
        elsif ($token =~ /^'\\(0|n|\\|')'$/) { push @bytes, $escapes{$1} }
        elsif ($token =~ /^\d+$/) { push @bytes, $token }
        else { die "derive.pl: unexpected token [$token] in $test\n" }
    }
    print pack('C*', @bytes);
} elsif ($mode eq 'xor160') {
    my ($keyfile, $file) = @ARGV;
    slurp($keyfile) =~ /^xor_key = b'\\\n(.*?)^'/ms or die "derive.pl: no xor_key in $keyfile\n";
    (my $key = $1) =~ s/\\\n//g;
    die "derive.pl: the key in $keyfile is " . length($key) . " bytes, not 160\n" unless length($key) == 160;
    my $data = slurp($file);
    my $stream = substr($key x (int(length($data) / 160) + 1), 0, length $data);
    print $data ^ $stream;
} else {
    die "usage: derive.pl c-array FILE.c TEST | xor160 KEYFILE FILE.xor\n";
}
