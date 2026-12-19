package Plugins::OmniFlow::Plugin;

# OmniFlow
# Lyrion Music Server (LMS) DSTM plugin using OmniFlow / MusicIP mix logic.
# Filters candidates against the configured minimum persistent track rating (0-100, 0 = no minimum).

use strict;
use warnings;
use base qw(Slim::Plugin::Base);

our $VERSION = '1.0.0';

use Encode ();
use Scalar::Util qw(blessed);
use URI::Escape qw(uri_escape uri_escape_utf8 uri_unescape);
use JSON::XS::VersionOneAndTwo;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Player::Playlist;
use Slim::Schema;
use Slim::Utils::Cache;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;

if (main::WEBUI) {
    require Plugins::OmniFlow::Settings;
}

my $log = Slim::Utils::Log->addLogCategory({
    category     => 'plugin.omniflow',
    defaultLevel => 'INFO',
    description  => 'PLUGIN_OMNIFLOW',
});

my $prefs = preferences('plugin.omniflow');
my $cache = Slim::Utils::Cache->new('omniflow');

# Per-client ring buffer of recently queued URLs / artists / albums
my %clientHistory;
# Per-client counter of total tracks added by DSTM (used for X unrated per Y ratio)
my %clientAddedCount;

sub initPlugin {
    my $class = shift;

    $prefs->init({
        musicipHost          => '127.0.0.1',
        musicipPort          => 10002,
        httpTimeoutSec       => 10,
        minRating            => 60,
        unratedMode          => 'exclude',
        unratedRatioCount    => 1,
        unratedRatioInterval => 10,
        trackRepeatDays       => 7,
        excludedGenres        => '',
        excludedArtists       => '',
        excludedPathPatterns  => '',
        excludedTitleKeywords => '',
        excludeCompilations   => 0,
        minDurationSec        => 90,
        maxDurationSec        => 720,
        ratingSource          => 'lms_persistent',
        mixSize           => 50,
        tracksToAdd       => 2,
        style             => 140,
        variety           => 3,
        mixGenre          => 0,
        rejectSize        => 12,
        rejectType        => 'artist',
        artistCooldown    => 6,
        albumCooldown     => 4,
        trackCooldown     => 20,
        maxRetries        => 3,
        fallbackBehavior  => 'retry_next_seed',
        musicipPathPrefix    => '/mnt/music',
        lmsPathPrefix        => '/music',
        debugLogging         => 1,
        tasteSource          => 'off',
        tasteWeight          => 25,
        tasteCacheHours      => 24,
        tasteRange           => 'year',
        listenbrainzUsername => '',
        lastfmUsername       => '',
        lastfmApiKey         => '',
    });

    if (main::WEBUI) {
        Plugins::OmniFlow::Settings->new;
    }

    $class->SUPER::initPlugin(@_);

    if (Slim::Utils::PluginManager->isEnabled('Slim::Plugin::DontStopTheMusic::Plugin')) {
        require Slim::Plugin::DontStopTheMusic::Plugin;
        Slim::Plugin::DontStopTheMusic::Plugin->registerHandler(
            'PLUGIN_OMNIFLOW_DSTM',
            \&dontStopTheMusic
        );
        $log->info('Registered DSTM handler: PLUGIN_OMNIFLOW_DSTM (minRating=' . $prefs->get('minRating') . ')');
    }
    else {
        $log->warn('DontStopTheMusic plugin is not enabled; OmniFlow handler not registered.');
    }

    _refreshTasteCacheIfNeeded();
}

sub getDisplayName {
    return 'PLUGIN_OMNIFLOW';
}

# Main DSTM entrypoint called by LMS when player queue needs more tracks.
sub dontStopTheMusic {
    my ($client, $cb) = @_;

    if (!$client) {
        $cb->($client, []);
        return;
    }

    # Trigger background taste cache refresh without blocking DSTM
    _refreshTasteCacheIfNeeded();

    my $seedTracks = _collectSeedTracks($client);
    if (!scalar @$seedTracks) {
        $log->warn('No seed tracks available on client ' . $client->id);
        $cb->($client, []);
        return;
    }

    my $cid = $client->id;
    my $baseCount = $clientAddedCount{$cid} || 0;
    my $wanted = $prefs->get('tracksToAdd') || 2;
    my $unratedSlots = 0;

    if (($prefs->get('unratedMode') || 'exclude') eq 'ratio') {
        my $uCount = $prefs->get('unratedRatioCount') || 0;
        my $uInterval = $prefs->get('unratedRatioInterval') || 10;
        $uInterval = 1 if $uInterval < 1;
        $uCount = $uInterval if $uCount > $uInterval;
        if ($uCount > 0) {
            for my $slot (0 .. ($wanted - 1)) {
                my $pos = ($baseCount + $slot) % $uInterval;
                $unratedSlots++ if $pos >= ($uInterval - $uCount);
            }
        }
    }

    my $state = {
        client       => $client,
        cb           => $cb,
        seeds        => $seedTracks,
        attempt      => 0,
        maxRetries   => ($prefs->get('fallbackBehavior') || 'retry_next_seed') eq 'stop_strict'
            ? 1
            : ($prefs->get('maxRetries') || 3),
        wanted       => $wanted,
        unratedSlots => $unratedSlots,
        selected        => [],
        fallbackUnrated => [],
        seenUrls        => {},
        triedSeeds      => {},
        latin1Retried   => {},
        skipStats       => {
            lines         => 0,
            dups          => 0,
            notInDb       => 0,
            genre         => 0,
            excluded      => 0,
            duration      => 0,
            repeatDays    => 0,
            unrated       => 0,
            unratedNoSlot => 0,
            ratingLow     => 0,
            cooldown      => 0,
        },
    };

    # Seed URLs must never be immediately re-added
    $state->{seenUrls}->{$_->url} = 1 for @$seedTracks;

    _fetchMusicIpMix($state);
}

sub _resolveTrackObject {
    my ($item) = @_;
    return undef unless defined $item;
    if (blessed($item) && $item->can('url')) {
        return $item;
    }
    if (!ref $item && length $item) {
        return eval { Slim::Schema->objectForUrl({ url => $item }) };
    }
    if (ref $item eq 'HASH' && $item->{url}) {
        return eval { Slim::Schema->objectForUrl({ url => $item->{url} }) };
    }
    return undef;
}

sub _collectSeedTracks {
    my ($client) = @_;
    my @seeds;
    my %seen;

    my $pushSeed = sub {
        my ($candidate) = @_;
        my $track = _resolveTrackObject($candidate);
        return unless $track && $track->can('url');
        my $url = $track->url;
        return unless defined $url && length $url;
        return if $seen{$url};
        $seen{$url} = 1;
        push @seeds, $track;
    };

    # Prefer current playing track (track() or song() during startup/transitions)
    $pushSeed->(eval { Slim::Player::Playlist::track($client) });
    $pushSeed->(eval { Slim::Player::Playlist::song($client) }) unless @seeds;

    # Include playlist items (handles both Track objects and raw URL strings)
    my $playlist = Slim::Player::Playlist::playList($client) || [];
    for my $item (reverse @$playlist) {
        $pushSeed->($item);
        last if scalar @seeds >= 8;
    }

    # Fallback to LMS DontStopTheMusic helper when queue only just started loading
    if (!@seeds && Slim::Utils::PluginManager->isEnabled('Slim::Plugin::DontStopTheMusic::Plugin')) {
        my $mixable = eval {
            Slim::Plugin::DontStopTheMusic::Plugin->getMixableProperties($client, 5);
        };
        if ($mixable && ref $mixable eq 'ARRAY') {
            for my $prop (@$mixable) {
                $pushSeed->($prop);
                last if scalar @seeds >= 8;
            }
        }
    }

    return \@seeds;
}

sub _fetchMusicIpMix {
    my ($state) = @_;
    my $client = $state->{client};

    if (scalar @{$state->{selected}} >= $state->{wanted}) {
        _finalizeSelection($state);
        return;
    }

    if ($state->{attempt} >= $state->{maxRetries}) {
        _finalizeSelection($state);
        return;
    }

    my $fallback = $prefs->get('fallbackBehavior') || 'retry_next_seed';
    my $seedCount = scalar @{$state->{seeds}};
    my $seedIdx = $fallback eq 'retry_next_seed'
        ? ($state->{attempt} % $seedCount)
        : 0;
    my $seedTrack = $state->{seeds}->[$seedIdx];
    my $seedUrl = $seedTrack->url;

    # Track how many times this exact seed was already queried (crucial for 1-track queues)
    my $seedRetry = $state->{triedSeeds}->{$seedUrl} || 0;
    $state->{triedSeeds}->{$seedUrl} = $seedRetry + 1;

    my $variety = defined $prefs->get('variety') ? $prefs->get('variety') : 0;
    my $sizeOverride = undef;
    my $rejectSizeOverride = undef;

    if ($fallback eq 'widen_variety') {
        $variety = $variety + ($state->{attempt} * 2);
        $variety = 9 if $variety > 9;
    }
    elsif ($seedRetry > 0) {
        # Same seed is being retried (e.g. only 1 track in queue): widen variety & relax rejectSize
        $variety = $variety + ($seedRetry * 2);
        $variety = 9 if $variety > 9;
        my $baseSize = $prefs->get('mixSize') || 50;
        $sizeOverride = $baseSize * 2;
        $sizeOverride = 100 if $sizeOverride < 100;
        $sizeOverride = 200 if $sizeOverride > 200;
        $rejectSizeOverride = 0;
    }

    $state->{attempt}++;

    my $mixUrl = _buildMusicIpMixUrl($seedTrack, $variety, $sizeOverride, $rejectSizeOverride, 0);
    my $timeout = $prefs->get('httpTimeoutSec') || 10;

    $log->info(sprintf(
        'Attempt %d/%d requesting MusicIP mix for seed "%s" (variety=%d): %s',
        $state->{attempt},
        $state->{maxRetries},
        ($seedTrack->title || $seedUrl),
        $variety,
        $mixUrl
    ));

    my $sendRequest;
    $sendRequest = sub {
        my ($url, $isLatin1) = @_;
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                my $response = shift;
                _handleMusicIpResponse($state, $seedTrack, $response->content);
            },
            sub {
                my ($httpObj, $error) = @_;
                # Some legacy MusicIP servers expect ISO-8859-1 instead of UTF-8 for accented filenames
                if (
                    !$isLatin1
                    && ($error || '') =~ /\b500\b/
                    && !$state->{latin1Retried}->{$seedUrl}
                ) {
                    my $rawPath = _translatePath(
                        _urlToFilePath($seedUrl),
                        $prefs->get('lmsPathPrefix'),
                        $prefs->get('musicipPathPrefix')
                    );
                    if ($rawPath =~ /[^\x00-\x7f]/) {
                        $state->{latin1Retried}->{$seedUrl} = 1;
                        my $latin1Url = _buildMusicIpMixUrl(
                            $seedTrack,
                            $variety,
                            $sizeOverride,
                            $rejectSizeOverride,
                            1
                        );
                        $log->info("Retrying MusicIP with ISO-8859-1 path encoding: $latin1Url");
                        $sendRequest->($latin1Url, 1);
                        return;
                    }
                }
                $log->error("MusicIP request failed: $error");
                _fetchMusicIpMix($state);
            },
            {
                timeout => $timeout,
            }
        );

        $http->get($url);
    };

    $sendRequest->($mixUrl, 0);
}

sub _encodeSongPath {
    my ($path, $useLatin1) = @_;
    return '' unless defined $path && length $path;

    # Normalize to Unicode characters regardless of whether input is UTF-8 bytes or Latin-1/wide chars
    my $chars = utf8::is_utf8($path)
        ? $path
        : eval { Encode::decode('UTF-8', $path, Encode::FB_CROAK) };
    $chars = $path unless defined $chars;

    if ($useLatin1) {
        my $latin1Bytes = eval { Encode::encode('iso-8859-1', $chars) };
        return uri_escape($latin1Bytes) if defined $latin1Bytes;
        return uri_escape($chars);
    }

    # Always emit single-encoded UTF-8 (never %C3%83%C2%A2)
    return uri_escape_utf8($chars);
}

sub _buildMusicIpMixUrl {
    my ($seedTrack, $variety, $sizeOverride, $rejectSizeOverride, $useLatin1) = @_;

    my $host       = $prefs->get('musicipHost') || '127.0.0.1';
    my $port       = $prefs->get('musicipPort') || 10002;
    my $size       = defined $sizeOverride ? $sizeOverride : ($prefs->get('mixSize') || 50);
    my $style      = defined $prefs->get('style') ? $prefs->get('style') : 140;
    my $mixGenre   = $prefs->get('mixGenre') ? 1 : 0;
    my $rejectSize = defined $rejectSizeOverride
        ? $rejectSizeOverride
        : (defined $prefs->get('rejectSize') ? $prefs->get('rejectSize') : 12);
    my $rejectType = $prefs->get('rejectType') || 'artist';

    my $lmsPath = _urlToFilePath($seedTrack->url);
    my $mipPath = _translatePath(
        $lmsPath,
        $prefs->get('lmsPathPrefix'),
        $prefs->get('musicipPathPrefix')
    );

    return sprintf(
        'http://%s:%d/api/mix?song=%s&size=%d&style=%d&variety=%d&mixgenre=%d&rejectsize=%d&rejecttype=%s&content=text',
        $host,
        $port,
        _encodeSongPath($mipPath, $useLatin1),
        $size,
        $style,
        $variety,
        $mixGenre,
        $rejectSize,
        uri_escape($rejectType)
    );
}

sub _handleMusicIpResponse {
    my ($state, $seedTrack, $body) = @_;
    my $client         = $state->{client};
    my $minRating      = $prefs->get('minRating');
    my $unratedMode    = $prefs->get('unratedMode') || 'exclude';
    my $repeatDays     = $prefs->get('trackRepeatDays') || 0;
    my $mixGenre       = $prefs->get('mixGenre');
    my $seedGenre      = $mixGenre ? ($seedTrack->genre ? $seedTrack->genre->name : '') : '';

    my $st = $state->{skipStats};
    my @lines = grep { defined $_ && $_ !~ /^\s*$/ } split(/\r?\n/, $body || '');
    $st->{lines} += scalar(@lines);
    $log->info('MusicIP returned ' . scalar(@lines) . ' candidate path(s).');

    my @eligibleRated;
    my @eligibleUnrated;

    for my $rawPath (@lines) {
        $rawPath =~ s/^\s+|\s+$//g;
        my $lmsPath = _translatePath(
            $rawPath,
            $prefs->get('musicipPathPrefix'),
            $prefs->get('lmsPathPrefix')
        );

        my $url = Slim::Utils::Misc::fileURLFromPath($lmsPath);
        if ($state->{seenUrls}->{$url}) {
            $st->{dups}++;
            next;
        }
        $state->{seenUrls}->{$url} = 1;

        my $track = Slim::Schema->objectForUrl({ url => $url });
        if (!$track) {
            $st->{notInDb}++;
            $log->debug("Skip (not in LMS DB): $lmsPath");
            next;
        }

        # Optional genre guard matching mixGenre behavior
        if ($mixGenre && $seedGenre) {
            my $candGenre = $track->genre ? $track->genre->name : '';
            if (lc($candGenre) ne lc($seedGenre)) {
                $st->{genre}++;
                $log->debug("Skip (genre mismatch $candGenre != $seedGenre): " . $track->title);
                next;
            }
        }

        # Exclusion list (genres, artists, folders/paths, title/album keywords, compilations)
        if (_isExcludedTrack($track, $lmsPath)) {
            $st->{excluded}++;
            next;
        }

        # Track duration filter (seconds, 0 = disabled)
        my $minDur = $prefs->get('minDurationSec') || 0;
        my $maxDur = $prefs->get('maxDurationSec') || 0;
        my $secs   = defined $track->secs ? $track->secs : 0;
        if ($minDur > 0 && $secs > 0 && $secs < $minDur) {
            $st->{duration}++;
            $log->debug(sprintf('Skip (too short %.0fs < %ds): %s', $secs, $minDur, $track->title));
            next;
        }
        if ($maxDur > 0 && $secs > $maxDur) {
            $st->{duration}++;
            $log->debug(sprintf('Skip (too long %.0fs > %ds): %s', $secs, $maxDur, $track->title));
            next;
        }

        # Repeat-days guard using tracks_persistent.lastPlayed (Unix epoch seconds)
        if ($repeatDays > 0) {
            my $lastPlayed = _getTrackLastPlayed($track);
            if (defined $lastPlayed && $lastPlayed > 0) {
                my $ageSeconds = time() - $lastPlayed;
                if ($ageSeconds < ($repeatDays * 86400)) {
                    $st->{repeatDays}++;
                    $log->debug(sprintf(
                        'Skip (played %.1f days ago < %d days): %s',
                        ($ageSeconds / 86400),
                        $repeatDays,
                        $track->title
                    ));
                    next;
                }
            }
        }

        # Strict rating check against configured minRating (LMS 0-100 scale, 0 = no minimum)
        my $rating = _getTrackRating($track);
        if (!defined $rating || $rating <= 0) {
            if ($unratedMode eq 'ratio') {
                push @eligibleUnrated, $track;
            }
            elsif ($unratedMode eq 'allow') {
                push @eligibleRated, $track;
            }
            else {
                $st->{unrated}++;
                $log->debug('Skip (unrated): ' . $track->title);
            }
            next;
        }
        elsif ($rating < $minRating) {
            $st->{ratingLow}++;
            $log->debug(sprintf('Skip (rating %d < %d): %s', $rating, $minRating, $track->title));
            next;
        }

        push @eligibleRated, $track;
    }

    # Record acoustic rank for unrated fallback candidates (never low-rated tracks)
    my $unratedCount = scalar @eligibleUnrated;
    my @unratedWithRank;
    for my $i (0 .. ($unratedCount - 1)) {
        my $acoustic = $unratedCount > 1 ? (100 - int(($i / $unratedCount) * 60)) : 100;
        push @unratedWithRank, {
            track    => $eligibleUnrated[$i],
            acoustic => $acoustic,
        };
    }

    # Optional hybrid re-ranking blending MusicIP rank with cached taste profile
    my $tasteSource = $prefs->get('tasteSource') || 'off';
    my $tasteWeight = $prefs->get('tasteWeight') || 0;
    if ($tasteSource ne 'off' && $tasteWeight > 0) {
        my $w = $tasteWeight > 100 ? 1 : ($tasteWeight / 100);
        my $sortByHybrid = sub {
            my ($listRef) = @_;
            my $total = scalar @$listRef;
            return unless $total > 1;
            my @scored;
            for my $i (0 .. ($total - 1)) {
                my $t = $listRef->[$i];
                my $acoustic = 100 - int(($i / $total) * 60);
                my $taste = _getArtistTasteScore($t->artistName || '');
                my $hybrid = ((1 - $w) * $acoustic) + ($w * $taste);
                push @scored, [ $hybrid, $t ];
            }
            @$listRef = map { $_->[1] } sort { $b->[0] <=> $a->[0] } @scored;
        };
        $sortByHybrid->(\@eligibleUnrated);
        $sortByHybrid->(\@eligibleRated);
    }

    # 1. Fill scheduled unrated ratio slots first
    my %pickedUnratedUrls;
    for my $track (@eligibleUnrated) {
        last if scalar @{$state->{selected}} >= $state->{wanted};
        last if $state->{unratedSlots} <= 0;
        if (_violatesCooldown($client, $track, $state->{selected})) {
            $st->{cooldown}++;
            next;
        }

        $log->info(sprintf(
            'Accepted unrated ratio track "%s" by %s',
            ($track->title || $track->url),
            ($track->artistName || 'Unknown')
        ));
        push @{$state->{selected}}, $track;
        $pickedUnratedUrls{$track->url} = 1;
        $state->{unratedSlots}--;
    }

    # Save unscheduled unrated MusicIP candidates as fallback (avoiding LMS Nummermix)
    if ($unratedMode eq 'ratio') {
        for my $entry (@unratedWithRank) {
            next if $pickedUnratedUrls{$entry->{track}->url};
            $st->{unratedNoSlot}++;
            push @{$state->{fallbackUnrated}}, $entry;
        }
    }

    # 2. Fill remaining slots with rated >= minRating tracks (safe fallback if no unrated found)
    for my $track (@eligibleRated) {
        last if scalar @{$state->{selected}} >= $state->{wanted};
        if (_violatesCooldown($client, $track, $state->{selected})) {
            $st->{cooldown}++;
            next;
        }

        my $rating = _getTrackRating($track);
        $log->info(sprintf(
            'Accepted track "%s" by %s (rating=%s)',
            ($track->title || $track->url),
            ($track->artistName || 'Unknown'),
            (defined $rating ? $rating : 'unrated')
        ));
        push @{$state->{selected}}, $track;
        if ($state->{unratedSlots} > 0) {
            $state->{unratedSlots}--;
        }
    }

    _fetchMusicIpMix($state);
}

sub _refreshTasteCacheIfNeeded {
    my $source = $prefs->get('tasteSource') || 'off';
    return if $source eq 'off';

    my $ttlHours = $prefs->get('tasteCacheHours') || 24;
    $ttlHours = 1 if $ttlHours < 1;
    my $ttlSec = int($ttlHours * 3600);
    my $range  = $prefs->get('tasteRange') || 'year';

    if ($source eq 'listenbrainz' || $source eq 'both') {
        my $lbUser = $prefs->get('listenbrainzUsername') || '';
        $lbUser =~ s/^\s+|\s+$//g;
        if (length $lbUser) {
            my $ck = "lb_artists_${lbUser}_${range}";
            if (!defined $cache->get($ck)) {
                my $lbRange = $range eq 'month' ? 'this_month' : ($range eq 'all_time' ? 'all_time' : 'this_year');
                my $url = sprintf(
                    'https://api.listenbrainz.org/1/stats/user/%s/artists?range=%s&count=100',
                    uri_escape_utf8($lbUser),
                    uri_escape_utf8($lbRange)
                );
                my $http = Slim::Networking::SimpleAsyncHTTP->new(
                    sub {
                        my $res = shift;
                        my $data = eval { from_json($res->content) };
                        return unless $data && ref $data->{payload} eq 'HASH' && ref $data->{payload}->{artists} eq 'ARRAY';
                        my %scores;
                        my $maxCount = 1;
                        for my $a (@{$data->{payload}->{artists}}) {
                            my $c = $a->{listen_count} || 0;
                            $maxCount = $c if $c > $maxCount;
                        }
                        for my $a (@{$data->{payload}->{artists}}) {
                            next unless $a->{artist_name};
                            my $norm = int((($a->{listen_count} || 0) / $maxCount) * 100);
                            $scores{lc($a->{artist_name})} = $norm if $norm > 0;
                        }
                        $cache->set($ck, \%scores, $ttlSec);
                        $log->info(sprintf('Cached %d ListenBrainz artists for %s', scalar(keys %scores), $lbUser));
                    },
                    sub {
                        my ($httpErr, $error) = @_;
                        $log->warn("ListenBrainz cache refresh failed: $error");
                    },
                    { timeout => 5 }
                );
                $http->get($url);
            }
        }
    }

    if ($source eq 'lastfm' || $source eq 'both') {
        my $lfmUser = $prefs->get('lastfmUsername') || '';
        my $lfmKey  = $prefs->get('lastfmApiKey') || '';
        $lfmUser =~ s/^\s+|\s+$//g;
        $lfmKey  =~ s/^\s+|\s+$//g;
        if (length $lfmUser && length $lfmKey) {
            my $ck = "lfm_artists_${lfmUser}_${range}";
            if (!defined $cache->get($ck)) {
                my $period = $range eq 'month' ? '1month' : ($range eq 'all_time' ? 'overall' : '12month');
                my $url = sprintf(
                    'https://ws.audioscrobbler.com/2.0/?method=user.gettopartists&user=%s&api_key=%s&period=%s&limit=100&format=json',
                    uri_escape_utf8($lfmUser),
                    uri_escape_utf8($lfmKey),
                    uri_escape_utf8($period)
                );
                my $http = Slim::Networking::SimpleAsyncHTTP->new(
                    sub {
                        my $res = shift;
                        my $data = eval { from_json($res->content) };
                        return unless $data && ref $data->{topartists} eq 'HASH' && ref $data->{topartists}->{artist} eq 'ARRAY';
                        my %scores;
                        my $maxCount = 1;
                        for my $a (@{$data->{topartists}->{artist}}) {
                            my $c = $a->{playcount} || 0;
                            $maxCount = $c if $c > $maxCount;
                        }
                        for my $a (@{$data->{topartists}->{artist}}) {
                            next unless $a->{name};
                            my $norm = int((($a->{playcount} || 0) / $maxCount) * 100);
                            $scores{lc($a->{name})} = $norm if $norm > 0;
                        }
                        $cache->set($ck, \%scores, $ttlSec);
                        $log->info(sprintf('Cached %d Last.fm artists for %s', scalar(keys %scores), $lfmUser));
                    },
                    sub {
                        my ($httpErr, $error) = @_;
                        $log->warn("Last.fm cache refresh failed: $error");
                    },
                    { timeout => 5 }
                );
                $http->get($url);
            }
        }
    }
}

sub _getArtistTasteScore {
    my ($artistName) = @_;
    return 0 unless defined $artistName && length $artistName;
    my $source = $prefs->get('tasteSource') || 'off';
    return 0 if $source eq 'off';

    my $range = $prefs->get('tasteRange') || 'year';
    my $keyName = lc($artistName);
    my $lbScore = 0;
    my $lfmScore = 0;

    if ($source eq 'listenbrainz' || $source eq 'both') {
        my $lbUser = $prefs->get('listenbrainzUsername') || '';
        $lbUser =~ s/^\s+|\s+$//g;
        if (length $lbUser) {
            my $map = $cache->get("lb_artists_${lbUser}_${range}");
            $lbScore = $map->{$keyName} || 0 if ref $map eq 'HASH';
        }
    }

    if ($source eq 'lastfm' || $source eq 'both') {
        my $lfmUser = $prefs->get('lastfmUsername') || '';
        $lfmUser =~ s/^\s+|\s+$//g;
        if (length $lfmUser) {
            my $map = $cache->get("lfm_artists_${lfmUser}_${range}");
            $lfmScore = $map->{$keyName} || 0 if ref $map eq 'HASH';
        }
    }

    return $lbScore if $source eq 'listenbrainz';
    return $lfmScore if $source eq 'lastfm';
    return int(($lbScore + $lfmScore) / 2) if $lbScore > 0 && $lfmScore > 0;
    return $lbScore > $lfmScore ? $lbScore : $lfmScore;
}

sub _parseList {
    my ($raw) = @_;
    return () unless defined $raw && $raw ne '';
    return grep { length $_ > 0 } map {
        my $s = lc($_);
        $s =~ s/^\s+|\s+$//g;
        $s;
    } split(/[,\n]+/, $raw);
}

sub _isExcludedTrack {
    my ($track, $lmsPath) = @_;

    my @genres = _parseList($prefs->get('excludedGenres'));
    if (@genres) {
        my $g = lc($track->genre ? $track->genre->name : '');
        for my $entry (@genres) {
            if ($g eq $entry || index($g, $entry) >= 0) {
                $log->debug("Skip (excluded genre '$entry'): " . $track->title);
                return 1;
            }
        }
    }

    my @artists = _parseList($prefs->get('excludedArtists'));
    if (@artists) {
        my $a = lc($track->artistName || '');
        for my $entry (@artists) {
            if ($a eq $entry || index($a, $entry) >= 0) {
                $log->debug("Skip (excluded artist '$entry'): " . $track->title);
                return 1;
            }
        }
    }

    my @paths = _parseList($prefs->get('excludedPathPatterns'));
    if (@paths) {
        my $p = lc($lmsPath || '');
        for my $entry (@paths) {
            if (index($p, $entry) >= 0) {
                $log->debug("Skip (excluded path '$entry'): " . $track->title);
                return 1;
            }
        }
    }

    my @keywords = _parseList($prefs->get('excludedTitleKeywords'));
    if (@keywords) {
        my $haystack = lc(($track->title || '') . ' ' . ($track->albumname || ''));
        for my $entry (@keywords) {
            if (index($haystack, $entry) >= 0) {
                $log->debug("Skip (excluded keyword '$entry'): " . $track->title);
                return 1;
            }
        }
    }

    if ($prefs->get('excludeCompilations')) {
        my $album = eval { $track->album };
        if ($album && eval { $album->compilation }) {
            $log->debug('Skip (compilation album): ' . $track->title);
            return 1;
        }
    }

    return 0;
}

sub _getTrackLastPlayed {
    my ($track) = @_;
    my $url = $track->url;

    # Primary: LMS tracks_persistent (persist.db)
    if (my $persistent = eval { $track->persistent }) {
        my $lp = eval { $persistent->lastplayed };
        return $lp if defined $lp && $lp > 0;
    }

    # Direct SQL fallback on tracks_persistent
    my $sqlLp = eval {
        my $dbh = Slim::Schema->dbh;
        my ($lp) = $dbh->selectrow_array(
            'SELECT lastPlayed FROM tracks_persistent WHERE url = ?',
            undef,
            $url
        );
        return $lp;
    };
    return $sqlLp if defined $sqlLp && $sqlLp > 0;

    return undef;
}

sub _getTrackRating {
    my ($track) = @_;
    my $source = $prefs->get('ratingSource') || 'lms_persistent';
    my $url    = $track->url;

    # Primary: LMS tracks_persistent (persist.db)
    if (my $persistent = eval { $track->persistent }) {
        my $r = eval { $persistent->rating };
        return $r if defined $r && $r > 0;
    }

    # Direct SQL fallback on tracks_persistent
    my $sqlRating = eval {
        my $dbh = Slim::Schema->dbh;
        my ($r) = $dbh->selectrow_array(
            'SELECT rating FROM tracks_persistent WHERE url = ?',
            undef,
            $url
        );
        return $r;
    };
    return $sqlRating if defined $sqlRating && $sqlRating > 0;

    # Optional RatingsLight fallback
    if ($source eq 'ratings_light' && Slim::Utils::PluginManager->isEnabled('Plugins::RatingsLight::Plugin')) {
        my $rl = eval {
            require Plugins::RatingsLight::Plugin;
            return Plugins::RatingsLight::Plugin::getRating($track);
        };
        return $rl if defined $rl && $rl > 0;
    }

    # Optional TrackStat fallback
    if ($source eq 'trackstat' && Slim::Utils::PluginManager->isEnabled('Plugins::TrackStat::Plugin')) {
        my $ts = eval {
            require Plugins::TrackStat::Plugin;
            return Plugins::TrackStat::Plugin::getRating($track);
        };
        return $ts if defined $ts && $ts > 0;
    }

    return undef;
}

sub _violatesCooldown {
    my ($client, $track, $pendingTracks) = @_;
    my $cid = $client->id;
    my $history = $clientHistory{$cid} || [];

    my @combined;
    my %seenInCombined;
    for my $h (@$history) {
        next unless $h && $h->{url};
        $seenInCombined{$h->{url}} = 1;
        push @combined, $h;
    }
    my $playlist = Slim::Player::Playlist::playList($client) || [];
    for my $rawItem (@$playlist) {
        my $item = _resolveTrackObject($rawItem);
        next unless $item && $item->can('url');
        my $u = $item->url;
        next if !$u || $seenInCombined{$u};
        $seenInCombined{$u} = 1;
        push @combined, {
            url    => $u,
            artist => lc($item->artistName || ''),
            album  => lc($item->albumname  || ''),
        };
    }
    for my $p (@$pendingTracks) {
        my $u = $p->url;
        next if !$u || $seenInCombined{$u};
        $seenInCombined{$u} = 1;
        push @combined, {
            url    => $u,
            artist => lc($p->artistName || ''),
            album  => lc($p->albumname  || ''),
        };
    }

    my $trackCd  = $prefs->get('trackCooldown')  || 0;
    my $artistCd = $prefs->get('artistCooldown') || 0;
    my $albumCd  = $prefs->get('albumCooldown')  || 0;

    my $candUrl    = $track->url;
    my $candArtist = lc($track->artistName || '');
    my $candAlbum  = lc($track->albumname  || '');

    if ($trackCd > 0) {
        my $start = @combined > $trackCd ? @combined - $trackCd : 0;
        for my $i ($start .. $#combined) {
            return 1 if $combined[$i]->{url} eq $candUrl;
        }
    }

    if ($artistCd > 0 && $candArtist) {
        my $start = @combined > $artistCd ? @combined - $artistCd : 0;
        for my $i ($start .. $#combined) {
            return 1 if $combined[$i]->{artist} && $combined[$i]->{artist} eq $candArtist;
        }
    }

    if ($albumCd > 0 && $candAlbum) {
        my $start = @combined > $albumCd ? @combined - $albumCd : 0;
        for my $i ($start .. $#combined) {
            return 1 if $combined[$i]->{album} && $combined[$i]->{album} eq $candAlbum;
        }
    }

    return 0;
}

sub _finalizeSelection {
    my ($state) = @_;
    my $client = $state->{client};
    my $cid    = $client->id;
    my $st     = $state->{skipStats};
    my $unratedMode = $prefs->get('unratedMode') || 'exclude';
    my $fallback    = $prefs->get('fallbackBehavior') || 'retry_next_seed';

    # Ratio fallback: prefer unrated MusicIP matches over LMS Nummermix when no rated tracks remain
    # Low-rated tracks (< minRating) are NEVER added. Next DSTM trigger retries the normal ratio.
    if (
        $unratedMode eq 'ratio'
        && $fallback ne 'stop_strict'
        && scalar @{$state->{selected}} < $state->{wanted}
        && scalar @{$state->{fallbackUnrated}}
    ) {
        my $tasteSource = $prefs->get('tasteSource') || 'off';
        my $tasteWeight = $prefs->get('tasteWeight') || 0;
        my $boostPct = $tasteWeight + 25;
        $boostPct = 100 if $boostPct > 100;
        my $wBoost = $boostPct / 100;

        my @rankedFallback;
        for my $entry (@{$state->{fallbackUnrated}}) {
            my $track = $entry->{track};
            my $acoustic = $entry->{acoustic} || 50;
            my $taste = $tasteSource ne 'off' ? _getArtistTasteScore($track->artistName || '') : 0;
            # Soft boost only when artist has a taste score, keeping MusicIP order for unknown artists
            my $score = $taste > 0
                ? (((1 - $wBoost) * $acoustic) + ($wBoost * $taste))
                : $acoustic;
            push @rankedFallback, {
                track    => $track,
                acoustic => $acoustic,
                taste    => $taste,
                score    => $score,
            };
        }

        @rankedFallback = sort { $b->{score} <=> $a->{score} } @rankedFallback;

        my %alreadySelected = map { $_->url => 1 } @{$state->{selected}};
        for my $cand (@rankedFallback) {
            last if scalar @{$state->{selected}} >= $state->{wanted};
            my $track = $cand->{track};
            next if $alreadySelected{$track->url};
            if (_violatesCooldown($client, $track, $state->{selected})) {
                $st->{cooldown}++;
                next;
            }
            $log->info(sprintf(
                'Accepted unrated MusicIP fallback track "%s" by %s (acoustic=%d, taste=%d, score=%.1f) to avoid Nummermix',
                ($track->title || $track->url),
                ($track->artistName || 'Unknown'),
                $cand->{acoustic},
                $cand->{taste},
                $cand->{score}
            ));
            push @{$state->{selected}}, $track;
            $alreadySelected{$track->url} = 1;
        }
    }

    if (!scalar @{$state->{selected}}) {
        $log->warn(sprintf(
            'OmniFlow found 0/%d tracks after %d attempt(s) (minRating=%d, seeds=%d, lines=%d, dups=%d, notInDb=%d, genre=%d, excluded=%d, duration=%d, repeatDays=%d, unrated=%d, unratedNoSlot=%d, ratingLow=%d, cooldown=%d). LMS may fall back to Song Mix (Nummermix).',
            $state->{wanted},
            $state->{attempt},
            $prefs->get('minRating'),
            scalar @{$state->{seeds}},
            $st->{lines},
            $st->{dups},
            $st->{notInDb},
            $st->{genre},
            $st->{excluded},
            $st->{duration},
            $st->{repeatDays},
            $st->{unrated},
            $st->{unratedNoSlot},
            $st->{ratingLow},
            $st->{cooldown}
        ));
    }
    elsif (scalar @{$state->{selected}} < $state->{wanted}) {
        $log->info(sprintf(
            'DSTM finished after %d attempt(s) with %d/%d tracks (minRating=%d, no low-rated fallback).',
            $state->{attempt},
            scalar @{$state->{selected}},
            $state->{wanted},
            $prefs->get('minRating')
        ));
    }

    my @urls;
    $clientHistory{$cid} ||= [];
    for my $track (@{$state->{selected}}) {
        push @urls, $track->url;
        push @{$clientHistory{$cid}}, {
            url    => $track->url,
            artist => lc($track->artistName || ''),
            album  => lc($track->albumname  || ''),
        };
    }

    $clientAddedCount{$cid} = ($clientAddedCount{$cid} || 0) + scalar(@urls);

    # Trim ring buffer
    my $maxKeep = 100;
    if (@{$clientHistory{$cid}} > $maxKeep) {
        splice @{$clientHistory{$cid}}, 0, @{$clientHistory{$cid}} - $maxKeep;
    }

    $state->{cb}->($client, \@urls);
}

sub _urlToFilePath {
    my ($url) = @_;
    return '' unless defined $url && length $url;
    if ($url =~ m{^file://}) {
        my $resolved = eval { Slim::Utils::Misc::pathFromFileURL($url) };
        return $resolved if defined $resolved && length $resolved;
    }
    my $path = $url;
    $path =~ s{^file://}{};
    $path = uri_unescape($path);
    return $path;
}

sub _translatePath {
    my ($path, $fromPrefix, $toPrefix) = @_;
    return $path unless defined $fromPrefix && $fromPrefix ne '' && defined $toPrefix && $toPrefix ne '';

    if (index($path, $fromPrefix) == 0) {
        my $rest = substr($path, length($fromPrefix));
        if ($toPrefix =~ m{\\} && $toPrefix !~ m{/}) {
            $rest =~ s{/}{\\}g;
        }
        else {
            $rest =~ s{\\}{/}g;
        }
        return $toPrefix . $rest;
    }
    return $path;
}

1;
