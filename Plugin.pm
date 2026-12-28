package Plugins::yandex::Plugin;

=encoding utf8

=head1 NAME

Plugins::yandex::Plugin - Yandex Music integration plugin for LMS

=head1 DESCRIPTION

This module implements the Yandex Music plugin for the Lyrion Music Server
(LMS). It manages account storage, creates and caches Yandex API clients,
handles player event callbacks, and integrates with the LMS browsing and
playback system.

=cut

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::OPMLBased);

use Plugins::yandex::ProtocolHandler;
use Plugins::yandex::API::Async;
use Plugins::yandex::API::Common;
use Plugins::yandex::Browse;
use Plugins::yandex::Browse::InfoMenu;
use Plugins::yandex::Ynison::Constants ();
use Plugins::yandex::Ynison::Log ();
use Plugins::yandex::Ynison::Message ();
use Plugins::yandex::Ynison::SeekGuard ();
use Slim::Player::ProtocolHandlers;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Versions;

use constant CAN_IMPORTER => (Slim::Utils::Versions->compareVersions($::VERSION, '8.0.0') >= 0);

my $YN_C = 'Plugins::yandex::Ynison::Constants';

my $log;
$log = Slim::Utils::Log->addLogCategory({
    'category'     => 'plugin.yandex',
    'defaultLevel' => 'ERROR',
    'description'  => string('PLUGIN_YANDEX'),
}) || Slim::Utils::Log::logger('plugin.yandex');

my $prefs = preferences('plugin.yandex');

# Cache of API client objects keyed by Yandex user ID.
my %api_clients;
# Active Ynison session objects keyed by LMS player ID.
my %ynison_instances;
# In-memory snapshot of rendered Vibe Wheel menus keyed by client id
our %wheel_snapshots;
# Last menu list actually DELIVERED to a client as the Vibe Wheel level.
# LMS XMLBrowser re-resolves clicked item indexes against a freshly fetched
# wheel level on every click; that fresh list can have a different wave order
# (rebuild-on-play, snapshot TTL refetch) than what the client still displays.
# Intermediate resolutions must therefore be served from this delivered copy.
our %wheel_delivered_snapshots;

# Main LMS plugin lifecycle hook. Sets up preferences, compatibility handling,
# and integration with both the LMS menu system and Yandex API clients.
sub initPlugin {
    my $class = shift;

    $log->info("YANDEX: initPlugin START");

    $prefs->init({
        accounts => {},
        dontImportAccounts => {},
        max_bitrate => 'high',
        use_raw_transport => 1,
        demux_backend => 'ffmpeg',
        remove_duplicates => 1,
        show_chart => 0,
        show_new_releases => 0,
        show_new_playlists => 0,
        show_audiobooks_in_collection => 1,
        # The transport pref doubles as Ynison's master switch: 'disabled'
        # (the default) is what the old enable_ynison checkbox used to do.
        ynison_transport => 'disabled',
        # R6 of docs/ynison-v3.3-alignment-recommendations.md: when the device
        # shows up in the app's Ynison list at all. 'always' (default) keeps
        # today's 24/7 presence (a phone cast needs the device listed BEFORE
        # playback starts); 'ondemand' joins only while Yandex content plays
        # and lingers a while after it stops; 'never' is transport=disabled
        # without hiding the rest of the settings UI.
        ynison_visibility => 'always',
        ynison_ondemand_linger => 10,
        ynison_debug => 0,
        yandex_wave_presets => [],
        show_wave_wizard     => 1,
        wizard_station_type  => 'activity',
        wizard_cat_diversity => 1,
        wizard_cat_mood      => 1,
        wizard_cat_language  => 1,
        yandex_wheel_id      => undef,
        yandex_wheel_seeds   => [],
        yandex_wheel_feedbacks => [],
        vibe_wheel_rebuild_on_play => 1,
        dstm_wheel_rebuild         => 0,
        yandex_wheel_pending_seed  => undef,
        yandex_wheel_pending_time  => 0,
        show_history               => 1,
        show_resume_quick_item     => 1,
        progress_save_interval     => 30,
    });

    # Preserve compatibility with the old single-token preference by moving
    # that token into the new accounts structure.
    _migrate_legacy_token();

    # Migrate legacy max_bitrate values (64/128/192/320/flac/lossless) to quality categories.
    _migrate_legacy_quality();

    # Fold the removed enable_ynison checkbox into ynison_transport. Must run
    # before the setChange registration below so the migration's set() does
    # not trigger the (re)build handler during initPlugin.
    _migrate_ynison_transport();

    # Keep Ynison creation/cleanup in step with the ynison_transport preference.
    $prefs->setChange(\&_on_ynison_transport_change, 'ynison_transport');
    $prefs->setChange(\&_on_ynison_visibility_change, 'ynison_visibility');
    $prefs->setChange(\&_on_ynison_debug_change,     'ynison_debug');

    # Locate ffmpeg and expose its path to LMS so mp4-based media handling works.
    _register_ffmpeg_path();

    my $deps = Plugins::yandex::API::Async::check_dependencies();
    if (!$deps->{rijndael} || !$deps->{ffmpeg}) {
        # Not fatal - both have built-in fallbacks. State what actually
        # changes instead of claiming playback may fail (an old user report
        # read this as "FLAC is broken without Crypt::Rijndael").
        my @missing;
        push @missing, "Crypt::Rijndael (encraw decryption via built-in pure-Perl AES - slower, higher CPU)"
            unless $deps->{rijndael};
        push @missing, "ffmpeg (flac-mp4/aac-mp4 demuxing via built-in pure-Perl MP4 demuxer)"
            unless $deps->{ffmpeg};
        $log->error("YANDEX: Optional dependencies missing - built-in fallbacks will be used: " .
            join('; ', @missing));
    }

    # Register Importer for OnlineLibrary
    $log->info("YANDEX: Registering Importer... (CAN_IMPORTER=" . CAN_IMPORTER . ")");
    Slim::Music::Import->addImporter('Plugins::yandex::Importer', { use => 1, onlineLibraryOnly => 1 });

    # Register service icon for OnlineLibrary (shows Yandex logo on album covers)
    if (Slim::Utils::PluginManager->isEnabled('Slim::Plugin::OnlineLibrary::Plugin')) {
        my $icon_path = '/plugins/yandex/html/images/yandex.png';
        my $ret = eval {
            Slim::Plugin::OnlineLibrary::Plugin->addLibraryIconProvider(
                'yandex',
                $icon_path
            );
        };
        if ($@) {
            $log->warn("YANDEX: Failed to register library icon: $@");
        } else {
            $log->info("YANDEX: Registered library icon at $icon_path");
        }
    } else {
        $log->debug("YANDEX: OnlineLibrary plugin not enabled, skipping library icon registration");
    }

    # Protocol registration
    $log->info("YANDEX INIT: Registering ProtocolHandler...");
    Slim::Player::ProtocolHandlers->registerHandler('yandexmusic', 'Plugins::yandex::ProtocolHandler');

    # Subscription to player status changes
    Slim::Control::Request::subscribe(
        \&playerEventCallback,
        [['playlist', 'mixer', 'play', 'pause', 'time', 'power'], ['newsong', 'jump', 'stop', 'clear', 'volume', 'pause', 'client', 'power']]
    );

    $class->SUPER::initPlugin(
        feed   => \&handleFeed,
        tag    => 'yandex',
        menu   => 'apps',
        weight => 50,
    );

    # Initialize API clients for all accounts at startup
    my $accounts = $prefs->get('accounts') || {};
    foreach my $userId (keys %$accounts) {
        _init_api_client($userId);
    }

    # Clean up legacy local music history from prefs (including orphaned accounts)
    if ($prefs->can('all')) {
        for my $k (keys %{ $prefs->all || {} }) {
            $prefs->remove($k) if $k =~ /^recent_played_music_/;
        }
    }
    for my $uid (keys %$accounts, 'default') {
        $prefs->remove("recent_played_music_${uid}") if $prefs->get("recent_played_music_${uid}");
    }

    Slim::Menu::TrackInfo->registerInfoProvider( yandex => (
        before => 'top',
        func   => \&Plugins::yandex::Browse::InfoMenu::trackInfoMenu,
    ) );

    Slim::Menu::AlbumInfo->registerInfoProvider( yandex => (
        after => 'top',
        func  => \&Plugins::yandex::Browse::InfoMenu::albumInfoMenu,
    ) );

    Slim::Menu::ArtistInfo->registerInfoProvider( yandex => (
        after => 'top',
        func  => \&Plugins::yandex::Browse::InfoMenu::artistInfoMenu,
    ) );

    if (Slim::Utils::PluginManager->isEnabled('Slim::Plugin::OnlineLibrary::Plugin')) {
        require Slim::Plugin::OnlineLibrary::BrowseArtist;
        Slim::Plugin::OnlineLibrary::BrowseArtist->registerBrowseArtistItem( yandex => sub {
            my ($client) = @_;
            return {
                name => cstring($client, 'PLUGIN_YANDEX_ON_YANDEX'),
                type => 'link',
                icon => $class->_pluginDataFor('icon'),
                url  => \&Plugins::yandex::Browse::InfoMenu::browseArtistMenu,
            };
        });
    }

    Slim::Menu::GlobalSearch->registerInfoProvider( yandex => (
        func => sub {
            my ($client, $tags) = @_;
            return {
                name  => 'Yandex Music',
                items => _globalSearchItems($client, $tags->{search}),
            };
        },
    ) );

    if (main::WEBUI) {
        require Plugins::yandex::Settings;
        Plugins::yandex::Settings->new();
        require Plugins::yandex::Settings::LegacyAuth;
        Plugins::yandex::Settings::LegacyAuth->new();
    }
}

# Don't Stop The Music integration. postinitPlugin runs after every plugin's
# initPlugin, so the DSTM core is loaded and can accept provider registrations.
sub postinitPlugin {
    my $class = shift;

    if ( Slim::Utils::PluginManager->isEnabled('Slim::Plugin::DontStopTheMusic::Plugin') ) {
        eval {
            require Plugins::yandex::DontStopTheMusic;
            Plugins::yandex::DontStopTheMusic->init();
            $log->info("YANDEX: DontStopTheMusic integration initialized successfully");
        };
        if ($@) {
            $log->error("YANDEX: Failed to initialize DontStopTheMusic: $@");
        }
    }
}

# Migrate legacy single-token storage into the current multi-account format.
sub _migrate_legacy_token {
    my $token = $prefs->get('token');
    return unless $token;

    my $accounts = $prefs->get('accounts') || {};
    return if %$accounts;  # Already migrated

    $log->info("YANDEX: Migrating legacy token to accounts hash");
    $accounts->{'migrating'} = { token => $token, name => 'Account', login => '' };
    $prefs->set('accounts', $accounts);
}

sub normalize_quality {
    my ($val) = @_;
    return Plugins::yandex::API::Common::normalize_quality($val);
}

# Migrate legacy max_bitrate values (64/128/192/320/flac/lossless) to quality categories.
sub _migrate_legacy_quality {
    my $raw_quality = $prefs->get('max_bitrate');
    if (!defined $raw_quality || !Plugins::yandex::API::Common::VALID_QUALITIES->{$raw_quality}) {
        my $migrated = normalize_quality($raw_quality);
        $prefs->set('max_bitrate', $migrated);
        $log->info("YANDEX: Migrated max_bitrate '" . (defined $raw_quality ? $raw_quality : 'undef') . "' -> '$migrated'");
    }
}

# The old enable_ynison checkbox is now the 'disabled' entry of the
# ynison_transport select. The checkbox is the only reliable on/off record for
# existing installs (the select stored 'ws' even while ynison was off), so
# consult it once and drop the pref. Removed pref => nothing to do, which also
# makes the migration a no-op on every restart after the first.
sub _migrate_ynison_transport {
    my $old_enable = $prefs->get('enable_ynison');
    return unless defined $old_enable;

    my $transport = $old_enable ? ($prefs->get('ynison_transport') || 'ws') : 'disabled';
    $prefs->set('ynison_transport', $transport);
    $prefs->remove('enable_ynison');
    $log->info("YANDEX: Migrated enable_ynison=$old_enable -> ynison_transport=$transport");
}

# Ynison runs whenever a real transport is selected; 'disabled' is the master
# off switch that used to be the enable_ynison checkbox.
sub _ynison_enabled {
    return 0 if ($prefs->get('ynison_visibility') || 'always') eq 'never';   # R6: same as disabled, UI stays
    return ($prefs->get('ynison_transport') || 'disabled') ne 'disabled';
}

# Whether this player may hold a Ynison instance right now (R6 of
# docs/ynison-v3.3-alignment-recommendations.md). 'always' is today's 24/7
# presence; 'ondemand' joins only while the player carries Yandex content - a
# phone cast needs the device listed the moment content starts, but a quiet
# LMS must not loiter in the app's device list. _ynison_enabled() already
# handles 'never'; the guard lives here too so every start path funnels
# through one check.
sub _ynison_may_connect {
    my ($client) = @_;
    return 0 unless _ynison_enabled();
    my $v = $prefs->get('ynison_visibility') || 'always';
    return 1 if $v eq 'always';
    return 0 unless $client;    # ondemand: no player context yet
    my $song = $client->playingSong();
    return ($song && $song->track() && $song->track()->url() =~ /^yandexmusic:\/\//) ? 1 : 0;
}

# ondemand: after the last Yandex content went away (the empty state was sent)
# keep the device in the app for the linger interval, then disconnect - the
# phone shows it just long enough for a hand-off, and the list stays clean.
sub _ynison_arm_linger {
    my ($client) = @_;
    _ynison_cancel_linger($client);
    my $minutes = $prefs->get('ynison_ondemand_linger') || 10;
    $minutes = 10 if $minutes < 1;
    $client->pluginData('ynison_linger_timer', Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + $minutes * 60, sub {
        my ($c) = @_;
        $c->pluginData('ynison_linger_timer', undef);
        if (exists $ynison_instances{$c->id()}) {
            $log->info('YANDEX: ondemand linger elapsed - Ynison disconnects until Yandex content plays again');
            $ynison_instances{$c->id()}->disconnect();
            delete $ynison_instances{$c->id()};
        }
    }));
    return;
}

sub _ynison_cancel_linger {
    my ($client) = @_;
    if (my $h = $client->pluginData('ynison_linger_timer')) {
        Slim::Utils::Timers::killSpecific($h);
        $client->pluginData('ynison_linger_timer', undef);
    }
    return;
}

# Initialize or refresh the Yandex API client for a specific account.
# The client object is cached in %api_clients and reused while the plugin
# remains loaded.
sub _init_api_client {
    my $userId = shift;

    my $accounts = $prefs->get('accounts') || {};
    my $account  = $accounts->{$userId} || return;
    my $token    = $account->{token}    || return;

    return if exists $api_clients{$userId};  # already initialized

    my $api = Plugins::yandex::API::Async->new($token);
    $api->init(
        sub {
            my $client_instance = shift;
            my $me = $client_instance->get_me();
            my $realUserId = $me->{uid};

            # Replace the temporary migration placeholder with the real
            # Yandex userId once the account metadata becomes available.
            if ($userId eq 'migrating' && $realUserId) {
                my $accounts = $prefs->get('accounts') || {};
                my $data = delete $accounts->{'migrating'};
                $data->{login} = $me->{login} || '';
                $data->{name}  = _format_account_name($me);
                $data->{uid}   = $realUserId;  # Store uid for scanner access
                $accounts->{$realUserId} = $data;
                $prefs->set('accounts', $accounts);
                $prefs->remove('token');  # Clean up legacy pref
                $api_clients{$realUserId} = $client_instance;
                delete $api_clients{'migrating'};
                $log->info("YANDEX: Migrated account to userId=$realUserId");

                # Update any players that had 'migrating' as userId
                foreach my $player (Slim::Player::Client::clients()) {
                    my $pUserId = $prefs->client($player)->get('userId') || '';
                    if ($pUserId eq 'migrating') {
                        $prefs->client($player)->set('userId', $realUserId);
                    }
                }

                _maybe_init_ynison($realUserId);
            } else {
                my $accounts = $prefs->get('accounts') || {};
                if ($accounts->{$userId}) {
                    $accounts->{$userId}{uid} = $realUserId;  # Store uid for scanner access
                    $prefs->set('accounts', $accounts);
                }
                $api_clients{$userId} = $client_instance;
                $log->info("YANDEX: API client ready for userId=$userId (" . ($me->{login} || '') . ")");
                _maybe_init_ynison($userId);
            }
        },
        sub {
            my $error = shift;
            $log->error("YANDEX: API init failed for userId=$userId: $error");

            # Attempt silent token refresh if account has a refresh_token or x_token
            if ($account->{refresh_token}) {
                $log->info("YANDEX: Attempting silent token refresh for userId=$userId via refresh_token");
                require Plugins::yandex::API::DeviceAuth;
                Plugins::yandex::API::DeviceAuth->refresh_access_token(
                    $account->{refresh_token},
                    sub {
                        my $res = shift;
                        if ($res && $res->{access_token}) {
                            $log->info("YANDEX: Token successfully refreshed for userId=$userId");
                            my $accs = $prefs->get('accounts') || {};
                            if ($accs->{$userId}) {
                                $accs->{$userId}->{token} = $res->{access_token};
                                $accs->{$userId}->{refresh_token} = $res->{refresh_token} if $res->{refresh_token};
                                $prefs->set('accounts', $accs);
                                delete $api_clients{$userId};
                                _init_api_client($userId);
                            }
                        }
                    },
                    sub {
                        my $rerr = shift;
                        $log->error("YANDEX: Silent token refresh failed for userId=$userId: $rerr");
                    }
                );
            } elsif ($account->{x_token}) {
                $log->info("YANDEX: Attempting silent token refresh for userId=$userId via x_token");
                require Plugins::yandex::API::QRAuth;
                Plugins::yandex::API::QRAuth->refresh_access_token(
                    $account->{x_token},
                    sub {
                        my $res = shift;
                        if ($res && $res->{access_token}) {
                            $log->info("YANDEX: Token successfully refreshed for userId=$userId via x_token");
                            my $accs = $prefs->get('accounts') || {};
                            if ($accs->{$userId}) {
                                $accs->{$userId}->{token} = $res->{access_token};
                                $prefs->set('accounts', $accs);
                                delete $api_clients{$userId};
                                _init_api_client($userId);
                            }
                        }
                    },
                    sub {
                        my $rerr = shift;
                        $log->error("YANDEX: Silent token refresh via x_token failed for userId=$userId: $rerr");
                    }
                );
            }
        }
    );
}

sub _start_ynison_for_player {
    my ($player, $userId) = @_;
    return unless $player && $userId;
    return unless _ynison_may_connect($player);   # transport + visibility (R6)
    return $ynison_instances{$player->id()} if exists $ynison_instances{$player->id()};
    return unless exists $api_clients{$userId};

    my $accounts = $prefs->get('accounts') || {};
    my $token    = $accounts->{$userId}{token} || return;
    my $uid      = $api_clients{$userId}->get_me()->{uid} || return;

    my $ynison;
    {
        require Plugins::yandex::Ynison::Adapter;
        my %opts;
        # The transport pref picks the wire: ws (default) or the native gRPC
        # client. The factory closure must carry a REAL logger:
        # Client._factory_transport passes logger => sub {} (commit 8aece25
        # lesson), so without it every GrpcTransport diagnostic would be lost.
        if (($prefs->get('ynison_transport') || 'ws') eq 'grpc') {
            require Plugins::yandex::Ynison::Grpc::Transport;
            $opts{transport_factory} = sub {
                my (%f) = @_;
                return Plugins::yandex::Ynison::Grpc::Transport->new(
                    logger    => Plugins::yandex::Ynison::Log::plugin_logger(),
                    scheduler => $f{scheduler},
                );
            };
        }
        $ynison = Plugins::yandex::Ynison::Adapter->new($player, $token, $uid, %opts);
    }
    # The Adapter hardcodes debug_mode=0 and the pref change callback only
    # fires on a toggle, so an instance created while the debug pref is
    # already on would silently run without debug logging.
    $ynison->{debug_mode} = $prefs->get('ynison_debug') ? 1 : 0;
    $ynison_instances{$player->id()} = $ynison;

    $ynison->on_state(sub {
        _handle_yandex_state_update($player, @_);
    });
    $ynison->connect();

    $log->info("YANDEX: Ynison started for player " . $player->name() . " (userId=$userId)");
    return $ynison;
}

# Start Ynison for all players assigned to a given userId (if enabled)
sub _maybe_init_ynison {
    my $userId = shift;
    return unless _ynison_enabled();
    return unless exists $api_clients{$userId};

    foreach my $player (Slim::Player::Client::clients()) {
        my $playerUserId = _getUserIdForClient($player);
        next unless defined $playerUserId && $playerUserId eq $userId;
        _start_ynison_for_player($player, $userId);
    }
}

# Remove an account's cached API client and shut down any Ynison sessions
# that were attached to that account.
sub _remove_api_client {
    my $userId = shift;
    delete $api_clients{$userId};

    # Cleanup Ynison for all players using this account
    foreach my $player (Slim::Player::Client::clients()) {
        my $pUserId = $prefs->client($player)->get('userId') || '';
        if ($pUserId eq $userId) {
            if (exists $ynison_instances{$player->id()}) {
                $ynison_instances{$player->id()}->disconnect();
                delete $ynison_instances{$player->id()};
            }
            $prefs->client($player)->remove('userId');
        }
    }
}

sub shutdownPlugin {
    my $class = shift;

    # Unregister the DSTM providers before the plugin goes away.
    if ( Slim::Utils::PluginManager->isEnabled('Slim::Plugin::DontStopTheMusic::Plugin') ) {
        eval {
            require Plugins::yandex::DontStopTheMusic;
            Plugins::yandex::DontStopTheMusic->shutdown();
        };
    }

    # Unsubscribe from player events and clean up any active Ynison sessions
    # before the plugin is unloaded.
    Slim::Control::Request::unsubscribe(\&playerEventCallback);

    foreach my $client (Slim::Player::Client::clients()) {
        _stop_progress_timer($client);
    }

    foreach my $id (keys %ynison_instances) {
        $ynison_instances{$id}->disconnect();
    }
    %ynison_instances = ();
    %wheel_snapshots = ();
    %wheel_delivered_snapshots = ();
}

# LMS core "canConflictWithDSTM" hook: while a Rotor radio session is filling
# the queue on its own, Don't Stop The Music must not add more tracks.
sub disableDSTM {
    my ($class, $client) = @_;

    return 0 unless $client;

    # Never let a failure here crash the core's eval-protected poll.
    my $rc = eval {
        my $active = 0;

        # A Ynison RADIO/WAVE queue replenishes itself from its rotor session,
        # so the core must not append its own tracks. The LMS queue only holds
        # plain yandexmusic://<track> URLs, which the rotor-URL check below
        # cannot recognise - ask the recorded entity kind instead. Only while
        # Ynison content plays: a local track, playlist or album cast keeps
        # DSTM fully eligible.
        if (my $song = $client->playingSong) {
            my $track = $song->track;
            my $url = !defined $track ? '' : (ref $track ? $track->url : $track);
            $url = '' unless defined $url;
            if ($url =~ /^yandexmusic:/) {
                my $entity_type = $client->pluginData('ynison_entity_type') // '';
                if (!$entity_type) {
                    my $master = $client->master;
                    if ($master && $master->id ne $client->id) {
                        $entity_type = $master->pluginData('ynison_entity_type') // '';
                    }
                }
                $active = 1 if $entity_type =~ /^(?:RADIO|WAVE)$/i;
            }
        }

        if (!$active) {
            require Plugins::yandex::DontStopTheMusic;
            $active = Plugins::yandex::DontStopTheMusic->isRotorActive($client) ? 1 : 0;
        }
        $active;
    };
    return $rc || 0;
}

# Handle incoming state updates from Yandex Ynison
# Every exit below logs its reason with the frame number: a phone command that
# changes nothing on LMS is otherwise invisible (diagnostics 2026-12-10).
sub _handle_yandex_state_update {
    my ($client, $state) = @_;

    return unless $client && $state;
    return if $state->{ping};

    my $ynison = $ynison_instances{$client->id()};
    return unless $ynison;

    # Volume sync is independent of everything else
    _ynison_sync_volume($client, $ynison, $state->{devices}, $state->{frame_no}) if $state->{devices};

    my $n                = $state->{frame_no} // '?';
    my $active_device_id = $state->{active_device_id_optional} // '';
    my $was_active       = $ynison->{we_are_active} // 0;
    my $is_active        = ($active_device_id eq $ynison->device_id) ? 1 : 0;
    $ynison->{we_are_active} = $is_active;
    my $who = $active_device_id eq $ynison->device_id ? 'US'
            : (length $active_device_id ? substr($active_device_id, 0, 6) . '…' : 'nobody');

    # Scenario: Playback taken over by another device (e.g. user pressed Play on phone)
    if ($was_active && !$is_active) {
        my $song = $client->playingSong();
        if ($song && $song->track() && $song->track()->url() =~ /^yandexmusic:/ && $client->isPlaying()) {
            $log->info("YANDEX: f$n: active device now $who (was US) - pausing LMS player; LMS is a follower until it is made active again");
            $ynison->{syncing_from_yandex} = 1;
            $client->execute(['pause', 1]);
            $ynison->{syncing_from_yandex} = 0;
        }
        else {
            $log->info("YANDEX: f$n: active device now $who (was US) - LMS keeps playing (not a playing Yandex track)");
        }
    }
    elsif (!$is_active) {
        $log->info("YANDEX: f$n: ignored - LMS is not the active device (active=$who); phone play/pause/next/prev/seek do not reach LMS while another device leads");
    }
    else {
        $log->info("YANDEX: f$n: LMS is the active device - applying the frame");
    }

    return unless $is_active;

    # The rewritten engine publishes the client's classification flags
    # (Adapter::_on_client_state). The listener frame is read-only here:
    # _apply_yandex_state only reads it; the compat cache is updated via
    # update_cached_queue. A relay frame must not seek (lesson L9).
    # This branch runs only for the active device: passive frames have
    # already returned above, so a foreign queue is never cast here.
    # The echo of our own skip carries the server-accepted queue; sync
    # the compat cache before the echo return or skip direction goes stale.
    $ynison->update_cached_queue($state->{player_state})
        if $state->{echo} || $state->{suppress_status};
    if ($state->{echo} || $state->{suppress_status}) {
        $log->info("YANDEX: f$n: echo of our own update - not applied (echo=$state->{echo} suppress=$state->{suppress_status})");
        return;
    }
    $ynison->{relay_frame} = $state->{relay};
    $ynison->{syncing_from_yandex} = 1;
    eval { _apply_yandex_state($client, $ynison, $state->{player_state}, $n) };
    $log->error("YANDEX: f$n: Error applying state: $@") if $@;
    $ynison->{syncing_from_yandex} = 0;
    $ynison->{relay_frame} = 0;
}

sub _apply_yandex_state {
    my ($client, $ynison, $player_state, $n) = @_;
    $n //= '?';

    my $queue  = $player_state->{player_queue} // {};
    my $status = $player_state->{status}       // {};

    # Remember the queue kind for the DSTM hook (see disableDSTM): a rotor
    # RADIO/WAVE queue replenishes itself and must suppress DSTM, while a
    # playlist or album cast keeps it eligible. Only a frame that carries the
    # queue updates the mark - a status-only frame must not clear it.
    if (ref $player_state->{player_queue} eq 'HASH'
        && exists $player_state->{player_queue}{entity_type})
    {
        $client->pluginData(ynison_entity_type => ($player_state->{player_queue}{entity_type} // ''));
    }

    # Inbound booleans are references (JSON booleans / plain \1|\0 from the
    # protobuf decoder): a bare truth test on one is always true under gRPC,
    # which made every remote status look paused and the cast never play.
    my $remote_paused = Plugins::yandex::Ynison::Message::truth($status->{paused});
    my $remote_list   = $queue->{playable_list} // [];

    # Status-only update (play/pause with no track list)
    if (!@$remote_list) {
        $log->info("YANDEX: f$n: status-only frame (no track list): remote paused=$remote_paused - syncing play/pause only");
        _ynison_sync_play_pause($client, $remote_paused, $ynison);
        $ynison->update_cached_queue($player_state);
        # We own the stage but the server has no queue: the phone can only
        # mirror play/pause and has nothing to choose. Publish the LMS
        # playlist so the session becomes controllable again (2026-12-11
        # 12:01-12:12: the phone re-selected LMS after the queue was cleared
        # on disconnect; only volume worked until the device was re-selected).
        $ynison->publish_local_queue();
        return;
    }

    my $remote_idx    = $queue->{current_playable_index} // 0;
    my $remote_entity = $queue->{entity_id} // '';

    if ($remote_idx < 0 || $remote_idx >= @$remote_list) {
        $log->info("YANDEX: f$n: ignored - remote index $remote_idx is outside the queue of " . scalar(@$remote_list));
        return;
    }

    my $remote_track = $remote_list->[$remote_idx]{playable_id} // '';
    if (!$remote_track) {
        $log->info("YANDEX: f$n: ignored - the remote queue item at index $remote_idx has no playable id");
        return;
    }

    # R4: the remote's current track is the one being listened - record it in
    # the rotor-session history the wave continuation is seeded from.
    _ynison_note_played($ynison, $queue, $remote_track);

    my $lms_track = '';
    if (my $song = $client->playingSong()) {
        if (my $track = $song->track()) {
            ($lms_track) = $track->url() =~ /yandexmusic:\/\/(\d+)/;
            $lms_track //= '';
        }
    }

    my $same_queue = _ynison_is_same_queue($ynison, $remote_list, $remote_entity);

    $log->info(sprintf('YANDEX: f%s: state: same_queue=%d remote_track=%s lms_track=%s paused=%d',
        $n, $same_queue, $remote_track, $lms_track, $remote_paused));

    if ($same_queue && $remote_track eq $lms_track) {
        # Remote seek from the mobile app. A bare position comparison is wrong:
        # LMS starts audio late (fetch, moov, demux, buffer), so the phone's
        # timeline runs a steady offset ahead and every "difference" used to
        # turn into a ['time'] seek - a stream reopen (MP4 resume), a deeper
        # lag and the next false seek 3 s later. Live evidence 2026-12-10:
        # dragging the volume slider alone produced 3-4 reopens per track.
        # SeekGuard only acts on a discontinuity of the REMOTE timeline.
        my $remote_pos_ms = $ynison->get_current_progress_ms($status);
        my $remote_pos = int(($remote_pos_ms || 0) / 1000);
        my $local_pos  = int(Slim::Player::Source::songTime($client) || 0);
        my $now        = time();

        # Relay frames repeat a known status: their position is stale, feeding
        # it to the guard would fake a discontinuity.
        if (!$ynison->{relay_frame}) {
            my $guard = $ynison->{seek_guard} //= Plugins::yandex::Ynison::SeekGuard->new;
            if ($guard->decide(
                    track       => $remote_track,
                    remote_ms   => $remote_pos_ms,
                    local_s     => $local_pos,
                    now         => $now,
                    paused      => $remote_paused,
                    grace_until => $ynison->{seek_grace_until} // 0,
                )) {
                $log->info("YANDEX: f$n: Incoming seek from app: $local_pos -> $remote_pos s (interpolated from ${remote_pos_ms}ms) - executing time $remote_pos");
                _ynison_arm_grace($ynison, $YN_C->SEEK_GRACE_DEFAULT());
                $client->execute(['time', $remote_pos]);
            }
        }
        else {
            $log->info("YANDEX: f$n: same track, relay frame - seek check skipped");
        }

        _ynison_sync_play_pause($client, $remote_paused, $ynison);
    } elsif ($same_queue) {
        # LMS ahead of the remote index on its own: a natural finish (or a
        # local skip whose echo has not landed yet). The frame's status is
        # authored by US in that case, while the queue stayed foreign - the
        # phone still points at the finished track. Reverting with a jump
        # restarts the finished track and loops one song forever (logged
        # 2026-12-10, a wave stuck on track idx 2). The active device owns
        # the queue progression: publish our index instead.
        my $status_author = (($player_state->{status} || {})->{version} || {})->{device_id} // '';
        my $author_is_us  = $status_author eq $ynison->device_id ? 1 : 0;
        my $our_idx;
        if ($author_is_us && $ynison->{we_are_active}) {
            my $cached = $ynison->{yandex_queue}{playable_list} // [];
            for my $i (0 .. $#$cached) {
                if (($cached->[$i]{playable_id} // '') eq $lms_track) { $our_idx = $i; last }
            }
        }
        if (defined $our_idx && $our_idx > $remote_idx && $our_idx - $remote_idx <= 2
            && $ynison->publish_index($our_idx)) {
            $log->info("YANDEX: f$n: Natural advance: LMS idx $our_idx ($lms_track) ahead of remote idx $remote_idx ($remote_track); publishing our index");
            _ynison_arm_grace($ynison, $YN_C->SEEK_GRACE_TRACK_START());
            _ynison_sync_play_pause($client, $remote_paused, $ynison);
        } else {
        # Navigate by TRACK ID inside the recorded LMS order: the LMS
        # playlist can diverge from the Ynison playable_list order, and
        # navigating by the Ynison index then plays the wrong track —
        # a jump loop with buffering on every state broadcast.
        my $target = $remote_idx;
        if (my $ids = $ynison->{lms_queue_ids}) {
            for my $i (0 .. $#$ids) {
                if ($ids->[$i] eq $remote_track) { $target = $i; last }
            }
        }
        # Why this is a jump and not a natural advance - the two differ by
        # one condition and the difference was invisible in the log.
        my $why = !$author_is_us             ? "the status is authored by " . ($status_author || 'nobody') . ', not by LMS'
                : !$ynison->{we_are_active}  ? 'LMS is not the active device'
                : !defined $our_idx         ? "LMS track $lms_track is not in the Ynison queue"
                : "LMS idx $our_idx is not 1-2 ahead of remote idx $remote_idx";
        $log->info("YANDEX: f$n: NEXT/PREV: remote idx $remote_idx track $remote_track -> jumping LMS to index $target (not a natural advance: $why)");
        _ynison_arm_grace($ynison, $YN_C->SEEK_GRACE_TRACK_START());
        $client->execute(['playlist', 'index', $target]);
        _ynison_sync_play_pause($client, $remote_paused, $ynison);
        }
    } else {
        $log->info(sprintf('YANDEX: f%s: Cast: entity=%s tracks=%d idx=%d track=%s',
            $n, $remote_entity || '(none)', scalar(@$remote_list), $remote_idx, $remote_track));
        _ynison_arm_grace($ynison, $YN_C->SEEK_GRACE_TRACK_START());
        my $remote_pos_ms = $ynison->get_current_progress_ms($status);
        my $remote_pos = int(($remote_pos_ms || 0) / 1000);
        _rebuild_lms_queue_from_yandex($client, $ynison, $queue, $remote_paused, $remote_pos);
    }

    $ynison->update_cached_queue($player_state);
}

# Arm the seek grace window. While it lasts Ynison::SeekGuard honors only
# divergences far beyond any buffer lag, so the seconds a player spends
# fetching/parsing/filling after our own action cannot be read as an app seek.
sub _ynison_arm_grace {
    my ($ynison, $seconds) = @_;
    return unless $ynison && $seconds;
    $ynison->{seek_grace_until} = time() + $seconds;
    return;
}

# True when a 'mixer volume' command carries the value we ourselves applied
# during the last session sync: LMS deferred the command past the flag reset,
# and the handler must not publish our own echo back to the server.
sub _ynison_volume_is_echo {
    my ($ynison, $target) = @_;
    return 0 unless $ynison && defined $ynison->{last_synced_volume} && defined $target;
    return 0 unless "$target" =~ /^-?\d+$/;
    return 0 + $target == $ynison->{last_synced_volume} ? 1 : 0;
}

sub _ynison_sync_play_pause {
    my ($client, $remote_paused, $ynison, $n) = @_;
    my $is_playing = $client->isPlaying() ? 1 : 0;
    my $is_paused  = $client->isPaused()  ? 1 : 0;
    my $why = $remote_paused ? 'remote paused' : 'remote playing';
    if ($remote_paused && $is_playing) {
        $log->info("YANDEX: f@{[ $n // '?' ]}: sync_play_pause: $why, LMS playing - pausing LMS");
        $client->execute(['pause', 1]);
    } elsif (!$remote_paused && $is_paused) {
        # A resume re-fills the buffer: keep the seek detector quiet while
        # the player catches up with the timeline it resumed on.
        $log->info("YANDEX: f@{[ $n // '?' ]}: sync_play_pause: $why, LMS paused - resuming LMS");
        _ynison_arm_grace($ynison, $YN_C->SEEK_GRACE_RESUME());
        $client->execute(['pause', 0]);
    } elsif (!$remote_paused && !$is_playing) {
        $log->info("YANDEX: f@{[ $n // '?' ]}: sync_play_pause: $why, LMS stopped - starting LMS");
        _ynison_arm_grace($ynison, $YN_C->SEEK_GRACE_RESUME());
        $client->execute(['play']);
    }
    # The fourth combination - LMS already matches the remote state - is the
    # routine one on every status frame, so it is not logged; an applied frame
    # with no action line after it means exactly that.
}

sub _ynison_is_same_queue {
    my ($ynison, $remote_list, $remote_entity) = @_;
    my $cached = $ynison->{yandex_queue};
    return 0 unless $cached;
    return 0 unless ($cached->{entity_id} // '') eq $remote_entity;
    my $cached_list = $cached->{playable_list} // [];
    return 0 unless @$cached_list == @$remote_list;
    for my $i (0..$#$remote_list) {
        return 0 unless ($remote_list->[$i]{playable_id} // '') eq
                        ($cached_list->[$i]{playable_id}  // '');
    }
    return 1;
}

sub _ynison_sync_volume {
    my ($client, $ynison, $devices, $n) = @_;
    return unless ref $devices eq 'ARRAY';
    my $our_id = $ynison->device_id;
    for my $dev (@$devices) {
        next unless ($dev->{info}{device_id} // '') eq $our_id;
        my $v = ($dev->{volume_info} // {})->{volume};
        $n //= '?';
        if (!defined $v) {
            $log->info("YANDEX: f$n: volume - the phone sent no volume for the LMS device");
            last;
        }
        my $new_vol = int($v * 100 + 0.5);
        my $cur_vol = int($client->volume() || 0);
        if (abs($new_vol - $cur_vol) >= 2) {
            $log->info("YANDEX: f$n: volume - session says $new_vol, LMS is $cur_vol - applying to LMS");
            $ynison->{syncing_from_yandex} = 1;
            $client->execute(['mixer', 'volume', $new_vol]);
            $ynison->{syncing_from_yandex} = 0;
            # LMS defers commands: by the time the mixer command dispatches,
            # syncing_from_yandex is already reset, and the 'volume' command
            # handler would publish this value back - which is exactly the
            # 90<->92 echo loop of 2026-12-11 08:35-08:37 (~2000 frames).
            # Remember the value so the handler can recognize its own echo.
            $ynison->{last_synced_volume} = $new_vol;
        }
        else {
            $log->info("YANDEX: f$n: volume - phone says $new_vol, LMS is $cur_vol - close enough, not applied");
        }
        last;
    }
    return;
}

sub _rebuild_lms_queue_from_yandex {
    my ($client, $ynison, $queue, $start_paused, $initial_pos) = @_;
    $initial_pos //= 0;

    my @playable_list = @{$queue->{playable_list} // []};
    my $current_index = $queue->{current_playable_index} // 0;
    return unless @playable_list;

    # Remember the LMS playlist order (it can diverge from the Ynison
    # playable_list order after edits/rebuilds) so NEXT/PREV can navigate
    # by track id instead of by Ynison index — otherwise a wrong track
    # plays and every state broadcast loops with buffering.
    $ynison->{lms_queue_ids} = [
        map { ($_->{playable_id} // '') }
        grep { ($_->{playable_type} // '') eq 'TRACK' }
        @playable_list
    ];

    $log->info(sprintf('YANDEX: Rebuilding queue: %d tracks idx=%d paused=%d pos=%ds',
        scalar(@playable_list), $current_index, $start_paused ? 1 : 0, $initial_pos));

    $client->execute(['playlist', 'clear']);

    for my $yandex_track (@playable_list) {
        my $track_id = $yandex_track->{playable_id} or next;
        next unless ($yandex_track->{playable_type} // '') eq 'TRACK';
        $client->execute(['playlist', 'add', 'yandexmusic://' . $track_id]);
    }

    if ($current_index >= 0 && $current_index < @playable_list) {
        $client->execute(['playlist', 'index', $current_index, 'noplay', 1]) if $start_paused;
        $client->execute(['playlist', 'index', $current_index]) unless $start_paused;
        if ($initial_pos >= 2) {
            $client->execute(['time', $initial_pos]);
        }
    }
}

# The rotor session id of a Ynison queue: fresh clients carry it in
# queue.wave_queue (entity_id is deprecated); fall back to entity_id.
sub _ynison_radio_session_id {
    my ($queue) = @_;
    return (($queue->{queue}{wave_queue}{entity_options}{wave_entity_optional}{session_id} // '')
        || ($queue->{entity_id} // ''));
}

# The listened-tracks history the rotor builds wave continuation from (R4 of
# docs/ynison-v3.3-alignment-recommendations.md): a ring of at most 100
# 'id:album_id' entries for the CURRENT rotor session; a session change resets
# it (and with it the starved-batch counters). A track whose album is unknown
# is not recorded: the history is the context recommendations are seeded from,
# and a bare id pollutes it.
sub _ynison_note_played {
    my ($ynison, $queue, $track_id) = @_;
    return unless $ynison && $queue && $track_id;
    my $sid = _ynison_radio_session_id($queue) or return;
    if (($ynison->{radio_history_sid} // '') ne $sid) {
        $ynison->{radio_history_sid} = $sid;
        $ynison->{radio_history}     = [];
        $ynison->{radio_dup_fetches} = 0;
        $ynison->{radio_starved}     = 0;
    }
    my $item;
    my $list = $queue->{playable_list} // [];
    for my $i (0 .. $#$list) {
        if (($list->[$i]{playable_id} // '') eq $track_id) { $item = $list->[$i]; last }
    }
    return unless $item;
    my $album = $item->{album_id_optional} // '';
    my $entry = length $album ? "$track_id:$album" : "$track_id";
    return if @{ $ynison->{radio_history} || [] } && ($ynison->{radio_history}[-1] // '') eq $entry;
    push @{ $ynison->{radio_history} }, $entry;
    shift @{ $ynison->{radio_history} } while @{ $ynison->{radio_history} } > 100;
    return;
}

# Auto-replenish radio / My Vibe queues when near the end of playable_list.
# R4: the recommendations the wave state already carries are consumed first;
# only when they are exhausted does the rotor session get asked for more, with
# the listened-tracks history as the context. A batch made of nothing but
# already-listened or already-queued tracks stops the extension after three
# tries (the reference gives up the same way).
sub _ynison_maybe_replenish_radio {
    my ($client, $ynison) = @_;
    return unless $client && $ynison;
    return if $ynison->{prefetch_inflight};

    my $queue = $ynison->{yandex_queue} // {};
    my $entity_type = $queue->{entity_type} // '';
    return unless $entity_type =~ /^(?:RADIO|WAVE)$/i;

    my $list = $queue->{playable_list} // [];
    my $total = scalar(@$list);
    return if $total == 0;

    my $cur_idx = $queue->{current_playable_index} // 0;
    return unless $cur_idx >= $total - 2;  # Trigger prefetch on penultimate or last track

    my $radio_session_id = _ynison_radio_session_id($queue);
    return unless $radio_session_id;

    # Nothing already in the playable list may enter it twice.
    my $known = { map { ($_->{playable_id} // '') => 1 } @$list };

    # In-state recommendations first: the wave carries a precomputed tail, and
    # once an item lands in playable_list the known-check keeps it from being
    # appended again on the next trigger.
    my $recs = $queue->{queue}{wave_queue}{recommended_playable_list} // [];
    my @rec_items;
    for my $r (@$recs) {
        my $tid = $r->{playable_id} // next;
        next if $known->{ $tid };
        $known->{ $tid } = 1;
        push @rec_items, {
            playable_id        => "" . $tid,
            album_id_optional  => "" . ($r->{album_id_optional} // ''),
            playable_type      => 'TRACK',
            from               => $r->{from} // '',
            title              => $r->{title} // '',
            cover_url_optional => $r->{cover_url_optional} // '',
        };
    }
    if (@rec_items) {
        $log->info(sprintf('YANDEX: Consuming %d in-state wave recommendations for session %s (current idx %d of %d)',
            scalar(@rec_items), $radio_session_id, $cur_idx, $total));
        _ynison_append_radio_items($client, $ynison, \@rec_items);
        return;
    }

    return if $ynison->{radio_starved};    # three starved batches: this session has nothing new

    my $last_track = $list->[-1];
    my $last_track_id = $last_track->{playable_id} // return;

    my $api_client = getAPIForClient($client) // return;

    $ynison->{prefetch_inflight} = 1;
    $log->info(sprintf('YANDEX: Pre-fetching radio tracks for session %s (current idx %d of %d, %d history items)',
        $radio_session_id, $cur_idx, $total, scalar @{ $ynison->{radio_history} || [] }));

    $api_client->rotor_session_tracks(
        $radio_session_id,
        $last_track_id,
        sub {
            my $res = shift;
            $ynison->{prefetch_inflight} = 0;
            my $new_tracks = $res->{tracks} // [];

            # The queue may have moved on since the request: skip against it too.
            my %current = map { ($_->{playable_id} // '') => 1 }
                @{ ($ynison->{yandex_queue} || {})->{playable_list} || [] };

            my $from_field = $last_track->{from} // '';
            my @added_items;
            for my $t (@$new_tracks) {
                my $tid = $t->{id} // next;
                next if $known->{ $tid } || $current{ $tid };   # already queued or listened
                $known->{ $tid } = 1;
                my $album_id = ($t->{albums} && @{$t->{albums}} && $t->{albums}[0]{id})
                    ? ("" . $t->{albums}[0]{id}) : "";

                push @added_items, {
                    playable_id        => "" . $tid,
                    album_id_optional  => $album_id,
                    playable_type      => 'TRACK',
                    from               => $from_field,
                    title              => $t->{title} // '',
                    cover_url_optional => $t->{coverUri} // '',
                };
            }

            if (!@added_items) {
                # Everything the rotor returned is already-listened or queued:
                # count the batch as a failure (the reference retries the same
                # way) and stop the extension after three in a row.
                if (++$ynison->{radio_dup_fetches} >= 3) {
                    $ynison->{radio_starved} = 1;
                    $log->info("YANDEX: radio session $radio_session_id keeps returning listened tracks; wave extension paused for this session");
                    return;
                }
                $log->info("YANDEX: rotor batch for $radio_session_id contained no new tracks (starved batch $ynison->{radio_dup_fetches} of 3)");
                return;
            }
            $ynison->{radio_dup_fetches} = 0;

            $log->info(sprintf('YANDEX: Received %d new tracks for radio session %s',
                scalar(@added_items), $radio_session_id));
            _ynison_append_radio_items($client, $ynison, \@added_items);
        },
        sub {
            my $err = shift;
            $ynison->{prefetch_inflight} = 0;
            $log->warn("YANDEX: Failed to replenish radio tracks: $err");
        },
        $ynison->{radio_history},
    );
}

# Append replenish items to the LMS playlist (without triggering a new Yandex
# cast) and publish them through the Adapter: 200-item window, index shift,
# compat cache (lesson L7).
sub _ynison_append_radio_items {
    my ($client, $ynison, $items) = @_;
    return unless $items && @$items;
    $ynison->{syncing_from_yandex} = 1;
    $client->execute(['playlist', 'add', 'yandexmusic://' . $_->{playable_id}]) for @$items;
    $ynison->radio_replenish($items);
    $ynison->{syncing_from_yandex} = 0;
    return;
}

sub _on_ynison_transport_change {
    my ($pref, $new_value) = @_;
    my $transport = $new_value || 'disabled';

    # The transport is picked when an instance is created, so any change
    # (disabled->ws/grpc, or ws<->grpc) starts from a clean slate: tear the
    # running sessions down first, then rebuild them if a transport is left.
    foreach my $id (keys %ynison_instances) {
        $ynison_instances{$id}->disconnect();
        delete $ynison_instances{$id};
    }

    if ($transport eq 'disabled') {
        # Ynison fully off - nothing may keep listening, and the debug flag
        # (hidden in the UI at this point) is cleared so it cannot linger.
        $prefs->set('ynison_debug', 0) if $prefs->get('ynison_debug');
        $log->info("YANDEX: Ynison disabled");
        return;
    }

    foreach my $player (Slim::Player::Client::clients()) {
        my $userId = _getUserIdForClient($player);
        _start_ynison_for_player($player, $userId) if $userId;
    }
    $log->info("YANDEX: Ynison transport set to $transport");
}

# The visibility pref (R6) rebuilds the instances the same way the transport
# pref does: 'always' recreates them immediately, 'ondemand'/'never' wait for
# the player events that own the join/leave decisions.
sub _on_ynison_visibility_change {
    my (undef, $new_value) = @_;
    my $visibility = $new_value || 'always';

    foreach my $id (keys %ynison_instances) {
        $ynison_instances{$id}->disconnect();
        delete $ynison_instances{$id};
    }
    foreach my $player (Slim::Player::Client::clients()) {
        _ynison_cancel_linger($player);
    }

    if ($visibility eq 'always') {
        foreach my $player (Slim::Player::Client::clients()) {
            my $userId = _getUserIdForClient($player);
            _start_ynison_for_player($player, $userId) if $userId;
        }
    }
    $log->info("YANDEX: Ynison visibility set to $visibility");
    return;
}

sub _on_ynison_debug_change {
    my ($pref, $new_value) = @_;
    my $debug = $new_value ? 1 : 0;
    foreach my $ynison (values %ynison_instances) {
        $ynison->{debug_mode} = $debug;
    }
    $log->info(sprintf("YANDEX: Ynison debug mode %s", $debug ? "enabled" : "disabled"));
}

# Player event handler
sub playerEventCallback {
    my $request = shift;
    my $client  = $request->client() || return;

    # Respond to LMS player events relevant to Yandex Music.
    # This includes radio feedback, Ynison lifecycle management, and volume
    # synchronization between the local player and Yandex.
    my $cmd0    = $request->getRequest(0) || '';
    my $command = $request->getRequest(1) || '';

    # Command trace (diagnostics 2026-12-10). syncing_from_yandex is raised
    # only around the plugin's own $client->execute() calls made in response
    # to a phone frame, so it tells a phone-driven command apart from one that
    # came from the LMS player itself (a remote, the web UI, another plugin,
    # or LMS advancing its playlist on its own). The latter used to be
    # invisible: two track changes in 1.6 s with nothing in the log to say
    # where they came from.
    if (grep { $_ ne '' } $cmd0, $command) {
        my $y = $ynison_instances{$client->id()};
        my $origin = ($y && $y->{syncing_from_yandex}) ? 'PHONE->LMS' : 'LMS-LOCAL';
        my @args = map { defined $_ ? "$_" : '' } map { $request->getRequest($_) } 2 .. 4;
        my $song = $client->playingSong();
        my ($tid) = $song && $song->track ? ($song->track->url =~ /yandexmusic:\/\/(\d+)/) : ();
        $log->info("YANDEX: cmd [$origin] $cmd0 $command @args"
            . (defined $tid ? " (LMS playing track $tid)" : ' (LMS playing non-Yandex content)'));
    }

    # Handle power events directly
    if ($cmd0 eq 'power' || $command eq 'power') {
        if (!$client->power() || (defined $request->getRequest(1) && $request->getRequest(1) eq '0')) {
            _handle_pause_or_stop($client);
            $client->pluginData('yandex_curr_track_id', '');
            _stop_progress_timer($client);
        }
    }

    # Handle client connection/disconnection for Ynison
    if ($command eq 'client') {
        my $sub_command = $request->getRequest(2);
        if ($sub_command eq 'new' || $sub_command eq 'reconnect') {
            my $userId = _getUserIdForClient($client);
            _start_ynison_for_player($client, $userId) if $userId;
        }
        elsif ($sub_command eq 'disconnect' || $sub_command eq 'forget') {
            _handle_pause_or_stop($client);
            $client->pluginData('yandex_curr_track_id', '');
            _stop_progress_timer($client);
            _ynison_cancel_linger($client);
            if (exists $ynison_instances{$client->id()}) {
                $ynison_instances{$client->id()}->disconnect();
                delete $ynison_instances{$client->id()};
            }
        }
    }

    if ($client->isSynced()) {
        return unless Slim::Player::Sync::isMaster($client);
    }

    if ($command eq 'newsong') {
        _handleRotorFeedback($client, 'natural_finish');
        _handleTrackSwitch($client);

        my $song = $client->playingSong();
        if ($song && $song->track() && $song->track()->url() =~ /rotor_(station|session)=/) {
            $client->pluginData('yandex_radio_url', $song->track()->url());
            $client->pluginData('yandex_track_duration', $song->duration() || 0);
            $client->pluginData('yandex_track_start_time', time());
            $client->pluginData('yandex_track_active', 1);
            _handleRotorFeedback($client, 'trackStarted');
        } else {
            $client->pluginData('yandex_track_active', 0);
        }
    }
    elsif ($command eq 'jump' || $command eq 'stop' || $cmd0 eq 'stop' || $command eq 'clear' || $cmd0 eq 'clear') {
        _handleRotorFeedback($client, 'manual_skip_or_stop');
        _handle_pause_or_stop($client);
        $client->pluginData('yandex_curr_track_id', '');
        _stop_progress_timer($client);
    }
    elsif ($command eq 'pause' || $cmd0 eq 'pause' || $command eq 'play' || $cmd0 eq 'play') {
        if ($client->isPaused()) {
            _handle_pause_or_stop($client);
        } elsif ($client->isPlaying() && $client->pluginData('yandex_curr_track_id')) {
            _start_progress_timer($client);
        }
    }

    # Ynison state sync
    if (_ynison_enabled()) {
        my $ynison = $ynison_instances{$client->id()};
        if (!$ynison) {
            my $userId = _getUserIdForClient($client);
            $ynison = _start_ynison_for_player($client, $userId) if $userId;
        }

        if ($ynison && !$ynison->{syncing_from_yandex}) {
            if ($command eq 'volume') {
                my $target = $request->getRequest(2);
                # A volume equal to the one we last synced is the echo of our
                # own apply landing in LMS (the flag is gone by dispatch time):
                # the server already has it, publishing it back feeds the
                # 90<->92 oscillation (see _ynison_sync_volume).
                if (_ynison_volume_is_echo($ynison, $target)) {
                    $log->info("YANDEX: volume $target is our own synced value - not published back");
                }
                else {
                    $ynison->send_volume_update();
                }
                return;
            }

            # Check if current content is Yandex Music
            my $song = $client->playingSong();
            my $is_yandex = 0;
            if ($song && $song->track()) {
                $is_yandex = 1 if $song->track()->url() =~ /^yandexmusic:\/\//;
            }

            if ($is_yandex) {
                # Scenario 4: Local Control (LMS -> Yandex)
                # We are playing Yandex Music, so we reflect local playback events to the Yandex app.
                _ynison_cancel_linger($client);   # R6 ondemand: Yandex content is back, the device stays
                if ($command eq 'pause' || $command eq 'play' || $command eq 'newsong') {
                    $ynison->{sent_paused} = $client->isPaused() ? 1 : 0;
                    # A new track needs seconds to fetch, parse and fill before
                    # its position means anything (see Ynison::SeekGuard).
                    _ynison_arm_grace($ynison, $YN_C->SEEK_GRACE_TRACK_START()) if $command eq 'newsong';
                    $ynison->update_state();
                    if ($command eq 'newsong') {
                        # R4: a locally advanced track is listened - record it
                        # before the near-end trigger can ask the rotor for more.
                        my ($tid) = $song && $song->track ? ($song->track->url =~ /yandexmusic:\/\/(\d+)/) : ();
                        _ynison_note_played($ynison, $ynison->{yandex_queue}, $tid) if $tid;
                        _ynison_maybe_replenish_radio($client, $ynison);
                    }
                }
                elsif ($command eq 'time') {
                    _ynison_arm_grace($ynison, $YN_C->SEEK_GRACE_DEFAULT());
                    $ynison->update_state();
                }
                elsif ($command eq 'jump') {
                    my $song = $client->playingSong();
                    my ($tid) = $song && $song->track ? ($song->track->url =~ /yandexmusic:\/\/(\d+)/) : ();
                    my $list = $ynison->{yandex_queue} ? ($ynison->{yandex_queue}{playable_list} || []) : [];
                    my $cached = $ynison->{yandex_queue}{current_playable_index} // -1;
                    my $new_idx;
                    for my $i (0 .. $#$list) {
                        if (($list->[$i]{playable_id} // '') eq ($tid // '')) { $new_idx = $i; last }
                    }
                    # The official clients turn "previous" pressed past the
                    # first seconds (3500 ms) into a restart of the current
                    # track instead of a hop to the previous one (R7 of
                    # docs/ynison-v3.3-alignment-recommendations.md). When LMS
                    # did exactly that - the same id at the same index - the
                    # old code published skip_forward, which would ADVANCE the
                    # phone while LMS restarted: publish the position (a seek
                    # to 0 from the session's point of view) instead. A genuine
                    # hop still publishes skip_back/skip_forward; a track
                    # outside the queue publishes nothing (update_state says
                    # why in the log).
                    if (!defined $new_idx) {
                        $log->info("YANDEX: LMS jump -> track @{[ $tid // '?' ]} is not in the Ynison queue - nothing published");
                    }
                    elsif ($new_idx == $cached) {
                        $log->info("YANDEX: LMS jump -> same track $tid (restart): publishing status, not a skip");
                        $ynison->update_state();
                    }
                    else {
                        $log->info("YANDEX: LMS jump -> publishing " . ($new_idx < $cached ? 'skip_back' : 'skip_forward')
                            . " to Ynison (LMS track $tid, cached idx $cached, new idx $new_idx, we_are_active=" . ($ynison->{we_are_active} ? 1 : 0) . ")");
                        $new_idx < $cached ? $ynison->skip_back : $ynison->skip_forward;
                    }
                }
                # Remember that we have an active Yandex session
                $client->pluginData('ynison_had_yandex_session', 1);
            } else {
                # Scenario 1 & 5: Local Content Isolation & Local Override
                # If the user switched to local content (FLAC, Spotify, etc.) and we previously
                # had an active Yandex session, we must send an "empty" state to disconnect the app.
                if ($client->pluginData('ynison_had_yandex_session')) {
                    $log->info("YANDEX: Local override detected. Sending empty state to clear Ynison session.");
                    $ynison->{yandex_queue} = undef;              # Clear local queue cache
                    # allow_empty: without it update_state returned silently on
                    # non-Yandex content and the phone kept the stale queue
                    # (the "Local override" publish never actually sent).
                    $ynison->update_state(allow_empty => 1);      # Sends the empty queue to disconnect the phone
                    $client->pluginData('ynison_had_yandex_session', 0);
                    # R6 ondemand: the device lingers a while for a possible
                    # hand-off, then disconnects; 'always' keeps it listed.
                    _ynison_arm_linger($client)
                        if ($prefs->get('ynison_visibility') || 'always') eq 'ondemand';
                }
                # If we are just playing local content normally, we do NOT send any updates to Yandex.
            }
        }
    }
}

sub _handleRotorFeedback {
    my ($client, $action) = @_;

    # Translate LMS playback events into Yandex rotor session feedback.
    # This helps Yandex improve personalization and keeps radio sessions aligned
    # with the actual user behavior.
    my $yandex_client = getAPIForClient($client);
    return unless $yandex_client;

    if ($action eq 'trackStarted') {
        my $song = $client->playingSong();
        return unless $song && $song->track();
        my $url = $song->track()->url();

        if ($url && $url =~ /rotor_session=([^&]+)/) {
            my $radio_session_id = URI::Escape::uri_unescape($1);
            my $batch_id = ($url =~ /batch_id=([^&]+)/) ? URI::Escape::uri_unescape($1) : undef;
            my $track_id = ($url =~ /yandexmusic:\/\/(?:track\/)?(\d+)/)[0];

            return unless $track_id;

            my $timestamp = Plugins::yandex::API::Common::get_iso_timestamp();

            $log->info("YANDEX NEW ROTOR SESSION: Track started. batch: " . ($batch_id||'none') . ", track: $track_id");
            $yandex_client->rotor_session_feedback($radio_session_id, $batch_id, 'trackStarted', $track_id, 0, $timestamp, sub {}, sub {});
        }
    }
    elsif ($action eq 'natural_finish' || $action eq 'manual_skip_or_stop') {
        my $active = $client->pluginData('yandex_track_active');
        return unless $active;

        my $url      = $client->pluginData('yandex_radio_url');
        my $duration = $client->pluginData('yandex_track_duration') || 0;

        if ($url && $url =~ /rotor_session=([^&]+)/) {
            my $station_or_session_id = URI::Escape::uri_unescape($1);
            my $batch_id = ($url =~ /batch_id=([^&]+)/) ? URI::Escape::uri_unescape($1) : undef;
            my $track_id = ($url =~ /yandexmusic:\/\/(?:track\/)?(\d+)/)[0];
            return unless $track_id;

            my $type;
            my $played_seconds = 0;

            if ($action eq 'natural_finish') {
                $type = 'trackFinished';
                $played_seconds = $duration;
            } else {
                $played_seconds = Slim::Player::Source::songTime($client) || 0;

                if (!$played_seconds) {
                    my $start_time = $client->pluginData('yandex_track_start_time');
                    if ($start_time) {
                        $played_seconds = time() - $start_time;
                    }
                }

                my $threshold = $duration > 0 ? $duration * 0.9 : 0;

                if (($duration > 0 && $played_seconds < $threshold) || ($duration == 0 && $played_seconds > 2)) {
                    $type = 'skip';
                } else {
                    $type = 'trackFinished';
                }
            }

            if ($type eq 'skip' && $played_seconds < 2) {
                $client->pluginData('yandex_track_active', 0);
                return;
            }

            my $timestamp = Plugins::yandex::API::Common::get_iso_timestamp();
            $log->info("YANDEX ROTOR SESSION: Sending '$type' feedback. Played: $played_seconds s. batch: " . ($batch_id||'none') . ", track: $track_id");
            $yandex_client->rotor_session_feedback($station_or_session_id, $batch_id, $type, $track_id, $played_seconds, $timestamp, sub {}, sub {});

            $client->pluginData('yandex_track_active', 0);
        }
    }
}

# --- Audiobooks/Podcasts Progress & Music Play Reporting ---

sub _handleTrackSwitch {
    my $client = shift;

    # 1. Process previous track finish
    my $prev_track_id   = $client->pluginData('yandex_curr_track_id');
    my $prev_album_id   = $client->pluginData('yandex_curr_album_id');
    my $prev_is_chapter = $client->pluginData('yandex_curr_is_chapter');
    my $prev_dur        = $client->pluginData('yandex_curr_duration') || 0;
    my $prev_start_time = $client->pluginData('yandex_curr_start_time') || 0;
    my $prev_play_sent  = $client->pluginData('yandex_curr_play_sent') || 0;

    if ($prev_track_id) {
        my $played_seconds = $prev_dur > 0 ? $prev_dur : (time() - $prev_start_time);
        if ($prev_is_chapter) {
            # Chapter completed naturally
            _mark_chapter_finished($client, $prev_track_id, $prev_dur);
            _save_current_progress($client, $prev_track_id, $prev_dur, $prev_dur, 1);
        } elsif ($played_seconds >= 30 && !$prev_play_sent) {
            _send_music_play($client, $prev_track_id, $prev_album_id, $played_seconds, $prev_dur);
        }
    }

    # 2. Inspect new playing song
    my $song = $client->playingSong();
    if ($song && $song->track() && $song->track()->url() =~ /^yandexmusic:\/\/(?:track\/)?(\d+)/) {
        my $new_track_id = $1;
        my $url = $song->track()->url();
        my $new_album_id;
        if ($url =~ /[?&]album_id=(\d+)/) {
            $new_album_id = $1;
        }
        my $cache = Slim::Utils::Cache->new();
        my $meta = $cache->get('yandex_meta_' . $new_track_id);
        if ($meta) {
            $new_album_id ||= $meta->{album_id};
        }
        my $is_chapter = 0;
        if (($meta && $meta->{is_podcast}) || ($meta && $meta->{album_type} && $meta->{album_type} =~ /podcast|audiobook/i) || ($url =~ /podcast|audiobook/i)) {
            $is_chapter = 1;
        }
        my $duration = ($meta && $meta->{duration}) || $song->duration() || 0;

        my $rotor_session;
        my $batch_id;
        if ($url =~ /[?&]rotor_session=([^&]+)/) {
            $rotor_session = URI::Escape::uri_unescape($1);
        }
        if ($url =~ /[?&]batch_id=([^&]+)/) {
            $batch_id = URI::Escape::uri_unescape($1);
        }

        $client->pluginData('yandex_curr_track_id', $new_track_id);
        $client->pluginData('yandex_curr_album_id', $new_album_id);
        $client->pluginData('yandex_curr_is_chapter', $is_chapter);
        $client->pluginData('yandex_curr_duration', $duration);
        $client->pluginData('yandex_curr_start_time', time());
        $client->pluginData('yandex_curr_play_sent', 0);
        # Defined-but-falsy for absent values: pluginData ignores undef, and a
        # skipped write would leave the PREVIOUS track's session/batch ids in
        # place, making ordinary plays report the old radio session.
        $client->pluginData('yandex_curr_radio_session', $rotor_session // '');
        $client->pluginData('yandex_curr_batch_id', $batch_id // '');

        if ($is_chapter && $new_album_id) {
            my $title = ($meta && ($meta->{album} || $meta->{album_title})) || '';
            my $cover = ($meta && ($meta->{cover} || $meta->{cover_uri} || $meta->{coverUri})) || '';
            if (!$title) {
                my $album_meta = $cache->get('yandex_album_' . $new_album_id);
                if ($album_meta && ref $album_meta eq 'HASH') {
                    $title = $album_meta->{title} || '';
                    $cover ||= $album_meta->{coverUri} || $album_meta->{ogImage} || '';
                }
            }
            my $userId = _getUserIdForClient($client) || 'default';
            if ($title) {
                my $book_info = {
                    album_id  => $new_album_id,
                    track_id  => $new_track_id,
                    title     => $title,
                    cover_uri => $cover,
                    timestamp => time(),
                };
                $prefs->set("last_played_audiobook_${userId}", $book_info);
            } else {
                my $api = getAPIForClient($client);
                if ($api) {
                    $api->get_album_with_tracks(
                        $new_album_id,
                        sub {
                            my $album_data = shift;
                            my $fetched_title = $album_data->{title} || '';
                            my $fetched_cover = $album_data->{coverUri} || $album_data->{ogImage} || '';
                            if ($fetched_title) {
                                my $book_info = {
                                    album_id  => $new_album_id,
                                    track_id  => $new_track_id,
                                    title     => $fetched_title,
                                    cover_uri => $fetched_cover,
                                    timestamp => time(),
                                };
                                $prefs->set("last_played_audiobook_${userId}", $book_info);
                            }
                        },
                        sub { }
                    );
                }
            }
        }

        _start_progress_timer($client);
    } else {
        $client->pluginData('yandex_curr_track_id', '');
        # pluginData ignores undef values (Slim::Player::Client), so clearing
        # must use a falsy but defined value or the key stays forever and
        # _send_music_play keeps attributing plays to a dead radio session.
        $client->pluginData('yandex_curr_radio_session', '');
        $client->pluginData('yandex_curr_batch_id', '');
        _stop_progress_timer($client);
    }
}

sub _handle_pause_or_stop {
    my $client = shift;
    my $track_id   = $client->pluginData('yandex_curr_track_id') or return;
    my $album_id   = $client->pluginData('yandex_curr_album_id');
    my $is_chapter = $client->pluginData('yandex_curr_is_chapter');
    my $dur        = $client->pluginData('yandex_curr_duration') || 0;
    my $pos        = Slim::Player::Source::songTime($client) || 0;

    if ($is_chapter) {
        _save_current_progress($client, $track_id, $pos, $dur, 0);
        if ($pos >= 30 && !$client->pluginData('yandex_curr_play_sent')) {
            $client->pluginData('yandex_curr_play_sent', 1);
            _send_book_play($client, $track_id, $album_id, $pos, $dur);
        }
    } elsif ($pos >= 30 && !$client->pluginData('yandex_curr_play_sent')) {
        $client->pluginData('yandex_curr_play_sent', 1);
        _send_music_play($client, $track_id, $album_id, $pos, $dur);
    }
    _stop_progress_timer($client);
}

sub _progress_timer_tick {
    my $client = shift;
    return unless $client && $client->isPlaying();

    my $track_id   = $client->pluginData('yandex_curr_track_id');
    return unless $track_id;

    my $album_id   = $client->pluginData('yandex_curr_album_id');
    my $is_chapter = $client->pluginData('yandex_curr_is_chapter');
    my $dur        = $client->pluginData('yandex_curr_duration') || 0;
    my $pos        = Slim::Player::Source::songTime($client) || 0;

    if ($is_chapter) {
        _save_current_progress($client, $track_id, $pos, $dur, 0);
        if ($pos >= 30 && !$client->pluginData('yandex_curr_play_sent')) {
            $client->pluginData('yandex_curr_play_sent', 1);
            _send_book_play($client, $track_id, $album_id, $pos, $dur);
        }
    } elsif ($pos >= 30 && !$client->pluginData('yandex_curr_play_sent')) {
        $client->pluginData('yandex_curr_play_sent', 1);
        _send_music_play($client, $track_id, $album_id, $pos, $dur);
    }

    my $interval = $prefs->get('progress_save_interval') || 30;
    Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + $interval, \&_progress_timer_tick);
}

sub _start_progress_timer {
    my $client = shift;
    _stop_progress_timer($client);
    my $interval = $prefs->get('progress_save_interval') || 30;
    Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + $interval, \&_progress_timer_tick);
}

sub _stop_progress_timer {
    my $client = shift;
    Slim::Utils::Timers::killTimers($client, \&_progress_timer_tick);
}

sub _save_current_progress {
    my ($client, $track_id, $pos, $dur, $finished) = @_;
    return unless $track_id;

    my $api = getAPIForClient($client);
    return unless $api;

    my $album_id = $client ? $client->pluginData('yandex_curr_album_id') : undef;
    if ($client && $album_id) {
        my $userId = _getUserIdForClient($client) || 'default';
        my $book_info = $prefs->get("last_played_audiobook_${userId}");
        if ($book_info && $book_info->{album_id} == $album_id) {
            $book_info->{track_id}  = $track_id;
            $book_info->{timestamp} = time();
            $prefs->set("last_played_audiobook_${userId}", $book_info);
        } else {
            my $cache = Slim::Utils::Cache->new();
            my $meta = eval { $cache->get('yandex_meta_' . $track_id) };
            my $album_meta = eval { $cache->get('yandex_album_' . $album_id) };
            my $title = ($meta && ($meta->{album} || $meta->{album_title}))
                     || ($album_meta && $album_meta->{title})
                     || '';
            my $cover = ($meta && ($meta->{cover} || $meta->{cover_uri} || $meta->{coverUri}))
                     || ($album_meta && ($album_meta->{coverUri} || $album_meta->{ogImage}))
                     || '';
            if ($title) {
                my $new_info = {
                    album_id  => $album_id,
                    track_id  => $track_id,
                    title     => $title,
                    cover_uri => $cover,
                    timestamp => time(),
                };
                $prefs->set("last_played_audiobook_${userId}", $new_info);
            } elsif ($api) {
                $api->get_album_with_tracks(
                    $album_id,
                    sub {
                        my $album_data = shift;
                        my $fetched_title = $album_data->{title} || '';
                        my $fetched_cover = $album_data->{coverUri} || $album_data->{ogImage} || '';
                        if ($fetched_title) {
                            my $new_info = {
                                album_id  => $album_id,
                                track_id  => $track_id,
                                title     => $fetched_title,
                                cover_uri => $fetched_cover,
                                timestamp => time(),
                            };
                            $prefs->set("last_played_audiobook_${userId}", $new_info);
                        }
                    },
                    sub { }
                );
            }
        }
    }

    $api->save_stream_progress(
        $track_id,
        $pos,
        $dur,
        $finished,
        sub {
            $log->debug("YANDEX: Saved progress for track $track_id: pos=$pos, dur=$dur, finished=$finished");
        },
        sub {
            my $err = shift;
            $log->warn("YANDEX: Failed to save progress for track $track_id: $err");
        }
    );
}

sub _mark_chapter_finished {
    my ($client, $track_id, $track_length_sec) = @_;
    return unless $track_id;

    my $api = getAPIForClient($client);
    return unless $api;

    $track_length_sec = int($track_length_sec || 0);
    if (!$track_length_sec) {
        my $cache = Slim::Utils::Cache->new();
        my $meta = eval { $cache->get('yandex_meta_' . $track_id) };
        if ($meta && ref $meta eq 'HASH' && $meta->{duration}) {
            $track_length_sec = int($meta->{duration});
        }
    }

    $api->mark_stream_finished(
        $track_id,
        sub {
            $log->info("YANDEX: Marked track $track_id finished");
        },
        sub {
            my $err = shift;
            $log->warn("YANDEX: Failed to mark track $track_id finished: $err");
        },
        $track_length_sec
    );
}

sub _send_music_play {
    my ($client, $track_id, $album_id, $played_sec, $dur) = @_;
    return unless $track_id;

    my $api = getAPIForClient($client);
    return unless $api;

    # Never record or report audiobook/podcast chapters as music
    my $is_chapter = $client ? $client->pluginData('yandex_curr_is_chapter') : undef;
    my $cache = Slim::Utils::Cache->new();
    my $meta = eval { $cache->get('yandex_meta_' . $track_id) };
    if (!$is_chapter && $meta && ref $meta eq 'HASH') {
        if ($meta->{is_podcast} || ($meta->{album_type} && $meta->{album_type} =~ /podcast|audiobook/i)) {
            $is_chapter = 1;
        }
    }
    return if $is_chapter;

    # Clean numeric trackId (never concatenate "trackId:albumId")
    if ($track_id =~ /^(\d+):(\d+)$/) {
        $track_id = $1;
        $album_id ||= $2;
    } elsif ($track_id =~ /^(\d+)/) {
        $track_id = $1;
    }

    if ($meta && ref $meta eq 'HASH') {
        $dur ||= $meta->{duration};
        $album_id ||= $meta->{album_id};
    }

    my $radio_session = $client ? $client->pluginData('yandex_curr_radio_session') : undef;
    my $batch_id      = $client ? $client->pluginData('yandex_curr_batch_id') : undef;

    my $play_obj = {
        trackId            => "$track_id",
        totalPlayedSeconds => int($played_sec || 0),
        trackLengthSeconds => int($dur || 0),
        endPositionSeconds => int($played_sec || 0),
        timestamp          => Plugins::yandex::API::Common::get_iso_timestamp(),
    };
    $play_obj->{albumId} = int($album_id) if $album_id;

    if ($radio_session) {
        $play_obj->{radioSessionId} = $radio_session;
        $play_obj->{batchId}        = $batch_id if $batch_id;
        $play_obj->{context}        = 'wave';
        $play_obj->{contextItem}    = $radio_session;
    }

    $log->info("YANDEX: Reporting music play >= 30s for track $track_id (played " . int($played_sec) . "s)");
    $api->send_play(
        $play_obj,
        sub {
            $log->info("YANDEX: Music play reported successfully for track $track_id");
        },
        sub {
            my $err = shift;
            $log->warn("YANDEX: Failed to report music play for track $track_id: $err");
        }
    );
}

# Report a listened audiobook/podcast chapter to the play service.
#
# This is what fills the account's bookshelf ("recently played audiobooks").
# Verified live on 2026-11-30 against two accounts: a POST /plays carrying the
# chapter id + album id lifts the album in /non-music/bookshelf/recently-played
# and sets album.lastListened, while /streams/progress/sync (the position sync
# in _save_current_progress) does NOT touch the bookshelf at all, and publishing
# the book queue into the Ynison session does not either (both transports).
# The server classifies by album type, so a chapter reported this way does not
# leak into the music history (checked 15 minutes after the report).
sub _send_book_play {
    my ($client, $track_id, $album_id, $played_sec, $dur) = @_;
    return unless $track_id && $album_id;

    my $api = getAPIForClient($client);
    return unless $api;

    if ($track_id =~ /^(\d+):(\d+)$/) {
        $track_id = $1;
        $album_id ||= $2;
    } elsif ($track_id =~ /^(\d+)/) {
        $track_id = $1;
    }

    $log->info("YANDEX: Reporting chapter play for track $track_id (album $album_id, "
             . int($played_sec || 0) . "s of " . int($dur || 0) . "s)");

    $api->send_play(
        {
            trackId            => "$track_id",
            albumId            => int($album_id),
            totalPlayedSeconds => int($played_sec || 0),
            endPositionSeconds => int($played_sec || 0),
            trackLengthSeconds => int($dur || 0),
            timestamp          => Plugins::yandex::API::Common::get_iso_timestamp(),
            changeReason       => 'other_track',
        },
        sub {
            $log->info("YANDEX: Chapter play reported for track $track_id");
        },
        sub {
            my $err = shift;
            $log->warn("YANDEX: Failed to report chapter play for track $track_id: $err");
        }
    );
}

sub getDisplayName { 'Yandex Music' }

sub handleFeed {
    my ($client, $cb, $args) = @_;

    # Build the root Yandex menu for the player, ensuring that an API client
    # exists for the current account before delegating to the browse renderer.
    my $userId = _getUserIdForClient($client);
    unless ($userId) {
        $cb->([{
            name => cstring($client, 'PLUGIN_YANDEX_NO_ACCOUNTS'),
            type => 'text',
        }]);
        return;
    }

    # Use cached API client if available
    if (my $cached = $api_clients{$userId}) {
        _renderRootMenu($client, $cb, $cached);
        return;
    }

    # Try to init
    my $accounts = $prefs->get('accounts') || {};
    my $account  = $accounts->{$userId};
    unless ($account && $account->{token}) {
        $cb->([{ name => 'Error: no token for account', type => 'text' }]);
        return;
    }

    my $api = Plugins::yandex::API::Async->new($account->{token});
    $api->init(
        sub {
            $api_clients{$userId} = shift;
            _renderRootMenu($client, $cb, $api_clients{$userId});
        },
        sub {
            my $error = shift;
            $log->error("YANDEX: handleFeed init error: $error");
            $cb->([{ name => "Error: $error", type => 'text' }]);
        },
    );
}

sub _iso_to_epoch {
    my $str = shift;
    return 0 unless defined $str && $str ne '';
    if ($str =~ /^\d{13,}$/) {
        return int($str / 1000);
    }
    if ($str =~ /^\d{9,11}$/) {
        return int($str);
    }
    return 0 unless $str =~ /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})/;
    require Time::Local;
    return eval { Time::Local::timegm($6, $5, $4, $3, $2 - 1, $1) } || 0;
}

sub _renderRootMenu {
    my ($client, $cb, $client_instance) = @_;

    my $render = sub {
        my $quick_item = shift;
        my @items;

        push @items, $quick_item if $quick_item;

        if ($prefs->get('show_chart')) {
            push @items, {
                name => cstring($client, 'PLUGIN_YANDEX_CHART'),
                type => 'link',
                url  => \&Plugins::yandex::Browse::_handleChart,
                passthrough => [$client_instance],
                image => 'plugins/yandex/html/images/focus_svg.png',
            };
        }

        if ($prefs->get('show_new_releases')) {
            push @items, {
                name => cstring($client, 'PLUGIN_YANDEX_NEW_RELEASES'),
                type => 'link',
                url  => \&Plugins::yandex::Browse::_handleNewReleases,
                passthrough => [$client_instance],
                image => 'html/images/albums.png',
            };
        }

        if ($prefs->get('show_new_playlists')) {
            push @items, {
                name => cstring($client, 'PLUGIN_YANDEX_NEW_PLAYLISTS'),
                type => 'link',
                url  => \&Plugins::yandex::Browse::_handleNewPlaylists,
                passthrough => [$client_instance],
                image => 'html/images/playlists.png',
            };
        }

        push @items, (
            {
                name => cstring($client, 'PLUGIN_YANDEX_FOR_YOU'),
                type => 'link',
                url  => \&Plugins::yandex::Browse::_handleForYou,
                passthrough => [$client_instance],
                image => 'plugins/yandex/html/images/personal_svg.png',
            },
            {
                name => cstring($client, 'PLUGIN_YANDEX_MY_COLLECTION'),
                type => 'link',
                url  => \&Plugins::yandex::Browse::_handleFavorites,
                passthrough => [$client_instance],
                image => 'plugins/yandex/html/images/favorites.png',
            },
        );

        if ($prefs->get('show_history')) {
            push @items, {
                name => cstring($client, 'PLUGIN_YANDEX_HISTORY'),
                type => 'link',
                url  => \&Plugins::yandex::Browse::_handleHistory,
                passthrough => [$client_instance],
                image => 'plugins/yandex/html/images/history_svg.png',
            };
        }

        push @items, (
            {
                name => cstring($client, 'PLUGIN_YANDEX_RADIOSTATIONS'),
                type => 'link',
                url  => \&Plugins::yandex::Browse::_handleRadioCategories,
                passthrough => [$client_instance],
                image => 'plugins/yandex/html/images/radio.png',
            },
            {
                name => cstring($client, 'PLUGIN_YANDEX_SEARCH'),
                type => 'link',
                url  => \&Plugins::yandex::Browse::_handleRecentSearches,
                passthrough => [$client_instance],
                image => 'html/images/search.png',
            },
        );

        # Account switcher — show if more than one account exists
        my $accounts = $prefs->get('accounts') || {};
        my @userIds  = grep { $_ ne 'migrating' } keys %$accounts;
        if (scalar(@userIds) > 1) {
            my $currentUserId = _getUserIdForClient($client);
            my $currentAccount = $accounts->{$currentUserId} || {};
            my $currentName = $currentAccount->{name} || $currentAccount->{login} || 'Account';

            push @items, {
                name  => cstring($client, 'PLUGIN_YANDEX_SWITCH_ACCOUNT') . ': ' . $currentName,
                type  => 'link',
                url   => \&selectAccount,
                image => 'plugins/yandex/html/images/accnts_svg.png',
            };
        }

        $cb->(\@items);
    };

    if ($prefs->get('show_resume_quick_item')) {
        my $userId = _getUserIdForClient($client) || 'default';
        # Per-account pref only: the per-player pluginData fallback leaked the
        # previous account's book after an account switch on the same player.
        my $local_book = $prefs->get("last_played_audiobook_${userId}");

        my $_build_quick_item = sub {
            my ($album_id, $title, $cover_uri) = @_;
            return undef unless $album_id && $title;

            my $icon = Plugins::yandex::Browse::Common::format_cover_url($cover_uri, '200x200');
            my $is_basic = Plugins::yandex::Browse::Common::is_basic_display_client($client);
            my $resume_token = $is_basic ? 'PLUGIN_YANDEX_QUICK_RESUME_BASIC' : 'PLUGIN_YANDEX_QUICK_RESUME';
            my $resume_fmt = cstring($client, $resume_token);
            if ($resume_token eq 'PLUGIN_YANDEX_QUICK_RESUME_BASIC' && $resume_fmt eq 'PLUGIN_YANDEX_QUICK_RESUME_BASIC') {
                $resume_fmt = cstring($client, 'PLUGIN_YANDEX_QUICK_RESUME');
            }
            if ($is_basic) {
                $resume_fmt =~ s/▶/>/g;
                $title = Plugins::yandex::Browse::Common::sanitize_for_client($client, $title);
            }
            if ($resume_fmt !~ /%s/) {
                $resume_fmt .= ': %s';
            }
            my $quick_label = sprintf($resume_fmt, $title);
            return {
                name        => $quick_label,
                line1       => $quick_label,
                type        => 'action',
                url         => \&Plugins::yandex::Browse::_handleQuickResumeBook,
                passthrough => [$client_instance, $album_id],
                image       => $icon,
                nextWindow  => 'nowPlaying',
            };
        };

        $client_instance->get_bookshelf_recently_played(
            0,
            1,
            sub {
                my $res = shift;
                my @raw;
                if (ref $res eq 'ARRAY') {
                    @raw = @$res;
                } elsif (ref $res eq 'HASH') {
                    for my $k (qw(entities items books albums history)) {
                        if ($res->{$k} && ref $res->{$k} eq 'ARRAY') {
                            @raw = @{$res->{$k}};
                            last;
                        }
                    }
                }

                my ($chosen_id, $chosen_title, $chosen_cover);
                my ($remote_id, $remote_title, $remote_cover);
                my $remote_ts = 0;

                if (@raw && $raw[0]) {
                    my $item = $raw[0];
                    my $album = $item->{album} // (exists $item->{volumes} || exists $item->{trackCount} ? $item : {});
                    $remote_id    = $album->{id} // $item->{id} // $item->{albumId};
                    $remote_title = $album->{title} // $item->{title} // $item->{name};
                    $remote_cover = $album->{coverUri} // $item->{coverUri} // $album->{ogImage} // $item->{ogImage};
                    my $date_str  = $item->{listeningDate}
                                 || $album->{listeningDate}
                                 || $item->{updateTime}
                                 || $album->{updateTime}
                                 || ($item->{track} && $item->{track}{streamProgress} && ($item->{track}{streamProgress}{updateTime} || $item->{track}{streamProgress}{timestamp}))
                                 || $item->{timestamp}
                                 || $album->{timestamp}
                                 || '';
                    $remote_ts    = _iso_to_epoch($date_str);
                }

                if ($remote_ts > 0 && $local_book && $local_book->{album_id} && $local_book->{title}) {
                    if (($local_book->{timestamp} || 0) >= $remote_ts) {
                        $chosen_id    = $local_book->{album_id};
                        $chosen_title = $local_book->{title};
                        $chosen_cover = $local_book->{cover_uri};
                    } else {
                        $chosen_id    = $remote_id;
                        $chosen_title = $remote_title;
                        $chosen_cover = $remote_cover;
                    }
                } elsif ($remote_id) {
                    $chosen_id    = $remote_id;
                    $chosen_title = $remote_title;
                    $chosen_cover = $remote_cover;
                } elsif ($local_book && $local_book->{album_id} && $local_book->{title}) {
                    $chosen_id    = $local_book->{album_id};
                    $chosen_title = $local_book->{title};
                    $chosen_cover = $local_book->{cover_uri};
                }

                my $quick_item = $_build_quick_item->($chosen_id, $chosen_title, $chosen_cover);
                $render->($quick_item);
            },
            sub {
                my $quick_item;
                if ($local_book && $local_book->{album_id} && $local_book->{title}) {
                    $quick_item = $_build_quick_item->($local_book->{album_id}, $local_book->{title}, $local_book->{cover_uri});
                }
                $render->($quick_item);
            }
        );
    } else {
        $render->(undef);
    }
}

# Menu: list accounts for switching (per player)
# Shows a selectable list of configured Yandex accounts for the current
# LMS player.
sub selectAccount {
    my ($client, $cb, $args) = @_;

    my $accounts      = $prefs->get('accounts') || {};
    my $currentUserId = _getUserIdForClient($client);

    my @items;
    foreach my $userId (sort keys %$accounts) {
        next if $userId eq 'migrating';
        my $account   = $accounts->{$userId};
        my $name      = $account->{name} || $account->{login} || $userId;
        my $isCurrent = defined $currentUserId && $userId eq $currentUserId;

        push @items, {
            name        => ($isCurrent ? '> ' : '  ') . $name,
            type        => 'link',
            url         => \&_switchAccount,
            passthrough => [$client, $userId],
        };
    }

    $cb->(\@items);
}

# Action: switch current player to a different account
sub _switchAccount {
    my ($client, $cb, $args, $passed_client, $userId) = @_;

    $client = $passed_client if $passed_client;
    unless ($client) {
        $cb->([{ name => 'Error: No player context available', type => 'text' }]);
        return;
    }

    my $accounts = $prefs->get('accounts') || {};
    unless (exists $accounts->{$userId}) {
        $cb->([{ name => 'Error: account not found', type => 'text' }]);
        return;
    }

    $prefs->client($client)->set('userId', $userId);
    $log->info("YANDEX: Player " . $client->name() . " switched to userId=$userId");

    # Restart Ynison for this player with new account
    if (exists $ynison_instances{$client->id()}) {
        $ynison_instances{$client->id()}->disconnect();
        delete $ynison_instances{$client->id()};
    }

    _start_ynison_for_player($client, $userId);

    # Return to main menu
    handleFeed($client, $cb, $args);
}

# Get API client for a given LMS player
sub getAPIForClient {
    my $client = shift;
    my $userId = _getUserIdForClient($client);
    return $userId ? $api_clients{$userId} : undef;
}

# Get userId assigned to a player (fallback to first available)
sub _getUserIdForClient {
    my $client = shift;
    my $accounts = $prefs->get('accounts') || {};

    if ($client) {
        my $userId = $prefs->client($client)->get('userId');
        if ($userId && exists $accounts->{$userId}) {
            return $userId;
        }
    }

    # Fall back to first available account
    my @ids = grep { $_ ne 'migrating' } keys %$accounts;
    return $ids[0] if @ids;
    return undef;
}

# Return first available API client (backward compat for Browse/ProtocolHandler)
sub getClient {
    my $userId = _getUserIdForClient(undef);
    return $userId ? $api_clients{$userId} : undef;
}

# Vibe Wheel state, feedback, and snapshot management (per-player)
sub get_wheel_snapshot {
    my ($client, $expected_seeds_str) = @_;
    return unless $client;

    my $id = ref $client ? $client->id : $client;
    my $snap = $wheel_snapshots{$id};
    return unless $snap;

    # Invalidate if older than 10 minutes (600s)
    if (time() - ($snap->{timestamp} || 0) > 600) {
        delete $wheel_snapshots{$id};
        return;
    }

    # Invalidate if seeds do not match
    if (defined $expected_seeds_str) {
        if (($snap->{seeds_str} // '') ne $expected_seeds_str) {
            return;
        }
    }

    return $snap;
}

sub set_wheel_snapshot {
    my ($client, $snapshot) = @_;
    return unless $client && ref $snapshot eq 'HASH';

    my $id = ref $client ? $client->id : $client;
    $snapshot->{timestamp} ||= time();
    $wheel_snapshots{$id} = $snapshot;
}

sub clear_wheel_snapshot {
    my $client = shift;
    return unless $client;

    my $id = ref $client ? $client->id : $client;
    delete $wheel_snapshots{$id};
}

# The list last delivered to this client as the wheel menu level. Used to
# resolve clicked item indexes: XMLBrowser resolves the click against a fresh
# fetch of the level, which may be reordered relative to what the client
# still displays. TTL 3600s matches XMLBrowser's browse session cache.
sub get_delivered_wheel_snapshot {
    my $client = shift;
    return unless $client;

    my $id = ref $client ? $client->id : $client;
    my $snap = $wheel_delivered_snapshots{$id};
    return unless $snap;

    if (time() - ($snap->{timestamp} || 0) > 3600) {
        delete $wheel_delivered_snapshots{$id};
        return;
    }

    return $snap;
}

sub set_delivered_wheel_snapshot {
    my ($client, $menu_result) = @_;
    return unless $client && $menu_result;

    my $id = ref $client ? $client->id : $client;
    $wheel_delivered_snapshots{$id} = {
        menu_result => $menu_result,
        timestamp   => time(),
    };
}

sub clear_delivered_wheel_snapshot {
    my $client = shift;
    return unless $client;

    my $id = ref $client ? $client->id : $client;
    delete $wheel_delivered_snapshots{$id};
}

sub get_wheel_state {
    my $client = shift;
    return unless $client;

    my $wheel_id = $prefs->client($client)->get('yandex_wheel_id');
    my $seeds    = $prefs->client($client)->get('yandex_wheel_seeds') || [];

    return {
        wheel_id => $wheel_id,
        seeds    => $seeds,
    };
}

sub set_wheel_state {
    my ($client, $state) = @_;
    return unless $client && ref $state eq 'HASH';

    my $wheel_id = $state->{wheel_id} // $state->{wheelId};
    $prefs->client($client)->set('yandex_wheel_id', $wheel_id);
    if (exists $state->{seeds}) {
        $prefs->client($client)->set('yandex_wheel_seeds', $state->{seeds} || []);
    }
}

sub add_wheel_feedback {
    my ($client, $event_type, $item_id, $position) = @_;
    return unless $client && $event_type && $item_id;

    my $wheel_id = $prefs->client($client)->get('yandex_wheel_id');
    return unless $wheel_id;

    require Time::HiRes;
    my $timestamp = int(Time::HiRes::time() * 1000);

    my $feedback = {
        wheelId   => $wheel_id,
        timestamp => $timestamp,
        eventType => $event_type,
        item      => {
            type => 'WAVE',
            id   => $item_id,
        },
        position  => defined $position ? int($position) : 0,
    };

    my $feedbacks = $prefs->client($client)->get('yandex_wheel_feedbacks') || [];
    push @$feedbacks, $feedback;

    if (scalar(@$feedbacks) > 50) {
        shift @$feedbacks while scalar(@$feedbacks) > 50;
    }

    $prefs->client($client)->set('yandex_wheel_feedbacks', $feedbacks);
}

sub take_wheel_feedbacks {
    my $client = shift;
    return [] unless $client;

    my $feedbacks = $prefs->client($client)->get('yandex_wheel_feedbacks') || [];
    if (@$feedbacks) {
        $prefs->client($client)->set('yandex_wheel_feedbacks', []);
    }
    return $feedbacks;
}

sub _format_account_name {
    # Generate a friendly account label from the Yandex profile data.
    my $me = shift;
    my $login   = $me->{login}       || '';
    my $display = $me->{displayName} || '';
    my $second  = $me->{secondName}  || '';
    my $name    = $login;
    if ($display || $second) {
        my $full = $display;
        if ($second && (!$display || index($display, $second) == -1)) {
            $full .= ($full ? ' ' : '') . $second;
        }
        $name .= ($name ? ' ' : '') . "($full)";
    }
    return $name || 'Account';
}

sub _register_ffmpeg_path {
    # Search common paths for ffmpeg and register the first valid location
    # with LMS so audio transcoding and demuxing work correctly.
    my @search_dirs;

    if (main::ISWINDOWS) {
        push @search_dirs, 'C:\\ffmpeg\\bin', 'C:\\Program Files\\ffmpeg\\bin',
                           'C:\\ffmpeg', 'C:\\tools\\ffmpeg\\bin';
        push @search_dirs, split /;/, ($ENV{PATH} || '');
    } else {
        push @search_dirs, '/usr/bin', '/usr/local/bin',
                           '/opt/homebrew/bin', '/opt/local/bin';
    }

    my $ffmpeg_name = main::ISWINDOWS ? 'ffmpeg.exe' : 'ffmpeg';
    for my $dir (@search_dirs) {
        next unless $dir && -d $dir;
        if (-e "$dir/$ffmpeg_name" || -e "$dir\\$ffmpeg_name") {
            $log->info("YANDEX: Registering ffmpeg path with LMS: $dir");
            Slim::Utils::Misc::addFindBinPaths($dir);
            return;
        }
    }

    $log->warn("YANDEX: ffmpeg not found - FLAC-in-MP4 (ymf) transcoding will not work");
}

sub _globalSearchItems {
    my ($client, $query) = @_;
    return [] unless $query;

    my $yandex_client = getAPIForClient($client);
    return [] unless $yandex_client;

    return [
        {
            name        => cstring($client, 'ARTISTS'),
            url         => \&Plugins::yandex::Browse::Search::handleSearchArtists,
            passthrough => [{ query => $query }],
        },
        {
            name        => cstring($client, 'ALBUMS'),
            url         => \&Plugins::yandex::Browse::Search::handleSearchAlbums,
            passthrough => [{ query => $query }],
        },
        {
            name        => cstring($client, 'SONGS'),
            url         => \&Plugins::yandex::Browse::Search::handleSearchTracks,
            passthrough => [{ query => $query }],
        },
    ];
}

sub onlineLibraryNeedsUpdate {
	if (CAN_IMPORTER) {
		my $class = shift;
		require Plugins::yandex::Importer;
		return Plugins::yandex::Importer->needsUpdate(@_);
	}
	else {
		$log->warn('YANDEX: The library importer feature requires at least Lyrion Music Server 8.0.0');
	}
}

1;
