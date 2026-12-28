#!/usr/bin/env perl

=encoding utf8

=head1 NAME

sniff_summary.pl - the analyzer CLI of the Ynison sniffer logs

=head1 SYNOPSIS

    perl sniff_summary.pl [--type TYPE] [--device ID] [--last N] [--json] FILE|DIR...

Directories expand to their *.jsonl files by name (rotated .gz are skipped).
--last N prints the last N frame records pretty-printed, --json prints the
summary as one JSON object.

=cut

use strict;
use warnings;

use FindBin qw($RealBin);
use lib $RealBin;
use lib "$RealBin/lib";

use Getopt::Long qw(GetOptions);
use JSON::XS::VersionOneAndTwo ();

use SniffSummary;

my ($type, $device, $last, $json);
GetOptions('type=s' => \$type, 'device=s' => \$device, 'last=i' => \$last, 'json' => \$json)
    or die "usage: sniff_summary.pl [--type T] [--device ID] [--last N] [--json] FILE|DIR...\n";
die "usage: sniff_summary.pl FILE|DIR...\n" unless @ARGV;

my @files = map { -d $_ ? glob("$_/events-*.jsonl") : ($_) } @ARGV;
@files = sort @files;
die "no log files found\n" unless @files;

my $s = SniffSummary::summarize(\@files, type => $type, device => $device);

if ($json) {
    print JSON::XS::VersionOneAndTwo::encode_json($s), "\n";
    exit 0;
}

if ($last) {
    my @frames;
    for my $file (@files) {
        open my $fh, '<', $file or next;
        while (my $line = <$fh>) {
            my $rec = eval { JSON::XS::VersionOneAndTwo::decode_json($line) };
            push @frames, $line if $rec && ($rec->{kind} // '') eq 'frame';
        }
    }
    my @tail = @frames > $last ? @frames[-$last .. -1] : @frames;
    print join('', map { pretty($_) } @tail);
    exit 0;
}

print "logs: @files\n\n";
print SniffSummary::format_text($s);

sub pretty {
    my ($line) = @_;
    my $rec = JSON::XS::VersionOneAndTwo::decode_json($line);
    return JSON::XS::VersionOneAndTwo::encode_json($rec), "\n";
}

1;
