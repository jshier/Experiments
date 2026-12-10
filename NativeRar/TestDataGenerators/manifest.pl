#!/usr/bin/perl
# Prints a manifest of the tree at ROOT, one line per item, sorted by path (bytes), tab-separated:
#   path  type (f, d, l)  mode (octal, permissions and special bits)  size  mtime (seconds, 6 decimals)  SHA-256 or link target
# The root itself isn't listed. Links aren't followed. The tests read the same fields from their own extraction.
# Files and directories it can't read are made readable after their mode is recorded (the tree is a scratch copy).
# (Native7z's Tests/Native7zTests/Fixtures/manifest.pl, with that.)
# Usage: manifest.pl ROOT
use strict;
use warnings;
use Digest::SHA;
use Time::HiRes ();

my $root = shift or die "usage: manifest.pl ROOT\n";
my @lines;
sub walk {
    my ($relative) = @_;
    my $path = $relative eq '' ? $root : "$root/$relative";
    if ($relative ne '') {
        my @stat = Time::HiRes::lstat($path) or die "lstat $path: $!\n";
        my ($mode, $size, $mtime) = ($stat[2], $stat[7], $stat[9]);
        my ($type, $detail);
        if (-l _) {
            $type = 'l';
            $detail = readlink($path) // die "readlink $path: $!\n";
        } elsif (-d _) {
            $type = 'd';
            $detail = '-';
            $size = 0;
        } else {
            $type = 'f';
            chmod(($mode & 07777) | 0400, $path) unless -r $path;
            $detail = Digest::SHA->new(256)->addfile($path, 'b')->hexdigest;
        }
        push @lines, join("\t", $relative, $type, sprintf('%04o', $mode & 07777), $size, sprintf('%.6f', $mtime), $detail);
    }
    return if $relative ne '' && (-l $path || !-d $path);
    chmod(((stat($path))[2] & 07777) | 0700, $path) unless -r $path && -x $path;
    opendir(my $directory, $path) or die "can't list $path: $!\n";
    my @names = sort grep { $_ ne '.' && $_ ne '..' } readdir($directory);
    closedir($directory);
    walk($relative eq '' ? $_ : "$relative/$_") for @names;
}
walk('');
print "$_\n" for sort @lines;
