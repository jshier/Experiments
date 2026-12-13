#!/usr/bin/perl
# Prints StuffIt13Tables.swift from XADMaster 1.10.8's XADStuffIt13Handle.m (argument 1; in TestData/stuffit-reference-sources'
# tarball):
#   perl BytesCompression/Generators/stuffit13-tables.pl XADStuffIt13Handle.m > BytesCompression/Sources/BytesCompression/StuffIt/StuffIt13Tables.swift
use strict; use warnings;
my %t; my ($name, @v);
open my $f, '<', $ARGV[0] or die;
while (<$f>) {
    if (/^static const int (\w+)\[(\d+)\]=/) { $name = $1; @v = (); next }
    if (defined $name && /^};/) { $t{$name} = [@v]; undef $name; next }
    push @v, /(0x[0-9a-fA-F]+|-?\d+)/g if defined $name;
}
sub arr { my ($indent, @x) = @_; my $out = ''; while (@x) { my @row = splice(@x, 0, 24); $out .= $indent . join(', ', @row) . ",\n" } $out }
print "// StuffIt method 13's fixed code sets and its meta code: format constants, generated (Perl) from XADMaster 1.10.8's\n";
print "// `XADStuffIt13Handle.m` (in `stuffit-reference-sources`; `BytesCompression/Generators/stuffit13-tables.pl`). Every set's\n";
print "// codes are complete; `StuffIt13DecoderTests` checks that, and the corpus's archives check the values.\n\n";
print "extension StuffIt13Decoder {\n";
print "    /// The fixed sets' code lengths, set by set: 321 first-code lengths, 321 second-code lengths, then the offset\n";
print "    /// code's (`fixedOffsetCounts` of them).\n";
print "    package static let fixedLengths: [UInt8] = [\n";
my @counts;
for my $s (1..5) {
    print "        // Set $s\n";
    for my $k ("FirstCodeLengths_$s", "SecondCodeLengths_$s", "OffsetCodeLengths_$s") { print arr('        ', @{$t{$k}}) }
    push @counts, scalar @{$t{"OffsetCodeLengths_$s"}};
}
print "    ]\n\n";
print "    /// Each fixed set's offset-code size.\n";
print "    package static let fixedOffsetCounts: [Int] = [" . join(', ', @counts) . "]\n\n";
my @codes = map { hex } @{$t{MetaCodes}};
print "    /// The meta code's 37 codes, read least significant bit first (bit 0 is the first bit of the stream), and their\n";
print "    /// lengths: not canonical.\n";
print "    package static let metaCodes: [UInt16] = [\n" . arr('        ', map { sprintf "0x%03X", $_ } @codes) . "    ]\n\n";
print "    package static let metaLengths: [UInt8] = [\n" . arr('        ', @{$t{MetaCodeLengths}}) . "    ]\n";
print "}\n";
