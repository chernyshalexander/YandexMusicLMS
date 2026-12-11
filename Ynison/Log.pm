package Plugins::yandex::Ynison::Log;

=encoding utf8

=head1 NAME

Plugins::yandex::Ynison::Log - the Slim logger bridge of the Ynison client

=head1 DESCRIPTION

One place for the (level, message) -> Slim::Utils::Log mapping that used to
be copy-pasted wherever Ynison code logs without an injected logger (the
Adapter on_event/logger/fallback paths, the transport factory in Plugin.pm):

    method_for($level)   'error'->error, 'warn'->warn, everything else->info
                         (LMS logs carry no debug-facing channel here; the
                         Client's debug lines surface as info, as before)
    plugin_logger()      a closure sub { ($level, $msg) => ... } with the
                         "Ynison[$prefix] $msg" tag; LMS log viewers color by
                         substring, so the tag doubles as the severity hook

Slim-aware: calls Slim::Utils::Log at runtime (full-qualified, no compile-time
require - the test harness stubs it). The pure modules keep taking a logger by
injection and never touch this package (01_purity.t).

=cut

use strict;
use warnings;

use Exporter ();

our @ISA       = ('Exporter');
our @EXPORT_OK = qw(method_for plugin_logger);
our %EXPORT_TAGS = (all => \@EXPORT_OK);

sub method_for {
    my ($level) = @_;
    return $level eq 'error' ? 'error' : $level eq 'warn' ? 'warn' : 'info';
}

sub plugin_logger {
    my ($prefix) = @_;
    $prefix = defined $prefix && length $prefix ? $prefix : 'new';
    return sub {
        my ($level, $msg) = @_;
        my $m = method_for($level);
        Slim::Utils::Log::logger('plugin.yandex')->$m("Ynison[$prefix] $msg");
    };
}

1;
