package SniffSummary;

=encoding utf8

=head1 NAME

SniffSummary - the analyzer of sniffer JSONL logs

=head1 DESCRIPTION

Reads events-*.jsonl files and builds the study summary: frame counts by
type (in/out split), the device table (device ids harvested from the frames'
device_id keys plus titles from device.info), and the session timeline (the
event records in ts order). Filters: a frame type, a device id. Pure data
in, pure summary out; formatting is a separate function.

=cut

use strict;
use warnings;

use JSON::XS::VersionOneAndTwo ();

sub summarize {
    my ($files, %o) = @_;
    my $s = { frames_by_type => {}, devices => {}, timeline => [],
              frame_count => 0, event_count => 0 };
    for my $file (@$files) {
        open my $fh, '<', $file or die "SniffSummary: $file: $!";
        while (my $line = <$fh>) {
            my $rec = eval { JSON::XS::VersionOneAndTwo::decode_json($line) };
            next unless ref $rec eq 'HASH';
            if (($rec->{kind} // '') eq 'frame') {
                next if $o{type} && ($rec->{type} // '') ne $o{type};
                if ($o{device} && !frame_mentions($rec->{frame}, $o{device})) { next }
                $s->{frame_count}++;
                my $d = $rec->{dir} eq 'out' ? 'out' : 'in';
                $s->{frames_by_type}{ $rec->{type} // 'other' }{$d}++;
                collect_devices($rec->{frame}, $rec->{ts}, $s->{devices});
            }
            elsif (($rec->{kind} // '') eq 'event') {
                next if $o{type} || $o{device};   # filters narrow to frames
                $s->{event_count}++;
                push @{ $s->{timeline} }, {
                    ts => $rec->{ts}, event => $rec->{event},
                    ($rec->{detail} ? (detail => $rec->{detail}) : ()),
                };
            }
        }
    }
    return $s;
}

sub frame_mentions {
    my ($node, $id) = @_;
    return 0 unless ref $node;
    if (ref $node eq 'HASH') {
        return 1 if grep { $_ eq 'device_id' && "$node->{$_}" eq "$id" } keys %$node;
        return 1 if grep { frame_mentions($node->{$_}, $id) } keys %$node;
        return 0;
    }
    if (ref $node eq 'ARRAY') {
        return 1 if grep { frame_mentions($_, $id) } @$node;
    }
    return 0;
}

sub collect_devices {
    my ($node, $ts, $devices) = @_;
    return unless ref $node eq 'HASH' || ref $node eq 'ARRAY';
    if (ref $node eq 'HASH') {
        my $id = $node->{device_id};
        if (defined $id && !ref $id && $id =~ /^[\w.-]+$/) {
            my $d = $devices->{"$id"} //= { title => undef, first => $ts, last => $ts, count => 0 };
            $d->{count}++;
            $d->{last}  = $ts if defined $ts && $ts gt ($d->{last} // '');
            $d->{first} = $ts if defined $ts && (!defined $d->{first} || $ts lt $d->{first});
            $d->{title} //= "$node->{title}" if defined $node->{title} && !ref $node->{title};
        }
        collect_devices($node->{$_}, $ts, $devices) for keys %$node;
        return;
    }
    collect_devices($_, $ts, $devices) for @$node;
    return;
}

sub format_text {
    my ($s) = @_;
    my @out;
    push @out, "frames: $s->{frame_count}  events: $s->{event_count}";
    push @out, 'by type:';
    for my $t (sort keys %{ $s->{frames_by_type} }) {
        my $v = $s->{frames_by_type}{$t};
        push @out, sprintf('  %-28s in %5d  out %5d', $t, $v->{in} // 0, $v->{out} // 0);
    }
    push @out, 'devices:';
    for my $id (sort keys %{ $s->{devices} }) {
        my $d = $s->{devices}{$id};
        push @out, sprintf('  %s  [%s]  %s .. %s  frames %d',
            $id, defined $d->{title} ? $d->{title} : '?',
            defined $d->{first} ? substr($d->{first}, 11, 8) : '?',
            defined $d->{last}  ? substr($d->{last}, 11, 8)  : '?',
            $d->{count});
    }
    push @out, 'timeline:';
    for my $e (@{ $s->{timeline} }) {
        my $detail = $e->{detail}
            ? join ', ', map { "$_=" . (ref $e->{detail}{$_} ? '...' : $e->{detail}{$_}) } sort keys %{ $e->{detail} }
            : '';
        push @out, sprintf('  %s  %-16s %s', substr($e->{ts}, 11, 8), $e->{event}, $detail);
    }
    return join "\n", @out, '';
}

1;
