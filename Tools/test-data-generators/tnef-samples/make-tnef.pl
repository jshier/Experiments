#!/usr/bin/perl
# make-tnef.pl OUTPUT_DIR: TNEF (winmail.dat) files written from Microsoft's [MS-OXTNEF] and [MS-OXCMSG], for what
# Apache POI's samples don't have. Each is OUTPUT_DIR/NAME.dat, and OUTPUT_DIR/intended/NAME/ holds the files it
# means to carry, under the names the specification gives them (UTF-8), for the ones meant to be read.
use strict;
use warnings;
use Encode qw(encode);

my ($out) = @ARGV;
die "usage: make-tnef.pl OUTPUT_DIR\n" unless defined $out;

sub bytes {
    my ($seed, $length) = @_;
    my $state = ($seed * 2654435761) % 4294967295 || 1;
    my @unit = map {
        $state ^= ($state << 13) & 0xffffffff;
        $state ^= $state >> 17;
        $state ^= ($state << 5) & 0xffffffff;
        $state & 255
    } 1 .. 4093;
    my $unit = pack 'C*', @unit;
    return substr($unit x (1 + $length / 4093), 0, $length);
}

# level, attribute (type and id), data, and the 16-bit sum of its bytes (wrong when `bad` says so).
sub attribute {
    my ($level, $id, $data, $bad) = @_;
    my $sum = unpack('%32C*', $data) & 0xffff;
    $sum = ($sum + 1) & 0xffff if $bad;
    return pack('C V V', $level, $id, length $data) . $data . pack('v', $sum);
}

sub pad4 { my ($data) = @_; return $data . "\0" x (-length($data) % 4) }

# MAPI properties: [type, id, value] each, with the leading count.
sub mapi {
    my @properties = @_;
    my $data = pack 'V', scalar @properties;
    for my $property (@properties) {
        my ($type, $id, $value) = @$property;
        $data .= pack 'v v', $type, $id;
        if ($type == 0x0003) { $data .= pack 'V', $value }
        elsif ($type == 0x001E || $type == 0x001F || $type == 0x0102) { $data .= pack('V V', 1, length $value) . pad4($value) }
        elsif ($type == 0x000D) { $data .= pack('V V', 1, length $value) . pad4($value) }
        else { die "make-tnef: property type $type\n" }
    }
    return $data;
}

sub date { return pack 'v7', 2001, 2, 3, 4, 5, 6, 6 }

sub unicode { return encode('UTF-16LE', $_[0] . "\0") }

# attachment(data => BYTES, title => 8-bit name, long => [type, encoded name], bad => 1, embedded => TNEF)
sub attachment {
    my (%a) = @_;
    my $out = attribute(2, 0x00069002, pack('v V v v V', $a{embedded} ? 2 : 1, 0xffffffff, 0, 0, 0));
    $out .= attribute(2, 0x00018010, "$a{title}\0") if defined $a{title};
    $out .= attribute(2, 0x0006800F, $a{data}, $a{bad}) if defined $a{data};
    $out .= attribute(2, 0x00038013, date());
    my @properties;
    push @properties, [$a{long}[0], 0x3707, $a{long}[1]] if $a{long};
    if ($a{embedded}) {
        push @properties, [0x0003, 0x3705, 5];
        # IID_IMessage, then the message as a TNEF stream of its own.
        push @properties, [0x000D, 0x3701, pack('H*', '0703020000000000c000000000000046') . $a{embedded}];
    } else {
        push @properties, [0x0003, 0x3705, 1];
    }
    $out .= attribute(2, 0x00069005, mapi(@properties));
    return $out;
}

sub message {
    my (%m) = @_;
    my $codepage = $m{codepage} // 1252;
    my $out = pack 'V v', 0x223E9F78, 0x0001;
    $out .= attribute(1, 0x00089006, pack('V', 0x00010000));
    $out .= attribute(1, 0x00069007, pack('V V', $codepage, 0));
    $out .= attribute(1, 0x00078008, "IPM.Microsoft Mail.Note\0");
    $out .= attribute(1, 0x00018004, "subject\0", $m{bad_subject});
    $out .= attribute(1, 0x00069003, mapi([0x0003, 0x3FDE, $codepage])) if $m{mapi_codepage};
    $out .= join '', map { attachment(%$_) } @{ $m{attachments} // [] };
    return $out;
}

mkdir "$out/intended" or die "make-tnef: $!\n";

sub write_file {
    my ($path, $data) = @_;
    open my $file, '>:raw', $path or die "make-tnef: $path: $!\n";
    print {$file} $data or die "make-tnef: $path: $!\n";
    close $file or die "make-tnef: $path: $!\n";
}

# NAME.dat of MESSAGE, and the files it means to carry: [name (characters), bytes].
sub sample {
    my ($name, $message, @files) = @_;
    write_file("$out/$name.dat", $message);
    return unless @files;
    mkdir "$out/intended/$name" or die "make-tnef: $!\n";
    write_file("$out/intended/$name/" . encode('UTF-8', $_->[0]), $_->[1]) for @files;
}

# One attachment named `name` in `codepage`, its 8-bit title and (with `wide`) its UTF-16 long name.
sub named {
    my ($sample, $codepage, $encoding, $name, $wide) = @_;
    my $data = bytes(length($sample) * 31, 5000);
    my $narrow = encode($encoding, $name);
    my %a = (data => $data, title => $narrow);
    $a{long} = $wide ? [0x001F, unicode($name)] : [0x001E, "$narrow\0"];
    sample($sample, message(codepage => $codepage, mapi_codepage => 1, attachments => [\%a]), [$name, $data]);
}

sample('one', message(attachments => [{ data => bytes(1, 1000), title => 'one.bin' }]), ['one.bin', bytes(1, 1000)]);
sample('no-attachments', message());
sample('empty-attachment', message(attachments => [{ data => '', title => 'empty.txt' }]), ['empty.txt', '']);
named('name-cp1252', 1252, 'cp1252', "caf\x{e9} \x{fc}ber.txt", 0);
named('name-cp932', 932, 'cp932', "\x{65e5}\x{672c}\x{8a9e}\x{306e}\x{30d5}\x{30a1}\x{30a4}\x{30eb}.txt", 0);
named('name-cp1251', 1251, 'cp1251', "\x{43f}\x{440}\x{438}\x{43c}\x{435}\x{440}.txt", 0);
named('name-utf8', 65001, 'UTF-8', "\x{3b1}\x{3b2}\x{3b3}.txt", 0);
named('name-utf16', 1252, 'cp1252', "\x{65e5}\x{672c} \x{e9}\x{2603}.txt", 1);
{
    # A long name beside a short one: the long one wins.
    my $data = bytes(5, 700);
    sample('long-and-short', message(attachments => [
        { data => $data, title => 'LONGNA~1.TXT', long => [0x001E, "a long attachment name.txt\0"] } ]),
        ['a long attachment name.txt', $data]);
}
{
    my $inner_data = bytes(6, 3000);
    my $inner = message(attachments => [{ data => $inner_data, title => 'inner.bin' }]);
    my $outer = bytes(7, 2000);
    write_file("$out/embedded.dat", message(attachments => [
        { data => $outer, title => 'outer.bin' }, { title => 'forwarded', embedded => $inner } ]));
}
write_file("$out/bad-checksum.dat", message(attachments => [{ data => bytes(8, 900), title => 'bad.bin', bad => 1 }]));
write_file("$out/bad-checksum-subject.dat",
    message(bad_subject => 1, attachments => [{ data => bytes(9, 900), title => 'fine.bin' }]));
{
    my @files = map { ["attachment-" . sprintf('%04d', $_) . ".bin", bytes(1000 + $_, 100 + $_ % 900)] } 1 .. 2000;
    sample('many', message(attachments => [map { +{ title => $_->[0], data => $_->[1] } } @files]), @files);
}
{
    my $data = bytes(10, 50 * 1024 * 1024);
    sample('big', message(attachments => [{ title => 'big.bin', data => $data }]), ['big.bin', $data]);
}
