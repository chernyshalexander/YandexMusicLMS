package Plugins::yandex::Ynison::WS::Framing;

=encoding utf8

=head1 NAME

Plugins::yandex::Ynison::WS::Framing - RFC 6455 codec for the Ynison WebSocket bridge

=head1 DESCRIPTION

Pure functions: no I/O and no LMS here. Replaces the
hand-rolled framing inside the transport; the Protocol::WebSocket shipped with
LMS is used only in a cross-check test, never by the plugin itself.

    encode_*             client -> server frames (masked, as RFC 6455 requires)
    encode_*_unmasked    server -> client frames; only the local test stand uses them
    parse_upgrade        splits the HTTP 101 response from the frames that follow it

The incremental frame decoder lives in its own module,
L<Plugins::yandex::Ynison::WS::Framing::Decoder> (it reuses _xor_mask below).

=cut

# RFC 6455 codec for the Ynison WebSocket bridge. Pure functions and an
# incremental decoder: no I/O and no LMS here.
#
#   encode_*             client → server frames (masked, as RFC 6455 requires)
#   encode_*_unmasked    server → client frames; only the local test stand uses them
#   parse_upgrade        splits the HTTP 101 response from the frames that follow it

use strict;
use warnings;

use Exporter ();

use Plugins::yandex::Ynison::Constants ();

our @ISA       = ('Exporter');
our @EXPORT_OK = qw(encode_text encode_ping encode_pong encode_close
                    encode_text_unmasked encode_ping_unmasked encode_close_unmasked
                    parse_upgrade);
our %EXPORT_TAGS = (all => \@EXPORT_OK);

# Opcode table (duplicated in WS/Framing/Decoder.pm). _xor_mask below is shared
# with that module, which calls it by its full package name.
my ($OP_CONT, $OP_TEXT, $OP_BIN, $OP_CLOSE, $OP_PING, $OP_PONG) = (0, 1, 2, 8, 9, 10);

sub _xor_mask {
    my ($data, $mask) = @_;
    use bytes;
    my $key = $mask x (int(length($data) / 4) + 1);
    return $data ^ substr($key, 0, length $data);
}

sub _frame {
    my ($opcode, $payload, $masked) = @_;
    use bytes;
    my $len    = length $payload;
    my $flag   = $masked ? 0x80 : 0x00;
    my $header = pack('C', 0x80 | $opcode);
    if    ($len < 126)    { $header .= pack('C',   $flag | $len) }
    elsif ($len < 65_536) { $header .= pack('Cn',  $flag | 126, $len) }
    else                  { $header .= pack('CNN', $flag | 127, 0, $len) }
    return $header . $payload unless $masked;
    my $mask = pack('C4', map { int(rand(256)) } 1 .. 4);
    return $header . $mask . _xor_mask($payload, $mask);
}

sub encode_text           { _frame($OP_TEXT,  $_[0], 1) }
sub encode_ping           { _frame($OP_PING,  '',    1) }
sub encode_pong           { _frame($OP_PONG,  '',    1) }
sub encode_close          { my ($code, $reason) = @_; _frame($OP_CLOSE, pack('n', $code || 1000) . ($reason // ''), 1) }
sub encode_text_unmasked  { _frame($OP_TEXT,  $_[0], 0) }
sub encode_ping_unmasked  { _frame($OP_PING,  '',    0) }
sub encode_close_unmasked { my ($code, $reason) = @_; _frame($OP_CLOSE, pack('n', $code || 1000) . ($reason // ''), 0) }

# ($status, \%headers, $remainder); the empty list while the header block is incomplete.
sub parse_upgrade {
    my ($buf) = @_;
    my $i = index($buf, "\r\n\r\n");
    return () if $i < 0;
    my $head = substr($buf, 0, $i);
    my $rest = substr($buf, $i + 4);
    my ($status) = $head =~ m{^HTTP/1\.[01] (\d{3})};
    my %headers;
    for my $line (split /\r\n/, $head) {
        next unless $line =~ /^([!#$%&'*+\-.^_`|~0-9A-Za-z]+)[ \t]*:[ \t]*(.*)$/;
        $headers{ lc $1 } = $2;
    }
    return (defined $status ? $status + 0 : 0, \%headers, $rest);
}
1;
