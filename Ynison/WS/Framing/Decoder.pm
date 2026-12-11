package Plugins::yandex::Ynison::WS::Framing::Decoder;

=encoding utf8

=head1 NAME

Plugins::yandex::Ynison::WS::Framing::Decoder - incremental RFC 6455 frame decoder

=head1 DESCRIPTION

Incremental frame decoder: feed($bytes) returns the events that became
complete; anything partial stays buffered until the next call. Pure: no I/O
and no LMS here. The masking helper lives in L<Plugins::yandex::Ynison::WS::Framing>
and is called there by its full name.

    Decoder->new(max_size => ...)   # max_size defaults to Constants::MAX_FRAME_SIZE_IN
    ->feed($bytes)                  # list of events:
                                    #   {type => 'text'|'binary', payload}
                                    #   {type => 'ping'} {type => 'pong'}
                                    #   {type => 'close', code, reason}
                                    #   {type => 'error', reason}

=cut

use strict;
use warnings;

use Plugins::yandex::Ynison::Constants ();

my ($OP_CONT, $OP_TEXT, $OP_BIN, $OP_CLOSE, $OP_PING, $OP_PONG) = (0, 1, 2, 8, 9, 10);

sub new {
    my ($class, %opts) = @_;
    return bless {
        max_size => $opts{max_size} || Plugins::yandex::Ynison::Constants::MAX_FRAME_SIZE_IN(),
        buf      => '',
        frag_op  => undef,    # opcode of the message being assembled
        frags    => '',
    }, $class;
}

sub feed {
    my ($self, $bytes) = @_;
    use bytes;
    $self->{buf} .= $bytes if defined $bytes && length $bytes;
    my @events;

    while (1) {
        my $buf = $self->{buf};
        last if length $buf < 2;

        my ($b1, $b2) = unpack('CC', $buf);
        my $fin    = ($b1 & 0x80) ? 1 : 0;
        my $opcode = $b1 & 0x0F;
        my $masked = ($b2 & 0x80) ? 1 : 0;
        my $len    = $b2 & 0x7F;
        my $hlen   = 2;

        if ($len == 126) {
            last if length $buf < 4;
            $len = unpack('n', substr($buf, 2, 2));
            $hlen += 2;
        }
        elsif ($len == 127) {
            last if length $buf < 10;
            my ($hi, $lo) = unpack('NN', substr($buf, 2, 8));
            if ($hi) {
                $self->{buf} = '';
                push @events, { type => 'error', reason => 'frame length above 4 GiB' };
                last;
            }
            $len = $lo;
            $hlen += 8;
        }
        $hlen += 4 if $masked;

        if ($opcode >= 8 && (!$fin || $len > 125)) {
            $self->{buf} = '';
            push @events, { type => 'error', reason => 'invalid control frame' };
            last;
        }
        if ($len > $self->{max_size}) {
            $self->{buf} = '';
            push @events, { type => 'error', reason => "frame of $len bytes exceeds max_size" };
            last;
        }
        my $total = $hlen + $len;
        last if length $buf < $total;

        $self->{buf} = substr($buf, $total);
        my $payload = substr($buf, $hlen, $len);
        $payload = Plugins::yandex::Ynison::WS::Framing::_xor_mask($payload, substr($buf, $hlen - 4, 4)) if $masked;

        if    ($opcode == $OP_PONG) { push @events, { type => 'pong' }; next }
        elsif ($opcode == $OP_PING) { push @events, { type => 'ping' }; next }
        elsif ($opcode == $OP_CLOSE) {
            my $code   = length $payload >= 2 ? unpack('n', substr($payload, 0, 2)) : 1005;
            my $reason = length $payload > 2 ? substr($payload, 2) : '';
            push @events, { type => 'close', code => $code, reason => $reason };
            next;
        }
        elsif ($opcode == $OP_CONT) {
            unless (defined $self->{frag_op}) {
                $self->{buf} = '';
                push @events, { type => 'error', reason => 'continuation without a fragmented message' };
                last;
            }
            $self->{frags} .= $payload;
        }
        elsif ($opcode == $OP_TEXT || $opcode == $OP_BIN) {
            if (defined $self->{frag_op}) {
                $self->{buf} = '';
                push @events, { type => 'error', reason => 'data frame inside a fragmented message' };
                last;
            }
            $self->{frag_op} = $opcode;
            $self->{frags}   = $payload;
        }
        else {
            $self->{buf} = '';
            push @events, { type => 'error', reason => "reserved opcode $opcode" };
            last;
        }

        next unless $fin;
        $opcode          = $self->{frag_op};
        $payload         = $self->{frags};
        $self->{frag_op} = undef;
        $self->{frags}   = '';
        push @events, { type => $opcode == $OP_TEXT ? 'text' : 'binary', payload => $payload };
    }
    return @events;
}

1;
