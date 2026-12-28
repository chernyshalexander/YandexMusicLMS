package SniffWS;

=encoding utf8

=head1 NAME

SniffWS - the blocking WebSocket engine of the Ynison sniffer

=head1 DESCRIPTION

RFC 6455 client over the plugin's own framing codec. The engine does not own
the run loop: inbound bytes enter via C<feed_bytes()> (the app sysreads and
hands the chunks over), outbound frames queue into C<out_bytes()>, events are
consumed via C<wait_event()> / C<next_event()>. C<connect()> is the one
blocking piece: TCP+TLS dial, the upgrade request, the 101 and the
Sec-WebSocket-Accept check. C<tap> sees every wire chunk in both directions
(the --raw dump), before decoding. No Slim, no timers; the heartbeat clock is
the caller's business.

    my ($ok, $why) = $ws->connect($host, $port, $path, $headers);
    $ws->send_text($json);                    # queued, flushed via out_bytes
    while (my $ev = $ws->wait_event(0.5)) { ... }

=cut

use strict;
use warnings;

use Digest::SHA qw(sha1);
use IO::Select ();
use IO::Socket::INET ();
use IO::Socket::SSL ();
use JSON::XS::VersionOneAndTwo ();
use MIME::Base64 ();
use Time::HiRes ();

use Plugins::yandex::Ynison::Constants ();
use Plugins::yandex::Ynison::Message ();
use Plugins::yandex::Ynison::WS::Framing
    qw(encode_text encode_ping encode_pong encode_close parse_upgrade);
use Plugins::yandex::Ynison::WS::Framing::Decoder ();

my $C    = 'Plugins::yandex::Ynison::Constants';
my $GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

sub new {
    my ($class, %o) = @_;
    return bless {
        tls    => $o{tls} ? 1 : 0,
        tap    => $o{tap},
        logger => $o{logger} // sub { },
        sock   => undef,
        dec    => Plugins::yandex::Ynison::WS::Framing::Decoder->new,
        buf_in => '',
        buf_out => '',
        events => [],
        open   => 0,
    }, $class;
}

sub socket { $_[0]{sock} }
sub is_open { $_[0]{open} ? 1 : 0 }
sub has_out { length $_[0]{buf_out} ? 1 : 0 }

# A failed handshake must not leave a half-open engine behind: the reconnect
# loop checks is_open() and would leak the fd on every rejected token. Best
# effort only; the failure reason is decided by the caller.
sub _connect_fail {
    my ($self, $sock, $reason) = @_;
    $self->{open}    = 0;
    $self->{sock}    = undef;
    $self->{buf_out} = '';
    eval { close $sock if $sock };
    return (0, $reason);
}

# Blocking dial + upgrade handshake. Returns (1) or (0, reason); the reason
# carries "HTTP $status" for a rejected handshake (the 401 token path).
sub connect {
    my ($self, $host, $port, $path, $headers) = @_;
    my $sock = $self->{tls}
        ? IO::Socket::SSL->new(PeerAddr => $host, PeerPort => $port, Proto => 'tcp',
                               Timeout => $C->WS_CONNECT_TIMEOUT())
        : IO::Socket::INET->new(PeerAddr => $host, PeerPort => $port, Proto => 'tcp',
                                Timeout => $C->WS_CONNECT_TIMEOUT());
    return (0, "connect $host:$port: $!") unless $sock;
    $sock->autoflush(1);
    $self->{sock}   = $sock;
    $self->{open}   = 1;
    $self->{dec}    = Plugins::yandex::Ynison::WS::Framing::Decoder->new;
    $self->{buf_in} = '';
    $self->{events} = [];
    my $key = Plugins::yandex::Ynison::Message::ws_key();
    $self->{buf_out} .= Plugins::yandex::Ynison::Message::upgrade_request(
        host => $host, path => $path, key => $key, headers => $headers);
    return $self->_connect_fail($sock, 'handshake write failed')
        unless $self->_blocking_flush($C->WS_CONNECT_TIMEOUT());
    my $buf = '';
    my $deadline = Time::HiRes::time() + $C->WS_CONNECT_TIMEOUT();
    while (index($buf, "\r\n\r\n") < 0) {
        my $left = $deadline - Time::HiRes::time();
        return $self->_connect_fail($sock, 'handshake timeout') if $left <= 0;
        my $sel = IO::Select->new($sock);
        return $self->_connect_fail($sock, 'handshake: peer closed') unless $sel->can_read($left);
        my $n = sysread($sock, $buf, 65536, length $buf);
        return $self->_connect_fail($sock, 'handshake: eof') if !defined $n || $n == 0;
    }
    my ($status, $h, $rest) = parse_upgrade($buf);
    return $self->_connect_fail($sock, "handshake: HTTP $status") unless $status && $status == 101;
    my $want = MIME::Base64::encode_base64(sha1($key . $GUID), '');
    return $self->_connect_fail($sock, 'handshake: bad Sec-WebSocket-Accept')
        unless ($h->{'sec-websocket-accept'} // '') eq $want;
    $self->{buf_in} = $rest;
    $self->_drain_in;
    return (1);
}

sub feed_bytes {
    my ($self, $bytes) = @_;
    return unless defined $bytes && length $bytes;
    $self->{tap}->('in', $bytes) if $self->{tap};
    $self->{buf_in} .= $bytes;
    $self->_drain_in;
    return;
}

sub _drain_in {
    my ($self) = @_;
    return unless $self->{dec};
    # The decoder keeps partial frames in its own buffer, so the handed-over
    # bytes are consumed here regardless of whether an event became complete;
    # clearing only on events would re-feed the buffered prefix (double feed).
    my @events = $self->{dec}->feed($self->{buf_in});
    $self->{buf_in} = '';
    for my $e (@events) {
        if    ($e->{type} eq 'text' || $e->{type} eq 'binary') {
            my $json = eval { JSON::XS::VersionOneAndTwo::decode_json($e->{payload}) };
            if ($@ || ref $json ne 'HASH') {
                push @{ $self->{events} }, { type => 'error', reason => 'undecodable text frame' };
            }
            else { push @{ $self->{events} }, { type => 'text', json => $json } }
        }
        elsif ($e->{type} eq 'ping')  { push @{ $self->{events} }, { type => 'ping' } }
        elsif ($e->{type} eq 'pong')  { push @{ $self->{events} }, { type => 'pong' } }
        elsif ($e->{type} eq 'close') {
            $self->{open} = 0;
            push @{ $self->{events} }, { type => 'close', code => $e->{code}, reason => $e->{reason} };
        }
        else {
            $self->{open} = 0;
            push @{ $self->{events} }, { type => 'error', reason => ($e->{reason} // 'decoder error') };
        }
    }
    return;
}

sub wait_event {
    my ($self, $seconds) = @_;
    return shift @{ $self->{events} } if @{ $self->{events} };
    return undef unless $self->{open} && $self->{sock};
    my $sel = IO::Select->new($self->{sock});
    return undef unless $sel->can_read($seconds // 0.5);
    my $chunk;
    my $n = sysread($self->{sock}, $chunk, 65536);
    if (!defined $n) {
        return undef if $!{EINTR};    # a signal handler ran; try again later
        $self->_fail("read: $!");
        return undef;
    }
    if ($n == 0)     { $self->_fail('eof (1006)');   return undef }
    $self->feed_bytes($chunk);
    return shift @{ $self->{events} };
}

sub next_event { return shift @{ $_[0]{events} } }

sub send_text  { $_[0]{buf_out} .= encode_text($_[1]);   return 1 }
sub send_ping  { $_[0]{buf_out} .= encode_ping();        return 1 }
sub send_pong  { $_[0]{buf_out} .= encode_pong();        return 1 }
sub send_close { $_[0]{buf_out} .= encode_close($_[1], $_[2]); $_[0]{open} = 0; return 1 }

sub out_bytes {
    my ($self) = @_;
    return '' unless length $self->{buf_out};
    my $b = $self->{buf_out};
    $self->{buf_out} = '';
    $self->{tap}->('out', $b) if $self->{tap};
    return $b;
}

sub close {
    my ($self) = @_;
    $self->{open} = 0;
    close $self->{sock} if $self->{sock};
    $self->{sock} = undef;
    return;
}

sub _fail {
    my ($self, $reason) = @_;
    $self->{open} = 0;
    push @{ $self->{events} }, { type => 'error', reason => $reason };
    return;
}

sub _blocking_flush {
    my ($self, $timeout) = @_;
    return 1 unless $self->{sock};
    my $deadline = Time::HiRes::time() + $timeout;
    while (length $self->{buf_out}) {
        my $n = syswrite($self->{sock}, $self->{buf_out});
        if (!defined $n) {
            return 0 unless $!{EAGAIN} || $!{EWOULDBLOCK};
            my $sel = IO::Select->new($self->{sock});
            return 0 if $self->{sock} && !$sel->can_write($deadline - Time::HiRes::time());
            next;
        }
        substr($self->{buf_out}, 0, $n) = '';
        return 0 if Time::HiRes::time() > $deadline && length $self->{buf_out};
    }
    return 1;
}

1;
