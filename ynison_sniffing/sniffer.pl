#!/usr/bin/env perl

=encoding utf8

=head1 NAME

sniffer.pl - the Ynison protocol sniffer: a passive observer device of an account session

=head1 SYNOPSIS

    perl sniffer.pl [--transport ws|grpc] [--token-file FILE] [--out DIR]
                    [--raw] [--max-mb N] [--device-id ID] [--insecure]
                    [--redirect-host HOST] [--redirect-port PORT]
                    [--user-id ID] [--quiet] [--selfcheck]

Connects to Ynison as its own device ("Ynison Sniffer"), registers once with
update_full_state + update_session_params(mute_events_if_passive=false) and
logs every session message to <out>/events-YYYYMMDD.jsonl. --raw adds the
wire-level chunk dump. Exits 2 when the token is rejected.

=cut

use strict;
use warnings;

use FindBin qw($RealBin);
use File::Basename qw(dirname);
use Getopt::Long qw(GetOptions);
use IO::Socket::INET ();
use Time::HiRes ();

use lib $RealBin;
use lib "$RealBin/lib";
use lib "$RealBin/..";

# In a repo checkout the Plugins::yandex::* modules live at the top level
# (this whole directory is installed as Plugins/yandex in the LMS tree), so
# map the package names onto the checkout paths, like the test harness does.
# BEGIN: it must be in place before `use SniffApp` compiles the engines.
BEGIN {
    unshift @INC, sub {
        my (undef, $file) = @_;
        return undef unless $file =~ m{^Plugins/yandex/(?:Ynison/)?(.+\.pm)$};
        my $path = "$RealBin/../Ynison/$1";
        $path = "$RealBin/../$1" unless -f $path;
        return undef unless -f $path;
        open my $fh, '<', $path or return undef;
        return $fh;
    };
}

use SniffApp;

my (%o, $quiet, $selfcheck, $insecure, $help);
GetOptions(
    'transport=s'    => \(my $transport),
    'token-file=s'   => \(my $token_file),
    'out=s'          => \(my $out),
    'raw'            => \($o{raw}),
    'max-mb=i'       => \(my $max_mb),
    'device-id=s'    => \(my $device_id),
    'user-id=s'      => \(my $user_id),
    'redirect-host=s' => \(my $redirect_host),
    'redirect-port=i' => \(my $redirect_port),
    'insecure'       => \$insecure,
    'quiet'          => \$quiet,
    'selfcheck'      => \$selfcheck,
    'help'           => \$help,
) or die "usage: sniffer.pl --help\n";

die "unknown --transport '$transport' (want ws or grpc)\n"
    if defined $transport && $transport !~ /^(?:ws|grpc)$/;

if ($help) {
    system('perldoc', '-T', $0);
    exit 0;
}

my $logger = sub {
    my ($level, $msg) = @_;
    return if $quiet;
    print STDERR 'sniffer[', ($level eq 'error' ? 'error' : $level eq 'warn' ? 'warn' : 'info'), "] $msg\n";
};

if ($selfcheck) { exit selfcheck($logger) }

my $repo = dirname($RealBin);
$token_file //= $ENV{YNISON_TOKEN_FILE} // "$repo/test/token.txt";
my $token = read_token($token_file);
die "no token at $token_file (use --token-file or YNISON_TOKEN_FILE)\n" unless $token;

$out //= "$RealBin/logs";
mkdir $out unless -d $out;
$transport //= 'ws';
my $device = $device_id // ensure_device_id($logger, $out, $device_id);

$SIG{TERM} = $SIG{INT} = sub { $o{stop_flag} = 1 };
$logger->('info', "sniffer starting: transport=$transport device=$device out=$out");

exit SniffApp->new(
    transport     => $transport,
    token         => $token,
    user_id       => $user_id,
    device_id     => $device,
    tls           => $insecure ? 0 : 1,
    redirect_host => $redirect_host,
    redirect_port => $redirect_port,
    out           => $out,
    raw           => $o{raw},
    max_mb        => $max_mb,
    stop          => sub { $o{stop_flag} },
    logger        => $logger,
)->run;

sub read_token {
    my ($path) = @_;
    return undef unless defined $path && -f $path;
    open my $fh, '<', $path or return undef;
    my $t = do { local $/; <$fh> };
    chomp $t;
    return $t =~ /^\s*$/ ? undef : $t;
}

sub ensure_device_id {
    my ($lg, $out, $existing) = @_;
    my $file = "$out/device_id";
    if (defined $existing) {
        open my $fh, '>', $file or die "$file: $!";
        print {$fh} $existing;
        close $fh;
        return $existing;
    }
    if (-f $file) {
        open my $fh, '<', $file or die "$file: $!";
        my $id = do { local $/; <$fh> };
        chomp $id;
        return $id if length $id;
    }
    my $id = sprintf('ynison-sniff-%08x', int(rand(0xFFFFFFFF)));
    open my $fh, '>', $file or die "$file: $!";
    print {$fh} $id;
    close $fh;
    $lg->('info', "generated a new device id: $id ($file)");
    return $id;
}

sub selfcheck {
    my ($lg) = @_;
    my @fail;
    for my $mod (qw(JSON::PP IO::Socket::SSL MIME::Base64 Digest::SHA IO::Select IO::Compress::Gzip)) {
        my $ok = eval "require $mod; 1";
        $ok ? $lg->('info', "module $mod: ok") : push @fail, "module $mod missing";
    }
    for my $eng (qw(SniffLog SniffWS SniffGrpc SniffApp)) {
        my $ok = eval "require $eng; 1";
        $ok ? $lg->('info', "engine $eng: ok") : push @fail, "engine $eng failed to load: $@";
    }
    {
        my $ok = eval {
            my $s = IO::Socket::INET->new(PeerAddr => 'ynison.music.yandex.ru', PeerPort => 443,
                                          Proto => 'tcp', Timeout => 5);
            close $s if $s;
            $s ? 1 : 0;
        };
        $ok ? $lg->('info', 'TCP 443 to ynison.music.yandex.ru: ok') : push @fail, 'no TCP route to ynison.music.yandex.ru:443';
    }
    {
        my $repo  = dirname($RealBin);
        my $path  = $ENV{YNISON_TOKEN_FILE} // "$repo/test/token.txt";
        my $token = read_token($path);
        if ($token) {
            $lg->('info', "token file $path: present");
            my $t = eval { SniffWS->new(tls => 1, logger => $lg) };
            my ($ok, $why) = $t->connect('ynison.music.yandex.ru', 443,
                Plugins::yandex::Ynison::Constants::YNISON_REDIRECT_PATH(),
                [['Authorization', "OAuth $token"], ['Origin', 'https://music.yandex.ru']]);
            if ($ok) {
                $lg->('info', 'redirector handshake: ok (the token is accepted)');
                $t->close;
            }
            elsif (($why // '') =~ /HTTP 401/) {
                push @fail, "the token is rejected (401): refresh test/token.txt";
            }
            else {
                push @fail, "redirector handshake failed: " . ($why // '?');
            }
        }
        else {
            push @fail, "no token at $path";
        }
    }
    if (@fail) {
        $lg->('error', "selfcheck FAILED: $_") for @fail;
        return 1;
    }
    $lg->('info', 'selfcheck: everything is in place');
    return 0;
}

1;
