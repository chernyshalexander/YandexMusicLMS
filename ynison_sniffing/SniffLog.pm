package SniffLog;

=encoding utf8

=head1 NAME

SniffLog - the JSONL logger of the Ynison sniffer

=head1 DESCRIPTION

One JSON object per line, three kinds keyed by C<kind>: C<frame> (a decoded
protocol message), C<event> (connection lifecycle), C<raw> (a socket chunk
before decoding, base64; only with C<raw => 1>). Daily files
C<events-YYYYMMDD.jsonl> / C<raw-YYYYMMDD.jsonl>; when a file grows past
C<max_mb> it is closed, gzipped as C<events-YYYYMMDD-NN.jsonl.gz> and a fresh
file continues. Every write is autoflushed: a line is written whole or not at
all. No Slim, no sockets.

=cut

use strict;
use warnings;

use File::Path qw(make_path);
use IO::Compress::Gzip qw(gzip);
use JSON::XS::VersionOneAndTwo ();
use MIME::Base64 ();
use POSIX qw(strftime);
use Time::HiRes ();

sub new {
    my ($class, %o) = @_;
    my $dir = $o{dir} or die 'SniffLog: dir required';
    make_path($dir) unless -d $dir;
    return bless {
        dir       => $dir,
        max_bytes => ($o{max_mb} // 100) * 1024 * 1024,
        raw       => $o{raw} ? 1 : 0,
        ev        => { fh => undef, name => undef, seq => 0 },
        rw        => { fh => undef, name => undef, seq => 0 },
    }, $class;
}

sub _ts {
    my $t = Time::HiRes::time();
    my $sec = int $t;
    return strftime('%Y-%m-%dT%H:%M:%S', gmtime($sec)) . sprintf('.%03dZ', int(($t - $sec) * 1000));
}

sub _day { strftime('%Y%m%d', gmtime()) }

# The next rotation index for (prefix, day): one above the highest archive
# already in the log dir, so a restart does not clobber earlier archives.
sub _next_seq {
    my ($dir, $prefix, $day) = @_;
    my $max = -1;
    for my $f (glob("$dir/$prefix-$day-*.jsonl.gz")) {
        $max = $1 if $f =~ /-(\d+)\.jsonl\.gz$/ && $1 > $max;
    }
    return $max < 0 ? 0 : $max;
}

sub _fh_for {
    my ($self, $st, $prefix) = @_;
    my $day = _day();
    my $name = "$prefix-$day.jsonl";
    return $st->{fh} if defined $st->{fh} && $st->{name} eq $name;
    close $st->{fh} if $st->{fh};
    my $path = "$self->{dir}/$name";
    $st->{seq} = _next_seq($self->{dir}, $prefix, $day);
    open $st->{fh}, '>>', $path or die "SniffLog: $path: $!";
    $st->{fh}->autoflush(1);
    $st->{name} = $name;
    return $st->{fh};
}

sub _rotate {
    my ($self, $st, $prefix) = @_;
    my $path = "$self->{dir}/$st->{name}";
    close $st->{fh};
    $st->{fh} = undef;
    $st->{seq}++;
    my $gz = sprintf('%s-%s-%02d.jsonl.gz', $prefix, _day(), $st->{seq});
    gzip($path => "$self->{dir}/$gz") or die "SniffLog: gzip $path: $!";
    unlink $path;
    open $st->{fh}, '>>', $path or die "SniffLog: $path: $!";
    $st->{fh}->autoflush(1);
    return;
}

sub _emit {
    my ($self, $st, $prefix, $obj) = @_;
    $self->_fh_for($st, $prefix);
    if (-s "$self->{dir}/$st->{name}" > $self->{max_bytes}) {
        $self->_rotate($st, $prefix);
    }
    print { $st->{fh} } JSON::XS::VersionOneAndTwo::encode_json($obj), "\n";
    return;
}

sub frame {
    my ($self, %a) = @_;
    $self->_emit($self->{ev}, 'events', {
        ts        => _ts(),
        kind      => 'frame',
        dir       => "$a{dir}",
        transport => "$a{transport}",
        conn      => 0 + ($a{conn} // 0),
        type      => ($a{type} // 'other'),
        (exists $a{rid} ? (rid => "$a{rid}") : ()),
        frame     => $a{frame},
    });
    return;
}

sub event {
    my ($self, $name, %detail) = @_;
    $self->_emit($self->{ev}, 'events', {
        ts    => _ts(),
        kind  => 'event',
        event => $name,
        (%detail ? (detail => \%detail) : ()),
    });
    return;
}

sub raw {
    my ($self, %a) = @_;
    return unless $self->{raw};
    $self->_emit($self->{rw}, 'raw', {
        ts        => _ts(),
        kind      => 'raw',
        dir       => "$a{dir}",
        conn      => 0 + ($a{conn} // 0),
        len       => length($a{bytes}),
        bytes_b64 => MIME::Base64::encode_base64($a{bytes}, ''),
    });
    return;
}

sub close {
    my ($self) = @_;
    close $_->{fh} for grep { $_->{fh} } $self->{ev}, $self->{rw};
    $self->{ev}{fh} = undef;
    $self->{rw}{fh} = undef;
    return;
}

1;
