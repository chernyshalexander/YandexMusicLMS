package SniffGrpc;

=encoding utf8

=head1 NAME

SniffGrpc - the native gRPC engine of the Ynison sniffer

=head1 DESCRIPTION

The same wire as the plugin's gRPC transport, rebuilt on the engine's own
Grpc/{H2,HPack,Proto,Framing,Schema} stack with a blocking socket policy.
The WS-style header pairs (Message::protocol_header shape) become gRPC
metadata (ynison-device-id, ynison-device-info as unpadded base64,
ynison-session-id, ynison-redirect-ticket, authorization). The engine does
not own the run loop: bytes in via C<feed_bytes()>, bytes out via
C<out_bytes()>, events via C<wait_event()> / C<next_event()>. Inbound DATA
decodes PutYnisonStateResponse into the JSON-contract hash (on_text parity
with the WS gateway). Error trailers surface as the gateway error hash first
and then close the channel. The h2 PING heartbeat never expects an ACK: the
Ynison front does not answer h2 PINGs (verified live 2026-12-10 by the
plugin transport). No Slim, no timers.

=cut

use strict;
use warnings;

use IO::Select ();
use IO::Socket::INET ();
use IO::Socket::SSL ();
use JSON::XS::VersionOneAndTwo ();
use MIME::Base64 ();
use Time::HiRes ();

use Plugins::yandex::Ynison::Constants ();
use Plugins::yandex::Ynison::Grpc::Framing ();
use Plugins::yandex::Ynison::Grpc::H2 ();
use Plugins::yandex::Ynison::Grpc::HPack ();
use Plugins::yandex::Ynison::Grpc::Proto ();
use Plugins::yandex::Ynison::Grpc::Schema ();

my $C      = 'Plugins::yandex::Ynison::Constants';
my $SCHEMA = Plugins::yandex::Ynison::Grpc::Schema::MESSAGES();

sub new {
    my ($class, %o) = @_;
    return bless {
        tls      => $o{tls} ? 1 : 0,
        dry      => $o{dry} ? 1 : 0,   # in-memory test mode: no socket, bytes ride the queues
        tap      => $o{tap},
        logger   => $o{logger} // sub { },
        sock     => undef,
        h2       => Plugins::yandex::Ynison::Grpc::H2->new,
        grpc_buf => '',
        wire_out => '',
        events   => [],
        stream   => undef,
        unary    => 0,
        unary_msg => undef,
        unary_trailers => undef,
        open     => 0,
    }, $class;
}

sub socket   { $_[0]{sock} }
sub is_open  { $_[0]{open} ? 1 : 0 }
sub has_out  { length $_[0]{wire_out} ? 1 : 0 }

sub _collect { my ($self) = @_; $self->{wire_out} .= $self->{h2}->take_output; return }

sub _dial {
    my ($self, $host, $port) = @_;
    my $sock = $self->{tls}
        ? IO::Socket::SSL->new(PeerAddr => $host, PeerPort => $port, Proto => 'tcp',
                               Timeout => $C->WS_CONNECT_TIMEOUT(), SSL_verify_mode => 0x01,
                               SSL_alpn_protocols => [ $C->GRPC_ALPN() ],
                               SSL_hostname       => $host)
        : IO::Socket::INET->new(PeerAddr => $host, PeerPort => $port, Proto => 'tcp',
                                Timeout => $C->WS_CONNECT_TIMEOUT());
    return (0, "dial $host:$port: $!") unless $sock;
    if ($self->{tls}) {    # without ALPN h2 the front answers with plain HTTP/1.1
        my $alpn = eval { $sock->get_alpn_selected };
        return (0, "dial $host:$port: negotiated '" . ($alpn // 'nothing') . "' instead of h2")
            if defined $alpn && length $alpn && $alpn ne $C->GRPC_ALPN();
    }
    $sock->autoflush(1);
    $self->{sock} = $sock;
    $self->{h2}   = Plugins::yandex::Ynison::Grpc::H2->new;
    $self->{open} = 1;
    $self->{wire_out} = $self->{h2}->initial_bytes;
    return (1);
}

sub _h2_headers {
    my ($self, $host, $port, $method, $pairs) = @_;
    my $authority = (!$port || $port == 443) ? $host : "$host:$port";
    my @hdr = (
        [ ':method', 'POST' ], [ ':path', $method ], [ ':scheme', 'https' ],
        [ ':authority', $authority ], [ 'content-type', 'application/grpc' ], [ 'te', 'trailers' ],
    );
    my $meta = _metadata_from_pairs($pairs);
    push @hdr, [ $_, $meta->{$_} ] for sort keys %$meta;
    return \@hdr;
}

sub _start_rpc {
    my ($self, $host, $port, $method, $pairs) = @_;
    unless ($self->{dry}) {
        my ($d_ok, $d_why) = $self->_dial($host, $port);
        return (0, $d_why) unless $d_ok;
    }
    else {
        # dry mode still queues the h2 preface + our SETTINGS, so the queued
        # flight is byte-identical to what a socket dial would send first.
        $self->{wire_out} .= $self->{h2}->initial_bytes;
    }
    my $st = $self->{h2}->open_stream;
    return (0, $st->{error}) unless $st->{ok};
    $self->{stream} = $st->{stream_id};
    $st = $self->{h2}->send_headers($self->{stream}, $self->_h2_headers($host, $port, $method, $pairs), 0);
    return (0, $st->{error}) unless $st->{ok};
    $self->_collect;
    return (1);
}

sub open_state {
    my ($self, $host, $port, $pairs) = @_;
    $self->{events}   = [];
    $self->{grpc_buf} = '';
    $self->{unary}    = 0;
    $self->{unary_msg} = undef;
    $self->{unary_trailers} = undef;
    my ($ok, $why) = $self->_start_rpc($host, $port, $C->GRPC_STATE_METHOD(), $pairs);
    return ($ok, $why);
}

# The unary redirect RPC: queue the flight, then block until the trailers
# (socket mode) and decode RedirectResponse. Returns
# ($data|undef, $http401|undef, $reason|undef).
sub fetch_redirect {
    my ($self, $host, $port, $pairs, $timeout) = @_;
    $timeout //= $C->REDIRECT_TIMEOUT();
    $self->{events} = [];
    $self->{grpc_buf} = '';
    $self->{unary} = 1;
    $self->{unary_msg} = undef;
    $self->{unary_trailers} = undef;
    my ($ok, $why) = $self->_start_rpc($host, $port, $C->GRPC_REDIRECT_METHOD(), $pairs);
    return (undef, undef, $why) unless $ok;
    my $st = $self->{h2}->send_data($self->{stream}, Plugins::yandex::Ynison::Grpc::Framing::encode_message(''), 1);
    return (undef, undef, $st->{error}) unless $st->{ok};
    $self->_collect;
    return (undef, undef, 'flush failed') unless $self->_blocking_flush($timeout);
    my $deadline = Time::HiRes::time() + $timeout;
    until (defined $self->{unary_trailers}) {
        my $left = $deadline - Time::HiRes::time();
        return (undef, undef, 'redirect timeout') if $left <= 0;
        last unless $self->wait_event($left);   # events accumulate; trailers are what we wait for
        last if !$self->{open};
    }
    return $self->redirect_result($self->{unary_trailers}, $self->{unary_msg});
}

sub redirect_result {
    my ($trailers, $msg) = @_;
    return (undef, undef, 'no grpc trailers (connection failed before the trailers)')
        unless defined $trailers && ref $trailers eq 'ARRAY';
    my $st = Plugins::yandex::Ynison::Grpc::Framing::trailer_status($trailers);
    return (undef, undef, 'no grpc-status') unless $st;
    if ($st->{ok}) {
        my $data = eval {
            Plugins::yandex::Ynison::Grpc::Proto::decode($SCHEMA, 'RedirectResponse', defined $msg ? $msg : '');
        };
        return (undef, undef, 'undecodable RedirectResponse') if $@ || ref $data ne 'HASH';
        return ($data, undef, undef);
    }
    return (undef, ($st->{code} == 16 ? 401 : undef), "$st->{code} $st->{message}");
}

# WS-style header pairs -> gRPC metadata (a verified copy of the plugin
# transport's _grpc_metadata: Grpc/Transport.pm lines 381-423).
sub _metadata_from_pairs {
    my ($pairs) = @_;
    my ($swsp, $auth);
    for my $p (@$pairs) {
        my ($n, $v) = @$p;
        $swsp = $v if $n eq 'Sec-WebSocket-Protocol' && !defined $swsp;
        $auth = $v if $n eq 'Authorization' && !defined $auth;
    }
    my %meta;
    my $json;
    if (defined $swsp && $swsp =~ /(\{.*\})/s) {
        $json = eval { JSON::XS::VersionOneAndTwo::decode_json($1) };
    }
    if (ref $json eq 'HASH') {
        $meta{'ynison-device-id'} = "$json->{'Ynison-Device-Id'}"
            if defined $json->{'Ynison-Device-Id'};
        my $info = eval { JSON::XS::VersionOneAndTwo::decode_json($json->{'Ynison-Device-Info'} // '') };
        if (ref $info eq 'HASH') {
            my $bytes = eval {
                Plugins::yandex::Ynison::Grpc::Proto::encode($SCHEMA, 'YnisonDeviceInfoHeader', {
                    type        => $info->{type} // 'WEB',
                    app_name    => $info->{app_name} // $C->APP_NAME(),
                    app_version => $info->{app_version} // $C->APP_VERSION(),
                });
            };
            if (defined $bytes) {
                my $b64 = MIME::Base64::encode_base64($bytes, '');
                $b64 =~ s/=+\z//;
                $meta{'ynison-device-info'} = $b64;
            }
        }
        $meta{'ynison-session-id'}      = "$json->{'Ynison-Session-Id'}"
            if defined $json->{'Ynison-Session-Id'};
        $meta{'ynison-redirect-ticket'} = "$json->{'Ynison-Redirect-Ticket'}"
            if defined $json->{'Ynison-Redirect-Ticket'};
        $auth = $json->{authorization} if !defined $auth && defined $json->{authorization};
    }
    $meta{authorization} = $auth if defined $auth;
    return \%meta;
}

sub feed_bytes {
    my ($self, $bytes) = @_;
    return unless defined $bytes && length $bytes;
    $self->{tap}->('in', $bytes) if $self->{tap};
    for my $ev ($self->{h2}->feed($bytes)) {
        $self->_on_h2($ev);
    }
    $self->_collect;
    return;
}

sub _on_h2 {
    my ($self, $ev) = @_;
    my $type = $ev->{type} // '';
    if ($type eq 'data') {
        $self->{grpc_buf} .= $ev->{data};
        my @msgs = eval { Plugins::yandex::Ynison::Grpc::Framing::parse_messages(\$self->{grpc_buf}) };
        if ($@) { $self->{logger}->('warn', 'grpc: frame parse failed'); return }
        for my $msg (@msgs) {
            if ($self->{unary}) {
                $self->{unary_msg} = $msg;
                next;
            }
            my $hash = eval { Plugins::yandex::Ynison::Grpc::Proto::decode($SCHEMA, 'PutYnisonStateResponse', $msg) };
            if ($@ || ref $hash ne 'HASH') { $self->{logger}->('warn', 'grpc: skipping an undecodable state message'); next }
            push @{ $self->{events} }, { type => 'text', json => $hash };
        }
    }
    elsif ($type eq 'headers' && $ev->{trailer}) {
        if ($self->{unary}) {
            $self->{unary_trailers} = $ev->{headers};
        }
        else {
            my $st = Plugins::yandex::Ynison::Grpc::Framing::trailer_status($ev->{headers});
            if (!$st) {
                push @{ $self->{events} }, { type => 'close', code => 1006, reason => 'trailers without grpc-status' };
            }
            elsif ($st->{ok}) {
                push @{ $self->{events} }, { type => 'close', code => 1006, reason => 'stream ended by healthy trailers' };
            }
            else {
                push @{ $self->{events} }, { type => 'text',  json => Plugins::yandex::Ynison::Grpc::Framing::gateway_error($ev->{headers}) };
                push @{ $self->{events} }, { type => 'close', code => 1006, reason => "grpc status $st->{code}" };
            }
            $self->{open} = 0;
        }
    }
    elsif ($type eq 'ping') {
        push @{ $self->{events} }, { type => 'ping' };   # the ACK is queued by H2
    }
    elsif ($type eq 'goaway') {
        $self->{open} = 0;
        push @{ $self->{events} }, { type => 'close', code => 1006, reason => 'goaway' };
    }
    elsif ($type eq 'rst_stream') {
        $self->{open} = 0;
        push @{ $self->{events} }, { type => 'close', code => 1006, reason => "rst: " . ($ev->{error} // $ev->{code}) };
    }
    elsif ($type eq 'error') {
        $self->{open} = 0;
        push @{ $self->{events} }, { type => 'error', reason => ($ev->{reason} // 'h2 error') };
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
    if (!defined $n) { return undef if $!{EINTR}; $self->_fail("read: $!");   return undef }
    if ($n == 0)     { $self->_fail('eof (1006)'); return undef }
    $self->feed_bytes($chunk);
    return shift @{ $self->{events} };
}

sub next_event { return shift @{ $_[0]{events} } }

sub send_text {
    my ($self, $json) = @_;
    return 0 unless $self->{stream};
    my $hash = eval { JSON::XS::VersionOneAndTwo::decode_json($json) };
    if ($@ || ref $hash ne 'HASH') { $self->{logger}->('warn', 'send_text: undecodable json'); return 0 }
    my $proto = eval { Plugins::yandex::Ynison::Grpc::Proto::encode($SCHEMA, 'PutYnisonStateRequest', $hash) };
    if ($@ || !defined $proto) { $self->{logger}->('warn', "send_text: encode failed: $@"); return 0 }
    my $st = $self->{h2}->send_data($self->{stream}, Plugins::yandex::Ynison::Grpc::Framing::encode_message($proto), 0);
    $self->_collect;
    return $st->{ok} ? 1 : 0;
}

# The heartbeat tick: an h2 PING, no ACK expected (the front never answers).
sub send_ping_tick {
    my ($self) = @_;
    my $st = $self->{h2}->send_ping(pack('N', int(Time::HiRes::time())));
    $self->_collect;
    return $st->{ok} ? 1 : 0;
}

sub out_bytes {
    my ($self) = @_;
    return '' unless length $self->{wire_out};
    my $b = $self->{wire_out};
    $self->{wire_out} = '';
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
    while (length $self->{wire_out}) {
        my $n = syswrite($self->{sock}, $self->{wire_out});
        if (!defined $n) {
            return 0 unless $!{EAGAIN} || $!{EWOULDBLOCK};
            my $sel = IO::Select->new($self->{sock});
            return 0 if $self->{sock} && !$sel->can_write($deadline - Time::HiRes::time());
            next;
        }
        substr($self->{wire_out}, 0, $n) = '';
        return 0 if Time::HiRes::time() > $deadline && length $self->{wire_out};
    }
    return 1;
}

1;
