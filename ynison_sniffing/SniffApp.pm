package SniffApp;

=encoding utf8

=head1 NAME

SniffApp - the run loop of the Ynison sniffer

=head1 DESCRIPTION

The orchestrator: the two-step connection (redirector, then state service)
over either transport, the two registration frames and nothing else, the
heartbeat from the redirector's keep-alive params, and the reconnect ladder
of ReconnectPolicy. Every protocol message in both directions is logged as a
C<frame> record, every lifecycle turn as an C<event> record; the wire tap
feeds the C<raw> dump. Never sends anything but the registration pair, so
the observer is invisible to the session. Returns 0 on a clean stop, 2 when
the token is rejected.

=cut

use strict;
use warnings;

# In a repo checkout the Plugins::yandex::* modules live at the top level
# (this directory is installed as Plugins/yandex in the LMS tree); map the
# package names onto the checkout paths. BEGIN: it must be in place before
# the `use Plugins::yandex::...` below compiles.
BEGIN {
    use Cwd ();
    my $abs = Cwd::abs_path(__FILE__);
    my $sniff_dir = substr($abs, 0, rindex($abs, '/'));
    unshift @INC, $sniff_dir;    # the sibling engines (SniffLog, SniffWS, SniffGrpc)
    unshift @INC, sub {
        my (undef, $file) = @_;
        return undef unless $file =~ m{^Plugins/yandex/(?:Ynison/)?(.+\.pm)$};
        my $path = "$sniff_dir/../Ynison/$1";
        $path = "$sniff_dir/../$1" unless -f $path;
        return undef unless -f $path;
        open my $fh, '<', $path or return undef;
        return $fh;
    };
}

use JSON::XS::VersionOneAndTwo ();
use Time::HiRes ();

use Plugins::yandex::Ynison::Constants ();
use Plugins::yandex::Ynison::Message ();
use Plugins::yandex::Ynison::ReconnectPolicy ();

use SniffLog ();
use SniffWS ();
use SniffGrpc ();

my $C = 'Plugins::yandex::Ynison::Constants';

sub new {
    my ($class, %o) = @_;
    return bless {
        transport     => ($o{transport} // 'ws') eq 'grpc' ? 'grpc' : 'ws',
        token         => $o{token},
        user_id       => $o{user_id},
        device_id     => $o{device_id},
        tls           => exists $o{tls} ? ($o{tls} ? 1 : 0) : 1,
        redirect_host => $o{redirect_host} // $C->YNISON_REDIRECT_HOST(),
        redirect_port => $o{redirect_port} // $C->YNISON_PORT(),
        log           => SniffLog->new(dir => $o{out}, raw => $o{raw}, max_mb => $o{max_mb}),
        stop          => $o{stop} // sub { 0 },
        clock         => $o{clock} // \&Time::HiRes::time,
        doze          => $o{doze} // sub { select undef, undef, undef, $_[0] },
        logger        => $o{logger} // sub { },
        conn          => 0,
        exit_code     => 0,
    }, $class;
}

sub run {
    my ($self) = @_;
    local $SIG{PIPE} = 'IGNORE';    # _pump is best-effort: writes must return EPIPE, not kill us
    $self->{log}->event('start', transport => $self->{transport}, device_id => $self->{device_id});
    my $policy = Plugins::yandex::Ynison::ReconnectPolicy->new;
    while (!$self->{stop}->()) {
        my $gw = $self->_redirect;
        if (!$gw) {
            last if $self->{exit_code};
            $policy->on_transport_failure;
            $self->_doze($policy->next_delay);
            next;
        }
        $self->_state_channel($gw, $policy);
        last if $self->{exit_code} || $self->{stop}->();
        $self->_doze($policy->next_delay);
    }
    $self->{log}->event('stop');
    $self->{log}->close;
    return $self->{exit_code};
}

sub _device_block {
    my ($self) = @_;
    return Plugins::yandex::Ynison::Message::device_block(
        device_id               => $self->{device_id},
        title                   => 'Ynison Sniffer',
        can_be_player           => 0,
        can_be_remote_controller => 0,
    );
}

# The WS-style header pairs both transports start from.
sub _headers {
    my ($self, $ticket, $session_id) = @_;
    return [
        ['Sec-WebSocket-Protocol', Plugins::yandex::Ynison::Message::protocol_header(
            device_id   => $self->{device_id},
            app_name    => 'ynison-sniffer',
            app_version => '1.0',
            token       => $self->{token},
            defined $self->{user_id} && length $self->{user_id} ? (user_id => $self->{user_id}) : (),
            defined $ticket     ? (ticket     => $ticket)     : (),
            defined $session_id ? (session_id => $session_id) : (),
        )],
        ['Authorization', 'OAuth ' . ($self->{token} // '')],
        ['Origin', $C->YNISON_ORIGIN()],
    ];
}

sub _redirect {
    my ($self) = @_;
    $self->{conn}++;
    my $conn = $self->{conn};
    my $tap  = sub { my ($dir, $bytes) = @_; $self->{log}->raw(dir => $dir, conn => $conn, bytes => $bytes) };
    my ($gw, $auth, $why);
    if ($self->{transport} eq 'grpc') {
        my $host = $self->{redirect_host} eq $C->YNISON_REDIRECT_HOST() ? $C->GRPC_REDIRECT_HOST() : $self->{redirect_host};
        my $t = SniffGrpc->new(tls => $self->{tls}, tap => $tap, logger => $self->{logger});
        ($gw, $auth, $why) = $t->fetch_redirect($host, $self->{redirect_port}, $self->_headers, $C->REDIRECT_TIMEOUT());
        $t->close;
    }
    else {
        my $t = SniffWS->new(tls => $self->{tls}, tap => $tap, logger => $self->{logger});
        my ($ok, $reason) = $t->connect($self->{redirect_host}, $self->{redirect_port},
                                        $C->YNISON_REDIRECT_PATH(), $self->_headers);
        if (!$ok) {
            $self->{log}->event('error', transport => 'ws', conn => $conn, reason => $reason);
            return undef if $self->_auth_reject($reason);
            return undef;
        }
        my $deadline = $self->{clock}->() + $C->REDIRECT_TIMEOUT();
        while ($self->{clock}->() <= $deadline) {
            my $ev = $t->wait_event(0.5);
            if ($ev && $ev->{type} eq 'text') {
                $gw = $ev->{json};
                last;
            }
            last if !$t->is_open;
        }
        $t->close;
    }
    if (!$gw || ref $gw ne 'HASH' || !$gw->{host}) {
        $self->{log}->event('error', transport => $self->{transport}, conn => $conn, reason => ($why || 'no redirect'));
        if (defined $auth && $auth == 401) {
            $self->{exit_code} = 2;
            $self->{log}->event('token_expired', transport => $self->{transport}, conn => $conn);
            return undef;
        }
        return undef if $self->{exit_code};
        return undef;
    }
    $self->{log}->frame(dir => 'in', transport => $self->{transport}, conn => $conn,
                        type => 'redirect', frame => $gw);
    $self->{log}->event('redirect', transport => $self->{transport}, conn => $conn,
                        host => "$gw->{host}", session_id => "$gw->{session_id}");
    return $gw;
}

sub _auth_reject {
    my ($self, $reason) = @_;
    return 0 unless defined $reason && $reason =~ /HTTP 401/;
    $self->{exit_code} = 2;
    $self->{log}->event('token_expired', transport => $self->{transport});
    return 1;
}

sub _state_channel {
    my ($self, $gw, $policy) = @_;
    my ($host, $port) = split /:(\d+)$/, "$gw->{host}";
    $port //= $C->YNISON_PORT();
    $self->{conn}++;
    my $conn = $self->{conn};
    my $tap  = sub { my ($dir, $bytes) = @_; $self->{log}->raw(dir => $dir, conn => $conn, bytes => $bytes) };
    my $t;
    if ($self->{transport} eq 'grpc') {
        $t = SniffGrpc->new(tls => $self->{tls}, tap => $tap, logger => $self->{logger});
        my ($ok, $why) = $t->open_state($host, $port, $self->_headers($gw->{redirect_ticket}, $gw->{session_id}));
        if (!$ok) {
            $self->{log}->event('error', transport => 'grpc', conn => $conn, reason => $why);
            $policy->on_transport_failure;
            $t->close;
            return;
        }
    }
    else {
        $t = SniffWS->new(tls => $self->{tls}, tap => $tap, logger => $self->{logger});
        my ($ok, $why) = $t->connect($host, $port, $C->YNISON_STATE_PATH(),
                                     $self->_headers($gw->{redirect_ticket}, $gw->{session_id}));
        if (!$ok) {
            $self->{log}->event('error', transport => 'ws', conn => $conn, reason => $why);
            $t->close;
            return if $self->_auth_reject($why);
            $policy->on_transport_failure;
            return;
        }
    }
    $self->_pump($t);
    $self->{log}->event('connect', transport => $self->{transport}, conn => $conn, host => "$host:$port");

    my $ka = $gw->{keep_alive_params};
    my $interval = $ka && $ka->{keep_alive_time_seconds}
        ? 0 + $ka->{keep_alive_time_seconds} : $C->WS_HEARTBEAT_DEFAULT();
    my $pong_sec = $ka && $ka->{keep_alive_timeout_seconds}
        ? 0 + $ka->{keep_alive_timeout_seconds} : $C->WS_PING_TIMEOUT_DEFAULT();

    # The registration pair: everything the protocol mandates, nothing more.
    my @register = (
        ['update_full_state', Plugins::yandex::Ynison::Message::update_full_state(
            device       => $self->_device_block,
            player_state => Plugins::yandex::Ynison::Message::empty_player_state($self->{device_id}),
        )],
        ['update_session_params', Plugins::yandex::Ynison::Message::update_session_params(0)],
    );
    for my $pair (@register) {
        my ($type, $frame) = @$pair;
        $self->{log}->frame(dir => 'out', transport => $self->{transport}, conn => $conn,
                            type => $type,
                            defined $frame->{rid} ? (rid => $frame->{rid}) : (),
                            frame => $frame);
        $t->send_text(JSON::XS::VersionOneAndTwo::encode_json($frame));
        $self->_pump($t);
    }

    my $hb_next     = $self->{clock}->() + $interval;
    my $pong_wait   = 0;
    my $open        = 1;
    while ($open && !$self->{stop}->() && !$self->{exit_code}) {
        my $ev = $t->wait_event(0.5);
        if ($ev) {
            $open = $self->_on_event($t, $ev, $policy, $conn, \$pong_wait);
        }
        my $now = $self->{clock}->();
        if ($now >= $hb_next) {
            if ($self->{transport} eq 'grpc') {
                $t->send_ping_tick;
            }
            else {
                $t->send_ping;
                $pong_wait = $now + $pong_sec;
            }
            $self->_pump($t);
            $hb_next = $now + $interval;
        }
        if ($self->{transport} eq 'ws' && $pong_wait && $now > $pong_wait) {
            $self->{log}->event('error', transport => 'ws', conn => $conn, reason => "no pong within ${pong_sec}s");
            $policy->on_transport_failure;
            $t->close;
            $open = 0;
        }
    }
    $t->close;
    return;
}

sub _on_event {
    my ($self, $t, $ev, $policy, $conn, $pong_ref) = @_;
    $$pong_ref = 0;                                    # any inbound satisfies the pong wait
    my $type = $ev->{type};
    if ($type eq 'text') {
        my $json = $ev->{json};
        my ($kind, $err) = Plugins::yandex::Ynison::Message::parse_frame($json);
        $self->{log}->frame(dir => 'in', transport => $self->{transport}, conn => $conn,
                            type => ($kind eq 'error' ? 'error' : _type_of($json, $kind)),
                            defined $json->{rid} ? (rid => $json->{rid}) : (),
                            frame => $json);
        $policy->on_healthy;
        return 1 unless $kind eq 'error';
        my $d = Plugins::yandex::Ynison::Message::error_details($err);
        $self->{log}->event('error_frame', conn => $conn,
                            code => $d->{code}, grpc_code => $d->{grpc_code},
                            go_away_s => $d->{go_away_s}, message => $d->{message});
        $self->{log}->event('go_away', conn => $conn, seconds => $d->{go_away_s}) if $d->{go_away_s};
        $policy->on_server_error(defined $d->{code} && $d->{code} ne '' ? $d->{code} : undef,
                                 go_away => $d->{go_away_s}, grpc_code => $d->{grpc_code});
        if ($d->{code} eq $C->ERR_UNAUTHENTICATED()) {
            $self->{exit_code} = 2;
            $self->{log}->event('token_expired', transport => $self->{transport}, conn => $conn);
            return 0;
        }
        return 1;    # the server may keep the channel open after a soft error
    }
    if ($type eq 'ping')  { $t->send_pong; $self->_pump($t); return 1 }
    if ($type eq 'pong')  { return 1 }
    if ($type eq 'close') {
        $self->{log}->event('close', transport => $self->{transport}, conn => $conn,
                            code => $ev->{code}, reason => $ev->{reason});
        return 0;
    }
    $self->{log}->event('error', transport => $self->{transport}, conn => $conn, reason => $ev->{reason});
    $policy->on_transport_failure;
    return 0;
}

sub _pump {
    my ($self, $t) = @_;
    return unless $t->has_out;
    my $bytes = $t->out_bytes;
    return unless length $bytes;
    return unless my $sock = $t->socket;
    syswrite($sock, $bytes);    # best effort; failures surface in the read path
    return;
}

sub _doze {
    my ($self, $seconds) = @_;
    $seconds = 0.5 if !defined $seconds || $seconds < 0;
    $self->{log}->event('reconnect_wait', delay => 0 + $seconds);
    my $until = $self->{clock}->() + $seconds;
    while (!$self->{stop}->() && $self->{clock}->() < $until) {
        $self->{doze}->(0.2);
    }
    return;
}

sub _type_of {
    my ($frame, $kind) = @_;
    my ($k) = grep { /^(update_|sync_)/ } keys %$frame;
    return $k if $k;
    # the server pushes the bare FullState (player_state/devices/...) without
    # the update_ wrapper - it is the update_full_state content, inbound.
    return 'update_full_state' if ($kind // '') eq 'state';
    return 'other';
}

1;
