#!/usr/bin/perl
# Encoders for the classic Mac formats, written from their specifications, for NativeMacEncodings' fixtures and
# benchmark inputs. No modules beyond Perl's own (MIME::Base64 for the 6-bit packing, Encode for Mac Roman).
#
#   perl macencode.pl fixtures OUT WORK      every fixture FixtureTests reads, into OUT (make-fixtures.sh runs this)
#   perl macencode.pl encode FORMAT IN OUT NAME   IN's bytes as the data fork of a file named NAME, in FORMAT:
#                                            macbinary, binhex, applesingle (benchmark inputs)
#
# Specifications:
# - MacBinary I (1985), II (1987, CRC-16 over bytes 0-123, secondary header), III (1996, `mBIN`, version 130).
# - BinHex 4.0 (Peter Lewis's binhex4.0_bits.txt): RLE with 0x90, a 64-character alphabet, CRC-16/XMODEM per part.
# - AppleSingle and AppleDouble (Apple, 1990: version 2; A/UX 1987: version 1).
use strict;
use warnings;
use Encode qw(decode encode);
use MIME::Base64 qw(encode_base64);
use Time::Local qw(timegm);

my $MAC_EPOCH = 2082844800;    # 1904-01-01 to 1970-01-01, in seconds
my $AS_EPOCH = 946684800;      # 2000-01-01 to 1970-01-01

# CRC-16/XMODEM (polynomial 0x1021, initial 0, no reflection): MacBinary II's header check and BinHex's.
sub crc16 {
    my ($bytes) = @_;
    my $crc = 0;
    for my $byte (unpack 'C*', $bytes) {
        $crc ^= $byte << 8;
        for (1 .. 8) {
            $crc = $crc & 0x8000 ? (($crc << 1) ^ 0x1021) & 0xFFFF : ($crc << 1) & 0xFFFF;
        }
    }
    return $crc;
}

sub pad128 { my ($bytes) = @_; my $rest = length($bytes) % 128; return $rest ? $bytes . ("\0" x (128 - $rest)) : $bytes; }

# A file: name (Mac Roman bytes), type, creator, Finder flags (16 bits), location, dates (Unix seconds), forks.
sub item {
    my (%f) = @_;
    return {
        name => $f{name}, type => $f{type} // 'TEXT', creator => $f{creator} // 'ttxt', flags => $f{flags} // 0x0100,
        v => $f{v} // 100, h => $f{h} // 200, created => $f{created}, modified => $f{modified},
        data => $f{data} // '', rsrc => $f{rsrc} // '', xflags => $f{xflags} // 0, comment => $f{comment} // '',
    };
}

# MacBinary: version 1, 2, or 3; `secondary` bytes of secondary header (II and III), padded to 128.
sub macbinary {
    my ($f, $version, %o) = @_;
    my $secondary = $o{secondary} // '';
    my $h = "\0" x 128;
    substr($h, 1, 1) = chr(length $f->{name});
    substr($h, 2, length $f->{name}) = $f->{name};
    substr($h, 65, 8) = $f->{type} . $f->{creator};
    substr($h, 73, 1) = chr($f->{flags} >> 8);
    substr($h, 75, 6) = pack 'nnn', $f->{v}, $f->{h}, 0;
    substr($h, 83, 8) = pack 'NN', length $f->{data}, length $f->{rsrc};
    substr($h, 91, 8) = pack 'NN', $f->{created} + $MAC_EPOCH, $f->{modified} + $MAC_EPOCH;
    if ($version >= 2) {
        substr($h, 99, 2) = pack 'n', length $f->{comment};
        substr($h, 101, 1) = chr($f->{flags} & 0xFF);
        substr($h, 116, 4) = pack 'N', 0;
        substr($h, 120, 2) = pack 'n', length $secondary;
        substr($h, 122, 2) = pack 'CC', $version == 3 ? 130 : 129, 129;
    }
    if ($version == 3) {
        substr($h, 102, 4) = 'mBIN';
        substr($h, 106, 1) = chr(0);
        substr($h, 107, 1) = chr($f->{xflags});
    }
    substr($h, 124, 2) = pack 'n', crc16(substr($h, 0, 124)) if $version >= 2;
    my $out = $h;
    $out .= pad128($secondary) if length $secondary;
    $out .= pad128($f->{data}) . pad128($f->{rsrc});
    $out .= $f->{comment} if $version >= 2 && length $f->{comment};
    return $out;
}

# BinHex 4.0's run-length encoding: a byte repeated 3 to 255 times is the byte, 0x90, the count; 0x90 itself is
# 0x90 0x00. The whole stream (header, forks, CRCs) is one run-length-encoded sequence.
sub rle90 {
    my ($bytes) = @_;
    my $out = '';
    while ($bytes =~ /\G((.)\2{0,254})/gs) {
        my ($run, $byte) = ($1, $2);
        my $literal = $byte eq "\x90" ? "\x90\x00" : $byte;
        $out .= length $run >= 3 ? $literal . "\x90" . chr(length $run) : $literal x length $run;
    }
    return $out;
}

# Bytes as BinHex's characters: 6 bits each, high bits first, the last group's missing bits zero (base64's packing,
# then its alphabet replaced).
sub binhex_characters {
    my ($bytes) = @_;
    my $text = encode_base64($bytes, '');
    $text =~ s/=+$//;
    $text =~ tr{A-Za-z0-9+/}{!"#\$%&'()*+,\-012345689\@ABCDEFGHIJKLMNPQRSTUVXYZ[`abcdefhijklmpqr};
    return $text;
}

# A BinHex 4.0 file: the banner line, then `:` the characters `:` in lines of 64, each ended with `eol`.
sub binhex {
    my ($f, %o) = @_;
    my $eol = $o{eol} // "\n";
    my $header = chr(length $f->{name}) . $f->{name} . "\0" . $f->{type} . $f->{creator} . pack('n', $f->{flags})
        . pack('NN', length $f->{data}, length $f->{rsrc});
    my $stream = $header . pack('n', crc16($header))
        . $f->{data} . pack('n', crc16($f->{data}))
        . $f->{rsrc} . pack('n', crc16($f->{rsrc}));
    my $text = ':' . binhex_characters(rle90($stream)) . ':';
    my $out = ($o{before} // '') . '(This file must be converted with BinHex 4.0)' . $eol;
    $out .= substr($text, 0, 64, '') . $eol while length $text > 64;
    return $out . $text . $eol . ($o{after} // '');
}

# AppleSingle (magic 0x00051600) or AppleDouble (0x00051607, no data fork), version 1 or 2.
sub applesingle {
    my ($f, %o) = @_;
    my $double = $o{double} // 0;
    my $version = $o{version} // 2;
    my @entries;
    push @entries, [3, $f->{name}];
    if ($version == 2) {
        # File dates: creation, modification, backup, access, seconds since 2000 (signed; unknown 0x80000000).
        push @entries, [8, pack('NNNN', ($f->{created} - $AS_EPOCH) & 0xFFFFFFFF, ($f->{modified} - $AS_EPOCH) & 0xFFFFFFFF,
            0x80000000, 0x80000000)];
    } else {
        # Version 1's Macintosh file info: creation, modification, backup (since 1904), attributes.
        push @entries, [7, pack('NNNN', $f->{created} + $MAC_EPOCH, $f->{modified} + $MAC_EPOCH, 0, 0)];
    }
    push @entries, [9, $f->{type} . $f->{creator} . pack('nnnn', $f->{flags}, $f->{v}, $f->{h}, 0) . ("\0" x 16)];
    # Macintosh file info: attributes (bit 0 locked, bit 1 protected). The specification makes it 4 bytes; Apple's
    # `applesingle encode` writes 8, and its decoder refuses 4 ("invalid AppleSingle Mac File info").
    push @entries, [10, "\0" x ($o{file_info} // 8)] if $version == 2;
    push @entries, [2, $f->{rsrc}] if length $f->{rsrc} || $double;
    push @entries, [1, $f->{data}] unless $double;
    my $filler = $version == 1 ? 'Macintosh       ' : "\0" x 16;
    my $out = pack('NN', $double ? 0x00051607 : 0x00051600, $version == 1 ? 0x00010000 : 0x00020000) . $filler
        . pack('n', scalar @entries);
    my $offset = length($out) + 12 * @entries;
    my $body = '';
    for my $entry (@entries) {
        $out .= pack 'NNN', $entry->[0], $offset + length $body, length $entry->[1];
        $body .= $entry->[1];
    }
    return $out . $body;
}

# A small resource fork in the Resource Manager's layout: a 256-byte header (data and map offsets and lengths,
# then reserved bytes), each resource's data with its length first, then the map (the header's copy, attributes,
# the type list, references, names).
sub resource_fork {
    my @resources = (['TEXT', 128, "Hello from the resource fork.\r"], ['STR ', 129, "\x0BNative Mac!"]);
    my ($data, @offsets) = ('');
    for my $r (@resources) {
        push @offsets, length $data;
        $data .= pack('N', length $r->[2]) . $r->[2];
    }
    my $types = @resources;
    my $type_list = pack('n', $types - 1);
    my $refs = '';
    my $ref_start = 2 + 8 * $types;
    for my $i (0 .. $#resources) {
        $type_list .= $resources[$i][0] . pack('nn', 0, $ref_start + length $refs);
        $refs .= pack('nnNN', $resources[$i][1], 0xFFFF, $offsets[$i] & 0xFFFFFF, 0);
    }
    my $map_body = $type_list . $refs;
    my $map_length = 28 + length $map_body;
    my $data_offset = 256;
    my $map_offset = $data_offset + length $data;
    my $header = pack('NNNN', $data_offset, $map_offset, length $data, $map_length);
    my $map = $header . pack('Nnnnn', 0, 0, 0, 28, $map_length) . $map_body;
    return $header . ("\0" x 240) . $data . $map;
}

sub write_file {
    my ($path, $bytes) = @_;
    open my $fh, '>:raw', $path or die "$path: $!";
    print {$fh} $bytes;
    close $fh or die "$path: $!";
}

sub read_file {
    my ($path) = @_;
    open my $fh, '<:raw', $path or die "$path: $!";
    local $/;
    my $bytes = <$fh>;
    close $fh;
    return $bytes // '';
}

# Deterministic text with runs: lines of words from a fixed LCG, a run of 300 'A's, 0x90 bytes alone, doubled, and
# in a run, and zeros, so BinHex's RLE meets every case.
sub sample_data {
    my ($lines) = @_;
    my $state = 12345;
    my @words = qw(apple banana cherry resource fork finder creator type binhex macbinary single double uuencode);
    my $text = '';
    for my $line (1 .. $lines) {
        my @line;
        for (1 .. 9) {
            $state = ($state * 1103515245 + 12345) % 2147483648;
            push @line, $words[$state % @words];
        }
        $text .= join(' ', @line) . "\n";
    }
    return $text . ('A' x 300) . "\x90" . "x\x90\x90y" . ("\x90" x 7) . ("\0" x 20) . "end\n";
}

sub fixtures {
    my ($out, $work) = @_;
    my $created = timegm(6, 5, 4, 3, 1, 2001);       # 2001-02-03 04:05:06 UTC
    my $modified = timegm(15, 14, 13, 12, 10, 2010); # 2010-11-12 13:14:15 UTC
    my $name = encode('MacRoman', "Read Me caf\x{e9} \x{2022}");
    my $data = sample_data(80);
    my $rsrc = resource_fork();
    my %base = (name => $name, created => $created, modified => $modified, data => $data, rsrc => $rsrc);
    my $full = item(%base);

    write_file("$out/macbinary1.bin", macbinary($full, 1));
    write_file("$out/macbinary2.bin", macbinary($full, 2));
    write_file("$out/macbinary3.bin", macbinary(item(%base, xflags => 0), 3));
    write_file("$out/macbinary2-comment.bin",
        macbinary(item(%base, comment => 'A Get Info comment.'), 2, secondary => "secondary header bytes"));
    write_file("$out/macbinary-data-only.bin", macbinary(item(%base, rsrc => ''), 2));
    write_file("$out/macbinary-rsrc-only.bin", macbinary(item(%base, data => ''), 2));
    write_file("$out/macbinary-slash.bin", macbinary(item(%base, name => 'a/b c'), 2));
    write_file("$out/macbinary-empty.bin", macbinary(item(%base, data => '', rsrc => ''), 2));

    my $junk = "From: someone\@example.com\nSubject: a file\n\n";
    write_file("$out/binhex.hqx", binhex($full, before => $junk));
    write_file("$out/binhex-crlf.hqx", binhex($full, eol => "\r\n"));
    write_file("$out/binhex-cr.hqx", binhex($full, eol => "\r"));
    write_file("$out/binhex-data-only.hqx", binhex(item(%base, rsrc => '')));
    write_file("$out/binhex-empty.hqx", binhex(item(%base, data => '', rsrc => '')));
    write_file("$out/binhex-slash.hqx", binhex(item(%base, name => 'a/b c', rsrc => '')));
    # Runs of every length around RLE's limit, and of 0x90, crossing into the CRC.
    my $runs = join '', map { (chr($_ % 251) x $_) . "\x90" x ($_ % 5) } 1 .. 300;
    write_file("$out/binhex-runs.hqx", binhex(item(%base, data => $runs . ("\0" x 600), rsrc => '')));

    write_file("$out/applesingle2.as", applesingle($full));
    write_file("$out/applesingle2-spec.as", applesingle($full, file_info => 4));
    write_file("$out/applesingle1.as", applesingle($full, version => 1));
    write_file("$out/applesingle-data-only.as", applesingle(item(%base, rsrc => '')));
    write_file("$out/appledouble2", applesingle($full, double => 1));

    # uuencode and `uuencode -m` (base64), from macOS's own tool: a file with mode 0640, its contents the sample's.
    write_file("$work/sample.txt", $data);
    chmod 0640, "$work/sample.txt" or die "chmod: $!";
    write_file("$out/sample.uu", scalar `cd '$work' && /usr/bin/uuencode sample.txt 'Read Me.txt'`);
    write_file("$out/sample-base64.uu", scalar `cd '$work' && /usr/bin/uuencode -m sample.txt 'Read Me.txt'`);
    write_file("$work/tool.sh", "#!/bin/sh\necho hi\n");
    chmod 0755, "$work/tool.sh" or die "chmod: $!";
    my $tool = `cd '$work' && /usr/bin/uuencode tool.sh tool.sh`;
    my $empty = '';
    write_file("$work/empty", '');
    $empty = `cd '$work' && /usr/bin/uuencode empty empty.txt`;
    # Several files in one input, with junk lines before, between, and after (as uudecode decodes them: each file
    # after the last's `end`); then the same after a line starting `begin` that isn't a header, which uudecode
    # refuses ("unable to parse file mode") and NativeMacEncodings skips.
    write_file("$out/tool.uu", $tool);
    write_file("$out/empty.uu", $empty);
    my $several = "Some mail text.\n" . read_file("$out/sample.uu") . "-- \nmore text\n" . $tool
        . read_file("$out/sample-base64.uu") =~ s/Read Me\.txt/second.txt/r . $empty . "trailing text\n";
    write_file("$out/multi.uu", $several);
    write_file("$out/multi-junk-begin.uu", "begin is not a header here\n" . $several);
    (my $crlf = read_file("$out/sample.uu")) =~ s/\n/\r\n/g;
    write_file("$out/sample-crlf.uu", $crlf);
    (my $cr = read_file("$out/sample-base64.uu")) =~ s/\n/\r/g;
    write_file("$out/sample-base64-cr.uu", $cr);
}

return 1 if caller;    # `require`d by a probe for its encoders
my $command = shift // '';
if ($command eq 'fixtures') {
    my ($out, $work) = @ARGV;
    fixtures($out, $work);
} elsif ($command eq 'encode') {
    my ($format, $in, $out, $name) = @ARGV;
    my $created = timegm(6, 5, 4, 3, 1, 2001);
    my $f = item(name => encode('MacRoman', decode('UTF-8', $name)), created => $created, modified => $created, data => read_file($in),
        rsrc => resource_fork());
    my %encoders = (macbinary => sub { macbinary($f, 3) }, binhex => sub { binhex($f) }, applesingle => sub { applesingle($f) });
    my $encoder = $encoders{$format} or die "unknown format: $format\n";
    write_file($out, $encoder->());
} else {
    die "usage: macencode.pl fixtures OUT WORK | encode macbinary|binhex|applesingle IN OUT NAME\n";
}
