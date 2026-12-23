package Plugins::yandex::Importer;

use strict;
use warnings;
use utf8;

use base qw(Slim::Plugin::OnlineLibraryBase);

use Digest::MD5 qw(md5_hex);
use Slim::Utils::Cache;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Progress;
use Slim::Utils::Strings qw(string);
use Slim::Utils::Versions;
use Plugins::yandex::API::Common;

use constant CAN_IMPORTER => (Slim::Utils::Versions->compareVersions($::VERSION, '8.0.0') >= 0);

my $cache = Slim::Utils::Cache->new();
my $log = logger('plugin.yandex');
my $prefs = preferences('plugin.yandex');

my ($ct, $splitChar);
my $previousArtistId = '';

sub initPlugin {
    my $class = shift;

    if (!CAN_IMPORTER) {
        $log->warn('YANDEX: Library importer requires Lyrion Music Server 8.0.0+');
        return;
    }

    if (!main::SCANNER) {
        return;
    }

    $class->SUPER::initPlugin(@_);
}

sub startScan { if (main::SCANNER) {
    my ($class) = @_;

    # Consume the scan-mode marker set by needsUpdate(). A 'dirty' scan
    # transfers the changed-codec set (yandex_dirty_tracks) into the tracks
    # rows without any Yandex API calls or a full library pass. The marker is
    # removed in both branches so a stale one can never force a dirty-only
    # scan after a later full scan.
    my $mode = $cache->get('yandex_scan_mode');
    $cache->remove('yandex_scan_mode');

    if (($mode || '') eq 'dirty') {
        _applyDirtyCodecs($class);
        $cache->set('yandex_last_dirty_pass', time(), '1y');
        Slim::Music::Import->endImporter($class);
        return;
    }

    require Plugins::yandex::API::Sync;

    # Import-time content type mirrors the reference plugins (TIDAL/Deezer/
    # Zvuk): derive it from the quality preference. The real codec of a track
    # is only known when its stream is resolved - ProtocolHandler persists it
    # to the tracks row on first playback (see getNextTrack), overwriting this
    # default for played tracks.
    my $q = Plugins::yandex::API::Common::normalize_quality($prefs->get('max_bitrate'));
    $ct = ($q eq 'superb') ? 'flac-MP4' : 'mp3';

    $splitChar = substr(Slim::Utils::Prefs::preferences('server')->get('splitList'), 0, 1);

    my $accounts = _enabledAccounts();

    if (scalar keys %$accounts) {
        my $playlistsOnly = Slim::Music::Import->scanPlaylistsOnly();

        $class->initOnlineTracksTable();

        if (!$playlistsOnly) {
            $class->scanAlbums($accounts);
            $class->scanArtists($accounts);
        }

        if (!$class->can('ignorePlaylists') || !$class->ignorePlaylists) {
            $class->scanPlaylists($accounts);
        }

        $class->deleteRemovedTracks();
        $cache->set('yandex_library_last_scan', time(), '1y');

        # Save library fingerprint for needsUpdate() to detect future changes
        my ($anyUserId) = values %$accounts;
        if ($anyUserId) {
            main::INFOLOG && $log->is_info && $log->info("Yandex startScan: computing library fingerprint for caching");
            my $fingerprint = Plugins::yandex::API::Sync->get_library_fingerprint($anyUserId);
            if ($fingerprint) {
                $cache->set('yandex_library_fingerprint', $fingerprint, '1y');
                main::INFOLOG && $log->is_info && $log->info("Yandex startScan: saved fingerprint=$fingerprint to cache");
            } else {
                main::INFOLOG && $log->is_info && $log->info("Yandex startScan: failed to compute fingerprint, skipping cache");
            }
        }
    }

    Slim::Music::Import->endImporter($class);
} }

# Apply the yandex_dirty_tracks set (trackId => codec) to the tracks rows.
# Runs in the scanner process - the only legitimate writer of tracks rows for
# remote URLs. ORM-only, UPDATE-only: rs('Track')->single() never INSERTs, so
# radio tracks that were never imported are simply skipped. The core caches
# (contentTypeCache/lastTrack) live in the server process and are not touched
# here. No Yandex API calls.
sub _applyDirtyCodecs { if (main::SCANNER) {
    my ($class) = @_;

    my $dirty = $cache->get('yandex_dirty_tracks') || {};
    return unless ref $dirty eq 'HASH' && keys %$dirty;

    require Plugins::yandex::ProtocolHandler;

    my $rs    = Slim::Schema->rs('Track');
    my $count = 0;

    for my $trackId (keys %$dirty) {
        my $codec = $dirty->{$trackId} or next;

        my $ct = eval { Plugins::yandex::ProtocolHandler::_content_type_for_codec($codec) };
        next unless $ct;

        my $track = $rs->single({ url => "yandexmusic://$trackId" }) or next;
        $track->update({
            content_type => $ct,
            lossless     => ($ct eq 'flac-MP4' ? 1 : 0),
            updated_time => time(),
        });
        $count++;
    }

    $cache->remove('yandex_dirty_tracks');
    main::INFOLOG && $log->is_info && $log->info("YANDEX: dirty codec pass updated $count of " . scalar(keys %$dirty) . " changed tracks");
} }

sub scanAlbums { if (main::SCANNER) {
    my ($class, $accounts) = @_;

    my $progress = Slim::Utils::Progress->new({
        'type'  => 'importer',
        'name'  => 'plugin_yandex_albums',
        'total' => 1,
        'every' => 1,
    });

    while (my ($accountName, $userId) = each %$accounts) {
        my %missingAlbums;

        $progress->update(string('PLUGIN_YANDEX_PROGRESS_READ_ALBUMS', $accountName));

        my $albums = Plugins::yandex::API::Sync->users_likes_albums($userId) || [];
        $progress->total(scalar @$albums);

        foreach my $album (@$albums) {
            my $albumId = $album->{id} or next;
            my $albumDetails = $cache->get('yandex_album_with_tracks_' . $albumId);

            if ($albumDetails && $albumDetails->{volumes} && ref $albumDetails->{volumes}) {
                $progress->update($album->{title});

                $class->storeTracks([
                    map { _prepareTrack($albumDetails, $_) } _flattenTracksWithNumbers($albumDetails)
                ], undef, $accountName);

                main::SCANNER && Slim::Schema->forceCommit;
            }
            else {
                $missingAlbums{$albumId} = $album;
            }
        }

        while (my ($albumId, $album) = each %missingAlbums) {
            $progress->update($album->{title});

            my $albumDetails = Plugins::yandex::API::Sync->get_album_with_tracks($albumId, $userId);

            if (!$albumDetails || !$albumDetails->{volumes}) {
                $log->warn("Didn't receive tracks for " . ($album->{title} || 'unknown') . "/$albumId");
                next;
            }

            $cache->set('yandex_album_with_tracks_' . $albumId, $albumDetails, '3M');

            $class->storeTracks([
                map { _prepareTrack($albumDetails, $_) } _flattenTracksWithNumbers($albumDetails)
            ], undef, $accountName);

            main::SCANNER && Slim::Schema->forceCommit;
        }
    }

    $progress->final();
    main::SCANNER && Slim::Schema->forceCommit;
} }

sub scanArtists { if (main::SCANNER) {
    my ($class, $accounts) = @_;

    my $progress = Slim::Utils::Progress->new({
        'type'  => 'importer',
        'name'  => 'plugin_yandex_artists',
        'total' => 1,
        'every' => 1,
    });

    $previousArtistId = '';

    while (my ($accountName, $userId) = each %$accounts) {
        $progress->update(string('PLUGIN_YANDEX_PROGRESS_READ_ARTISTS', $accountName));

        my $artists = Plugins::yandex::API::Sync->users_likes_artists($userId) || [];
        $progress->total($progress->total + scalar @$artists);

        foreach my $artist (@$artists) {
            my $name = $artist->{name} or next;

            $progress->update($name);
            main::SCANNER && Slim::Schema->forceCommit;

            Slim::Schema::Contributor->add({
                'artist' => $class->normalizeContributorName($name),
                'extid'  => 'yandex:artist:' . $artist->{id},
            });

            _cacheArtistPicture($artist, '3M');
        }
    }

    $progress->final();
    main::SCANNER && Slim::Schema->forceCommit;
} }

sub scanPlaylists { if (main::SCANNER) {
    my ($class, $accounts) = @_;

    my $dbh = Slim::Schema->dbh();
    my $insertTrackInTempTable_sth = $dbh->prepare_cached("INSERT OR IGNORE INTO online_tracks (url) VALUES (?)") if !$main::wipe;

    my $progress = Slim::Utils::Progress->new({
        'type'  => 'importer',
        'name'  => 'plugin_yandex_playlists',
        'total' => 0,
        'every' => 1,
    });

    $progress->update(string('PLAYLIST_DELETED_PROGRESS'), $progress->done);
    my $deletePlaylists_sth = $dbh->prepare_cached("DELETE FROM tracks WHERE url LIKE 'yandexmusic://playlist/%'");
    $deletePlaylists_sth->execute();

    while (my ($accountName, $userId) = each %$accounts) {
        $progress->update(string('PLUGIN_YANDEX_PROGRESS_READ_PLAYLISTS', $accountName));

        my $playlists = Plugins::yandex::API::Sync->users_likes_playlists($userId) || [];
        $progress->total($progress->total + @$playlists);

        my $prefix = 'Yandex' . string('COLON') . ' ';

        foreach my $playlist (@{$playlists || []}) {
            my $id = $playlist->{kind} or next;
            my $ownerUid = $playlist->{owner}{uid} or next;

            my $tracks = Plugins::yandex::API::Sync->get_playlist_tracks($userId, $ownerUid, $id) || [];

            $progress->update($accountName . string('COLON') . ' ' . $playlist->{title});
            Slim::Schema->forceCommit;

            my $url = "yandexmusic://playlist/$ownerUid/$id";

            my $cover = $playlist->{cover} ? _normalizeImageUrl($playlist->{cover}{uri} || '') : '';

            my $playlistObj = Slim::Schema->updateOrCreate({
                url        => $url,
                playlist   => 1,
                integrateRemote => 1,
                attributes => {
                    TITLE        => $prefix . $playlist->{title},
                    COVER        => $cover,
                    AUDIO        => 1,
                    EXTID        => $url,
                    CONTENT_TYPE => 'ssp'
                },
            });

            my @trackIds = map { "yandexmusic://$_->{id}" } @$tracks;

            $playlistObj->setTracks(\@trackIds) if $playlistObj && scalar @trackIds;
            $insertTrackInTempTable_sth && $insertTrackInTempTable_sth->execute($url);
        }

        Slim::Schema->forceCommit;
    }

    $progress->final();
    Slim::Schema->forceCommit;
} }

# Called from SCANNER process — synchronous API call is valid here
sub getArtistPicture { if (main::SCANNER) {
    my ($class, $id) = @_;

    my $url = $cache->get('yandex_artist_image_' . $id);
    return $url if $url;

    $id =~ s/yandex:artist://;

    my $accounts = _enabledAccounts();
    my ($anyUserId) = keys %$accounts;
    return unless $anyUserId;

    require Plugins::yandex::API::Sync;
    my $artist = Plugins::yandex::API::Sync->get_artist($id, $anyUserId) || {};

    if ($artist->{cover_uri}) {
        my $cover = _normalizeImageUrl($artist->{cover_uri});
        $cache->set('yandex_artist_image_yandex:artist:' . $id, $cover, '3M');
        return $cover;
    }

    return;
} }

sub trackUriPrefix { 'yandexmusic://' }

sub needsUpdate { if (!main::SCANNER) {
    my ($class, $cb) = @_;

    my $accounts = _enabledAccounts();
    return $cb->(0) unless scalar keys %$accounts;

    my $lastScanTime = $cache->get('yandex_library_last_scan');
    my $lastFingerprint = $cache->get('yandex_library_fingerprint') || '';

    main::INFOLOG && $log->is_info && $log->info("Yandex needsUpdate called. lastScanTime=" . ($lastScanTime || 'never') . ", lastFingerprint=" . ($lastFingerprint || 'none'));

    return $cb->(1) unless $lastScanTime;

    # For multi-account setups, fingerprint is checked for first account only.
    # Different accounts may have different libraries; manual rescan can be triggered via UI.
    my @userIds = sort values %$accounts;
    my ($anyUserId) = @userIds;
    my $token = ($prefs->get('accounts') || {})->{$anyUserId}{token};

    unless ($token) {
        main::INFOLOG && $log->is_info && $log->info("Yandex needsUpdate: no token found for user $anyUserId, falling back to time-based check");
        return $cb->( (time() - $lastScanTime) / 86400 > 7 ? 1 : 0 );
    }

    require Plugins::yandex::API::Async;
    require Plugins::yandex::API::Common;
    my $api = Plugins::yandex::API::Async->new($token);

    main::INFOLOG && $log->is_info && $log->info("Yandex needsUpdate: fetching fingerprint from /library/all-ids endpoint");

    $api->get(
        Plugins::yandex::API::Common::BASE_URL . '/library/all-ids',
        undef,
        sub {
            my $result = shift;
            my $r = ref $result eq 'HASH' ? ($result->{result} || {}) : {};

            my $albumsCount = scalar keys %{$r->{albums} || {}};
            my $artistsCount = scalar keys %{$r->{artists} || {}};
            my $libraryCount = scalar keys %{$r->{library} || {}};
            my $playlistsCount = scalar keys %{$r->{playlists} || {}};

            my $fingerprint = md5_hex(
                'albums='    . $albumsCount . '|' .
                'artists='   . $artistsCount . '|' .
                'library='   . $libraryCount . '|' .
                'playlists=' . $playlistsCount
            );

            main::INFOLOG && $log->is_info && $log->info("Yandex fingerprint computed: albums=$albumsCount, artists=$artistsCount, library=$libraryCount, playlists=$playlistsCount, md5=$fingerprint");
            main::INFOLOG && $log->is_info && $log->info("Yandex fingerprint comparison: current=$fingerprint vs cached=$lastFingerprint");

            my $needsScan = $fingerprint ne $lastFingerprint;
            if ($needsScan) {
                main::INFOLOG && $log->is_info && $log->info("Yandex needsUpdate result: SCAN NEEDED (fingerprint changed)");
                return $cb->(1);
            }

            # Library unchanged. Playback never writes the library DB; the
            # ProtocolHandler records each resolved codec in yandex_meta_<id>
            # and marks changed tracks in yandex_dirty_tracks (plus the
            # yandex_last_play stamp). If a codec changed since the last full
            # scan and has not been transferred yet, request a scan and tag it
            # 'dirty' so startScan applies only the dirty set - no Yandex API
            # calls, no full library pass.
            my $lastDirtyPass = $cache->get('yandex_last_dirty_pass') || 0;
            my $lastPlay      = $cache->get('yandex_last_play') || 0;
            if ($lastPlay > $lastScanTime && $lastPlay > $lastDirtyPass) {
                $cache->set('yandex_scan_mode', 'dirty', '2h');
                main::INFOLOG && $log->is_info && $log->info("Yandex needsUpdate result: SCAN NEEDED (dirty codec transfer)");
                return $cb->(1);
            }

            main::INFOLOG && $log->is_info && $log->info("Yandex needsUpdate result: SKIP SCAN (fingerprint unchanged)");
            $cb->(0);
        },
        sub {
            my $error = shift;
            main::INFOLOG && $log->is_info && $log->info("Yandex fingerprint check failed: $error, falling back to time-based check");
            my $daysSinceScan = (time() - $lastScanTime) / 86400;
            my $needsScan = $daysSinceScan > 7 ? 1 : 0;
            main::INFOLOG && $log->is_info && $log->info("Yandex fallback: days since last scan=$daysSinceScan, needsScan=$needsScan");
            $cb->($needsScan);
        }
    );
} }

sub _enabledAccounts {
    my $accounts = $prefs->get('accounts') || {};
    my $dontImportAccounts = $prefs->get('dontImportAccounts') || {};

    my $enabledAccounts = {};

    while (my ($uid, $account) = each %$accounts) {
        next if $uid eq 'migrating';
        next if $dontImportAccounts->{$uid};

        $enabledAccounts->{ $account->{name} || $account->{login} || $uid } = $uid;
    }

    return $enabledAccounts;
}

sub _flattenTracks {
    my ($album) = @_;
    return unless $album->{volumes};
    return map { @{$_} } grep { ref $_ eq 'ARRAY' } @{$album->{volumes}};
}

sub _flattenTracksWithNumbers {
    my ($album) = @_;
    return unless $album->{volumes};

    my @tracks;
    foreach my $volume_idx (0 .. @{$album->{volumes}} - 1) {
        my $volume = $album->{volumes}[$volume_idx];
        foreach my $track_idx (0 .. @$volume - 1) {
            my $track = $volume->[$track_idx];
            $track->{_track_number} = $track_idx + 1;
            push @tracks, $track;
        }
    }
    return @tracks;
}

sub _normalizeImageUrl {
    my ($url) = @_;
    return '' unless $url;
    $url =~ s/%%/200x200/;
    $url = "https://$url" if $url !~ /^https?:/;
    return $url;
}

sub _prepareTrack {
    my ($album, $track) = @_;

    my $trackId = $track->{id} or return;
    my $url = 'yandexmusic://' . $trackId;

    my $duration = $track->{durationMs} ? int($track->{durationMs} / 1000) : 0;

    my $artist_name = 'Unknown';
    if ($track->{artists} && ref $track->{artists} eq 'ARRAY' && @{$track->{artists}}) {
        $artist_name = $track->{artists}[0]{name};
    }

    my $track_num = $track->{_track_number} || 0;

    # The scanner is the only legitimate writer of tracks rows for remote
    # URLs. The playback path never touches the DB; instead it records the
    # codec actually served by Yandex in the yandex_meta_<id> cache (30d TTL,
    # merged on every playback). Semantics: last-play wins - each scan
    # rewrites CONTENT_TYPE/LOSSLESS to the most recently played codec for
    # played tracks, pref-based default for never-played ones. Playcount and
    # rating live in tracks_persistent and are not part of trackData, so they
    # survive rescan. A playback after this scan re-arms the trigger
    # (needsUpdate checks yandex_last_play vs yandex_library_last_scan).
    my $track_ct = $ct;
    if (my $meta = $cache->get('yandex_meta_' . $trackId)) {
        if ($meta->{codec}) {
            my $real_ct = eval { Plugins::yandex::ProtocolHandler::_content_type_for_codec($meta->{codec}) };
            $track_ct = $real_ct if $real_ct;
        }
    }

    my $trackData = {
        url          => $url,
        TITLE        => $track->{title} || 'Unknown',
        ARTIST       => $artist_name,
        ARTIST_EXTID => 'yandex:artist:' . ($track->{artists}[0]{id} || ''),
        ALBUM        => $album->{title} || 'Unknown',
        ALBUM_EXTID  => 'yandex:album:' . $album->{id},
        TRACKNUM     => $track_num,
        SECS         => $duration,
        COVER        => $album->{coverUri} ? _normalizeImageUrl($album->{coverUri}) : '',
        AUDIO        => 1,
        EXTID        => $url,
        CONTENT_TYPE => $track_ct,
        LOSSLESS     => ($track_ct eq 'flac-MP4' ? 1 : 0),
    };

    if ($track->{artists} && @{$track->{artists}} > 1) {
        my @otherArtists = map { $_->{name} } grep { $_->{name} ne $artist_name } @{$track->{artists}};
        if (@otherArtists) {
            $trackData->{TRACKARTIST} = join($splitChar, @otherArtists);
        }
    }

    return $trackData;
}

sub _cacheArtistPicture {
    my ($artist, $ttl) = @_;

    my $artistId = $artist->{id};
    return if !$artistId || $artistId eq $previousArtistId;

    my $cover = ref $artist->{cover} eq 'HASH' ? $artist->{cover}{uri} : '';
    return unless $cover;

    $cache->set('yandex_artist_image_yandex:artist:' . $artistId, _normalizeImageUrl($cover), $ttl || '3M');
    $previousArtistId = $artistId;
}

1;
