#!/usr/bin/perl
# The sdk-shaped set's hard-link overlay: gives COUNT of the tree's files a second name somewhere else in the tree, and
# every sixth of them a third, chosen from the sorted list of files alone, so the same tree always gets the same links.
#
#     overlay.pl ROOT COUNT
#
# The files are ROOT's regular files (not symbolic links, not followed), sorted by their paths' bytes; of N, file
# i * floor(N / COUNT) gets the name `hardlink-II-NAME` in the directory of the file N/2 places on (wrapping), and for
# every sixth i, `hardlink-II-again-NAME` in the directory of the file N/3 places on. Prints the directories it added
# names to (relative to ROOT, `.` for ROOT itself), one a line, sorted: the caller sets their times back. ROOT must be
# inside the repository's TestData/ (the generator checks it); nothing outside ROOT is touched.
use strict;
use warnings;
use File::Find;
use File::Basename qw(basename dirname);

my ($root, $count) = @ARGV;
die "usage: overlay.pl ROOT COUNT\n" unless defined $count && $count =~ /^[1-9][0-9]*$/ && -d $root;
$root =~ s{/+$}{};

my @files;
find({ no_chdir => 1, wanted => sub {
    lstat($File::Find::name) or die "lstat $File::Find::name: $!\n";
    return unless -f _;
    push @files, substr($File::Find::name, length($root) + 1);
} }, $root);
@files = sort @files;
my $n = @files;
die "overlay.pl: $n files under $root, fewer than $count\n" if $n < $count;
my $step = int($n / $count);

my %directories;
sub add_name {
    my ($source, $beside, $name) = @_;
    my $directory = dirname($beside);
    die "overlay.pl: name too long: $name\n" if length($name) > 255;
    my $target = $directory eq '.' ? "$root/$name" : "$root/$directory/$name";
    die "overlay.pl: $target already exists\n" if -e $target || -l $target;
    link("$root/$source", $target) or die "link $root/$source $target: $!\n";
    $directories{$directory} = 1;
}
for my $i (0 .. $count - 1) {
    my $index = $i * $step;
    my $source = $files[$index];
    my $name = basename($source);
    add_name($source, $files[($index + int($n / 2)) % $n], sprintf('hardlink-%02d-%s', $i, $name));
    add_name($source, $files[($index + int($n / 3)) % $n], sprintf('hardlink-%02d-again-%s', $i, $name)) if $i % 6 == 5;
}
print "$_\n" for sort keys %directories;
