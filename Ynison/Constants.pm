package Plugins::yandex::Ynison::Constants;

=encoding utf8

=head1 NAME

Plugins::yandex::Ynison::Constants - protocol constants and policy defaults of the Ynison client

=head1 DESCRIPTION

Single place of record for every endpoint, timeout, frame limit and error code
the Ynison engine uses. Pure data: nothing here loads Slim::* or touches the
network.

=cut

# Protocol constants and policy defaults of the Ynison client. Pure data:
# nothing here loads Slim::* or touches the network.

use strict;
use warnings;

use constant {
    YNISON_REDIRECT_HOST => 'ynison.music.yandex.ru',
    YNISON_REDIRECT_PATH => '/redirector.YnisonRedirectService/GetRedirectToYnison',
    YNISON_STATE_PATH    => '/ynison_state.YnisonStateService/PutYnisonState',
    YNISON_ORIGIN        => 'https://music.yandex.ru',
    YNISON_PORT          => 443,

    # the gRPC transport (pref ynison_transport=grpc); the WS path ignores these.
    # Endpoints live-verified (2026-11-26): the redirector answers on the .net host.
    GRPC_REDIRECT_HOST   => 'ynison.music.yandex.net',
    GRPC_REDIRECT_METHOD => '/ynison_redirect.YnisonRedirectService/GetRedirectToYnison',
    GRPC_STATE_METHOD    => '/ynison_state.YnisonStateService/PutYnisonState',
    GRPC_ALPN            => 'h2',

    DEVICE_TYPE_WEB     => 'WEB',    # DeviceType.WEB as protobuf-JSON (enum names)
    DEVICE_TYPE_WEB_NUM => 1,        # DeviceType.WEB in the Sec-WebSocket-Protocol header (numbers)
    APP_NAME            => 'yandex-music-lms',
    APP_VERSION         => '0.798.2',  # keep equal to <version> in install.xml (wiring.t checks it)
    VOLUME_GRANULARITY  => 100,

    INTERCEPT_NONE    => 'DO_NOT_INTERCEPT_BY_DEFAULT',
    INTERCEPT_IF_FREE => 'INTERCEPT_IF_NO_ONE_ACTIVE',
    INTERCEPT_EAGER   => 'INTERCEPT_EAGER',

    RECONNECT_DELAYS      => [1, 5, 30],
    RECONNECT_IDLE_DELAY  => 300,
    RETRYABLE_GRPC_CODES  => { 8 => 1, 10 => 1, 14 => 1 },
    RECONNECT_ERROR_CODES => { '300100001' => 1, '300100002' => 1 },
    REBALANCE_WINDOW_S    => 60,   # a rebalance series is counted inside this window
    REBALANCE_SERIES_LIMIT => 3,   # a series this long climbs the ladder instead of re-dialing
    RECONNECT_JITTER_S    => 0.25, # 0-250 ms added to ladder delays (anti-lockstep, like the reference)

    STATUS_DEDUP_WINDOW_MS  => 2000,
    ECHO_WATERMARK_WINDOW_S => 2,
    ECHO_WATERMARKS_MAX     => 8,

    WS_CONNECT_TIMEOUT      => 15,
    REDIRECT_TIMEOUT        => 10,
    FIRST_FRAME_TIMEOUT     => 10,
    WS_HEARTBEAT_DEFAULT    => 20,
    WS_PING_TIMEOUT_DEFAULT => 20,
    WS_MIN_HEARTBEAT        => 5,
    MAX_FRAME_SIZE_IN       => 64 * 1024 * 1024,
    MAX_FRAME_SIZE_OUT      => 16 * 1024 * 1024,
    MAX_WRITE_QUEUE         => 100,

    SETTLE_WINDOW   => 2.0,
    RECLAIM_DELAY   => 0.3,
    CONV_QUIET_S        => 600,  # no frames and no online peers this long: the session looks lonely
    CONV_PROBE_EVERY_S  => 600,  # at most one convergence probe per this interval
    VOLUME_DEBOUNCE => 0.2,
    QUEUE_WINDOW    => 200,

    ERR_PROGRESS_RANGE      => '400030001',
    ERR_QUEUE_BOUNDARY      => '400030002',
    ERR_DEVICE_DISPLACED    => '400090001',
    ERR_REBALANCED          => '300100001',
    ERR_NOT_SERVED          => '300100002',
    ERR_UNAUTHENTICATED     => '400160000',
    ERR_TOO_MANY_RECONNECTS => '500140000',

    # Seek detection (Plugin._apply_yandex_state / Ynison::SeekGuard): a genuine
    # app seek moves the REMOTE timeline itself, while a stable phone-vs-LMS
    # offset (LMS starts audio late: fetch, moov, demux, buffer) must not reopen
    # the stream. Live evidence: touching the volume slider made the app author
    # frames 6-9 s ahead of the interpolated timeline - that is an authoring
    # artifact, not a seek, hence the asymmetric forward threshold (real
    # forward drags move tens of seconds; backward drags stay at 5 s).
    SEEK_MIN_JUMP           => 5,     # s: a remote backward step above this is a seek
    SEEK_MIN_JUMP_FORWARD   => 15,    # s: forward steps 5-14 s are volume-drag artifacts
    SEEK_MIN_LOCAL_DELTA    => 3,     # s: skip a seek when the player is already there
    SEEK_GRACE_BYPASS_DELTA => 15,    # s: inside grace only a divergence this big is honored
    SEEK_GRACE_DEFAULT      => 3.0,   # after our own seek / jump
    SEEK_GRACE_TRACK_START  => 6.0,   # a new track needs time to fetch/parse/fill
    SEEK_GRACE_RESUME       => 5.0,   # a resume re-fills the buffer

    SERVER_DISCONNECT_AUTHOR => 'server-paused-on-active-device-disconnecting',
};

1;
