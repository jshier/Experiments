#!/usr/bin/perl
# reference.pl UNRAR ROOT MANIFEST PASSWORDS ARCHIVES_TSV FILES_TSV WORK
#
# What the reference unrar makes of every sample under ROOT (rar-samples), run from ROOT so paths are relative:
# for each archive in MANIFEST (every file but the .uu sources, ClamAV's XOR-obfuscated originals, junrar's corpus.zip,
# and rarfile's .exp dumps; volumes each on their own: unrar starts a new-style set at its first volume), once with no
# password (`-p-`) and once with each of its passwords in PASSWORDS, `unrar t` and `unrar lt`. Writes ARCHIVES_TSV (one
# row per archive and password: unrar t's exit status and its name, the listing's Details line, unrar's messages: its
# stderr's lines, then the lines on stdout that aren't test progress, each once) and
# FILES_TSV (one row per entry `unrar lt` lists for that volume, with the entry's `unrar t` result). Both have a header
# row; fields escape backslash, tab, CR, and newline as \\, \t, \r, \n. Runs unrar with `-cfg- -c- -idcdp -y`, no input,
# TZ=UTC and LC_ALL=en_US.UTF-8 (RAR 5 times are UTC, shown in local time; names print only in a UTF-8 locale), each run
# stopped after 120 s (exit "timeout"). WORK holds each run's output while it's read. The caller has checked the paths
# it writes (ARCHIVES_TSV, FILES_TSV, and WORK/stdout, WORK/stderr) with in_testdata.
use strict;
use warnings;

my ($unrar, $root, $manifest, $passwords, $archives_tsv, $files_tsv, $work) = @ARGV;
die "usage: reference.pl UNRAR ROOT MANIFEST PASSWORDS ARCHIVES_TSV FILES_TSV WORK\n" unless defined $work;
$ENV{TZ} = 'UTC';
$ENV{LC_ALL} = 'en_US.UTF-8';
my $limit = 120;
my %exit_names = (
    0 => 'ok', 1 => 'warning', 2 => 'fatal', 3 => 'crc', 4 => 'locked', 5 => 'write', 6 => 'open', 7 => 'usage',
    8 => 'memory', 9 => 'create', 10 => 'no-files', 11 => 'bad-password', 12 => 'read', 13 => 'bad-archive',
    14 => 'delete', 15 => 'user-limit', 255 => 'user-break',
);

my @archives;
open(my $m, '<', $manifest) or die "reference.pl: $manifest: $!\n";
<$m>;
while (<$m>) {
    chomp;
    my ($set, $file) = split /\t/;
    next if $set =~ /^(libarchive-test-uu|clamav-xor|junrar-corpus)$/ || $file =~ /\.exp$/;
    push @archives, "$set/$file";
}
close $m;
@archives = sort @archives;

my %passwords;
open(my $p, '<', $passwords) or die "reference.pl: $passwords: $!\n";
<$p>;
while (<$p>) {
    chomp;
    my ($archive, $password) = split /\t/, $_, 2;
    push @{ $passwords{$archive} }, $password;
}
close $p;
for my $archive (sort keys %passwords) {
    die "reference.pl: $archive is in $passwords but not a tested sample\n" unless grep { $_ eq $archive } @archives;
}

sub field { my $s = shift // ''; $s =~ s/\\/\\\\/g; $s =~ s/\t/\\t/g; $s =~ s/\r/\\r/g; $s =~ s/\n/\\n/g; $s }
sub row { join("\t", map { field($_) } @_) . "\n" }
sub slurp { my $f = shift; open(my $h, '<:raw', $f) or die "reference.pl: $f: $!\n"; local $/; my $s = <$h>; $s // '' }

# run(COMMAND...): (exit status or "timeout", stdout, stderr).
sub run {
    my @command = @_;
    my $pid = fork() // die "reference.pl: fork: $!\n";
    if ($pid == 0) {
        open(STDIN, '<', '/dev/null') or exit 127;
        open(STDOUT, '>', "$work/stdout") or exit 127;
        open(STDERR, '>', "$work/stderr") or exit 127;
        exec(@command) or exit 127;
    }
    my $timed_out = 0;
    local $SIG{ALRM} = sub { $timed_out = 1; kill 'KILL', $pid };
    alarm $limit;
    waitpid($pid, 0);
    my $status = $?;
    alarm 0;
    my $exit = $timed_out ? 'timeout' : ($status & 127) ? 'signal ' . ($status & 127) : $status >> 8;
    return ($exit, slurp("$work/stdout"), slurp("$work/stderr"));
}

open(my $at, '>', $archives_tsv) or die "reference.pl: $archives_tsv: $!\n";
open(my $ft, '>', $files_tsv) or die "reference.pl: $files_tsv: $!\n";
print $at row(qw(archive password exit verdict details messages));
print $ft row(qw(archive password name type size packed mtime attributes checksum host compression flags target test));
chdir $root or die "reference.pl: $root: $!\n";
for my $archive (@archives) {
    for my $password ('-', @{ $passwords{$archive} // [] }) {
        my @switches = ('-cfg-', '-c-', '-idcdp', '-y', $password eq '-' ? '-p-' : "-p$password", '--', $archive);

        # The listing of this volume: "Details:" after "Archive:", then a block of "Key: value" lines per entry.
        my (undef, $listing) = run($unrar, 'lt', @switches);
        my ($details, @entries, $entry) = ('');
        my $listed = 0;
        for my $line (split /\n/, $listing) {
            if ($line =~ /^Archive: /) { $listed = 1; next }
            next unless $listed;
            if ($line =~ /^Details: (.*)$/) { $details = $1; next }
            if ($line =~ /^\s+Name: (.*)$/) { push @entries, $entry = { Name => $1 }; next }
            if ($entry && $line =~ /^\s+([A-Za-z][A-Za-z0-9 -]*): (.*?)\s*$/) { $entry->{$1} //= $2 }
        }

        # The test: "Testing     NAME" (padded to 56) then " OK " or "   ? " (no checksum to check), or nothing when it
        # failed; a file split across volumes continues on "...         NAME" lines, its result on the last.
        my ($exit, $output, $errors) = run($unrar, 't', @switches);
        my @results;
        for my $line (split /\n/, $output) {
            next unless $line =~ /^(Testing {5}|\.{3} {9})(.*)$/;
            my ($prefix, $rest) = ($1, $2);
            my $kind = $prefix =~ /^T/ ? 'Testing' : '...';
            my $result = $rest =~ s/ +(OK|\?) *$// ? ($1 eq 'OK' ? 'ok' : 'unverified') : 'failed';
            $rest =~ s/ +$//;
            if ($kind eq 'Testing') {
                push @results, [$rest, $result];
            } else {
                my ($last) = grep { $_->[0] eq $rest } reverse @results;
                $last->[1] = $result if $last;
            }
        }
        # unrar's stderr, then what else it printed on stdout and not on stderr too (some refusals go only there: a
        # dictionary over its limit), each once.
        my @notes = grep { !/^(Testing {5}|\.{3} {9}|Testing archive |\s*(OK|\?)\s*$)/ } split /\n/, $output;
        my %said;
        my $messages = join(' | ', grep { /\S/ && !$said{$_}++ } map { s/\s+$//r } (split(/\n/, $errors), @notes));
        my $verdict = $exit =~ /^\d+$/ ? ($exit_names{$exit} // "exit-$exit") : $exit;
        print $at row($archive, $password, $exit, $verdict, $details, $messages);

        # The k-th entry named N in the listing gets the k-th "Testing N" result.
        my %taken;
        for my $e (@entries) {
            my $name = $e->{Name};
            my @same = grep { $_->[0] eq $name } @results;
            my $match = $same[$taken{$name}++ // 0];
            my ($sum) = map { "$_:$e->{$_}" } grep { /CRC32|BLAKE2/ } sort keys %$e;
            print $ft row($archive, $password, $name, @$e{'Type', 'Size', 'Packed size', 'mtime', 'Attributes'}, $sum,
                @$e{'Host OS', 'Compression', 'Flags', 'Target'}, $match ? $match->[1] : '-');
        }
    }
}
close $at or die "reference.pl: $archives_tsv: $!\n";
close $ft or die "reference.pl: $files_tsv: $!\n";
unlink "$work/stdout", "$work/stderr";
