package Plugins::yandex::Ynison::TransportBase;

=encoding utf8

=head1 NAME

Plugins::yandex::Ynison::TransportBase - the shared skeleton of the two Ynison transports

=head1 DESCRIPTION

L<Plugins::yandex::Ynison::WS::Transport> (RFC 6455 over Slim::Networking::Async)
and L<Plugins::yandex::Ynison::Grpc::Transport> (native HTTP/2 + gRPC)
advertise a drop-in-identical surface; this base class holds the parts that
used to be copy-pasted between the two files, so they cannot drift apart
silently:

    _log, _arm_write (the EV-watcher leak guard), is_open, set_heartbeat,
    set_ping_timeout, close, _fail, _teardown (the socket part),
    _on_writable (the write-queue discipline), _on_readable (the read loop),
    _hb_tick (the heartbeat re-arm)

The wire-specific parts stay in the subclasses and reach the base through
small hooks:

    _delivery_timeout($fh)   what a stalled flush means: the WS transport
                             drops the oldest frame; h2 cannot spare bytes
                             mid-stream, so it fails the connection
    _teardown_extra          subclass timers and wire state
    _hb_log                  the per-tick heartbeat log line
    _hb_liveness             the liveness policy: WS arms a pong wait; h2
                             relies on TCP keepalive instead (the Ynison
                             front never ACKs an HTTP/2 PING)
    _on_inbound($buf)        what to do with a non-empty read chunk

Slim-aware (Slim::Networking::IO::Select): deliberately NOT in the
01_purity.t whitelist.

=cut

use strict;
use warnings;

use Slim::Networking::IO::Select ();

use Plugins::yandex::Ynison::Constants ();

my $C = 'Plugins::yandex::Ynison::Constants';

# The common constructor fields; subclasses add their wire-specific ones on
# top of SUPER::new.
sub new {
    my ($class, %o) = @_;
    return bless {
        logger    => $o{logger} // sub { },
        scheduler => $o{scheduler},
        handlers  => {},
        headers   => [],
        conn      => undef,
        socket    => undef,
        test_sock => undef,
        write_q   => [],
        heartbeat => undef,          # scheduler handle
        hb_sec    => 0,
        pong_sec  => Plugins::yandex::Ynison::Constants::WS_PING_TIMEOUT_DEFAULT(),
        open      => 0,
        closed    => 0,
        write_armed => 0,            # one write watcher at a time (see _arm_write)
    }, $class;
}

sub _log { my ($self, $level, $msg) = @_; $self->{logger}->($level, $msg); return }

# Slim::Networking::IO::Select::addWrite creates a NEW EV watcher on every
# call and removeWrite stops only the LAST one. A second addWrite while a
# watcher is already armed leaks it on an always-writable fd - and a leaked
# level-triggered WRITE watcher spins the event loop at 100% CPU for as long
# as the socket lives. Arm once; clear the flag wherever removeWrite happens.
sub _arm_write {
    my ($self) = @_;
    return if $self->{write_armed};
    $self->{write_armed} = 1;
    Slim::Networking::IO::Select::addWrite($self->{socket}, sub { $self->_on_writable(@_) });
    return;
}

sub is_open { $_[0]->{open} ? 1 : 0 }

# on_error($reason, $status) — the shared failure path of both transports
# ($status is the HTTP status on a failed WS handshake, undef on the gRPC
# path where no HTTP handshake exists).
sub _fail {
    my ($self, $reason, $status) = @_;
    return if $self->{closed};
    $self->{closed} = 1;
    $self->_teardown;
    my $cb = $self->{handlers}{on_error};
    $cb->($self, $reason, $status) if $cb;
    return;
}

sub _teardown {
    my ($self) = @_;
    $self->{open} = 0;
    if (my $h = $self->{heartbeat}) {
        $self->{scheduler}{kill}->($h) if $self->{scheduler};
        $self->{heartbeat} = undef;
    }
    if (my $fh = delete $self->{socket}) {
        Slim::Networking::IO::Select::removeRead($fh);
        Slim::Networking::IO::Select::removeWrite($fh);
        eval { $fh->close } if $fh->can('close');
    }
    $self->{test_sock}   = undef;
    $self->{write_q}     = [];
    $self->{write_armed} = 0;
    $self->_teardown_extra;
    return;
}

# The subclass timers and wire state (pong wait / dial deadlines / h2 engine).
sub _teardown_extra { return }

# close(): local close; on_close is deliberately not fired — the client knows
# about its own close, and a callback here would feed the reconnect loop.
sub close {
    my ($self) = @_;
    $self->{closed} = 1;
    $self->_teardown;
    return;
}

# set_heartbeat($seconds): a heartbeat frame every $seconds while open (a WS
# ping / an h2 PING — send_ping decides).
sub set_heartbeat {
    my ($self, $sec) = @_;
    if (my $h = delete $self->{heartbeat}) {
        $self->{scheduler}{kill}->($h) if $self->{scheduler};
    }
    return unless $sec && $sec > 0 && $self->{scheduler};
    $self->{hb_sec} = $sec;
    $self->{heartbeat} = $self->{scheduler}{set}->($sec, sub { $self->_hb_tick }) if $self->{open};
    return;
}

sub set_ping_timeout { $_[0]->{pong_sec} = $_[1] if $_[1] && $_[1] > 0; return }

# The heartbeat re-arm both transports share; the log line (_hb_log) and the
# liveness policy (_hb_liveness) are the subclasses' business.
sub _hb_tick {
    my ($self) = @_;
    return unless $self->{open};
    $self->send_ping;
    $self->_log('info', $self->_hb_log);
    $self->_hb_liveness;
    $self->{heartbeat} = $self->{scheduler}{set}->($self->{hb_sec}, sub { $self->_hb_tick });
    return;
}

# Liveness policy hook: the base is a no-op (the gRPC transport keeps it that
# way — TCP keepalive does the death detection); the WS transport overrides
# this with the pong wait.
sub _hb_liveness { return }

# The write-queue discipline both transports share. The only wire-dependent
# branch is the delivery timeout: _delivery_timeout decides whether a stalled
# flush drops a frame or kills the connection.
sub _on_writable {
    my ($self, $fh) = @_;
    return unless @{ $self->{write_q} };
    my $job  = $self->{write_q}[0];
    my $data = $job->{data};

    if (time() - $job->{sent_at} > $C->WS_CONNECT_TIMEOUT()) {
        return $self->_delivery_timeout($fh);
    }
    my $n = $fh->syswrite($data);
    if (!defined $n) {
        $self->_log('info', sprintf('write: %s (queued %d)', $!, scalar @{ $self->{write_q} }))
            if $!{EAGAIN} || $!{EWOULDBLOCK};
        return if $!{EAGAIN} || $!{EWOULDBLOCK};
        $self->_fail("write error: $!");
        return;
    }
    if ($n == length $data) {
        shift @{ $self->{write_q} };
        unless (@{ $self->{write_q} }) {
            Slim::Networking::IO::Select::removeWrite($fh);
            $self->{write_armed} = 0;
        }
    }
    else {
        $job->{data} = substr($data, $n);              # partial write: keep going,
    }                                                  # the delivery timeout protects us
    return;
}

# The read loop both transports share; the payload handling (_on_inbound)
# is where WS framing and the h2 engine part ways.
sub _on_readable {
    my ($self, $fh) = @_;
    # method call: the fake sockets in tests are not IO::Handles
    my $n = $fh->sysread(my $buf, 65_536);
    if (!defined $n) {
        return if $!{EAGAIN} || $!{EWOULDBLOCK};
        $self->_fail("read error: $!");
        return;
    }
    if ($n == 0) {
        my $cb = $self->{handlers}{on_close};
        $self->{closed} = 1;
        $self->_teardown;
        $cb->($self, 1006, 'connection EOF') if $cb;
        return;
    }
    $self->_on_inbound($buf);
    return;
}

1;
