package Plugins::yandex::Ynison::Adapter;

=encoding utf8

=head1 NAME

Plugins::yandex::Ynison::Adapter - the seam between the from-scratch client and the legacy Plugin.pm

=head1 DESCRIPTION

Wraps Ynison::Client with the method surface and compat fields legacy
Plugin.pm expects (update_state, update_cached_queue, get_current_progress_ms,
send_volume_update, radio_replenish, skip_forward/skip_back, the
{yandex_queue}/{syncing_from_yandex}/{seek_grace_until}/{prefetch_inflight}/
{we_are_active}/{sent_paused} fields). The listener receives the legacy frame
shape plus the client's classification flags; the compat cache {yandex_queue}
is updated ONLY by update_cached_queue (lesson L5); radio_replenish keeps the
200-item window and extends the cache too (lesson L7); skip publishes the
neighbour in playback order with a published-index dedup. Slim is used only
for the device-id preference and the fallback timers.

=cut

# The seam between the from-scratch client (Ynison/Client.pm) and the legacy
# Plugin.pm expectations. The listener receives the legacy frame shape plus
# the client's classification flags; the compat cache {yandex_queue} is
# updated ONLY by update_cached_queue (lesson L5); radio_replenish keeps the
# 200-item window and extends the cache too (lesson L7).

use strict;
use warnings;

use Storable qw(dclone);
use Time::HiRes ();

use Slim::Utils::Log;
use Slim::Utils::Prefs;

use Plugins::yandex::Ynison::Client ();
use Plugins::yandex::Ynison::Constants ();
use Plugins::yandex::Ynison::Log ();
use Plugins::yandex::Ynison::Message ();

my $C = 'Plugins::yandex::Ynison::Constants';

sub new {
    my ($class, $player, $token, $user_id, %o) = @_;
    return unless $player && $token && $user_id;
    my $clock = $o{clock} // sub { Time::HiRes::time() };
    my $api;
    if ($o{scheduler}) { $api = $o{scheduler} }
    else {
        require Slim::Utils::Timers;
        $api = {
            set  => sub { my ($delay, $cb) = @_; Slim::Utils::Timers::setTimer($player, Time::HiRes::time() + $delay, $cb) },
            kill => sub { my ($h) = @_; Slim::Utils::Timers::killSpecific($h) },
        };
    }
    my $device_id = $o{device_id} // _device_id_for($player);
    my $self = bless {
        client        => $player,
        device_id     => $device_id,
        yandex_queue  => undef,
        syncing_from_yandex => 0,
        seek_grace_until    => 0,
        prefetch_inflight   => 0,
        we_are_active       => 0,
        sent_paused         => 0,
        debug_mode          => 0,
        engine              => 'new',
        last_frame          => undef,
        listeners           => [],
        status_timer        => undef,
        status_tick_s       => $o{status_tick_s} // 30,
        logger              => $o{logger},
        clock               => $clock,
    }, $class;
    $self->{_client} = Plugins::yandex::Ynison::Client->new(
        token => $token, user_id => $user_id,
        device => {
            device_id   => $device_id,
            title       => $player->name . ' (LMS)',
            app_name    => $C->APP_NAME(),
            app_version => $C->APP_VERSION(),
        },
        can_be_player => 1,
        convergence => 1,                                   # probe the redirector when lonely
        get_volume => sub { ($player->volume || 0) / 100 },
        on_state => sub { $self->_on_client_state($_[0]) },
        on_event => Plugins::yandex::Ynison::Log::plugin_logger(),   # the client's only log channel: surface it
        on_reclaim => sub { $self->update_state; $self->{_client}->set_active_device($device_id) },
        transport_factory => $o{transport_factory},
        logger => Plugins::yandex::Ynison::Log::plugin_logger(),     # Transport/_log passthrough: surface in server.log
        scheduler => $api, clock => $clock,
    );
    $self->{scheduler_hook} = $api;
    $self->_arm_status_tick;
    return $self;
}

# The same preference key as the legacy engine (constraint 11): switching
# engines keeps the device's identity. 16 hex chars, like the legacy generator.
sub _device_id_for {
    my ($player) = @_;
    my $prefs = preferences('plugin.yandex');
    my $key = 'ynison_device_id_' . $player->id;
    my $id = $prefs->get($key);
    unless ($id) {
        $id = sprintf('%08x%08x', int(rand(0xffffffff)), int(rand(0xffffffff)));
        $prefs->set($key, $id);
    }
    return $id;
}

# --- legacy seam ----------------------------------------------------------------
sub on_state   { my ($self, $cb) = @_; push @{ $self->{listeners} }, $cb; return }
sub connect {
    my ($self) = @_;
    $self->{_client}->connect;
    $self->_arm_status_tick;
    return;
}

# The periodic status keeps the device listed as online (legacy parity) and
# refreshes the position in the app while we play.
sub _arm_status_tick {
    my ($self) = @_;
    return unless $self->{scheduler_hook};
    my $s = $self->{scheduler_hook};
    $self->{status_timer} = $s->{set}->($self->{status_tick_s}, sub { $self->_status_tick });
    return;
}

sub _status_tick {
    my ($self) = @_;
    $self->{status_timer} = undef;
    my $c = $self->{_client};
    if ($c && $c->is_ready) {
        # Self-heal the stuck "active with an empty session queue" state even
        # when no frame arrives to trigger it (the timer runs every 30 s).
        $self->publish_local_queue;
        my $player = $self->{client};
        my $song = $player->playingSong;
        my $url = $song && $song->track ? $song->track->url : '';
        if (defined $url && $url =~ /^yandexmusic:\/\//) {
            my $dur = int(($song->duration || 0) * 1000);
            my $prog = 0;
            eval { $prog = int((Slim::Player::Source::songTime($player) || 0) * 1000) };
            my $paused = ($player->isPaused || !$player->isPlaying) ? 1 : 0;
            $c->heartbeat_status($prog, $dur, $paused);
        }
    }
    $self->_arm_status_tick;
    return;
}
sub disconnect {
    my ($self) = @_;
    if (my $h = delete $self->{status_timer}) {
        $self->{scheduler_hook}{kill}->($h) if $self->{scheduler_hook};
    }
    $self->{_client}->disconnect;
    return;
}
sub device_id  { my ($self) = @_; return $self->{device_id} }
sub is_connected { my ($self) = @_; return $self->{_client}->is_ready }
sub is_active  { my ($self) = @_; return $self->is_connected && $self->{we_are_active} }

sub update_cached_queue {
    my ($self, $player_state) = @_;
    $self->{yandex_queue} = dclone($player_state->{player_queue})
        if $player_state && ref $player_state->{player_queue} eq 'HASH';
    return;
}

sub get_current_progress_ms {
    my ($self, $status, $now_ms) = @_;
    return 0 unless $status && ref $status eq 'HASH';
    my $progress = defined $status->{progress_ms}
        && "$status->{progress_ms}" =~ /^(\d+)/ ? 0 + $1 : 0;
    my $ts = defined $status->{version} && defined $status->{version}{timestamp_ms}
        && "$status->{version}{timestamp_ms}" =~ /^(\d+)/ ? 0 + $1 : 0;
    my $paused = Plugins::yandex::Ynison::Message::truth($status->{paused});
    if (!$paused && $ts > 0) {
        $now_ms //= int($self->{clock}->() * 1000);
        my $elapsed = $now_ms - $ts;
        $elapsed = 0 if $elapsed < 0;
        my $speed = $status->{playback_speed} || 1.0;
        $speed = 1.0 if $speed <= 0;
        $progress += int($elapsed * $speed);
    }
    return Plugins::yandex::Ynison::Message::clamp_progress($progress, 0 + ($status->{duration_ms} // 0));
}

# --- inbound frames ----------------------------------------------------------------
sub _on_client_state {
    my ($self, $client) = @_;
    my $ev = $client->last_event;
    $self->{we_are_active} = $self->{device_id} eq ($client->state->active_device_id // '') ? 1 : 0;
    # A foreign-authored queue version means the queue changed elsewhere;
    # reset the skip dedup so the next legitimate skip publishes even if it
    # lands on the previously published index.
    my $q_author = (($client->state->player_queue || {})->{version} || {})->{device_id} // '';
    $self->{published_index} = undef
        if $q_author ne '' && $q_author ne $self->{device_id};
    my $ps = $client->state->player_state;
    $self->{_frames} = ($self->{_frames} // 0) + 1;
    my $frame = {
        ping => 0,
        device_id                 => $self->{device_id},
        frame_no                  => $self->{_frames},   # ties the Plugin's decision lines to this frame
        player_state              => $ps,
        active_device_id_optional => $client->state->active_device_id,
        devices                   => $client->state->devices,
        echo                      => $ev->{is_echo} ? 1 : 0,
        relay                     => $ev->{status_is_relay} ? 1 : 0,
        item_changed              => $ev->{item_changed} ? 1 : 0,
        active_changed            => $ev->{active_changed} ? 1 : 0,
        suppress_status           => $ev->{suppress_status} ? 1 : 0,
        engine                    => 'new',
    };
    $self->{last_frame} = $frame;

    # Live visibility. EVERY inbound frame is logged (diagnostics 2026-12-10:
    # a phone command that changes nothing on LMS leaves no other trace - the
    # command IS a frame, and a frame that used to be skipped silently was
    # invisible). The roster is a one-time block on the first frame.
    {
        my $st = $client->state;
        my $stt = $st->status || {};
        my $s_author = (($stt->{version} || {})->{device_id} // '');
        my $q_author = ((($st->player_queue || {})->{version} || {})->{device_id} // '');
        my $who = sub {
            my ($id) = @_;
            return '-' unless defined $id && length $id;
            return 'US' if $id eq $self->{device_id};
            return substr($id, 0, 6) . '…';
        };
        $self->_log('info', sprintf(
            'f%d: track=%s idx=%s paused=%d active=%s echo=%d relay=%d item=%d act_chg=%d suppress=%d prog=%s dur=%s author=%s qauthor=%s',
            $self->{_frames},
            $st->current_track_id // '-', $st->current_index, $st->is_paused,
            $who->($st->active_device_id),
            $ev->{is_echo} ? 1 : 0, $ev->{status_is_relay} ? 1 : 0,
            $ev->{item_changed} ? 1 : 0, $ev->{active_changed} ? 1 : 0, $ev->{suppress_status} ? 1 : 0,
            $stt->{progress_ms} // '-', $stt->{duration_ms} // '-',
            $who->($s_author), $who->($q_author)));

        if ($self->{_frames} == 1) {                 # one-time roster: prove our device is published
            for my $d (@{ $st->devices }) {
                my $info = $d->{info} || {};
                $self->_log('info', sprintf('  device: %s%s [%s] app=%s ver=%s offline=%d',
                    ($info->{device_id} // '') eq $self->{device_id} ? '* ' : '  ',
                    $info->{title} // '?', $info->{type} // '?',
                    $info->{app_name} // '?', $info->{app_version} // '-',
                    Plugins::yandex::Ynison::Message::truth($d->{is_offline})));
            }
        }
    }
    for my $cb (@{ $self->{listeners} }) {
        eval { $cb->($frame) };
        $self->_log('error', "listener error: $@") if $@;
    }
    return;
}

# --- outbound: mirror LMS playback into Ynison -----------------------------------
sub update_state {
    my ($self, %opts) = @_;
    my $say = sub { $self->_log('info', 'publish: ' . $_[0]) };    # diagnostics 2026-12-10
    if ($self->{syncing_from_yandex}) {
        $say->('not sent - a phone frame is being applied right now (syncing_from_yandex)');
        return;
    }
    my $client = $self->{client};
    if (!$self->{_client}->is_ready) {
        $say->('not sent - the Ynison channel is not connected');
        return;
    }
    unless ($client->isPlaying || $client->isPaused) {
        $say->('not sent - the LMS player is neither playing nor paused');
        return;
    }

    my $song = $client->playingSong;
    my ($track_id) = $song && $song->track ? ($song->track->url =~ /yandexmusic:\/\/(\d+)/) : ();
    if (!$track_id) {
        return unless $opts{allow_empty};
        # Local override: publish an empty queue so the phone drops the session.
        $say->('empty queue - the LMS player is on non-Yandex content');
        $self->{_client}->set_player_state(Plugins::yandex::Ynison::Message::empty_player_state($self->{device_id}));
        return;
    }

    my $paused = ($client->isPaused || !$client->isPlaying) ? 1 : 0;
    my $dur_ms = $song ? int(($song->duration || 0) * 1000) : 0;
    my $prog_ms = 0;
    eval { $prog_ms = int((Slim::Player::Source::songTime($client) || 0) * 1000) };
    $prog_ms = Plugins::yandex::Ynison::Message::clamp_progress($prog_ms, $dur_ms);

    my $cache = $self->{yandex_queue};
    my $list = $cache && $cache->{playable_list} ? $cache->{playable_list} : [];
    my $our_index;
    for my $i (0 .. $#$list) {
        if (($list->[$i]{playable_id} // '') eq ($track_id // '')) { $our_index = $i; last }
    }
    if (!defined $our_index) {
        # The LMS track is not part of the Ynison queue: publish an empty state.
        if (!$opts{allow_empty}) {
            $say->("not sent - LMS track $track_id is not in the Ynison queue (a locally started queue, e.g. a DSTM wave: the phone keeps showing the old queue)");
            return;
        }
        $say->("empty queue - LMS track $track_id is not in the Ynison queue");
        $self->{_client}->set_player_state(Plugins::yandex::Ynison::Message::empty_player_state($self->{device_id}));
        return;
    }

    # Same playback as the retained queue: report the position only.
    my $r = $self->{_client}->report_status($prog_ms, $dur_ms, $paused, strict => $opts{strict} ? 1 : 0);
    $say->(sprintf('status track %s (queue idx %d) prog=%d dur=%d paused=%d -> %s',
        $track_id, $our_index, $prog_ms, $dur_ms, $paused,
        $r ? 'sent' : 'not sent (the guard, if not logged just above, is "status unchanged": nothing new for Ynison)'));
    return;
}

sub send_volume_update {
    my ($self) = @_;
    return unless $self->{_client}->is_ready;
    $self->{_client}->set_volume(($self->{client}->volume || 0) / 100);
    return;
}

# --- self-heal: publish the LMS playlist when the session queue is empty -------
# When the server names us the active device but its player_queue is empty, the
# phone (now a remote controller) has nothing to play, pause or skip: a
# status-only frame can only mirror play/pause, and the LMS playlist stays
# stuck. The server clears the queue when the previous session goes away
# (logged 2026-12-11 12:01-12:12: after the restart the phone re-selected
# SqueezePlay, active=US with track=- idx=-1; only volume worked until the
# device was re-selected by hand). The active player owns the queue, so
# republish the LMS playlist - the session then has something to control.
sub publish_local_queue {
    my ($self) = @_;
    my $c = $self->{_client};
    return 0 unless $c->is_ready;
    return 0 unless $c->state->is_active;

    # Never overwrite a real queue, whether it is ours or the phone's.
    my $srv_q = $c->state->player_queue;
    return 0 if $srv_q && ref $srv_q->{playable_list} eq 'ARRAY' && @{ $srv_q->{playable_list} };

    # A heal attempt per dedup window; the server echo normally makes the
    # session queue non-empty before the next frame, so this only throttles
    # the retries of an update the server did not accept.
    my $now = $self->{clock}->();
    return 0 if $self->{local_publish_at} && $now - $self->{local_publish_at} < 2;

    my $player = $self->{client};
    my $song = $player->playingSong or return 0;
    my $track = $song->track or return 0;
    my ($cur_id) = ('' . $track->url) =~ m{^yandexmusic://(?:track/)?(\d+)};
    return 0 unless $cur_id;

    # The LMS playlist in playback order (shufflelist maps playlist positions
    # to the order the player actually plays), filtered to Yandex tracks.
    require Slim::Player::Playlist;
    my $playlist = eval { Slim::Player::Playlist::playList($player) } || [];
    my $order = eval { Slim::Player::Playlist::shuffleList($player) } || [ 0 .. $#$playlist ];
    my (@ids, $cur);
    for my $i (0 .. $#$order) {
        my $entry = $playlist->[ $order->[$i] ];
        my $url = !defined $entry ? '' : ref $entry ? eval { $entry->url } : $entry;
        my ($id) = (defined $url ? $url : '') =~ m{^yandexmusic://(?:track/)?(\d+)};
        next unless defined $id;
        push @ids, { playable_id => $id, playable_type => 'TRACK' };
        $cur = $#ids if $i == ($song->index // -1);
    }
    if (!defined $cur) {                       # no shufflelist match: fall back to the id
        for my $i (0 .. $#ids) {
            if ($ids[$i]{playable_id} eq $cur_id) { $cur = $i; last }
        }
    }
    return 0 unless @ids && defined $cur;

    # Same 200-item cap as the radio window; a longer LMS playlist keeps a
    # window around the current item so the published index stays meaningful.
    my $window = $C->QUEUE_WINDOW();
    if (@ids > $window) {
        my $start = $cur - int($window / 2);
        $start = 0 if $start < 0;
        $start = @ids - $window if $start > @ids - $window;
        splice(@ids, 0, $start);
        $cur -= $start;
    }

    my $dur_ms = int(($song->duration || 0) * 1000);
    my $prog_ms = 0;
    eval { $prog_ms = int((Slim::Player::Source::songTime($player) || 0) * 1000) };
    $prog_ms = Plugins::yandex::Ynison::Message::clamp_progress($prog_ms, $dur_ms);

    my $version = Plugins::yandex::Ynison::Message::new_version($self->{device_id});
    my $queue = {
        current_playable_index => $cur,
        playable_list          => \@ids,
        options                => { repeat_mode => 'NONE' },
        entity_id              => '',
        entity_type            => 'VARIOUS',
        entity_context         => 'BASED_ON_ENTITY_BY_DEFAULT',
        from_optional          => '',
        version                => $version,
    };
    my $state = {
        status => {
            progress_ms    => Plugins::yandex::Ynison::Message::i64($prog_ms),
            duration_ms    => Plugins::yandex::Ynison::Message::i64($dur_ms),
            paused         => ($player->isPaused || !$player->isPlaying) ? \1 : \0,
            playback_speed => 1.0,
            version        => $version,
        },
        player_queue => $queue,
    };

    return 0 unless $c->set_player_state($state);

    $self->{local_publish_at} = $now;
    # The compat cache must follow, or a later update_state looks the LMS
    # track up in the stale (empty) list, finds nothing and stays silent.
    $self->{yandex_queue} = dclone($queue);

    $self->_log('info', sprintf(
        'publish: local queue %d tracks idx %d (active with an empty session queue)',
        scalar @ids, $cur));
    return 1;
}

# --- skip: publish the neighbour in the playback order --------------------------
sub _publish_neighbour {
    my ($self, $delta) = @_;
    return unless $self->{_client}->is_ready;
    my $queue = $self->{_client}->state->player_queue or return;
    my $list = $queue->{playable_list} or return;
    my $idx = $queue->{current_playable_index} // -1;
    my $next = $idx + $delta;
    return if $next < 0 || $next > $#$list;
    return $self->publish_index($next);
}

# The natural-advance counterpart of skip: LMS moved to $idx on its own (the
# previous track finished), while the phone's queue still points at the old
# index. The active device owns the queue progression - publishing the
# advancement here is what stops a natural finish from being reverted into a
# one-song loop (logged 2026-12-10, a wave stuck on one track).
sub publish_index {
    my ($self, $idx) = @_;
    return 0 unless $self->{_client}->is_ready;
    return 0 unless defined $idx && $idx >= 0;
    my $queue = dclone($self->{_client}->state->player_queue) or return 0;
    my $list = $queue->{playable_list} or return 0;
    return 0 if $idx > $#$list;
    return 1 if defined $self->{published_index} && $idx == $self->{published_index};
    $self->{published_index} = $idx;
    $queue->{current_playable_index} = $idx;
    $queue->{version} = Plugins::yandex::Ynison::Message::new_version($self->{device_id});
    my $ps = dclone($self->{_client}->state->player_state);
    $ps->{player_queue} = $queue;
    $ps->{status} = {
        progress_ms => '0', duration_ms => '0',
        paused => \0, playback_speed => 1.0,
        version => Plugins::yandex::Ynison::Message::new_version($self->{device_id}),
    };

    # The compat cache must follow, or every later update_state() looks the
    # current track up in a stale list, finds nothing and stays silent: the
    # phone then shows the previous index for as long as the queue lives
    # (logged 2026-12-10: half an hour on "idx 1" while LMS played on).
    if (my $cache = $self->{yandex_queue}) {
        $cache = dclone($cache);
        $cache->{current_playable_index} = $idx;
        $cache->{version} = $queue->{version};
        $self->{yandex_queue} = $cache;
    }
    return $self->{_client}->set_player_state($ps) ? 1 : 0;
}

sub skip_forward { my ($self) = @_; return $self->_publish_neighbour(1) }
sub skip_back    { my ($self) = @_; return $self->_publish_neighbour(-1) }

# --- radio replenish: a 200-item window around the current item -----------------
sub radio_replenish {
    my ($self, $new_items) = @_;
    return unless $new_items && @$new_items;
    return unless $self->{_client}->is_ready && $self->{_client}->state->is_active;

    my $queue = dclone($self->{_client}->state->player_queue);
    my $list = [ @{ $queue->{playable_list} || [] }, @$new_items ];
    my $current = $queue->{current_playable_index} // -1;
    my $dropped = 0;
    if (@$list > $C->QUEUE_WINDOW()) {
        $dropped = @$list - $C->QUEUE_WINDOW();
        splice(@$list, 0, $dropped);
    }
    $queue->{playable_list} = $list;
    $queue->{current_playable_index} = $current - $dropped;
    $queue->{version} = Plugins::yandex::Ynison::Message::new_version($self->{device_id});
    my $ps = dclone($self->{_client}->state->player_state);
    $ps->{player_queue} = $queue;
    $self->{_client}->set_player_state($ps);

    # Legacy parity: extend the compat cache, or the next inbound frame looks
    # like a queue change and triggers a full rebuild (lesson L7).
    if (my $cache = $self->{yandex_queue}) {
        $cache = dclone($cache);
        my $cached = [ @{ $cache->{playable_list} || [] }, @$new_items ];
        my $d = @$cached > $C->QUEUE_WINDOW() ? @$cached - $C->QUEUE_WINDOW() : 0;
        splice(@$cached, 0, $d) if $d;
        $cache->{playable_list} = $cached;
        $cache->{current_playable_index} = ($cache->{current_playable_index} // 0) - $d;
        $cache->{version} = $queue->{version};
        $self->{yandex_queue} = $cache;
    }
    return $dropped;
}

sub debug_snapshot {
    my ($self) = @_;
    return {
        engine => 'new',
        ready  => $self->{_client}->is_ready,
        active => $self->{we_are_active},
        cache_size => $self->{yandex_queue} && $self->{yandex_queue}{playable_list}
                    ? scalar @{ $self->{yandex_queue}{playable_list} } : 0,
        client => $self->{_client}->debug_snapshot,
    };
}

{
    my $FALLBACK = Plugins::yandex::Ynison::Log::plugin_logger();
    sub _log {
        my ($self, $level, $msg) = @_;
        if (my $l = $self->{logger}) { $l->(Plugins::yandex::Ynison::Log::method_for($level), $msg); return }   # test override
        $FALLBACK->($level, $msg);
        return;
    }
}

1;
