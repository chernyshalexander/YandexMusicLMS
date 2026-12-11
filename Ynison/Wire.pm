package Plugins::yandex::Ynison::Wire;

=encoding utf8

=head1 NAME

Plugins::yandex::Ynison::Wire - the wire conventions of the Ynison protocol

=head1 DESCRIPTION

The smallest conventions every protocol layer agrees on, split out of
Message.pm so the pure binary codec (Grpc/Proto) does not have to depend on
the JSON-bridge builders:

    now_ms()       wall clock as epoch-milliseconds (a string)
    new_version()  {device_id, version, timestamp_ms}, a 19-digit version
                   that grows with time so the server takes a later edit
                   for a newer one
    i64($v)        int64 on the wire: always a plain string of digits
    truth($v)      inbound boolean unwrapping: the JSON contract carries
                   booleans as references (\1 / \0) — JSON::XS::Boolean from
                   the WebSocket gateway, plain \1 / \0 from the gRPC
                   protobuf decoder

Pure functions: no I/O and no LMS here.

=cut

use strict;
use warnings;

use Exporter ();
use Time::HiRes qw(gettimeofday);

our @ISA       = ('Exporter');
our @EXPORT_OK = qw(now_ms new_version i64 truth);
our %EXPORT_TAGS = (all => \@EXPORT_OK);

my $SEQ = 0;

sub _now_parts { return gettimeofday() }

sub now_ms {
    my ($sec, $usec) = _now_parts();
    return sprintf('%d%03d', $sec, int($usec / 1000));
}

# {device_id, version, timestamp_ms}. The version has 19 digits: seconds,
# microseconds and a per-process counter, so it grows with time and the server
# takes a later edit for a newer one. Kept as a string: it does not fit a double.
sub new_version {
    my ($device_id) = @_;
    my ($sec, $usec) = _now_parts();
    $SEQ = ($SEQ + 1) % 1000;
    return {
        device_id    => "$device_id",
        version      => sprintf('%d%06d%03d', $sec, $usec, $SEQ),
        timestamp_ms => sprintf('%d%03d', $sec, int($usec / 1000)),
    };
}

# int64 on the wire: always a plain string of digits, never a Perl number.
sub i64 {
    my ($v) = @_;
    return "$v" if defined $v && !ref $v && ($v =~ /^[1-9]\d{0,18}$/ || $v eq '0');
    my $n = 0;
    {
        no warnings 'numeric';    # garbage in, zero out: perl's own conversion, silently
        $n = defined $v && !ref $v ? $v + 0 : 0;
    }
    $n = 0 if $n < 0;
    return $n < 1e15 ? int($n) . '' : sprintf('%.0f', $n);
}

# The JSON contract carries booleans as references (\1 / \0): JSON::XS::Boolean
# from the WebSocket gateway and plain \1 / \0 from the gRPC protobuf decoder.
# JSON booleans are false-aware, plain references are TRUE to Perl truth, so
# every consumer of an inbound boolean must unwrap it here - a bare
# `$status->{paused} ?` is always true under the gRPC transport (the cast-never
# -plays bug of 2026-11-27). Scalars pass through so LMS-side 0/1 works too.
sub truth {
    my ($v) = @_;
    return ref $v ? ($$v ? 1 : 0) : ($v ? 1 : 0);
}

1;
