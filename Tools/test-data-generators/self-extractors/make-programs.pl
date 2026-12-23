#!/usr/bin/perl
# make-programs.pl OUTPUT: a small static x86-64 ELF executable (it exits 0), with a program header, a .text and a
# .shstrtab section, and the section headers last, so the program's end is where its headers say it is.
use strict;
use warnings;

my ($out) = @ARGV;
die "usage: make-programs.pl OUTPUT\n" unless defined $out;
my $code = "\x31\xff\xb8\x3c\x00\x00\x00\x0f\x05";    # xor edi, edi; mov eax, 60; syscall
my $names = "\0.text\0.shstrtab\0";
my $code_at = 64 + 56;
my $names_at = $code_at + length $code;
my $sections_at = ($names_at + length($names) + 7) & ~7;
my $base = 0x400000;
my $header = "\x7fELF\x02\x01\x01" . "\0" x 9
    . pack('v v V Q< Q< Q< V v v v v v v', 2, 62, 1, $base + $code_at, 64, $sections_at, 0, 64, 56, 1, 64, 3, 2);
my $program = pack 'V V Q< Q< Q< Q< Q< Q<', 1, 5, 0, $base, $base, $code_at + length($code), $code_at + length($code), 4096;
my $section = sub { pack 'V V Q< Q< Q< Q< V V Q< Q<', @_ };
my $file = $header . $program . $code . $names;
$file .= "\0" x ($sections_at - length $file);
$file .= $section->(0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    . $section->(1, 1, 6, $base + $code_at, $code_at, length $code, 0, 0, 16, 0)
    . $section->(7, 3, 0, 0, $names_at, length $names, 0, 0, 1, 0);
open my $handle, '>:raw', $out or die "make-programs: $out: $!\n";
print {$handle} $file or die "make-programs: $out: $!\n";
close $handle or die "make-programs: $out: $!\n";
chmod 0755, $out;
