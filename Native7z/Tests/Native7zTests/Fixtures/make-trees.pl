#!/usr/bin/perl
# Writes the source trees the 7z fixtures are made from, deterministically (a fixed xorshift seed, fixed times),
# into WORK: sample/ (every kind of item), exe/ (code for the branch filters), many/ (small files, for the bulk
# tests), sizes/ (0 to 34 bytes, and around 4 and 64 KiB). Usage: make-trees.pl WORK
use strict;
use warnings;
use File::Path qw(make_path);

my $work = shift or die "usage: make-trees.pl WORK\n";
chdir $work or die "can't enter $work: $!\n";

# xorshift32, seeded: the same bytes on every run and machine (32-bit values, so Perl's unsigned integers never
# overflow into floating point).
my $state = 0x9E3779B9;
sub next_random {
    $state ^= ($state << 13) & 0xFFFFFFFF;
    $state ^= $state >> 17;
    $state ^= ($state << 5) & 0xFFFFFFFF;
    return $state;
}
sub random_bytes {
    my ($count) = @_;
    my @words;
    for (1 .. int(($count + 3) / 4)) { push @words, next_random(); }
    return substr(pack('V*', @words), 0, $count);
}
my @words = qw(archive folder coder stream header solid block lzma range decoder entry file directory link
    seven zip mode time attribute password filter branch delta copy deflate bzip ppmd model context order);
sub text {
    my ($count) = @_;
    my $text = '';
    my $line = 0;
    while (length($text) < $count) {
        $text .= sprintf("%06d ", $line++);
        for (1 .. 12) { $text .= $words[next_random() % @words] . ' '; }
        $text .= "\n";
    }
    return substr($text, 0, $count);
}
sub write_file {
    my ($path, $bytes, $mode) = @_;
    open(my $file, '>:raw', $path) or die "can't write $path: $!\n";
    print $file $bytes;
    close($file) or die "can't close $path: $!\n";
    chmod($mode // 0644, $path) or die "can't chmod $path: $!\n";
}

# A fixed time for everything, then a few others.
my $time = 1700000000;    # 2023-11-14T22:13:20Z

make_path('sample/text', 'sample/binary', 'sample/emptydir', 'sample/modes', 'sample/links', 'sample/unicode', 'sample/odd-names');
write_file('sample/text/hello.txt', "Hello, 7z!\n");
write_file('sample/text/lorem.txt', text(100_000));
write_file('sample/text/odd.txt', text(3 * 1024 * 1024 + 17));
write_file('sample/binary/random.bin', random_bytes(1024 * 1024 + 13));
write_file('sample/binary/zeros.bin', "\0" x (256 * 1024));
write_file('sample/empty.txt', '');
write_file('sample/modes/exec.sh', "#!/bin/sh\necho hello\n", 0755);
write_file('sample/modes/private.txt', "private\n", 0600);
write_file('sample/modes/readonly.txt', "read only\n", 0444);
write_file('sample/modes/group.txt', "group writable\n", 0664);
make_path('sample/modes/private-dir');
write_file('sample/modes/private-dir/inside.txt', "inside\n");
write_file('sample/links/target.txt', "target\n");
symlink('target.txt', 'sample/links/file-link') or die "symlink: $!\n";
symlink('../text', 'sample/links/dir-link') or die "symlink: $!\n";
symlink('nowhere.txt', 'sample/links/dangling') or die "symlink: $!\n";
write_file("sample/unicode/caf\x{c3}\x{a9}.txt", "composed\n");
write_file("sample/unicode/cafe\x{cc}\x{81}-decomposed.txt", "decomposed\n");
write_file("sample/unicode/\x{e6}\x{97}\x{a5}\x{e6}\x{9c}\x{ac}\x{e8}\x{aa}\x{9e}.txt", "nihongo\n");
write_file("sample/unicode/emoji-\x{f0}\x{9f}\x{98}\x{80}.txt", "emoji\n");
write_file('sample/odd-names/back\\slash.txt', "backslash\n");
write_file('sample/odd-names/space name.txt', "space\n");
write_file('sample/odd-names/.hidden', "hidden\n");
my $deep = 'sample/deep';
for my $level (1 .. 40) { $deep .= "/d$level"; }
make_path($deep);
write_file("$deep/leaf.txt", "deep\n");

# Code for the branch filters: real x86-64 and ARM64 (macOS's ls, both slices), and random bytes, in which every
# converter's patterns occur.
make_path('exe');
open(my $ls, '<:raw', '/bin/ls') or die "can't read /bin/ls: $!\n";
my $code = do { local $/; <$ls> };
close($ls);
write_file('exe/ls', $code, 0755);
write_file('exe/random.bin', random_bytes(512 * 1024 + 3));
write_file('exe/text.txt', text(64 * 1024));

# A small tree, for the sweeps over every cut and every byte of an archive.
make_path('small/dir');
write_file('small/hello.txt', "Hello, 7z!\n" x 20);
write_file('small/dir/data.bin', random_bytes(700));
write_file('small/empty', '');
symlink('hello.txt', 'small/link') or die "symlink: $!\n";

# Files of every size around AES's blocks and the decoders' buffers.
make_path('sizes');
for my $size (0 .. 34, 4095 .. 4097, 65535 .. 65537) { write_file(sprintf('sizes/%05d.bin', $size), $size % 2 ? random_bytes($size) : text($size)); }

# The benchmarks' trees: 1,000 and 4,000 files of 1–3 KB, so mallocs per entry show as the difference between them.
for my $count (1000, 4000) {
    for my $file (0 .. $count - 1) {
        my $directory = sprintf('bench%d/d%02d', $count, $file % 40);
        make_path($directory);
        write_file("$directory/f$file.txt", text(1024 + next_random() % 2048));
    }
}

# Many small files (the bulk tests).
for my $directory (0 .. 29) {
    make_path("many/dir$directory");
    for my $file (0 .. 99) {
        write_file("many/dir$directory/file$file.txt", text(64 + next_random() % 4000));
    }
}

# Instructions of every branch converter's, close together: several of the least blocks 7-Zip cuts (1 MiB), so that filters
# go over blocks' ends in every state.
{
    my @instructions = (
        sub { chr(0xE8 + next_random() % 2) . random_bytes(3) . (next_random() % 2 ? "\0" : "\xFF") },    # x86's call, jump
        sub { random_bytes(3) . "\xEB" },                                                                  # ARM's BL
        sub { my $r = random_bytes(4); substr($r, 1, 1) = chr(0xF0 + next_random() % 8); substr($r, 3, 1) = chr(0xF8 + next_random() % 8); $r },
        sub { random_bytes(3) . chr(0x94 + next_random() % 4) },                                          # ARM64's BL
        sub { pack('V', 0x90000000 | (next_random() % 0x4000) << 5) },                                     # ARM64's ADRP
        sub { "\x48" . random_bytes(2) . chr(1 | (next_random() % 64) << 2) },                             # PowerPC's bl
        sub { "\x40" . chr(next_random() % 0x40) . random_bytes(2) },                                      # SPARC's call
        sub { "\xEF" . random_bytes(3) },                                                                  # RISC-V's JAL
        sub { "\x97" . random_bytes(3) . "\xE7\x80" . random_bytes(2) },                                   # RISC-V's AUIPC, JALR
        sub { chr(0x10 + next_random() % 16) . random_bytes(15) },                                         # IA-64's branch bundles
        sub { random_bytes(1 + next_random() % 7) },
        sub { substr("the quick brown fox jumps over the lazy dog, again and again", 0, 4 * (1 + next_random() % 15)) },
    );
    my $dense = '';
    $dense .= $instructions[next_random() % @instructions]->() while length($dense) < 4_600_001;
    make_path('dense');
    write_file('dense/dense.bin', $dense);
    write_file('dense/end.bin', substr($dense, 0, 70_003));
}

# Times: everything at `$time`, a few files at others (and before 1970), then directories, deepest first.
my @items;
sub walk {
    my ($path) = @_;
    push @items, $path;
    return if -l $path || !-d $path;
    opendir(my $directory, $path) or die "can't list $path: $!\n";
    my @names = sort grep { $_ ne '.' && $_ ne '..' } readdir($directory);
    closedir($directory);
    walk("$path/$_") for @names;
}
walk($_) for ('sample', 'exe', 'many', 'small', 'sizes', 'dense', 'bench1000', 'bench4000');
for my $item (reverse @items) {
    if (-l $item) {
        system('/usr/bin/touch', '-h', '-t', '202311142213.20', $item) == 0 or die "touch -h $item\n";
    } else {
        utime($time, $time, $item) or die "utime $item: $!\n";
    }
}
utime(946684800, 946684800, 'sample/text/hello.txt') or die;      # 2000-01-01
utime(4102444800, 4102444800, 'sample/text/lorem.txt') or die;    # 2100-01-01
utime(-86400, -86400, 'sample/modes/group.txt') or die;           # 1969-12-31
utime($time, $time, 'sample/text') or die;
utime($time, $time, 'sample/modes') or die;
# Read-only directories last (their contents' times are set).
chmod(0700, 'sample/modes/private-dir') or die;
chmod(0555, 'sample/emptydir') or die;
