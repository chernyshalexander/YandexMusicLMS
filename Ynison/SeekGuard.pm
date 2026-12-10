package Plugins::yandex::Ynison::SeekGuard;

=encoding utf8

=head1 NAME

Plugins::yandex::Ynison::SeekGuard - tell a genuine app seek from a steady
phone-vs-player position offset

=head1 DESCRIPTION

The remote status carries an interpolated playback position. Comparing it with
the local player position and seeking on any difference is wrong: LMS starts
audio late (fetch, moov parse, demux, buffer fill), so the phone's timeline
runs a steady 5-9 s ahead while both clocks advance at the same speed. Seeking
on that offset closes and reopens the stream (MP4 resume), which makes the
player fall even further behind - a self-sustaining stutter loop. Live
evidence 2026-12-10: every "Incoming seek from app" line was followed ~100 ms
later by "MP4 resume", several times per track while only the volume was being
changed on the phone.

A genuine app seek is different: it moves the REMOTE timeline itself, i.e. the
position steps by seconds between two consecutive frames instead of advancing
1:1 with elapsed time. C<decide> tracks that timeline and reports a seek only
for a discontinuity, when the player is not already at the target, and outside
the post-action grace window (inside it only a divergence far beyond any
buffer lag counts, so a real seek right after a track start still works).

=head1 METHODS

=over

=item new()

=item reset()

Forget the baseline (track change, reconnect).

=item decide(%args) -> 0|1

    track       => remote track id
    remote_ms   => interpolated remote position in ms
    local_s     => local player position in seconds (undef when unknown)
    now         => wall clock seconds
    paused      => remote paused flag (progress freezes while paused)
    grace_until => do not act on small jumps before this time

Returns 1 when the caller should execute a seek to C<remote_ms>.

=back

=cut

use strict;
use warnings;

use Plugins::yandex::Ynison::Constants ();

my $C = 'Plugins::yandex::Ynison::Constants';

sub new { my ($class, %o) = @_; return bless {}, $class }

sub reset {
    my ($self) = @_;
    $self->{track}     = undef;
    $self->{remote_ms} = undef;
    $self->{at}        = undef;
    $self->{paused}    = 0;
    return;
}

sub decide {
    my ($self, %a) = @_;
    my $track  = defined $a{track} ? "$a{track}" : '';
    my $remote = 0 + ($a{remote_ms} // 0);
    my $now    = 0 + ($a{now} // 0);
    my $paused = $a{paused} ? 1 : 0;
    my $local  = defined $a{local_s} ? 0 + $a{local_s} : undef;
    my $grace  = 0 + ($a{grace_until} // 0);

    my $first = !defined $self->{remote_ms} || $track ne ($self->{track} // '');
    my ($prev_remote, $prev_at, $prev_paused) =
        ($self->{remote_ms}, $self->{at}, $self->{paused} // 0);

    # This frame becomes the baseline even when the verdict is "no seek": the
    # guard follows whatever timeline the app is on (a constant offset must
    # stay a constant offset).
    $self->{track}     = $track;
    $self->{remote_ms} = $remote;
    $self->{at}        = $now;
    $self->{paused}    = $paused;

    return 0 if $first;

    my $elapsed = $now - ($prev_at // $now);
    $elapsed = 0 if $elapsed < 0;              # the wall clock went backwards
    # While paused the remote progress is frozen; otherwise it advances 1:1.
    my $expected = 0 + $prev_remote + ($prev_paused ? 0 : $elapsed * 1000);
    my $jump = $remote - $expected;
    # Asymmetric thresholds: a forward 5-14 s step is the volume-drag artifact
    # (the app authors a frame from a display 6-9 s ahead of the timeline) and
    # must not reopen the stream; real forward drags move tens of seconds.
    my $min_jump = $jump > 0 ? $C->SEEK_MIN_JUMP_FORWARD() : $C->SEEK_MIN_JUMP();
    return 0 if abs($jump) < $min_jump * 1000;

    # A discontinuity alone is not enough: the player may already be there.
    my $delta = defined $local ? abs($remote / 1000 - $local) : undef;
    return 0 if defined $delta && $delta < $C->SEEK_MIN_LOCAL_DELTA();

    # Inside grace only a divergence far beyond any buffer lag is honored, so
    # a real seek right after a track start or resume still passes.
    if ($now < $grace) {
        return 0 if !defined $delta || $delta < $C->SEEK_GRACE_BYPASS_DELTA();
    }
    return 1;
}

1;
