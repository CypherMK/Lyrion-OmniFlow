package Plugins::OmniFlow::ExternalData;

use strict;
use warnings;

use Scalar::Util qw(blessed);
use URI::Escape qw(uri_escape uri_escape_utf8);
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Timers;

# Deduplicate concurrent background taste-cache refreshes
my %tasteFetchInFlight;
# Deduplicate concurrent background global popularity cache refreshes
my %popularityFetchInFlight;
my $lastfmBadKey = '';
my $listenbrainzBadToken = '';
my $lbAnonTopBlockedUntil = 0;
my %lbMbidSkipUntil;
my @deezerPopQueue;
my %deezerPopInFlight;
my $deezerPopTimerActive = 0;
my $deezerPopRequestActive = 0;
my $deezerPopBackoffUntil = 0;
my $DEEZER_MIN_INTERVAL_SEC = 0.25;
my $DEEZER_BACKOFF_SEC = 10;
my @musicbrainzYearQueue;
my %musicbrainzYearInFlight;
my $musicbrainzTimerActive = 0;
my $musicbrainzRequestActive = 0;
my $musicbrainzBackoffSec = 0;
my $musicbrainzBackoffUntil = 0;
my $musicbrainzConsecutive503 = 0;
my $MB_MIN_INTERVAL_SEC = 3.5;
my $MB_MAX_BACKOFF_SEC = 60;
my $MB_LONG_PAUSE_SEC = 300;
my $MB_LONG_PAUSE_AFTER = 5;
my $MB_MAX_RETRIES = 2;
my %similarFetchInFlight;

sub resetLastFmKeyState {
    $lastfmBadKey          = '';
    $listenbrainzBadToken  = '';
    $lbAnonTopBlockedUntil = 0;
    %lbMbidSkipUntil       = ();
}

sub shutdownTimers {
    eval { Slim::Utils::Timers::killTimers(undef, \&_processMusicBrainzYearQueue) };
    eval { Slim::Utils::Timers::killTimers(undef, \&_processDeezerPopQueue) };
    @musicbrainzYearQueue    = ();
    %musicbrainzYearInFlight  = ();
    $musicbrainzTimerActive   = 0;
    $musicbrainzRequestActive = 0;
    $musicbrainzBackoffUntil  = 0;
    @deezerPopQueue           = ();
    %deezerPopInFlight        = ();
    $deezerPopTimerActive     = 0;
    $deezerPopRequestActive   = 0;
    $deezerPopBackoffUntil    = 0;
    %tasteFetchInFlight       = ();
    %popularityFetchInFlight  = ();
    %similarFetchInFlight     = ();
    $lastfmBadKey             = '';
    $listenbrainzBadToken     = '';
    $lbAnonTopBlockedUntil    = 0;
    %lbMbidSkipUntil          = ();
}

sub _refreshTasteCacheForAllProfiles {
    my $profiles = Plugins::OmniFlow::Plugin::_getProfiles();
    my %seen;
    my $foundAny = 0;

    for my $p (@$profiles) {
        my $src = $p->{tasteSource} || 'off';
        next if $src eq 'off';
        $foundAny = 1;
        my $range = $p->{tasteRange} || 'year';
        my $level = $p->{tasteLevel} || 'artist';
        my $pairKey = "${src}|${range}|${level}";
        next if $seen{$pairKey};
        $seen{$pairKey} = 1;
        _refreshTasteCacheIfNeeded($p);
    }

    if (!$foundAny) {
        _refreshTasteCacheIfNeeded();
    }
}

sub _safeCacheKey {
    my ($key) = @_;
    return '' unless defined $key && length $key;
    my $bytes = "$key";
    utf8::encode($bytes) if utf8::is_utf8($bytes);
    $bytes =~ s/([^A-Za-z0-9_.: -])/sprintf('%%%02X', ord($1))/ge;
    utf8::downgrade($bytes, 1);
    return $bytes;
}

sub _cacheGet {
    my ($key) = @_;
    my $safeKey = _safeCacheKey($key);
    return undef unless length $safeKey;
    return Plugins::OmniFlow::Plugin::_cache()->get($safeKey);
}

sub _cacheSet {
    my ($key, $val, $ttl) = @_;
    my $safeKey = _safeCacheKey($key);
    return unless length $safeKey;
    return Plugins::OmniFlow::Plugin::_cache()->set($safeKey, $val, $ttl);
}

sub _normalizeTasteLevel {
    my ($profile) = @_;
    my $level = $profile ? ($profile->{tasteLevel} || 'artist') : (Plugins::OmniFlow::Plugin::_prefs()->get('tasteLevel') || 'artist');
    return ($level eq 'track' || $level eq 'both') ? $level : 'artist';
}

sub _getTasteCacheCount {
    my ($profile) = @_;
    my $source = $profile ? ($profile->{tasteSource} || 'off') : (Plugins::OmniFlow::Plugin::_prefs()->get('tasteSource') || 'off');
    return 0 if $source eq 'off';
    my $range = $profile ? ($profile->{tasteRange} || 'year') : (Plugins::OmniFlow::Plugin::_prefs()->get('tasteRange') || 'year');
    my $level = _normalizeTasteLevel($profile);
    my $needArtists = ($level eq 'artist' || $level eq 'both') ? 1 : 0;
    my $needTracks  = ($level eq 'track'  || $level eq 'both') ? 1 : 0;
    my $count = 0;

    if ($source eq 'listenbrainz' || $source eq 'both') {
        my $lbUser = Plugins::OmniFlow::Plugin::_prefs()->get('listenbrainzUsername') || '';
        $lbUser =~ s/^\s+|\s+$//g;
        if (length $lbUser) {
            if ($needArtists) {
                my $map = _cacheGet("lb_artists_${lbUser}_${range}_500");
                $count += scalar(keys %$map) if ref $map eq 'HASH';
            }
            if ($needTracks) {
                my $tmap = _cacheGet("lb_tracks_${lbUser}_${range}_1000");
                $count += scalar(keys %$tmap) if ref $tmap eq 'HASH';
            }
        }
    }
    if ($source eq 'lastfm' || $source eq 'both') {
        my $lfmUser = Plugins::OmniFlow::Plugin::_prefs()->get('lastfmUsername') || '';
        $lfmUser =~ s/^\s+|\s+$//g;
        if (length $lfmUser) {
            if ($needArtists) {
                my $map = _cacheGet("lfm_artists_${lfmUser}_${range}_250");
                $count += scalar(keys %$map) if ref $map eq 'HASH';
            }
            if ($needTracks) {
                my $tmap = _cacheGet("lfm_tracks_${lfmUser}_${range}_500");
                $count += scalar(keys %$tmap) if ref $tmap eq 'HASH';
            }
        }
    }
    return $count;
}

sub _normalizeTasteCountMap {
    my ($items, $getCount, $getKey) = @_;
    my %scores;
    my $maxCount = 1;
    for my $item (@$items) {
        my $c = $getCount->($item) || 0;
        $maxCount = $c if $c > $maxCount;
    }
    for my $item (@$items) {
        my $key = $getKey->($item);
        next unless defined $key && length $key;
        my $c = $getCount->($item) || 0;
        my $norm = int(($c / $maxCount) * 100);
        $norm = 1 if $norm < 1 && $c > 0;
        next unless $norm > 0;
        $scores{$key} = $norm if !defined $scores{$key} || $norm > $scores{$key};
    }
    return \%scores;
}

sub _fetchTasteEndpoint {
    my ($opts) = @_;
    my $ck = $opts->{key};
    my $now = $opts->{now};
    my $inFlight = $tasteFetchInFlight{$ck} || 0;
    return if defined _cacheGet($ck) || ($now - $inFlight) <= 60;

    $tasteFetchInFlight{$ck} = $now;
    my $label    = $opts->{label};
    my $ttlSec   = $opts->{ttlSec};
    my $errTtl   = $ttlSec < 600  ? $ttlSec : 600;
    my $emptyTtl = $ttlSec < 3600 ? $ttlSec : 3600;
    my $http = Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $res = shift;
            Plugins::OmniFlow::Plugin::_runGuarded(undef, "$label cache response", sub {
                delete $tasteFetchInFlight{$ck};
                my $body = $res->content;
                if (!defined $body || $body !~ /\S/) {
                    Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, $emptyTtl);
                    Plugins::OmniFlow::Plugin::_log()->info(sprintf('Cached empty %s response (no content/204 for %ds) for key=%s', $label, $emptyTtl, $ck));
                    return;
                }
                my $data = eval { Plugins::OmniFlow::Plugin::from_json($body) };
                if (!$data) {
                    Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, $errTtl);
                    Plugins::OmniFlow::Plugin::_log()->warn(sprintf('%s cache returned invalid JSON (caching empty for %ds)', $label, $errTtl));
                    return;
                }
                if (ref $data ne 'HASH') {
                    Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, $errTtl);
                    Plugins::OmniFlow::Plugin::_log()->warn(sprintf('%s cache returned non-object JSON (caching empty for %ds)', $label, $errTtl));
                    return;
                }
                if (defined $data->{error}) {
                    my $errMsg = ref $data->{error} eq 'HASH'
                        ? ($data->{error}{message} || $data->{error}{code} || 'unknown')
                        : ($data->{message} || $data->{error});
                    Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, $errTtl);
                    Plugins::OmniFlow::Plugin::_log()->warn(sprintf('%s cache returned API error (caching empty for %ds): %s', $label, $errTtl, Plugins::OmniFlow::Plugin::_redactSecrets($errMsg)));
                    return;
                }
                my $scores = $opts->{parse}->($data);
                if (ref $scores ne 'HASH') {
                    Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, $errTtl);
                    Plugins::OmniFlow::Plugin::_log()->warn(sprintf('%s cache returned unexpected payload (caching empty for %ds)', $label, $errTtl));
                    return;
                }
                Plugins::OmniFlow::Plugin::_cacheSet($ck, $scores, $ttlSec);
                Plugins::OmniFlow::Plugin::_log()->info($opts->{formatDone}->(scalar(keys %$scores)));
            });
        },
        sub {
            my ($httpErr, $error) = @_;
            Plugins::OmniFlow::Plugin::_runGuarded(undef, "$label cache error", sub {
                delete $tasteFetchInFlight{$ck};
                Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, $errTtl);
                Plugins::OmniFlow::Plugin::_log()->warn("$label cache refresh failed (backing off for ${errTtl}s): " . Plugins::OmniFlow::Plugin::_redactSecrets($error));
            });
        },
        { timeout => 8 }
    );
    if (($opts->{method} || 'GET') eq 'POST') {
        $http->post($opts->{url}, 'Content-Type' => 'application/x-www-form-urlencoded', $opts->{formBody});
    }
    else {
        $http->get($opts->{url});
    }
}

sub _refreshTasteCacheIfNeeded {
    my ($profile) = @_;
    my $source = $profile ? ($profile->{tasteSource} || 'off') : (Plugins::OmniFlow::Plugin::_prefs()->get('tasteSource') || 'off');
    return if $source eq 'off';

    my $ttlHours = Plugins::OmniFlow::Plugin::_prefs()->get('tasteCacheHours') || 24;
    $ttlHours = 1 if $ttlHours < 1;
    my $ttlSec = int($ttlHours * 3600);
    my $range  = $profile ? ($profile->{tasteRange} || 'year') : (Plugins::OmniFlow::Plugin::_prefs()->get('tasteRange') || 'year');
    my $level  = _normalizeTasteLevel($profile);
    my $needArtists = ($level eq 'artist' || $level eq 'both') ? 1 : 0;
    my $needTracks  = ($level eq 'track'  || $level eq 'both') ? 1 : 0;
    my $now    = time();

    if ($source eq 'listenbrainz' || $source eq 'both') {
        my $lbUser = Plugins::OmniFlow::Plugin::_prefs()->get('listenbrainzUsername') || '';
        $lbUser =~ s/^\s+|\s+$//g;
        if (length $lbUser) {
            my $lbRange = $range eq 'month' ? 'this_month' : ($range eq 'all_time' ? 'all_time' : 'this_year');
            if ($needArtists) {
                _fetchTasteEndpoint({
                    key    => "lb_artists_${lbUser}_${range}_500",
                    label  => 'ListenBrainz taste',
                    method => 'GET',
                    url    => sprintf(
                        'https://api.listenbrainz.org/1/stats/user/%s/artists?range=%s&count=500',
                        uri_escape_utf8($lbUser),
                        uri_escape_utf8($lbRange)
                    ),
                    ttlSec => $ttlSec,
                    now    => $now,
                    parse  => sub {
                        my ($data) = @_;
                        return undef unless ref $data->{payload} eq 'HASH' && ref $data->{payload}->{artists} eq 'ARRAY';
                        return _normalizeTasteCountMap(
                            $data->{payload}->{artists},
                            sub { $_[0]->{listen_count} || 0 },
                            sub { $_[0]->{artist_name} ? Plugins::OmniFlow::Plugin::_normalizeArtistKey($_[0]->{artist_name}) : '' }
                        );
                    },
                    formatDone => sub { sprintf('Cached %d ListenBrainz artists for %s (range=%s)', $_[0], $lbUser, $range) },
                });
            }

            if ($needTracks) {
                _fetchTasteEndpoint({
                    key    => "lb_tracks_${lbUser}_${range}_1000",
                    label  => 'ListenBrainz top-tracks',
                    method => 'GET',
                    url    => sprintf(
                        'https://api.listenbrainz.org/1/stats/user/%s/recordings?range=%s&count=1000',
                        uri_escape_utf8($lbUser),
                        uri_escape_utf8($lbRange)
                    ),
                    ttlSec => $ttlSec,
                    now    => $now,
                    parse  => sub {
                        my ($data) = @_;
                        return undef unless ref $data->{payload} eq 'HASH' && ref $data->{payload}->{recordings} eq 'ARRAY';
                        return _normalizeTasteCountMap(
                            $data->{payload}->{recordings},
                            sub { $_[0]->{listen_count} || 0 },
                            sub {
                                ($_[0]->{artist_name} && $_[0]->{track_name})
                                    ? Plugins::OmniFlow::Plugin::_buildSongVersionKey($_[0]->{artist_name}, $_[0]->{track_name})
                                    : '';
                            }
                        );
                    },
                    formatDone => sub { sprintf('Cached %d ListenBrainz top tracks for %s (range=%s)', $_[0], $lbUser, $range) },
                });
            }
        }
    }

    if ($source eq 'lastfm' || $source eq 'both') {
        my $lfmUser = Plugins::OmniFlow::Plugin::_prefs()->get('lastfmUsername') || '';
        my $lfmKey  = Plugins::OmniFlow::Plugin::_prefs()->get('lastfmApiKey') || '';
        $lfmUser =~ s/^\s+|\s+$//g;
        $lfmKey  =~ s/^\s+|\s+$//g;
        if (length $lfmUser && length $lfmKey) {
            my $period = $range eq 'month' ? '1month' : ($range eq 'all_time' ? 'overall' : '12month');
            my $url = 'https://ws.audioscrobbler.com/2.0/';

            if ($needArtists) {
                _fetchTasteEndpoint({
                    key      => "lfm_artists_${lfmUser}_${range}_250",
                    label    => 'Last.fm taste',
                    method   => 'POST',
                    url      => $url,
                    formBody => sprintf(
                        'method=user.gettopartists&user=%s&api_key=%s&period=%s&limit=250&format=json',
                        uri_escape_utf8($lfmUser),
                        uri_escape_utf8($lfmKey),
                        uri_escape_utf8($period)
                    ),
                    ttlSec   => $ttlSec,
                    now      => $now,
                    parse    => sub {
                        my ($data) = @_;
                        return undef unless ref $data->{topartists} eq 'HASH' && ref $data->{topartists}->{artist} eq 'ARRAY';
                        return _normalizeTasteCountMap(
                            $data->{topartists}->{artist},
                            sub { $_[0]->{playcount} || 0 },
                            sub { $_[0]->{name} ? Plugins::OmniFlow::Plugin::_normalizeArtistKey($_[0]->{name}) : '' }
                        );
                    },
                    formatDone => sub { sprintf('Cached %d Last.fm artists for %s (range=%s)', $_[0], $lfmUser, $range) },
                });
            }

            if ($needTracks) {
                _fetchTasteEndpoint({
                    key      => "lfm_tracks_${lfmUser}_${range}_500",
                    label    => 'Last.fm top-tracks',
                    method   => 'POST',
                    url      => $url,
                    formBody => sprintf(
                        'method=user.gettoptracks&user=%s&api_key=%s&period=%s&limit=500&format=json',
                        uri_escape_utf8($lfmUser),
                        uri_escape_utf8($lfmKey),
                        uri_escape_utf8($period)
                    ),
                    ttlSec   => $ttlSec,
                    now      => $now,
                    parse    => sub {
                        my ($data) = @_;
                        return undef unless ref $data->{toptracks} eq 'HASH' && ref $data->{toptracks}->{track} eq 'ARRAY';
                        return _normalizeTasteCountMap(
                            $data->{toptracks}->{track},
                            sub { $_[0]->{playcount} || 0 },
                            sub {
                                my $artistName = (ref $_[0]->{artist} eq 'HASH') ? ($_[0]->{artist}{name} || '') : '';
                                my $trackName  = defined $_[0]->{name} ? $_[0]->{name} : '';
                                (length $artistName && length $trackName)
                                    ? Plugins::OmniFlow::Plugin::_buildSongVersionKey($artistName, $trackName)
                                    : '';
                            }
                        );
                    },
                    formatDone => sub { sprintf('Cached %d Last.fm top tracks for %s (range=%s)', $_[0], $lfmUser, $range) },
                });
            }
        }
    }
}

sub _getArtistTasteScore {
    my ($artistName, $profile) = @_;
    return 0 unless defined $artistName && length $artistName;
    my $source = $profile ? ($profile->{tasteSource} || 'off') : (Plugins::OmniFlow::Plugin::_prefs()->get('tasteSource') || 'off');
    return 0 if $source eq 'off';

    my $range = $profile ? ($profile->{tasteRange} || 'year') : (Plugins::OmniFlow::Plugin::_prefs()->get('tasteRange') || 'year');
    my $keyName = Plugins::OmniFlow::Plugin::_normalizeArtistKey($artistName);
    my $rawKey  = lc($artistName);
    $rawKey =~ s/^\s+|\s+$//g;
    my $lbScore = 0;
    my $lfmScore = 0;

    if ($source eq 'listenbrainz' || $source eq 'both') {
        my $lbUser = Plugins::OmniFlow::Plugin::_prefs()->get('listenbrainzUsername') || '';
        $lbUser =~ s/^\s+|\s+$//g;
        if (length $lbUser) {
            my $map = _cacheGet("lb_artists_${lbUser}_${range}_500");
            if (ref $map eq 'HASH') {
                $lbScore = $map->{$keyName} || $map->{$rawKey} || 0;
            }
        }
    }

    if ($source eq 'lastfm' || $source eq 'both') {
        my $lfmUser = Plugins::OmniFlow::Plugin::_prefs()->get('lastfmUsername') || '';
        $lfmUser =~ s/^\s+|\s+$//g;
        if (length $lfmUser) {
            my $map = _cacheGet("lfm_artists_${lfmUser}_${range}_250");
            if (ref $map eq 'HASH') {
                $lfmScore = $map->{$keyName} || $map->{$rawKey} || 0;
            }
        }
    }

    return $lbScore if $source eq 'listenbrainz';
    return $lfmScore if $source eq 'lastfm';
    return int(($lbScore + $lfmScore) / 2) if $lbScore > 0 && $lfmScore > 0;
    return $lbScore > $lfmScore ? $lbScore : $lfmScore;
}

sub _getTrackTasteScore {
    my ($artistName, $title, $profile) = @_;
    return 0 unless defined $artistName && length $artistName && defined $title && length $title;
    my $source = $profile ? ($profile->{tasteSource} || 'off') : (Plugins::OmniFlow::Plugin::_prefs()->get('tasteSource') || 'off');
    return 0 if $source eq 'off';

    my $range = $profile ? ($profile->{tasteRange} || 'year') : (Plugins::OmniFlow::Plugin::_prefs()->get('tasteRange') || 'year');
    my $songKey = Plugins::OmniFlow::Plugin::_buildSongVersionKey($artistName, $title);
    return 0 unless length $songKey;
    my $lbScore = 0;
    my $lfmScore = 0;

    if ($source eq 'listenbrainz' || $source eq 'both') {
        my $lbUser = Plugins::OmniFlow::Plugin::_prefs()->get('listenbrainzUsername') || '';
        $lbUser =~ s/^\s+|\s+$//g;
        if (length $lbUser) {
            my $map = _cacheGet("lb_tracks_${lbUser}_${range}_1000");
            if (ref $map eq 'HASH') {
                $lbScore = $map->{$songKey} || 0;
            }
        }
    }

    if ($source eq 'lastfm' || $source eq 'both') {
        my $lfmUser = Plugins::OmniFlow::Plugin::_prefs()->get('lastfmUsername') || '';
        $lfmUser =~ s/^\s+|\s+$//g;
        if (length $lfmUser) {
            my $map = _cacheGet("lfm_tracks_${lfmUser}_${range}_500");
            if (ref $map eq 'HASH') {
                $lfmScore = $map->{$songKey} || 0;
            }
        }
    }

    return $lbScore if $source eq 'listenbrainz';
    return $lfmScore if $source eq 'lastfm';
    return int(($lbScore + $lfmScore) / 2) if $lbScore > 0 && $lfmScore > 0;
    return $lbScore > $lfmScore ? $lbScore : $lfmScore;
}

sub _getTasteScoreDetails {
    my ($track, $profile) = @_;
    return { score => 0, basis => 'off' } unless $track;
    my $source = $profile ? ($profile->{tasteSource} || 'off') : (Plugins::OmniFlow::Plugin::_prefs()->get('tasteSource') || 'off');
    return { score => 0, basis => 'off' } if $source eq 'off';

    my $artist = $track->can('artistName') ? ($track->artistName || '') : '';
    my $title  = $track->can('title')      ? ($track->title || '')      : '';
    my $level  = _normalizeTasteLevel($profile);

    if ($level eq 'track') {
        return { score => _getTrackTasteScore($artist, $title, $profile), basis => 'track' };
    }
    if ($level eq 'both') {
        my $trackScore = _getTrackTasteScore($artist, $title, $profile);
        return { score => $trackScore, basis => 'track' } if $trackScore > 0;
        return { score => _getArtistTasteScore($artist, $profile), basis => 'artist_fallback' };
    }
    return { score => _getArtistTasteScore($artist, $profile), basis => 'artist' };
}

sub _getTasteScore {
    my ($track, $profile) = @_;
    return _getTasteScoreDetails($track, $profile)->{score};
}

sub _pushRejectedSample {
    my ($state, $track, $reason, $detail) = @_;
    return unless $state && ref $state eq 'HASH';
    $state->{rejectedSamples} ||= [];
    $state->{_rejectedSeen}   ||= {};
    return if scalar(@{$state->{rejectedSamples}}) >= 15;

    my $title  = '';
    my $artist = '';
    if (blessed($track)) {
        $title  = $track->can('title')      ? ($track->title // '')      : '';
        $artist = $track->can('artistName') ? ($track->artistName // '') : '';
        $title  = ($track->can('url') ? ($track->url // '') : '') unless length $title;
    }
    elsif (ref $track eq 'HASH') {
        $title  = defined $track->{title}  ? $track->{title}  : ($track->{url} // '');
        $artist = defined $track->{artist} ? $track->{artist} : '';
    }
    return unless length($title) || length($artist);

    my $rk = lc($title) . '|' . lc($artist) . '|' . ($reason || '');
    return if $state->{_rejectedSeen}{$rk};
    $state->{_rejectedSeen}{$rk} = 1;

    push @{$state->{rejectedSamples}}, {
        title  => "$title",
        artist => "$artist",
        reason => ($reason || ''),
        detail => (defined $detail && length $detail ? "$detail" : ''),
    };
}

# --- Global Hits / Popularity Filter (Last.fm artist.getTopTracks + ListenBrainz sitewide) ---

sub _getPopularityThreshold {
    my ($strictness) = @_;
    $strictness ||= 'normal';
    return 35 if $strictness eq 'relaxed';
    return 80 if $strictness eq 'strict';
    return 60;
}

sub _getPopularityCacheTtlSec {
    my $days = Plugins::OmniFlow::Plugin::_prefs()->get('popularityCacheDays');
    $days = 30 unless defined $days && $days =~ /^\d+$/;
    $days = 1 if $days < 1;
    $days = 180 if $days > 180;
    return int($days * 86400);
}

sub _effectivePopularitySource {
    my ($profile) = @_;
    my $src = $profile ? ($profile->{popularitySource} || 'auto') : 'auto';
    return $src if $src =~ /^(?:auto|deezer|lastfm|listenbrainz|both)$/;
    return 'auto';
}

sub _refreshPopularityCacheForAllProfiles {
    my $profiles = Plugins::OmniFlow::Plugin::_getProfiles();
    for my $p (@$profiles) {
        next if ($p->{popularityMode} || 'off') eq 'off';
        last if _refreshPopularityCacheIfNeeded($p); # ListenBrainz global cache is shared across profiles
    }
}

sub _refreshPopularityCacheIfNeeded {
    my ($profile) = @_;
    my $eff = _effectivePopularitySource($profile);
    return 0 unless $eff eq 'auto' || $eff eq 'listenbrainz' || $eff eq 'both';
    _refreshListenBrainzGlobalCache();
    return 1;
}

sub _refreshListenBrainzGlobalCache {
    my $ttlSec = _getPopularityCacheTtlSec();
    my $now    = time();

    # 1. Sitewide top recordings (keyless public endpoint)
    my $recKey = 'lb_global_recordings_1000';
    if (!defined _cacheGet($recKey) && ($now - ($popularityFetchInFlight{$recKey} || 0)) > 120) {
        $popularityFetchInFlight{$recKey} = $now;
        my $url = 'https://api.listenbrainz.org/1/stats/sitewide/recordings?count=1000&range=all_time';
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                delete $popularityFetchInFlight{$recKey};
                my $res = shift;
                my $data = eval { Plugins::OmniFlow::Plugin::from_json($res->content) };
                return unless $data && ref $data->{payload} eq 'HASH' && ref $data->{payload}->{recordings} eq 'ARRAY';
                my %scores;
                my $list = $data->{payload}->{recordings};
                my $total = scalar(@$list) || 1;
                for my $i (0 .. $#$list) {
                    my $r = $list->[$i] or next;
                    my $artist = $r->{artist_name} || '';
                    my $title  = $r->{track_name} || '';
                    my $key = Plugins::OmniFlow::Plugin::_buildSongVersionKey($artist, $title);
                    next unless length $key;
                    my $score = 100 - int(($i / $total) * 65);
                    $score = 35 if $score < 35;
                    $scores{$key} = $score if !defined $scores{$key} || $score > $scores{$key};
                }
                Plugins::OmniFlow::Plugin::_cacheSet($recKey, \%scores, $ttlSec);
                Plugins::OmniFlow::Plugin::_log()->info(sprintf('Cached %d ListenBrainz global hit recordings (ttl=%dd)', scalar(keys %scores), int($ttlSec / 86400)));
            },
            sub {
                delete $popularityFetchInFlight{$recKey};
                my ($httpErr, $error) = @_;
                Plugins::OmniFlow::Plugin::_log()->warn("ListenBrainz global recordings refresh failed: $error");
            },
            { timeout => 10 }
        );
        $http->get($url);
    }

    # 2. Sitewide top artists (fallback signal for well-known artists)
    my $artKey = 'lb_global_artists_1000';
    if (!defined _cacheGet($artKey) && ($now - ($popularityFetchInFlight{$artKey} || 0)) > 120) {
        $popularityFetchInFlight{$artKey} = $now;
        my $url = 'https://api.listenbrainz.org/1/stats/sitewide/artists?count=1000&range=all_time';
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                delete $popularityFetchInFlight{$artKey};
                my $res = shift;
                my $data = eval { Plugins::OmniFlow::Plugin::from_json($res->content) };
                return unless $data && ref $data->{payload} eq 'HASH' && ref $data->{payload}->{artists} eq 'ARRAY';
                my %scores;
                my $list = $data->{payload}->{artists};
                my $total = scalar(@$list) || 1;
                for my $i (0 .. $#$list) {
                    my $a = $list->[$i] or next;
                    my $norm = Plugins::OmniFlow::Plugin::_normalizeArtistKey($a->{artist_name} || '');
                    next unless length $norm;
                    my $score = 100 - int(($i / $total) * 65);
                    $score = 35 if $score < 35;
                    $scores{$norm} = $score if !defined $scores{$norm} || $score > $scores{$norm};
                }
                Plugins::OmniFlow::Plugin::_cacheSet($artKey, \%scores, $ttlSec);
                Plugins::OmniFlow::Plugin::_log()->info(sprintf('Cached %d ListenBrainz global hit artists (ttl=%dd)', scalar(keys %scores), int($ttlSec / 86400)));
            },
            sub {
                delete $popularityFetchInFlight{$artKey};
                my ($httpErr, $error) = @_;
                Plugins::OmniFlow::Plugin::_log()->warn("ListenBrainz global artists refresh failed: $error");
            },
            { timeout => 10 }
        );
        $http->get($url);
    }
}

sub _queueLastFmArtistPopularityFetch {
    my ($artistName) = @_;
    return 0 unless defined $artistName && length $artistName;
    my $lfmKey = Plugins::OmniFlow::Plugin::_prefs()->get('lastfmApiKey') || '';
    $lfmKey =~ s/^\s+|\s+$//g;
    return 0 unless length $lfmKey;
    return 0 if $lfmKey eq $lastfmBadKey;

    my $normArtist = Plugins::OmniFlow::Plugin::_normalizeArtistKey($artistName);
    return 0 unless length $normArtist;
    my $ck     = "lfm_toptracks_${normArtist}";
    my $rankCk = "lfm_topranks_${normArtist}";
    my $now = time();
    return 0 if defined _cacheGet($ck) && defined _cacheGet($rankCk);
    return 0 if ($now - ($popularityFetchInFlight{$ck} || 0)) <= 120;

    $popularityFetchInFlight{$ck} = $now;
    my $ttlSec = _getPopularityCacheTtlSec();
    my $url = 'https://ws.audioscrobbler.com/2.0/';
    my $formBody = sprintf(
        'method=artist.gettoptracks&artist=%s&limit=100&autocorrect=1&api_key=%s&format=json',
        uri_escape_utf8($artistName),
        uri_escape_utf8($lfmKey)
    );
    my $http = Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $res = shift;
            Plugins::OmniFlow::Plugin::_runGuarded(undef, 'Last.fm top tracks response', sub {
                my $data = eval { Plugins::OmniFlow::Plugin::from_json($res->content) };
                my $lfmErr = (ref $data eq 'HASH' && defined $data->{error} && $data->{error} =~ /^\d+$/) ? int($data->{error}) : 0;
                if ($lfmErr == 10 || $lfmErr == 26) {
                    $lastfmBadKey = $lfmKey;
                    delete $popularityFetchInFlight{$ck};
                    Plugins::OmniFlow::Plugin::_log()->warn('Last.fm rejected the API key; skipping Last.fm until the key is changed.');
                    return;
                }
                unless (ref $data eq 'HASH' && (ref $data->{toptracks} eq 'HASH' || $lfmErr == 6)) {
                    # Leave $popularityFetchInFlight{$ck} set so transient errors back off for 120s
                    Plugins::OmniFlow::Plugin::_log()->debug("Last.fm top tracks returned invalid/error payload for '$artistName'; skipping cache.");
                    return;
                }
                delete $popularityFetchInFlight{$ck};
                my %scores;
                my %ranks;
                if (ref $data->{toptracks} eq 'HASH' && ref $data->{toptracks}->{track} eq 'ARRAY') {
                    my $list = $data->{toptracks}->{track};
                    my $top25Total = scalar(@$list) > 25 ? 25 : (scalar(@$list) || 1);
                    my $rankPos = 0;
                    for my $i (0 .. $#$list) {
                        my $tr = $list->[$i] or next;
                        my $normTitle = Plugins::OmniFlow::Plugin::_normalizeSongTitle($tr->{name} || '');
                        next unless length $normTitle;
                        if (!defined $ranks{$normTitle} && $rankPos < 100) {
                            $rankPos++;
                            $ranks{$normTitle} = $rankPos;
                        }
                        # Rank 1 = 100, top 5 >= 80 (strict), top 10 >= 60 (normal), top 25 >= 35 (relaxed), 26..100 -> 34..5
                        my $score;
                        if ($i < 25) {
                            $score = 100 - int(($i / ($top25Total > 1 ? $top25Total - 1 : 1)) * 65);
                            $score = 100 if $i == 0;
                            $score = 35 if $score < 35;
                        }
                        else {
                            $score = 34 - int((($i - 25) / 75) * 29);
                            $score = 5 if $score < 5;
                        }
                        $scores{$normTitle} = $score if !defined $scores{$normTitle} || $score > $scores{$normTitle};
                    }
                }
                # Cache empty only on valid response or error 6 ("artist not found")
                Plugins::OmniFlow::Plugin::_cacheSet($ck, \%scores, $ttlSec);
                Plugins::OmniFlow::Plugin::_cacheSet($rankCk, \%ranks, $ttlSec);
                Plugins::OmniFlow::Plugin::_log()->debug(sprintf('Cached %d Last.fm top tracks/ranks for "%s"', scalar(keys %ranks), $artistName));
            });
        },
        sub {
            my ($httpErr, $error, $response) = @_;
            Plugins::OmniFlow::Plugin::_runGuarded(undef, 'Last.fm top tracks error', sub {
                delete $popularityFetchInFlight{$ck};
                my $errText = defined $error ? "$error" : '';
                my $errCode = (blessed($response) && $response->can('code')) ? eval { $response->code } : undef;
                if ((defined $errCode && "$errCode" eq '403') || $errText =~ /\b403\b/) {
                    $lastfmBadKey = $lfmKey;
                    Plugins::OmniFlow::Plugin::_log()->warn('Last.fm rejected the API key (HTTP 403); skipping Last.fm until the key is changed.');
                }
                else {
                    Plugins::OmniFlow::Plugin::_log()->warn("Last.fm top tracks lookup failed for '$artistName': " . Plugins::OmniFlow::Plugin::_redactSecrets($errText));
                }
            });
        },
        { timeout => 8 }
    );
    $http->post($url, 'Content-Type' => 'application/x-www-form-urlencoded', $formBody);
    return 1;
}

sub _normalizeDeezerRank {
    my ($rank) = @_;
    return 0 unless defined $rank && $rank =~ /^\d+(?:\.\d+)?$/;
    my $score = int($rank / 10000);
    $score = 0 if $score < 0;
    $score = 100 if $score > 100;
    return $score;
}

my $DZ_HAVE_NFD = eval { require Unicode::Normalize; 1 } ? 1 : 0;

sub _cleanDeezerQueryText {
    my ($s) = @_;
    return '' unless defined $s && length $s;
    my $out = "$s";
    $out =~ s/[\x{2018}\x{2019}\x{201B}\x{02BC}\x{2032}]/'/g;
    $out =~ s/[\x{2010}\x{2011}\x{2012}\x{2013}\x{2014}\x{2212}]/-/g;
    $out =~ s/[\x{201C}\x{201D}\x{2033}"]/ /g;
    $out =~ s/\s+/ /g;
    $out =~ s/^\s+|\s+$//g;
    return $out;
}

sub _normalizeDeezerArtistKey {
    my ($name) = @_;
    my $s = _cleanDeezerQueryText($name);
    return '' unless length $s;
    $s = lc($s);
    if ($DZ_HAVE_NFD) {
        $s = Unicode::Normalize::NFD($s);
        $s =~ s/\pM//g;
    } else {
        $s =~ s/[\x{00C0}-\x{00C5}\x{00E0}-\x{00E5}]/a/g;
        $s =~ s/[\x{00C6}\x{00E6}]/ae/g;
        $s =~ s/[\x{00C7}\x{00E7}]/c/g;
        $s =~ s/[\x{00C8}-\x{00CB}\x{00E8}-\x{00EB}]/e/g;
        $s =~ s/[\x{00CC}-\x{00CF}\x{00EC}-\x{00EF}]/i/g;
        $s =~ s/[\x{00D0}\x{00F0}\x{0110}\x{0111}]/d/g;
        $s =~ s/[\x{00D1}\x{00F1}]/n/g;
        $s =~ s/[\x{00D2}-\x{00D6}\x{00D8}\x{00F2}-\x{00F6}\x{00F8}]/o/g;
        $s =~ s/[\x{0152}\x{0153}]/oe/g;
        $s =~ s/[\x{00D9}-\x{00DC}\x{00F9}-\x{00FC}]/u/g;
        $s =~ s/[\x{00DD}\x{00FD}\x{00FF}]/y/g;
        $s =~ s/[\x{00DF}]/ss/g;
        $s =~ s/[\x{0141}\x{0142}]/l/g;
    }
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    1 while $s =~ s/^the (.+)$/$1/;
    return $s;
}

sub _extractDeezerTrackScore {
    my ($data, $normArtist, $normTitle) = @_;
    return { score => 0, rank => 0 } unless $data && ref $data eq 'HASH' && ref $data->{data} eq 'ARRAY';
    my $wantArtist = _normalizeDeezerArtistKey($normArtist);
    my $wantTitle  = Plugins::OmniFlow::Plugin::_normalizeSongTitle(_cleanDeezerQueryText($normTitle));
    my $bestRank = 0;
    for my $item (@{$data->{data}}) {
        next unless ref $item eq 'HASH';
        my $itemArtist = (ref $item->{artist} eq 'HASH') ? ($item->{artist}{name} || '') : '';
        my $itemTitle  = defined $item->{title} ? $item->{title} : '';
        my $nItemArtist = _normalizeDeezerArtistKey($itemArtist);
        my $nItemTitle  = Plugins::OmniFlow::Plugin::_normalizeSongTitle(_cleanDeezerQueryText($itemTitle));
        next unless length($nItemArtist) && length($nItemTitle);

        if (length $wantArtist) {
            next unless $nItemArtist eq $wantArtist
                || (length($nItemArtist) >= 3 && index($wantArtist, $nItemArtist) == 0)
                || (length($wantArtist) >= 3 && index($nItemArtist, $wantArtist) == 0);
        }
        if (length $wantTitle) {
            next unless $nItemTitle eq $wantTitle
                || (length($wantTitle) >= 4 && index($nItemTitle, $wantTitle) == 0)
                || (length($wantTitle) >= 4 && index($wantTitle, $nItemTitle) == 0);
        }

        my $r = (defined $item->{rank} && $item->{rank} =~ /^\d+(?:\.\d+)?$/) ? int($item->{rank}) : 0;
        $bestRank = $r if $r > $bestRank;
    }
    return {
        score => _normalizeDeezerRank($bestRank),
        rank  => $bestRank,
    };
}

sub _scheduleNextDeezerPop {
    my ($delaySec) = @_;
    return unless @deezerPopQueue;
    my $now = Time::HiRes::time();
    my $wait = (defined $delaySec && $delaySec > 0) ? $delaySec : $DEEZER_MIN_INTERVAL_SEC;
    my $backoffWait = $deezerPopBackoffUntil - $now;
    $wait = $backoffWait if $backoffWait > $wait;
    $deezerPopTimerActive = 1;
    Slim::Utils::Timers::setTimer(undef, $now + $wait, \&_processDeezerPopQueue);
}

sub _finishDeezerPopRequest {
    my ($delaySec) = @_;
    $deezerPopRequestActive = 0;
    _scheduleNextDeezerPop($delaySec);
}

sub _queueDeezerTrackPopularityFetch {
    my ($track) = @_;
    return 0 unless $track;
    my $artist = $track->can('artistName') ? ($track->artistName || '') : '';
    my $title  = $track->can('title')      ? ($track->title || '')      : '';
    return 0 unless length($artist) && length($title);

    my $songKey    = Plugins::OmniFlow::Plugin::_buildSongVersionKey($artist, $title);
    my $normArtist = _normalizeDeezerArtistKey($artist);
    my $normTitle  = Plugins::OmniFlow::Plugin::_normalizeSongTitle(_cleanDeezerQueryText($title));
    return 0 unless length $songKey;

    my $ck = "deezer_pop_${songKey}";
    return 0 if defined _cacheGet($ck);
    return 0 if $deezerPopInFlight{$ck};
    return 0 if scalar(@deezerPopQueue) >= 60;

    my $cleanTitle = _cleanDeezerQueryText($title);
    $cleanTitle =~ s/\s*[(\[](?:[^)\]]*\b(?:remaster(?:ed)?|remix|mix|edit|live|demo|acoustic|mono|stereo|version|extended|instrumental|bonus|deluxe|anniversary|reissue)\b[^)\]]*)[)\]]\s*$//i;
    $cleanTitle =~ s/\s+-\s+.*\b(?:remaster(?:ed)?|remix|mix|radio edit|live|demo|acoustic|extended|version)\b.*$//i;
    $cleanTitle = _cleanDeezerQueryText($title) unless $cleanTitle =~ /\S/;
    my $qArtist = _cleanDeezerQueryText($artist);
    my $qTitle  = _cleanDeezerQueryText($cleanTitle);
    my $query = 'artist:"' . $qArtist . '" track:"' . $qTitle . '"';
    my $url = 'https://api.deezer.com/search/track?q=' . uri_escape_utf8($query) . '&limit=5';

    $deezerPopInFlight{$ck} = time();
    push @deezerPopQueue, {
        cacheKey   => $ck,
        url        => $url,
        normArtist => $normArtist,
        normTitle  => $normTitle,
        label      => "$artist - $title",
    };

    if (!$deezerPopTimerActive && !$deezerPopRequestActive) {
        my $now = Time::HiRes::time();
        my $wait = 0.05;
        my $backoffWait = $deezerPopBackoffUntil - $now;
        $wait = $backoffWait if $backoffWait > $wait;
        $deezerPopTimerActive = 1;
        Slim::Utils::Timers::setTimer(undef, $now + $wait, \&_processDeezerPopQueue);
    }
    return 1;
}

sub _processDeezerPopQueue {
    if ($deezerPopRequestActive) {
        $deezerPopTimerActive = 0;
        return;
    }

    my $now = Time::HiRes::time();
    if ($deezerPopBackoffUntil > $now) {
        _scheduleNextDeezerPop($deezerPopBackoffUntil - $now);
        return;
    }

    my $item = shift @deezerPopQueue;
    if (!$item) {
        $deezerPopTimerActive = 0;
        return;
    }

    $deezerPopTimerActive   = 0;
    $deezerPopRequestActive = 1;

    my $ck     = $item->{cacheKey};
    my $ttlSec = _getPopularityCacheTtlSec();
    my $handled = 0;
    eval {
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                return if $handled++;
                my $res = shift;
                my $data = eval { Plugins::OmniFlow::Plugin::from_json($res->content) };
                if (ref $data eq 'HASH' && ref $data->{error} eq 'HASH' && ($data->{error}{code} || 0) == 4) {
                    $deezerPopBackoffUntil = Time::HiRes::time() + $DEEZER_BACKOFF_SEC;
                    Plugins::OmniFlow::Plugin::_log()->debug("Deezer rate limit reached (code 4) for $item->{label}; backing off ${DEEZER_BACKOFF_SEC}s.");
                    delete $deezerPopInFlight{$ck};
                    eval { $item->{onFail}->($item) } if ref $item->{onFail} eq 'CODE';
                    _finishDeezerPopRequest($DEEZER_BACKOFF_SEC);
                    return;
                }
                delete $deezerPopInFlight{$ck};
                unless (ref $data eq 'HASH' && ref $data->{data} eq 'ARRAY') {
                    Plugins::OmniFlow::Plugin::_log()->debug("Deezer returned malformed/error payload for $item->{label}; skipping cache.");
                    eval { $item->{onFail}->($item) } if ref $item->{onFail} eq 'CODE';
                    _finishDeezerPopRequest($DEEZER_MIN_INTERVAL_SEC);
                    return;
                }
                if (ref $item->{onData} eq 'CODE') {
                    eval { $item->{onData}->($data, $item) };
                    _finishDeezerPopRequest($DEEZER_MIN_INTERVAL_SEC);
                    return;
                }
                my $parsed = _extractDeezerTrackScore($data, $item->{normArtist}, $item->{normTitle});
                Plugins::OmniFlow::Plugin::_cacheSet($ck, $parsed, $ttlSec);
                Plugins::OmniFlow::Plugin::_log()->debug(sprintf('Cached Deezer popularity score=%d (rank=%d) for %s', $parsed->{score}, $parsed->{rank}, $item->{label}));
                _finishDeezerPopRequest($DEEZER_MIN_INTERVAL_SEC);
            },
            sub {
                return if $handled++;
                delete $deezerPopInFlight{$ck};
                my ($httpErr, $error, $response) = @_;
                my $errText = defined $error ? "$error" : 'unknown error';
                my $errCode = (blessed($response) && $response->can('code')) ? eval { $response->code } : undef;
                my $isRateLimited = (defined $errCode && $errCode =~ /^(?:429|503)$/) || ($errText =~ /\b(?:429|503)\b/);
                if ($isRateLimited) {
                    $deezerPopBackoffUntil = Time::HiRes::time() + $DEEZER_BACKOFF_SEC;
                    Plugins::OmniFlow::Plugin::_log()->debug("Deezer rate-limited ($errText) for $item->{label}; backing off ${DEEZER_BACKOFF_SEC}s.");
                    eval { $item->{onFail}->($item) } if ref $item->{onFail} eq 'CODE';
                    _finishDeezerPopRequest($DEEZER_BACKOFF_SEC);
                    return;
                }
                eval { $item->{onFail}->($item) } if ref $item->{onFail} eq 'CODE';
                Plugins::OmniFlow::Plugin::_log()->debug("Deezer lookup failed for $item->{label}: $errText");
                _finishDeezerPopRequest($DEEZER_MIN_INTERVAL_SEC);
            },
            { timeout => 8 }
        );
        $http->get($item->{url});
    };
    if ($@ && !$handled++) {
        delete $deezerPopInFlight{$ck};
        eval { $item->{onFail}->($item) } if ref $item->{onFail} eq 'CODE';
        Plugins::OmniFlow::Plugin::_log()->debug("Deezer request exception for $item->{label}: $@");
        _finishDeezerPopRequest($DEEZER_MIN_INTERVAL_SEC);
    }
}

sub _getTrackPopularityScore {
    my ($track, $profile) = @_;
    return { score => 0, source => '', hasAnyData => 0, pending => 0, needLastFm => 0, needDeezer => 0 } unless $track;
    my $artist = $track->can('artistName') ? ($track->artistName || '') : '';
    my $title  = $track->can('title')      ? ($track->title || '')      : '';
    my $normArtist = Plugins::OmniFlow::Plugin::_normalizeArtistKey($artist);
    my $normTitle  = Plugins::OmniFlow::Plugin::_normalizeSongTitle($title);
    my $songKey    = Plugins::OmniFlow::Plugin::_buildSongVersionKey($artist, $title);

    my $eff = _effectivePopularitySource($profile);
    my $lfmKey = Plugins::OmniFlow::Plugin::_prefs()->get('lastfmApiKey') || '';
    $lfmKey =~ s/^\s+|\s+$//g;

    my $wantDz  = ($eff eq 'deezer' || $eff eq 'auto');
    my $wantLfm = ($eff eq 'lastfm' || $eff eq 'both' || $eff eq 'auto') && length($lfmKey) && $lfmKey ne $lastfmBadKey;
    my $wantLb  = ($eff eq 'listenbrainz' || $eff eq 'both' || $eff eq 'auto');

    my $dzCached = 0;
    my $dzScore  = 0;
    my $needDz   = 0;
    if ($wantDz && length $songKey) {
        my $dzEntry = _cacheGet("deezer_pop_${songKey}");
        if (ref $dzEntry eq 'HASH' && defined $dzEntry->{score}) {
            $dzCached = 1;
            $dzScore  = int($dzEntry->{score});
        }
        elsif (defined $dzEntry && $dzEntry =~ /^\d+$/) {
            $dzCached = 1;
            $dzScore  = int($dzEntry);
        }
        else {
            $needDz = 1;
        }
    }

    my $lfmCached = 0;
    my $lfmScore  = 0;
    my $needLfm   = 0;
    if ($wantLfm && length $normArtist) {
        my $map = _cacheGet("lfm_toptracks_${normArtist}");
        if (ref $map eq 'HASH') {
            $lfmCached = 1;
            $lfmScore = (length $normTitle && defined $map->{$normTitle}) ? $map->{$normTitle} : 0;
        }
        else {
            $needLfm = 1;
        }
    }

    my $lbCached = 0;
    my $lbScore  = 0;
    if ($wantLb) {
        my $recMap = _cacheGet('lb_global_recordings_1000');
        my $artMap = _cacheGet('lb_global_artists_1000');
        if (ref $recMap eq 'HASH' || ref $artMap eq 'HASH') {
            $lbCached = 1;
            if (ref $recMap eq 'HASH' && length $songKey && defined $recMap->{$songKey}) {
                $lbScore = $recMap->{$songKey};
            }
            elsif (ref $artMap eq 'HASH' && length $normArtist && defined $artMap->{$normArtist}) {
                # Artist-only hit gets half weight so obscure album cuts do not slip past strict mode
                $lbScore = int($artMap->{$normArtist} * 0.5);
            }
        }
    }

    my $hasAnyData = ($dzCached || $lfmCached || $lbCached) ? 1 : 0;
    my $pending    = (($wantDz && !$dzCached) || ($wantLfm && !$lfmCached) || ($wantLb && !$lbCached)) ? 1 : 0;

    my ($finalScore, $label) = (0, '');
    if ($eff eq 'deezer') {
        $finalScore = $dzScore;
        $label = 'Deezer' if $dzScore > 0;
    }
    elsif ($eff eq 'lastfm') {
        $finalScore = $lfmScore;
        $label = 'Last.fm' if $lfmScore > 0;
    }
    elsif ($eff eq 'listenbrainz') {
        $finalScore = $lbScore;
        $label = 'ListenBrainz' if $lbScore > 0;
    }
    elsif ($eff eq 'both') {
        if ($lfmScore > 0 && $lbScore > 0) {
            $finalScore = int(0.6 * $lfmScore + 0.4 * $lbScore);
            $label = 'Last.fm + ListenBrainz';
        }
        elsif ($lfmScore > 0) {
            $finalScore = $lfmScore;
            $label = 'Last.fm';
        }
        elsif ($lbScore > 0) {
            $finalScore = $lbScore;
            $label = 'ListenBrainz';
        }
    }
    else {
        # 'auto': combine keyless Deezer + ListenBrainz (plus Last.fm if API key set), pick highest score
        my @cands;
        push @cands, { score => $dzScore,  label => 'Deezer' }       if $dzScore > 0;
        push @cands, { score => $lbScore,  label => 'ListenBrainz' } if $lbScore > 0;
        push @cands, { score => $lfmScore, label => 'Last.fm' }      if $lfmScore > 0;
        if (@cands) {
            @cands = sort { $b->{score} <=> $a->{score} } @cands;
            $finalScore = $cands[0]{score};
            $label = $cands[0]{label};
        }
    }

    return {
        score      => $finalScore,
        source     => $label,
        hasAnyData => $hasAnyData,
        pending    => $pending,
        needLastFm => $needLfm,
        needDeezer => $needDz,
    };
}

# --- v1.6.2: Per-Artist Top-100 Ranks, Homonym Verification, & Consensus Ranking ---

sub _getLocalArtistSampleData {
    my ($artistName, $seedTrack) = @_;
    my %out = (mbid => '', titles => {}, albums => {});
    if ($seedTrack) {
        my $tTitle = $seedTrack->can('title') ? ($seedTrack->title || '') : '';
        my $nt = Plugins::OmniFlow::Plugin::_normalizeSongTitle($tTitle);
        $out{titles}{$nt} = 1 if length $nt;
        my $tAlb = $seedTrack->can('albumname') ? ($seedTrack->albumname || '') : '';
        my $na = Plugins::OmniFlow::Plugin::_normalizeAlbumKey($tAlb);
        $out{albums}{$na} = 1 if length $na;
        if ($seedTrack->can('artist') && eval { $seedTrack->artist && $seedTrack->artist->can('musicbrainz_id') }) {
            my $am = $seedTrack->artist->musicbrainz_id || '';
            $out{mbid} = lc($am) if $am =~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
        }
    }
    my $normArtist = Plugins::OmniFlow::Plugin::_normalizeArtistKey($artistName || '');
    return \%out unless length $normArtist;
    my $dbh = eval { Slim::Schema->dbh };
    return \%out unless $dbh;

    my @nameConds = ($normArtist, "the $normArtist");
    my $rawLc = lc($artistName || '');
    $rawLc =~ s/^\s+|\s+$//g;
    push @nameConds, $rawLc if length($rawLc) && $rawLc ne $normArtist && $rawLc ne "the $normArtist";
    my $ph = join(',', ('?') x @nameConds);

    eval {
        my $rows = $dbh->selectall_arrayref(
            "SELECT t.title, COALESCE(a.title, ''), COALESCE(c.musicbrainz_id, '') "
            . 'FROM tracks t '
            . 'JOIN contributors c ON c.id = t.primary_artist '
            . 'LEFT JOIN albums a ON a.id = t.album '
            . "WHERE t.audio = 1 AND LOWER(c.name) IN ($ph) LIMIT 80",
            undef,
            @nameConds
        ) || [];
        for my $r (@$rows) {
            next unless ref $r eq 'ARRAY';
            my $nt = Plugins::OmniFlow::Plugin::_normalizeSongTitle($r->[0] || '');
            $out{titles}{$nt} = 1 if length $nt;
            my $na = Plugins::OmniFlow::Plugin::_normalizeAlbumKey($r->[1] || '');
            $out{albums}{$na} = 1 if length $na;
            if (!length($out{mbid}) && defined($r->[2]) && $r->[2] =~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i) {
                $out{mbid} = lc($r->[2]);
            }
        }
    };
    return \%out;
}

sub _countLocalOverlap {
    my ($ranksRef, $albumsRef, $localSample) = @_;
    return 0 unless ref $localSample eq 'HASH';
    my $localTitles = $localSample->{titles} || {};
    my $localAlbums = $localSample->{albums} || {};
    my $overlap = 0;
    if (ref $ranksRef eq 'HASH' && ref $localTitles eq 'HASH' && %$localTitles) {
        for my $t (keys %$ranksRef) {
            $overlap++ if $localTitles->{$t};
        }
    }
    if (ref $albumsRef eq 'HASH' && ref $localAlbums eq 'HASH' && %$localAlbums) {
        for my $a (keys %$albumsRef) {
            $overlap++ if $localAlbums->{$a};
        }
    }
    return $overlap;
}

sub _extractListenBrainzTopRecordings {
    my ($data) = @_;
    return undef unless ref $data eq 'ARRAY';
    my @rows = grep { ref $_ eq 'HASH' && defined $_->{recording_name} && length $_->{recording_name} } @$data;
    @rows = sort {
        int($b->{total_listen_count} || 0) <=> int($a->{total_listen_count} || 0)
        || int($b->{total_user_count} || 0) <=> int($a->{total_user_count} || 0)
    } @rows;

    my %ranks;
    my %albums;
    my $pos = 0;
    for my $row (@rows) {
        my $normTitle = Plugins::OmniFlow::Plugin::_normalizeSongTitle($row->{recording_name} || '');
        next unless length $normTitle;
        if (defined $row->{release_name} && length $row->{release_name}) {
            my $na = Plugins::OmniFlow::Plugin::_normalizeAlbumKey($row->{release_name});
            $albums{$na} = 1 if length $na;
        }
        next if defined $ranks{$normTitle};
        last if $pos >= 100;
        $pos++;
        $ranks{$normTitle} = $pos;
    }
    return { ranks => \%ranks, albums => \%albums };
}

sub _extractDeezerArtistTop {
    my ($data) = @_;
    return undef unless ref $data eq 'HASH' && ref $data->{data} eq 'ARRAY';
    my @items = grep { ref $_ eq 'HASH' && defined $_->{title} && length $_->{title} } @{$data->{data}};
    # Preserve API popularity rank descending when present
    my $idx = 0;
    my @tagged = map { [ int($_->{rank} || 0), $idx++, $_ ] } @items;
    @tagged = sort { ($b->[0] <=> $a->[0]) || ($a->[1] <=> $b->[1]) } @tagged;

    my %ranks;
    my %albums;
    my $pos = 0;
    for my $entry (@tagged) {
        my $row = $entry->[2];
        my $normTitle = Plugins::OmniFlow::Plugin::_normalizeSongTitle($row->{title} || '');
        next unless length $normTitle;
        if (ref $row->{album} eq 'HASH' && defined $row->{album}{title} && length $row->{album}{title}) {
            my $na = Plugins::OmniFlow::Plugin::_normalizeAlbumKey($row->{album}{title});
            $albums{$na} = 1 if length $na;
        }
        next if defined $ranks{$normTitle};
        last if $pos >= 100;
        $pos++;
        $ranks{$normTitle} = $pos;
    }
    return { ranks => \%ranks, albums => \%albums };
}

sub _normalizeArtistMatchKey {
    my ($name) = @_;
    my $s = Plugins::OmniFlow::Plugin::_normalizeArtistKey($name);
    return '' unless length $s;
    $s =~ s/\s*(?:&|\+)\s*/ and /g;
    $s =~ s/\s+/ /g;
    $s =~ s/^\s+|\s+$//g;
    return $s;
}

sub _extractDeezerArtistCandidates {
    my ($data, $normArtist) = @_;
    return [] unless ref $data eq 'HASH' && ref $data->{data} eq 'ARRAY';
    my $matchTarget = _normalizeArtistMatchKey($normArtist);
    my (@exact, @fallback);
    for my $item (@{$data->{data}}) {
        next unless ref $item eq 'HASH' && defined $item->{id} && $item->{id} =~ /^\d+$/;
        my $nm = defined $item->{name} ? $item->{name} : '';
        my $na = _normalizeArtistMatchKey($nm);
        next unless length $na;
        my $fans = int($item->{nb_fan} || 0);
        if (length($matchTarget) && $na eq $matchTarget) {
            push @exact, { id => int($item->{id}), name => "$nm", fans => $fans, exact => 1 };
        }
        elsif (
            (length($na) >= 3 && length($matchTarget) && index($matchTarget, $na) == 0)
            || (length($matchTarget) >= 3 && index($na, $matchTarget) == 0)
        ) {
            push @fallback, { id => int($item->{id}), name => "$nm", fans => $fans, exact => 0 };
        }
    }
    @exact    = sort { $b->{fans} <=> $a->{fans} } @exact;
    @fallback = sort { $b->{fans} <=> $a->{fans} } @fallback;
    if (@exact) {
        splice(@exact, 5) if @exact > 5;
        return \@exact;
    }
    splice(@fallback, 3) if @fallback > 3;
    return \@fallback;
}

sub _extractMusicBrainzArtistCandidates {
    my ($data, $normArtist) = @_;
    return [] unless ref $data eq 'HASH' && ref $data->{artists} eq 'ARRAY';
    my $matchTarget = _normalizeArtistMatchKey($normArtist);
    my (@exact, @fallback);
    for my $a (@{$data->{artists}}) {
        next unless ref $a eq 'HASH' && defined $a->{id};
        my $id = "$a->{id}";
        next unless $id =~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
        $id = lc($id);
        my $na = _normalizeArtistMatchKey($a->{name} || '');
        my $sc = int($a->{score} || 0);
        if (length($matchTarget) && $na eq $matchTarget) {
            push @exact, { mbid => $id, score => $sc, exact => 1 };
        }
        elsif ($sc >= 75) {
            push @fallback, { mbid => $id, score => $sc, exact => 0 };
        }
    }
    @exact    = sort { $b->{score} <=> $a->{score} } @exact;
    @fallback = sort { $b->{score} <=> $a->{score} } @fallback;
    my @chosen = @exact ? @exact : @fallback;
    splice(@chosen, 4) if @chosen > 4;
    return [ map { $_->{mbid} } @chosen ];
}

sub _queueDeezerArtistTopFetch {
    my ($artistName, $seedTrack) = @_;
    return 0 unless defined $artistName && length $artistName;
    my $normArtist = Plugins::OmniFlow::Plugin::_normalizeArtistKey($artistName);
    return 0 unless length $normArtist;
    my $ck = "deezer_topranks_${normArtist}";
    my $now = time();
    return 0 if defined _cacheGet($ck);
    return 0 if ($now - ($popularityFetchInFlight{$ck} || 0)) <= 120;
    return 0 if scalar(@deezerPopQueue) >= 60;

    my $localSample  = _getLocalArtistSampleData($artistName, $seedTrack);
    my $localCount   = scalar(keys %{$localSample->{titles} || {}}) + scalar(keys %{$localSample->{albums} || {}});
    my $hasLocalHint = $localCount > 0 ? 1 : 0;
    my $ttlSec       = _getPopularityCacheTtlSec();

    $popularityFetchInFlight{$ck} = $now;
    (my $qArtist = $artistName) =~ s/"/ /g;
    $qArtist =~ s/^\s+|\s+$//g;
    # Unquoted query with limit=15 lets Deezer rank exact artist matches (e.g. "Sonia") ahead of fuzzy/prefix namesakes
    my $searchUrl = 'https://api.deezer.com/search/artist?q=' . uri_escape_utf8($qArtist) . '&limit=15';

    my $finalizeDeezerProbe = sub {
        my ($cands, $best) = @_;
        if (!$best || ref $best->{ranks} ne 'HASH' || scalar(keys %{$best->{ranks}}) == 0) {
            Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, $ttlSec);
            delete $popularityFetchInFlight{$ck};
            return;
        }
        my $bestOverlap = int($best->{overlap} || 0);
        if ($hasLocalHint && $bestOverlap == 0) {
            # Never poison an artist with a non-exact prefix match (e.g. "Sonia Liebing" for "Sonia") or unresolved multi-homonym mismatch
            if (!$best->{exact} || scalar(@$cands) > 1) {
                Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, $ttlSec);
                delete $popularityFetchInFlight{$ck};
                Plugins::OmniFlow::Plugin::_log()->debug(sprintf(
                    'Skipped ambiguous Deezer artist match for "%s" (cand=%d "%s", exact=%d, overlap=0, candidates=%d)',
                    $artistName, $best->{id}, ($best->{name} || ''), ($best->{exact} ? 1 : 0), scalar(@$cands)
                ));
                return;
            }
        }
        Plugins::OmniFlow::Plugin::_cacheSet($ck, $best->{ranks}, $ttlSec);
        Plugins::OmniFlow::Plugin::_cacheSet("deezer_artist_id_${normArtist}", $best->{id}, 30 * 86400) if defined $best->{id} && $best->{id} =~ /^\d+$/;
        delete $popularityFetchInFlight{$ck};
        Plugins::OmniFlow::Plugin::_log()->debug(sprintf(
            'Cached %d Deezer artist top tracks for "%s" (cand=%d, overlap=%d)',
            scalar(keys %{$best->{ranks}}), $artistName, $best->{id}, $bestOverlap
        ));
    };

    my $probeTopCandidate = sub {
        my ($self, $cands, $idx, $best) = @_;
        if ($idx >= scalar(@$cands)) {
            $finalizeDeezerProbe->($cands, $best);
            return;
        }
        my $cand = $cands->[$idx];
        my $topUrl = sprintf('https://api.deezer.com/artist/%d/top?limit=100', $cand->{id});
        my $subCk = "deezer_topprobe_${normArtist}_$cand->{id}";
        $deezerPopInFlight{$subCk} = time();
        push @deezerPopQueue, {
            cacheKey => $subCk,
            url      => $topUrl,
            label    => "Deezer top100:$artistName (#$cand->{id})",
            onFail   => sub {
                if (($idx + 1) < scalar(@$cands)) {
                    $self->($self, $cands, $idx + 1, $best);
                }
                else {
                    $finalizeDeezerProbe->($cands, $best);
                }
            },
            onData   => sub {
                my ($tdata) = @_;
                my $parsed = _extractDeezerArtistTop($tdata);
                if (ref $parsed ne 'HASH') {
                    if (($idx + 1) < scalar(@$cands)) {
                        $self->($self, $cands, $idx + 1, $best);
                    }
                    else {
                        $finalizeDeezerProbe->($cands, $best);
                    }
                    return;
                }
                my $ranks   = $parsed->{ranks}  || {};
                my $albums  = $parsed->{albums} || {};
                my $overlap = _countLocalOverlap($ranks, $albums, $localSample);
                my $hasTracks = scalar(keys %$ranks) > 0 ? 1 : 0;
                if ($hasTracks) {
                    my $better = !$best
                        || ($overlap > ($best->{overlap} || 0))
                        || ($overlap == ($best->{overlap} || 0) && $cand->{exact} && !$best->{exact});
                    if ($better) {
                        $best = {
                            id      => $cand->{id},
                            name    => $cand->{name},
                            exact   => $cand->{exact} ? 1 : 0,
                            overlap => $overlap,
                            ranks   => $ranks,
                        };
                    }
                }
                if (!$hasLocalHint || ($cand->{exact} && $overlap > 0) || $overlap >= 2 || ($idx + 1) >= scalar(@$cands)) {
                    $finalizeDeezerProbe->($cands, $best);
                    return;
                }
                $self->($self, $cands, $idx + 1, $best);
            },
        };
        if (!$deezerPopTimerActive && !$deezerPopRequestActive) {
            my $qNow = Time::HiRes::time();
            my $wait = 0.05;
            my $bw = $deezerPopBackoffUntil - $qNow;
            $wait = $bw if $bw > $wait;
            $deezerPopTimerActive = 1;
            Slim::Utils::Timers::setTimer(undef, $qNow + $wait, \&_processDeezerPopQueue);
        }
    };

    $deezerPopInFlight{$ck} = $now;
    push @deezerPopQueue, {
        cacheKey => $ck,
        url      => $searchUrl,
        label    => "Deezer artist:$artistName",
        onFail   => sub {
            delete $popularityFetchInFlight{$ck};
        },
        onData   => sub {
            my ($sdata) = @_;
            my $cands = _extractDeezerArtistCandidates($sdata, $normArtist);
            if (!@$cands) {
                Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, $ttlSec);
                delete $popularityFetchInFlight{$ck};
                return;
            }
            $probeTopCandidate->($probeTopCandidate, $cands, 0, undef);
        },
    };
    if (!$deezerPopTimerActive && !$deezerPopRequestActive) {
        my $qNow = Time::HiRes::time();
        my $wait = 0.05;
        my $bw = $deezerPopBackoffUntil - $qNow;
        $wait = $bw if $bw > $wait;
        $deezerPopTimerActive = 1;
        Slim::Utils::Timers::setTimer(undef, $qNow + $wait, \&_processDeezerPopQueue);
    }
    return 1;
}

sub _queueListenBrainzArtistTopFetch {
    my ($artistName, $seedTrack) = @_;
    return 0 unless defined $artistName && length $artistName;
    my $normArtist = Plugins::OmniFlow::Plugin::_normalizeArtistKey($artistName);
    return 0 unless length $normArtist;
    my $ck     = "lb_topranks_${normArtist}";
    my $mbidCk = "mb_artist_mbid_${normArtist}";
    my $now    = time();
    return 0 if defined _cacheGet($ck);
    return 0 if ($now - ($popularityFetchInFlight{$ck} || 0)) <= 120;
    return 0 if ($lbMbidSkipUntil{$ck} || 0) > $now;

    my $lbToken = Plugins::OmniFlow::Plugin::_prefs()->get('listenbrainzToken') || '';
    $lbToken =~ s/^\s+|\s+$//g;
    my $hasValidToken = (length($lbToken) && $lbToken ne $listenbrainzBadToken) ? 1 : 0;
    return 0 if !$hasValidToken && $now < $lbAnonTopBlockedUntil;

    my $localSample  = _getLocalArtistSampleData($artistName, $seedTrack);
    my $localCount   = scalar(keys %{$localSample->{titles} || {}}) + scalar(keys %{$localSample->{albums} || {}});
    my $hasLocalHint = $localCount > 0 ? 1 : 0;
    my $ttlSec       = _getPopularityCacheTtlSec();
    my $ua           = 'Lyrion-OmniFlow/1.9.0 (https://github.com/CypherMK/Lyrion-OmniFlow)';

    my $finalizeLbProbe = sub {
        my ($best) = @_;
        if (ref $best eq 'HASH' && ref $best->{ranks} eq 'HASH' && scalar(keys %{$best->{ranks}}) > 0) {
            Plugins::OmniFlow::Plugin::_cacheSet($ck, $best->{ranks}, $ttlSec);
            Plugins::OmniFlow::Plugin::_cacheSet($mbidCk, $best->{mbid}, $ttlSec) if length($best->{mbid} || '');
            Plugins::OmniFlow::Plugin::_log()->debug(sprintf(
                'Cached %d ListenBrainz top tracks for "%s" (mbid=%s, overlap=%d)',
                scalar(keys %{$best->{ranks}}), $artistName, ($best->{mbid} || ''), int($best->{overlap} || 0)
            ));
        }
        else {
            Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, $ttlSec);
        }
        delete $popularityFetchInFlight{$ck};
    };

    my $probeLbMbids = sub {
        my ($self, $mbids, $idx, $bestFallback) = @_;
        if ($idx >= scalar(@$mbids)) {
            $finalizeLbProbe->($bestFallback);
            return;
        }
        my $mbid = $mbids->[$idx];
        my $lbUrl = 'https://api.listenbrainz.org/1/popularity/top-recordings-for-artist/' . uri_escape_utf8($mbid);
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                my $res = shift;
                Plugins::OmniFlow::Plugin::_runGuarded(undef, 'ListenBrainz artist top recordings response', sub {
                    my $data = eval { Plugins::OmniFlow::Plugin::from_json($res->content) };
                    my $parsed = _extractListenBrainzTopRecordings($data);
                    if (ref $parsed ne 'HASH') {
                        if (($idx + 1) < scalar(@$mbids)) {
                            $self->($self, $mbids, $idx + 1, $bestFallback);
                        }
                        else {
                            $finalizeLbProbe->($bestFallback);
                        }
                        return;
                    }
                    my $ranks   = $parsed->{ranks}  || {};
                    my $albums  = $parsed->{albums} || {};
                    my $overlap = _countLocalOverlap($ranks, $albums, $localSample);
                    if (scalar(keys %$ranks) > 0 && (!$bestFallback || $overlap > ($bestFallback->{overlap} || 0))) {
                        $bestFallback = { ranks => $ranks, mbid => $mbid, overlap => $overlap };
                    }
                    if (!$hasLocalHint || $overlap > 0 || ($idx + 1) >= scalar(@$mbids)) {
                        $finalizeLbProbe->($bestFallback);
                        return;
                    }
                    $self->($self, $mbids, $idx + 1, $bestFallback);
                });
            },
            sub {
                my ($httpErr, $error, $response) = @_;
                delete $popularityFetchInFlight{$ck};
                my $errText = defined $error ? "$error" : 'unknown';
                my $errCode = (blessed($response) && $response->can('code')) ? eval { $response->code } : undef;
                if ((defined $errCode && $errCode =~ /^(?:401|403)$/) || $errText =~ /\b(?:401|403)\b/) {
                    if ($hasValidToken) {
                        if ($listenbrainzBadToken ne $lbToken) {
                            $listenbrainzBadToken = $lbToken;
                            Plugins::OmniFlow::Plugin::_log()->warn("ListenBrainz rejected user token ($errText); falling back to Deezer/Last.fm for artist popularity.");
                        }
                        Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, 3600);
                    }
                    else {
                        if (time() >= $lbAnonTopBlockedUntil) {
                            Plugins::OmniFlow::Plugin::_log()->info("ListenBrainz artist popularity returned $errText (User Token required on cache miss); pausing anonymous artist-top lookups for 30m and using Deezer/Last.fm.");
                        }
                        $lbAnonTopBlockedUntil = time() + 1800;
                        Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, 6 * 3600);
                    }
                    return;
                }
                Plugins::OmniFlow::Plugin::_log()->debug("ListenBrainz artist top tracks fetch failed for '$artistName': $errText");
            },
            { timeout => 8 }
        );
        my @hdrs = ('User-Agent' => $ua);
        push @hdrs, ('Authorization' => "Token $lbToken") if $hasValidToken;
        $http->get($lbUrl, @hdrs);
    };

    my $knownMbid = $localSample->{mbid} || '';
    if (!length($knownMbid)) {
        my $cachedMbid = _cacheGet($mbidCk);
        $knownMbid = $cachedMbid if defined $cachedMbid && $cachedMbid =~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
    }

    if (length $knownMbid) {
        $popularityFetchInFlight{$ck} = $now;
        $probeLbMbids->($probeLbMbids, [$knownMbid], 0, undef);
        return 1;
    }

    return 0 if $musicbrainzBackoffUntil > Time::HiRes::time();
    return 0 if $musicbrainzYearInFlight{$ck};
    return 0 if scalar(@musicbrainzYearQueue) >= 40;
    $popularityFetchInFlight{$ck} = $now;
    $musicbrainzYearInFlight{$ck} = $now;
    (my $qArtist = $artistName) =~ s/"/ /g;
    my $mbUrl = 'https://musicbrainz.org/ws/2/artist/?query='
        . uri_escape_utf8('artist:"' . $qArtist . '"')
        . '&fmt=json&limit=5';
    push @musicbrainzYearQueue, {
        cacheKey   => $ck,
        url        => $mbUrl,
        label      => "artist-mbid:$artistName",
        retries    => 0,
        maxRetries => 1,
        onFail     => sub {
            $lbMbidSkipUntil{$ck} = time() + 600;
            delete $popularityFetchInFlight{$ck};
        },
        onData   => sub {
            my ($data) = @_;
            if (ref $data ne 'HASH' || ref $data->{artists} ne 'ARRAY') {
                delete $popularityFetchInFlight{$ck};
                return;
            }
            my $mbids = _extractMusicBrainzArtistCandidates($data, $normArtist);
            if (!@$mbids) {
                Plugins::OmniFlow::Plugin::_cacheSet($ck, {}, 7 * 86400) if scalar(@{$data->{artists}}) == 0;
                delete $popularityFetchInFlight{$ck};
                return;
            }
            $probeLbMbids->($probeLbMbids, $mbids, 0, undef);
        },
    };
    if (!$musicbrainzTimerActive && !$musicbrainzRequestActive) {
        my $qNow = Time::HiRes::time();
        my $wait = 0.05;
        my $backoffWait = $musicbrainzBackoffUntil - $qNow;
        $wait = $backoffWait if $backoffWait > $wait;
        $musicbrainzTimerActive = 1;
        Slim::Utils::Timers::setTimer(undef, $qNow + $wait, \&_processMusicBrainzYearQueue);
    }
    return 1;
}

sub _computeConsensusArtistRanks {
    my ($sourcesList) = @_;
    return { ranks => {}, labels => {}, sourceNames => [] } unless ref $sourcesList eq 'ARRAY';

    my @active = grep {
        ref $_ eq 'HASH' && ref $_->{map} eq 'HASH' && scalar(keys %{$_->{map}}) > 0
    } @$sourcesList;
    return { ranks => {}, labels => {}, sourceNames => [] } unless @active;

    my @srcNames = map { $_->{label} } @active;
    if (scalar(@active) == 1) {
        my %ranks;
        my %labels;
        my $only = $active[0];
        for my $t (keys %{$only->{map}}) {
            my $r = int($only->{map}{$t} || 0);
            next if $r <= 0 || $r > 100;
            $ranks{$t}  = $r;
            $labels{$t} = $only->{label};
        }
        return { ranks => \%ranks, labels => \%labels, sourceNames => \@srcNames };
    }

    my %allTitles;
    for my $s (@active) {
        $allTitles{$_} = 1 for keys %{$s->{map}};
    }

    my @scored;
    my $PENALTY_RANK = 105;
    for my $t (keys %allTitles) {
        my $wSum = 0;
        my $wTot = 0;
        my $hits = 0;
        my $minR = 999;
        my @presentIn;
        for my $s (@active) {
            my $w = $s->{weight} || 1.0;
            my $r = defined $s->{map}{$t} ? int($s->{map}{$t}) : $PENALTY_RANK;
            if (defined $s->{map}{$t} && $r > 0 && $r <= 100) {
                $hits++;
                $minR = $r if $r < $minR;
                push @presentIn, $s->{label};
            }
            else {
                $r = $PENALTY_RANK;
            }
            $wSum += ($r * $w);
            $wTot += $w;
        }
        next unless $hits > 0 && $wTot > 0;
        push @scored, {
            title   => $t,
            avgRank => ($wSum / $wTot),
            hits    => $hits,
            minR    => $minR,
            label   => (@presentIn > 1 ? join(' + ', @presentIn) : ($presentIn[0] || '')),
        };
    }

    @scored = sort {
        ($a->{avgRank} <=> $b->{avgRank})
        || ($b->{hits} <=> $a->{hits})
        || ($a->{minR} <=> $b->{minR})
        || ($a->{title} cmp $b->{title})
    } @scored;

    my %ranks;
    my %labels;
    my $pos = 0;
    for my $item (@scored) {
        last if $pos >= 100;
        $pos++;
        $ranks{$item->{title}}  = $pos;
        $labels{$item->{title}} = $item->{label};
    }
    return { ranks => \%ranks, labels => \%labels, sourceNames => \@srcNames };
}

sub _getArtistTrackRank {
    my ($track, $profile, $dryRun, $consCache) = @_;
    return {
        rank        => undef,
        inTopN      => 0,
        artistKnown => 0,
        pending     => 0,
        source      => '',
        needLb      => 0,
        needDz      => 0,
        needLfm     => 0,
    } unless $track;

    my $artist = $track->can('artistName') ? ($track->artistName || '') : '';
    my $title  = $track->can('title')      ? ($track->title || '')      : '';
    my $normArtist = Plugins::OmniFlow::Plugin::_normalizeArtistKey($artist);
    my $normTitle  = Plugins::OmniFlow::Plugin::_normalizeSongTitle($title);

    my $topLimit = ($profile && defined $profile->{artistTopLimit}) ? int($profile->{artistTopLimit}) : 5;
    $topLimit = 1   if $topLimit < 1;
    $topLimit = 100 if $topLimit > 100;

    my $eff      = _effectivePopularitySource($profile);
    my $cacheKey = (length $normArtist && ref $consCache eq 'HASH') ? "${eff}|${normArtist}" : '';
    my $entry    = length($cacheKey) ? $consCache->{$cacheKey} : undef;

    if (!ref $entry || ref $entry ne 'HASH') {
        my $lfmKey = Plugins::OmniFlow::Plugin::_prefs()->get('lastfmApiKey') || '';
        $lfmKey =~ s/^\s+|\s+$//g;

        my $lbToken = Plugins::OmniFlow::Plugin::_prefs()->get('listenbrainzToken') || '';
        $lbToken =~ s/^\s+|\s+$//g;
        my $hasValidLbToken = (length($lbToken) && $lbToken ne $listenbrainzBadToken) ? 1 : 0;

        my $wantLb  = ($eff eq 'auto' || $eff eq 'listenbrainz' || $eff eq 'both') ? 1 : 0;
        my $wantDz  = ($eff eq 'auto' || $eff eq 'deezer') ? 1 : 0;
        my $wantLfm = (($eff eq 'auto' || $eff eq 'lastfm' || $eff eq 'both') && length($lfmKey) && $lfmKey ne $lastfmBadKey) ? 1 : 0;

        my @sources;
        my ($needLb, $needDz, $needLfm) = (0, 0, 0);

        if ($wantLb && length $normArtist) {
            my $lbMap = _cacheGet("lb_topranks_${normArtist}");
            if (ref $lbMap eq 'HASH') {
                push @sources, { label => 'ListenBrainz', weight => 1.0, map => $lbMap };
            }
            elsif ($hasValidLbToken || time() >= $lbAnonTopBlockedUntil) {
                my $ck = "lb_topranks_${normArtist}";
                $needLb = 1 if ($lbMbidSkipUntil{$ck} || 0) <= time();
            }
        }

        if ($wantDz && length $normArtist) {
            my $dzMap = _cacheGet("deezer_topranks_${normArtist}");
            if (ref $dzMap eq 'HASH') {
                push @sources, { label => 'Deezer', weight => 1.0, map => $dzMap };
            }
            else {
                $needDz = 1;
            }
        }

        if ($wantLfm && length $normArtist) {
            my $lfmRanks = _cacheGet("lfm_topranks_${normArtist}");
            if (ref $lfmRanks eq 'HASH') {
                push @sources, { label => 'Last.fm', weight => 0.9, map => $lfmRanks };
            }
            else {
                my $lfmScores = _cacheGet("lfm_toptracks_${normArtist}");
                if (ref $lfmScores eq 'HASH' && scalar(keys %$lfmScores) > 0 && $topLimit <= 25) {
                    # Instant fallback from pre-v1.6.2 Last.fm top-25 cache while upgrading to 100
                    my @ordered = sort {
                        ($lfmScores->{$b} <=> $lfmScores->{$a}) || ($a cmp $b)
                    } keys %$lfmScores;
                    my %derived;
                    for my $i (0 .. $#ordered) {
                        $derived{$ordered[$i]} = $i + 1;
                    }
                    push @sources, { label => 'Last.fm', weight => 0.9, map => \%derived };
                    $needLfm = 1;
                }
                else {
                    $needLfm = 1;
                }
            }
        }

        $entry = {
            cons    => _computeConsensusArtistRanks(\@sources),
            needLb  => $needLb,
            needDz  => $needDz,
            needLfm => $needLfm,
        };
        $consCache->{$cacheKey} = $entry if length $cacheKey;
    }

    my $needLb  = $entry->{needLb}  ? 1 : 0;
    my $needDz  = $entry->{needDz}  ? 1 : 0;
    my $needLfm = $entry->{needLfm} ? 1 : 0;
    my $pending = ($needLb || $needDz || $needLfm) ? 1 : 0;
    my $cons    = $entry->{cons}    || {};
    my $ranks   = $cons->{ranks}    || {};
    my $labels  = $cons->{labels}   || {};
    my $artistKnown = scalar(keys %$ranks) > 0 ? 1 : 0;
    my $rank    = (length($normTitle) && defined $ranks->{$normTitle}) ? int($ranks->{$normTitle}) : undef;
    my $inTopN  = (defined($rank) && $rank >= 1 && $rank <= $topLimit) ? 1 : 0;
    my $srcLbl  = (length($normTitle) && defined $labels->{$normTitle})
        ? $labels->{$normTitle}
        : join(' + ', @{$cons->{sourceNames} || []});

    return {
        rank        => $rank,
        inTopN      => $inTopN,
        artistKnown => $artistKnown,
        pending     => $pending,
        source      => $srcLbl,
        needLb      => $needLb,
        needDz      => $needDz,
        needLfm     => $needLfm,
    };
}

sub _getYearCacheTtlSec {
    my $days = Plugins::OmniFlow::Plugin::_prefs()->get('yearCacheDays');
    $days = 90 unless defined $days && $days =~ /^\d+$/;
    $days = 1 if $days < 1;
    $days = 365 if $days > 365;
    return $days * 86400;
}

sub _isSecondaryReleaseGroup {
    my ($rel) = @_;
    return 0 unless $rel && ref $rel eq 'HASH';
    my $rg = $rel->{'release-group'};
    return 0 unless $rg && ref $rg eq 'HASH';
    my $sec = $rg->{'secondary-types'};
    if (ref $sec eq 'ARRAY') {
        for my $t (@$sec) {
            return 1 if defined $t && $t =~ /^(?:Compilation|Live|Remix|DJ-mix|Mixtape\/Street|Interview|Audio drama|Spokenword)$/i;
        }
    }
    return 0;
}

sub _extractEarliestYearFromMusicBrainz {
    my ($data) = @_;
    return 0 unless $data && ref $data eq 'HASH';
    my @recs;
    my $isSearch = 0;
    if (ref $data->{recordings} eq 'ARRAY') {
        @recs = @{$data->{recordings}};
        $isSearch = 1;
    }
    else {
        @recs = ($data);
    }

    my $bestOriginal = 0;
    my $bestFallback = 0;

    for my $rec (@recs) {
        next unless $rec && ref $rec eq 'HASH';
        # For search results, skip weak/unrelated matches when MusicBrainz provides a score
        if ($isSearch && defined $rec->{score} && $rec->{score} =~ /^\d+$/ && int($rec->{score}) < 70) {
            next;
        }

        my $recHasReleaseList = (ref $rec->{releases} eq 'ARRAY' && scalar(@{$rec->{releases}}) > 0) ? 1 : 0;
        my $recHasOriginalRel = 0;
        my $recEarliestOrig   = 0;
        my $recEarliestAny    = 0;

        if ($recHasReleaseList) {
            for my $rel (@{$rec->{releases}}) {
                next unless $rel && ref $rel eq 'HASH';
                my $isSecondary = _isSecondaryReleaseGroup($rel);
                if (defined $rel->{date} && $rel->{date} =~ /^(\d{4})/) {
                    my $y = int($1);
                    if ($y >= 1900 && $y <= 2100) {
                        $recEarliestAny = $y if (!$recEarliestAny || $y < $recEarliestAny);
                        if (!$isSecondary) {
                            $recHasOriginalRel = 1;
                            $recEarliestOrig = $y if (!$recEarliestOrig || $y < $recEarliestOrig);
                        }
                    }
                }
            }
        }

        if (defined $rec->{'first-release-date'} && $rec->{'first-release-date'} =~ /^(\d{4})/) {
            my $y = int($1);
            if ($y >= 1900 && $y <= 2100) {
                $recEarliestAny = $y if (!$recEarliestAny || $y < $recEarliestAny);
                # Trust first-release-date as original unless all listed releases are compilations/live/remixes
                if (!$recHasReleaseList || $recHasOriginalRel) {
                    $recEarliestOrig = $y if (!$recEarliestOrig || $y < $recEarliestOrig);
                }
            }
        }

        if ($recEarliestOrig && (!$bestOriginal || $recEarliestOrig < $bestOriginal)) {
            $bestOriginal = $recEarliestOrig;
        }
        if ($recEarliestAny && (!$bestFallback || $recEarliestAny < $bestFallback)) {
            $bestFallback = $recEarliestAny;
        }
    }

    return $bestOriginal || $bestFallback;
}

sub _getMusicBrainzYearCacheKey {
    my ($track) = @_;
    return '' unless $track;
    my $mbid = $track->can('musicbrainz_id') ? ($track->musicbrainz_id || '') : '';
    if ($mbid =~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i) {
        return 'mb_year_id_' . lc($mbid);
    }
    my $artist = $track->can('artistName') ? ($track->artistName || '') : '';
    my $title  = $track->can('title')      ? ($track->title || '')      : '';
    my $songKey = Plugins::OmniFlow::Plugin::_buildSongVersionKey($artist, $title);
    return length($songKey) ? "mb_year_${songKey}" : '';
}

sub _computeMusicBrainzBackoff {
    my ($currentSec) = @_;
    my $cur = int($currentSec || 0);
    my $next = $cur <= 0 ? 5 : ($cur * 2);
    $next = $MB_MAX_BACKOFF_SEC if $next > $MB_MAX_BACKOFF_SEC;
    return $next;
}

sub _scheduleNextMusicBrainzYear {
    my ($delaySec) = @_;
    if (!@musicbrainzYearQueue) {
        $musicbrainzTimerActive = 0;
        return;
    }
    my $now = Time::HiRes::time();
    my $wait = defined $delaySec ? $delaySec : $MB_MIN_INTERVAL_SEC;
    $wait = $MB_MIN_INTERVAL_SEC if $wait < $MB_MIN_INTERVAL_SEC;
    my $backoffWait = $musicbrainzBackoffUntil - $now;
    $wait = $backoffWait if $backoffWait > $wait;

    $musicbrainzTimerActive = 1;
    Slim::Utils::Timers::setTimer(undef, $now + $wait, \&_processMusicBrainzYearQueue);
}

sub _queueMusicBrainzYearFetch {
    my ($track) = @_;
    my $cacheKey = _getMusicBrainzYearCacheKey($track);
    return 0 unless length $cacheKey;
    return 0 if defined _cacheGet($cacheKey);
    return 0 if $musicbrainzYearInFlight{$cacheKey};
    return 0 if scalar(@musicbrainzYearQueue) >= 40;

    my $mbid = $track->can('musicbrainz_id') ? ($track->musicbrainz_id || '') : '';
    my $url;
    if ($mbid =~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i) {
        $url = 'https://musicbrainz.org/ws/2/recording/' . lc($mbid) . '?fmt=json';
    }
    else {
        my $artist = $track->can('artistName') ? ($track->artistName || '') : '';
        my $title  = $track->can('title')      ? ($track->title || '')      : '';
        return 0 unless length($artist) && length($title);
        (my $qArtist = $artist) =~ s/"/ /g;
        my $cleanTitle = $title;
        # Strip common remix/remaster/live/edit tags so search finds the original studio recording
        $cleanTitle =~ s/\s*[(\[](?:[^)\]]*\b(?:remaster(?:ed)?|remix|edit|live|demo|acoustic|mono|stereo|version|extended|instrumental|bonus|deluxe|anniversary|reissue)\b[^)\]]*)[)\]]\s*$//i;
        $cleanTitle =~ s/\s+-\s+.*\b(?:remaster(?:ed)?|remix|radio edit|live|demo|acoustic|extended|version)\b.*$//i;
        $cleanTitle = $title unless $cleanTitle =~ /\S/;
        (my $qTitle = $cleanTitle) =~ s/"/ /g;
        my $query = 'recording:"' . $qTitle . '" AND artist:"' . $qArtist . '"';
        $url = 'https://musicbrainz.org/ws/2/recording/?query=' . uri_escape_utf8($query) . '&fmt=json&limit=10';
    }

    $musicbrainzYearInFlight{$cacheKey} = time();
    push @musicbrainzYearQueue, {
        cacheKey => $cacheKey,
        url      => $url,
        label    => ($track->can('title') ? ($track->title || $cacheKey) : $cacheKey),
        retries  => 0,
    };

    if (!$musicbrainzTimerActive && !$musicbrainzRequestActive) {
        my $now = Time::HiRes::time();
        my $wait = 0.05;
        my $backoffWait = $musicbrainzBackoffUntil - $now;
        $wait = $backoffWait if $backoffWait > $wait;
        $musicbrainzTimerActive = 1;
        Slim::Utils::Timers::setTimer(undef, $now + $wait, \&_processMusicBrainzYearQueue);
    }
    return 1;
}

sub _finishMusicBrainzRequest {
    my ($delaySec) = @_;
    $musicbrainzRequestActive = 0;
    _scheduleNextMusicBrainzYear($delaySec);
}

sub _processMusicBrainzYearQueue {
    # Never overlap requests: wait until the active HTTP request finishes.
    if ($musicbrainzRequestActive) {
        $musicbrainzTimerActive = 0;
        return;
    }

    my $now = Time::HiRes::time();
    if ($musicbrainzBackoffUntil > $now) {
        _scheduleNextMusicBrainzYear($musicbrainzBackoffUntil - $now);
        return;
    }

    my $item = shift @musicbrainzYearQueue;
    if (!$item) {
        $musicbrainzTimerActive = 0;
        return;
    }

    $musicbrainzTimerActive   = 0;
    $musicbrainzRequestActive = 1;

    my $cacheKey = $item->{cacheKey};
    my $ttlSec   = _getYearCacheTtlSec();
    my $ua       = 'Lyrion-OmniFlow/1.9.0 (https://github.com/CypherMK/Lyrion-OmniFlow)';

    my $handled = 0;
    eval {
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                return if $handled++;
                delete $musicbrainzYearInFlight{$cacheKey};
                $musicbrainzBackoffSec     = 0;
                $musicbrainzBackoffUntil   = 0;
                $musicbrainzConsecutive503 = 0;
                my $res = shift;
                my $data = eval { Plugins::OmniFlow::Plugin::from_json($res->content) };
                unless (ref $data eq 'HASH' && !defined $data->{error}) {
                    Plugins::OmniFlow::Plugin::_log()->debug("MusicBrainz returned invalid/error payload for $item->{label}; skipping cache.");
                    eval { $item->{onFail}->($item) } if ref $item->{onFail} eq 'CODE';
                    _finishMusicBrainzRequest($MB_MIN_INTERVAL_SEC);
                    return;
                }
                if (ref $item->{onData} eq 'CODE') {
                    eval { $item->{onData}->($data, $item) };
                    _finishMusicBrainzRequest($MB_MIN_INTERVAL_SEC);
                    return;
                }
                my $yr = _extractEarliestYearFromMusicBrainz($data);
                Plugins::OmniFlow::Plugin::_cacheSet($cacheKey, { year => $yr }, $ttlSec);
                if ($yr > 0) {
                    Plugins::OmniFlow::Plugin::_log()->debug(sprintf('Cached MusicBrainz original year %d for %s', $yr, $item->{label}));
                }
                _finishMusicBrainzRequest($MB_MIN_INTERVAL_SEC);
            },
            sub {
                return if $handled++;
                my ($httpErr, $error, $response) = @_;
                my $errText = defined $error ? "$error" : 'unknown error';
                my $errCode = (blessed($response) && $response->can('code')) ? eval { $response->code } : undef;
                my $isRateLimited = (defined $errCode && $errCode =~ /^(?:503|429)$/) || ($errText =~ /\b(?:503|429)\b/);
                if ($isRateLimited) {
                    $musicbrainzConsecutive503++;
                    if ($musicbrainzConsecutive503 >= $MB_LONG_PAUSE_AFTER) {
                        $musicbrainzBackoffSec = $MB_LONG_PAUSE_SEC;
                    }
                    else {
                        $musicbrainzBackoffSec = _computeMusicBrainzBackoff($musicbrainzBackoffSec);
                    }
                    $musicbrainzBackoffUntil = Time::HiRes::time() + $musicbrainzBackoffSec;
                    my $retries = int($item->{retries} || 0);
                    my $maxRetries = defined $item->{maxRetries} ? int($item->{maxRetries}) : $MB_MAX_RETRIES;
                    if ($retries < $maxRetries) {
                        $item->{retries} = $retries + 1;
                        push @musicbrainzYearQueue, $item;
                        Plugins::OmniFlow::Plugin::_log()->debug(sprintf(
                            'MusicBrainz rate-limited (%s) for %s; pausing %ds (retry %d/%d, streak=%d).',
                            $errText, $item->{label}, $musicbrainzBackoffSec, $item->{retries}, $maxRetries, $musicbrainzConsecutive503
                        ));
                    }
                    else {
                        delete $musicbrainzYearInFlight{$cacheKey};
                        eval { $item->{onFail}->($item) } if ref $item->{onFail} eq 'CODE';
                        Plugins::OmniFlow::Plugin::_log()->debug(sprintf(
                            'MusicBrainz rate-limited (%s) for %s; max retries reached, pausing %ds (streak=%d).',
                            $errText, $item->{label}, $musicbrainzBackoffSec, $musicbrainzConsecutive503
                        ));
                    }
                    _finishMusicBrainzRequest($musicbrainzBackoffSec);
                    return;
                }

                delete $musicbrainzYearInFlight{$cacheKey};
                eval { $item->{onFail}->($item) } if ref $item->{onFail} eq 'CODE';
                Plugins::OmniFlow::Plugin::_log()->debug("MusicBrainz lookup failed for $item->{label}: $errText");
                _finishMusicBrainzRequest($MB_MIN_INTERVAL_SEC);
            },
            { timeout => 10 }
        );
        $http->get($item->{url}, 'User-Agent' => $ua);
    };
    if ($@) {
        if (!$handled++) {
            delete $musicbrainzYearInFlight{$cacheKey};
            eval { $item->{onFail}->($item) } if ref $item->{onFail} eq 'CODE';
            Plugins::OmniFlow::Plugin::_log()->debug("MusicBrainz queue error: $@");
            _finishMusicBrainzRequest($MB_MIN_INTERVAL_SEC);
        }
    }
}

sub _resolveEffectiveTrackYear {
    my ($track, $profile, $dryRun) = @_;
    return { year => 0, source => '', pending => 0 } unless $track;
    my $src = ($profile && $profile->{yearSource}) ? $profile->{yearSource} : 'tag_then_musicbrainz';
    my $tagYear = ($track->can('year') && defined $track->year) ? int($track->year || 0) : 0;

    if ($src eq 'tag') {
        return { year => $tagYear, source => ($tagYear > 0 ? 'tag' : ''), pending => 0 };
    }

    my $cacheKey = _getMusicBrainzYearCacheKey($track);
    my $cached = length($cacheKey) ? _cacheGet($cacheKey) : undef;

    if ($src eq 'musicbrainz_first') {
        if (ref $cached eq 'HASH') {
            my $mbYear = int($cached->{year} || 0);
            if ($mbYear > 0) {
                return { year => $mbYear, source => 'musicbrainz', pending => 0 };
            }
            return { year => $tagYear, source => ($tagYear > 0 ? 'tag' : ''), pending => 0 };
        }
        Plugins::OmniFlow::Plugin::_queueMusicBrainzYearFetch($track) unless $dryRun;
        return { year => $tagYear, source => ($tagYear > 0 ? 'tag' : ''), pending => 1 };
    }

    # tag_then_musicbrainz (default)
    if ($tagYear > 0) {
        return { year => $tagYear, source => 'tag', pending => 0 };
    }
    if (ref $cached eq 'HASH') {
        my $mbYear = int($cached->{year} || 0);
        return { year => $mbYear, source => ($mbYear > 0 ? 'musicbrainz' : ''), pending => 0 };
    }
    Plugins::OmniFlow::Plugin::_queueMusicBrainzYearFetch($track) unless $dryRun;
    return { year => 0, source => '', pending => 1 };
}

# v1.6.0 / v1.9.1: Cached non-blocking similar-artist lookups (Last.fm, Deezer keyless, & ListenBrainz).

sub _getCachedSimilarArtists {
    my ($mode, $artistName, $cacheOnly) = @_;
    $mode ||= 'auto_then_genre';
    return [] if $mode eq 'off' || $mode eq 'genre';
    return [] unless defined $artistName && length $artistName;
    my $norm = Plugins::OmniFlow::Plugin::_normalizeArtistKey($artistName);
    return [] unless length $norm;

    my @sources;
    if ($mode eq 'lastfm_then_genre') {
        @sources = ('lastfm');
    }
    elsif ($mode eq 'deezer_then_genre') {
        @sources = ('deezer');
    }
    elsif ($mode eq 'listenbrainz_then_genre') {
        @sources = ('listenbrainz');
    }
    else {
        @sources = ('lastfm', 'deezer', 'listenbrainz');
    }

    my @out;
    my %seen;
    for my $src (@sources) {
        my $ck = "sim_artists_${src}_${norm}";
        my $cached = _cacheGet($ck);
        if (ref $cached eq 'ARRAY') {
            for my $name (@$cached) {
                next unless defined $name && length $name;
                my $k = Plugins::OmniFlow::Plugin::_normalizeArtistKey($name);
                next if !$k || $seen{$k};
                $seen{$k} = 1;
                push @out, $name;
            }
        }
        else {
            _queueSimilarArtistsFetch($src, $artistName) unless $cacheOnly;
        }
    }
    return \@out;
}

sub _extractMusicBrainzArtistMbid {
    my ($data) = @_;
    return '' unless ref $data eq 'HASH' && ref $data->{artists} eq 'ARRAY' && @{$data->{artists}};
    my $first = $data->{artists}[0];
    return '' unless ref $first eq 'HASH' && defined $first->{id};
    my $id = "$first->{id}";
    return ($id =~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i) ? lc($id) : '';
}

sub _extractDeezerRelatedArtists {
    my ($data) = @_;
    return undef unless ref $data eq 'HASH' && ref $data->{data} eq 'ARRAY';
    my @names;
    my %seen;
    for my $row (@{$data->{data}}) {
        last if scalar(@names) >= 100;
        next unless ref $row eq 'HASH';
        my $nm = defined $row->{name} ? "$row->{name}" : '';
        next unless length $nm;
        my $k = lc($nm);
        next if $seen{$k}++;
        push @names, $nm;
    }
    return \@names;
}

sub _extractListenBrainzSimilarArtists {
    my ($sdata) = @_;
    return undef unless ref $sdata eq 'ARRAY';
    my @names;
    my %seen;
    for my $row (@$sdata) {
        last if scalar(@names) >= 100;
        next unless ref $row eq 'HASH';
        my $nm = defined $row->{name} ? $row->{name}
            : (defined $row->{artist_name} ? $row->{artist_name} : $row->{artist_credit_name});
        next unless defined $nm && length $nm;
        my $k = lc("$nm");
        next if $seen{$k}++;
        push @names, "$nm";
    }
    return \@names;
}

sub _queueListenBrainzSimilarByMbid {
    my ($ck, $artistName, $mbid, $ua) = @_;
    my $algo = 'session_based_days_7500_session_300_contribution_5_threshold_10_limit_100_filter_True_skip_30';
    my $simUrl = 'https://labs.api.listenbrainz.org/similar-artists/json?artist_mbids='
        . uri_escape_utf8($mbid)
        . '&algorithm=' . $algo;
    my $simHttp = Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $sres = shift;
            Plugins::OmniFlow::Plugin::_runGuarded(undef, 'ListenBrainz labs similar artists response', sub {
                my $sdata = eval { Plugins::OmniFlow::Plugin::from_json($sres->content) };
                my $namesRef = _extractListenBrainzSimilarArtists($sdata);
                if (ref $namesRef eq 'ARRAY') {
                    _cacheSet($ck, $namesRef, 30 * 86400);
                }
                delete $similarFetchInFlight{$ck};
            });
        },
        sub {
            delete $similarFetchInFlight{$ck};
            Plugins::OmniFlow::Plugin::_log()->debug("ListenBrainz similar artists fetch failed for '$artistName'");
        },
        { timeout => 5 }
    );
    $simHttp->get($simUrl, 'User-Agent' => $ua);
    return 1;
}

sub _queueDeezerRelatedById {
    my ($ck, $artistName, $artistId) = @_;
    my $relUrl = sprintf('https://api.deezer.com/artist/%d/related', int($artistId));
    my $subCk = "deezer_rel_${artistId}";
    $deezerPopInFlight{$subCk} = time();
    push @deezerPopQueue, {
        cacheKey => $subCk,
        url      => $relUrl,
        label    => "Deezer related:$artistName (#$artistId)",
        onFail   => sub {
            delete $similarFetchInFlight{$ck};
        },
        onData   => sub {
            my ($rdata) = @_;
            my $namesRef = _extractDeezerRelatedArtists($rdata);
            if (ref $namesRef eq 'ARRAY') {
                _cacheSet($ck, $namesRef, 30 * 86400);
            }
            delete $similarFetchInFlight{$ck};
        },
    };
    if (!$deezerPopTimerActive && !$deezerPopRequestActive) {
        my $qNow = Time::HiRes::time();
        my $wait = 0.05;
        my $bw = $deezerPopBackoffUntil - $qNow;
        $wait = $bw if $bw > $wait;
        $deezerPopTimerActive = 1;
        Slim::Utils::Timers::setTimer(undef, $qNow + $wait, \&_processDeezerPopQueue);
    }
    return 1;
}

sub _queueSimilarArtistsFetch {
    my ($src, $artistName) = @_;
    return 0 unless defined $src && defined $artistName && length $artistName;
    my $norm = Plugins::OmniFlow::Plugin::_normalizeArtistKey($artistName);
    return 0 unless length $norm;
    my $ck = "sim_artists_${src}_${norm}";
    my $now = time();
    for my $k (keys %similarFetchInFlight) {
        delete $similarFetchInFlight{$k} if ($now - ($similarFetchInFlight{$k} || 0)) > 300;
    }
    return 0 if defined _cacheGet($ck);
    return 0 if ($now - ($similarFetchInFlight{$ck} || 0)) <= 300;

    if ($src eq 'lastfm') {
        my $lfmKey = Plugins::OmniFlow::Plugin::_prefs()->get('lastfmApiKey') || '';
        $lfmKey =~ s/^\s+|\s+$//g;
        return 0 unless length $lfmKey;
        return 0 if $lfmKey eq $lastfmBadKey;
        $similarFetchInFlight{$ck} = $now;
        my $url = 'https://ws.audioscrobbler.com/2.0/';
        my $formBody = sprintf(
            'method=artist.getsimilar&artist=%s&limit=100&autocorrect=1&api_key=%s&format=json',
            uri_escape_utf8($artistName),
            uri_escape_utf8($lfmKey)
        );
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                my $res = shift;
                Plugins::OmniFlow::Plugin::_runGuarded(undef, 'Last.fm similar artists response', sub {
                    my $data = eval { Plugins::OmniFlow::Plugin::from_json($res->content) };
                    if (ref $data ne 'HASH') {
                        delete $similarFetchInFlight{$ck};
                        return;
                    }
                    my $lfmErr = (defined $data->{error} && $data->{error} =~ /^\d+$/) ? int($data->{error}) : 0;
                    if ($lfmErr) {
                        $lastfmBadKey = $lfmKey if ($lfmErr == 10 || $lfmErr == 26);
                        delete $similarFetchInFlight{$ck};
                        return;
                    }
                    my @names;
                    if (ref $data->{similarartists} eq 'HASH' && ref $data->{similarartists}{artist} eq 'ARRAY') {
                        for my $a (@{$data->{similarartists}{artist}}) {
                            push @names, $a->{name} if ref $a eq 'HASH' && defined $a->{name} && length $a->{name};
                        }
                    }
                    _cacheSet($ck, \@names, 30 * 86400);
                    delete $similarFetchInFlight{$ck};
                });
            },
            sub {
                delete $similarFetchInFlight{$ck};
                Plugins::OmniFlow::Plugin::_log()->debug("Last.fm similar artists fetch failed for '$artistName'");
            },
            { timeout => 5 }
        );
        $http->post($url, 'Content-Type' => 'application/x-www-form-urlencoded', $formBody);
        return 1;
    }

    if ($src eq 'deezer') {
        return 0 if scalar(@deezerPopQueue) >= 60;
        my $idCk = "deezer_artist_id_${norm}";
        my $cachedId = _cacheGet($idCk);
        if (defined $cachedId && "$cachedId" =~ /^\d+$/) {
            $similarFetchInFlight{$ck} = $now;
            return _queueDeezerRelatedById($ck, $artistName, int($cachedId));
        }
        $similarFetchInFlight{$ck} = $now;
        (my $qArtist = $artistName) =~ s/"/ /g;
        $qArtist =~ s/^\s+|\s+$//g;
        my $searchUrl = 'https://api.deezer.com/search/artist?q=' . uri_escape_utf8($qArtist) . '&limit=10';
        $deezerPopInFlight{$ck} = $now;
        push @deezerPopQueue, {
            cacheKey => $ck,
            url      => $searchUrl,
            label    => "Deezer sim-search:$artistName",
            onFail   => sub {
                delete $similarFetchInFlight{$ck};
            },
            onData   => sub {
                my ($sdata) = @_;
                my $cands = _extractDeezerArtistCandidates($sdata, $norm);
                if (!@$cands) {
                    _cacheSet($ck, [], 7 * 86400);
                    delete $similarFetchInFlight{$ck};
                    return;
                }
                my $aid = $cands->[0]{id};
                _cacheSet($idCk, $aid, 30 * 86400) if defined $aid && "$aid" =~ /^\d+$/;
                _queueDeezerRelatedById($ck, $artistName, $aid);
            },
        };
        if (!$deezerPopTimerActive && !$deezerPopRequestActive) {
            my $qNow = Time::HiRes::time();
            my $wait = 0.05;
            my $bw = $deezerPopBackoffUntil - $qNow;
            $wait = $bw if $bw > $wait;
            $deezerPopTimerActive = 1;
            Slim::Utils::Timers::setTimer(undef, $qNow + $wait, \&_processDeezerPopQueue);
        }
        return 1;
    }

    if ($src eq 'listenbrainz') {
        my $ua = 'Lyrion-OmniFlow/1.9.0 (https://github.com/CypherMK/Lyrion-OmniFlow)';
        my $mbidCk = "mb_artist_mbid_${norm}";
        my $knownMbid = _cacheGet($mbidCk);
        if (!defined $knownMbid || $knownMbid !~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i) {
            my $localSample = _getLocalArtistSampleData($artistName);
            my $lm = ($localSample && $localSample->{mbid}) ? $localSample->{mbid} : '';
            $knownMbid = $lm if $lm =~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
        }
        if (defined $knownMbid && $knownMbid =~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i) {
            $similarFetchInFlight{$ck} = $now;
            return _queueListenBrainzSimilarByMbid($ck, $artistName, lc($knownMbid), $ua);
        }

        return 0 if $musicbrainzBackoffUntil > Time::HiRes::time();
        return 0 if $musicbrainzYearInFlight{$ck};
        return 0 if scalar(@musicbrainzYearQueue) >= 40;
        $similarFetchInFlight{$ck} = $now;
        $musicbrainzYearInFlight{$ck} = $now;
        (my $qArtist = $artistName) =~ s/"/ /g;
        my $mbUrl = 'https://musicbrainz.org/ws/2/artist/?query='
            . uri_escape_utf8('artist:"' . $qArtist . '"')
            . '&fmt=json&limit=1';
        push @musicbrainzYearQueue, {
            cacheKey   => $ck,
            url        => $mbUrl,
            label      => "artist:$artistName",
            retries    => 0,
            maxRetries => 0,
            onFail     => sub {
                delete $similarFetchInFlight{$ck};
            },
            onData     => sub {
                my ($data) = @_;
                if (ref $data ne 'HASH' || ref $data->{artists} ne 'ARRAY') {
                    delete $similarFetchInFlight{$ck};
                    return;
                }
                my $mbid = _extractMusicBrainzArtistMbid($data);
                if (!length $mbid) {
                    # Valid empty MusicBrainz response: artist unknown, safe to negative-cache 7d.
                    _cacheSet($ck, [], 7 * 86400) if scalar(@{$data->{artists}}) == 0;
                    delete $similarFetchInFlight{$ck};
                    return;
                }
                _cacheSet($mbidCk, $mbid, 30 * 86400);
                _queueListenBrainzSimilarByMbid($ck, $artistName, $mbid, $ua);
            },
        };
        if (!$musicbrainzTimerActive && !$musicbrainzRequestActive) {
            my $qNow = Time::HiRes::time();
            my $wait = 0.05;
            my $backoffWait = $musicbrainzBackoffUntil - $qNow;
            $wait = $backoffWait if $backoffWait > $wait;
            $musicbrainzTimerActive = 1;
            Slim::Utils::Timers::setTimer(undef, $qNow + $wait, \&_processMusicBrainzYearQueue);
        }
        return 1;
    }

    return 0;
}

1;
