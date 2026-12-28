package Plugins::OmniFlow::Plugin;

# OmniFlow
# Lyrion Music Server (LMS) DSTM plugin supporting MusicIP and Bliss Mixer mix sources.
# Filters candidates against the configured minimum persistent track rating (0-100, 0 = no minimum),
# optional LMS Library Views (Virtual Libraries), and multiple per-player Mix Profiles.

use strict;
use warnings;
use base qw(Slim::Plugin::Base);

our $VERSION = '1.4.0';

use Encode ();
use Scalar::Util qw(blessed refaddr weaken);
use Time::HiRes qw(gettimeofday tv_interval);
use URI::Escape qw(uri_escape uri_escape_utf8 uri_unescape);
use JSON::XS::VersionOneAndTwo;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Player::Playlist;
use Slim::Schema;
use Slim::Utils::Cache;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Strings;
use Slim::Utils::Timers;

if (main::WEBUI) {
    require Plugins::OmniFlow::Settings;
    require Plugins::OmniFlow::GeneralSettings;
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
# Per-client offset subtracted from clientAddedCount for exploration phase (resets on profile switch, skips seedOverride rounds)
my %clientExplorationOffset;
# Cache of LMS genres table keyed by dbh refaddr with weakref guard
my %EXPL_GENRE_CACHE;
# Per-client ring buffer of recent live DSTM selection rounds (max 10 rounds per player)
my %clientLiveFeed;
my %clientLiveFeedLastAccess;
my $liveFeedAccessSeq = 0;
my $MAX_LIVE_FEED_CLIENTS = 32;
my $MAX_EXCLUDED_TRACKS = 500;
my $MAX_EXCLUDED_TOKENS = 500;
# Dynamic per-profile DSTM handler tokens currently registered with LMS
my @registeredProfileTokens;
# Deduplicate concurrent background taste-cache refreshes
my %tasteFetchInFlight;
# Deduplicate concurrent background global popularity cache refreshes
my %popularityFetchInFlight;
my $lastfmBadKey = '';
my @deezerPopQueue;
my %deezerPopInFlight;
my $deezerPopTimerActive = 0;
my $deezerPopRequestActive = 0;
my $deezerPopBackoffUntil = 0;
my $DEEZER_MIN_INTERVAL_SEC = 0.4;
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
# Active & recent dry-run profile test jobs (reusable by future daily playlist maker)
my %profileTestJobs;
# Active DSTM mix states holding watchdog/poll timers so shutdown & exceptions clean up deterministically
my %activeStates;
my $profileTestSeq = 0;

sub initPlugin {
    my $class = shift;

    $prefs->init({
        musicipHost          => '127.0.0.1',
        musicipPort          => 10002,
        blissHost            => '127.0.0.1',
        blissPort            => 12000,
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
        excludedTracks        => '',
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
        rejectType        => 'tracks',
        artistCooldown    => 6,
        albumCooldown     => 4,
        trackCooldown     => 20,
        genreCooldown     => 0,
        journeyMode       => 'off',
        driftStrength     => 40,
        seedJumpInterval  => 5,
        genreJourney      => '',
        genreJourneySteps => 3,
        genreFamilies     => 1,
        maxRetries        => 3,
        fallbackBehavior  => 'retry_next_seed',
        musicipPathPrefix    => '/mnt/music',
        lmsPathPrefix        => '/music',
        debugLogging         => 1,
        tasteSource          => 'off',
        tasteWeight          => 25,
        tasteCacheHours      => 24,
        popularityCacheDays  => 30,
        yearCacheDays        => 90,
        tasteRange           => 'year',
        tasteLevel           => 'artist',
        listenbrainzUsername => '',
        lastfmUsername       => '',
        lastfmApiKey         => '',
        libraryViewMode      => 'all',
        libraryViewId        => '',
        defaultProfileId     => 'default',
        profilesJson         => '[{"id":"default","name":"Default Flow","mixSource":"musicip","minRating":60,"unratedMode":"exclude","unratedRatioCount":1,"unratedRatioInterval":10,"trackRepeatDays":7,"dedupeSongVersions":false,"excludedGenres":"","excludedArtists":"","excludedPathPatterns":"","excludedTitleKeywords":"","excludedTracks":"","excludeCompilations":false,"minDurationSec":90,"maxDurationSec":720,"minYear":0,"maxYear":0,"unknownYearMode":"allow","yearSource":"tag_then_musicbrainz","mixSize":50,"tracksToAdd":2,"style":140,"variety":3,"mixGenre":false,"rejectSize":12,"rejectType":"tracks","artistCooldown":6,"albumCooldown":4,"trackCooldown":20,"genreCooldown":0,"journeyMode":"off","driftStrength":40,"seedJumpInterval":5,"genreJourney":"","genreJourneySteps":3,"genreFamilies":true,"maxRetries":3,"fallbackBehavior":"retry_next_seed","tasteSource":"off","tasteWeight":25,"tasteRange":"year","tasteLevel":"artist","popularityMode":"off","popularityStrictness":"normal","popularitySource":"auto","libraryViewMode":"all","libraryViewId":""},{"id":"focus","name":"Focus","minRating":70,"unratedMode":"exclude","unratedRatioCount":1,"unratedRatioInterval":10,"trackRepeatDays":14,"excludedGenres":"","excludedArtists":"","excludedPathPatterns":"","excludedTitleKeywords":"demo, live, interlude, soundcheck","excludeCompilations":true,"minDurationSec":180,"maxDurationSec":600,"mixSize":60,"tracksToAdd":2,"style":170,"variety":2,"mixGenre":true,"rejectSize":14,"rejectType":"tracks","artistCooldown":8,"albumCooldown":5,"trackCooldown":25,"maxRetries":3,"fallbackBehavior":"retry_next_seed","tasteSource":"off","tasteWeight":20,"tasteRange":"year","libraryViewMode":"all","libraryViewId":"","mixSource":"musicip","dedupeSongVersions":false,"popularityMode":"off","popularityStrictness":"normal","popularitySource":"auto","minYear":0,"maxYear":0,"unknownYearMode":"allow","yearSource":"tag_then_musicbrainz","tasteLevel":"artist"},{"id":"discovery","name":"Discovery","minRating":60,"unratedMode":"ratio","unratedRatioCount":1,"unratedRatioInterval":4,"trackRepeatDays":7,"excludedGenres":"","excludedArtists":"","excludedPathPatterns":"","excludedTitleKeywords":"","excludeCompilations":false,"minDurationSec":90,"maxDurationSec":720,"mixSize":80,"tracksToAdd":2,"style":110,"variety":5,"mixGenre":false,"rejectSize":10,"rejectType":"tracks","artistCooldown":6,"albumCooldown":4,"trackCooldown":20,"maxRetries":3,"fallbackBehavior":"widen_variety","tasteSource":"off","tasteWeight":30,"tasteRange":"month","libraryViewMode":"all","libraryViewId":"","mixSource":"musicip","dedupeSongVersions":false,"popularityMode":"off","popularityStrictness":"normal","popularitySource":"auto","minYear":0,"maxYear":0,"unknownYearMode":"allow","yearSource":"tag_then_musicbrainz","tasteLevel":"artist"}]',
    });

    if (main::WEBUI) {
        Plugins::OmniFlow::Settings->new;
        Plugins::OmniFlow::GeneralSettings->new;
        eval {
            my $registerPage = sub {
                my ($rx, $fn) = @_;
                if (Slim::Web::Pages->can('addPageFunction')) {
                    Slim::Web::Pages->addPageFunction($rx, $fn);
                }
                elsif (Slim::Web::HTTP->can('addPageFunction')) {
                    Slim::Web::HTTP::addPageFunction($rx, $fn);
                }
            };
            $registerPage->(qr{^plugins/OmniFlow/test/start\.json$},     \&_handleWebTestStart);
            $registerPage->(qr{^plugins/OmniFlow/test/status\.json$},    \&_handleWebTestStatus);
            $registerPage->(qr{^plugins/OmniFlow/test/mutate\.json$},    \&_handleWebTestMutate);
            $registerPage->(qr{^plugins/OmniFlow/test/play\.json$},      \&_handleWebTestPlay);
            $registerPage->(qr{^plugins/OmniFlow/live\.html$},             \&_handleWebLivePage);
            $registerPage->(qr{^plugins/OmniFlow/live/feed\.json$},      \&_handleWebLiveFeed);
            $registerPage->(qr{^plugins/OmniFlow/live/replace\.json$},   \&_handleWebLiveReplace);
            $registerPage->(qr{^plugins/OmniFlow/live/mixfromhere\.json$}, \&_handleWebLiveMixFromHere);
            $registerPage->(qr{^plugins/OmniFlow/profile/exclude\.json$}, \&_handleWebProfileExclude);
            $registerPage->(qr{^plugins/OmniFlow/profile/switch\.json$},  \&_handleWebProfileSwitch);
            $registerPage->(qr{^plugins/OmniFlow/backup/export\.json$}, \&_handleWebBackupExport);
            $registerPage->(qr{^plugins/OmniFlow/backup/import\.json$}, \&_handleWebBackupImport);
            if (Slim::Web::Pages->can('addPageLinks')) {
                Slim::Web::Pages->addPageLinks('plugins', { 'PLUGIN_OMNIFLOW_LIVE_MENU' => 'plugins/OmniFlow/live.html' });
                Slim::Web::Pages->addPageLinks('icons',   { 'PLUGIN_OMNIFLOW_LIVE_MENU' => 'plugins/OmniFlow/html/images/icon.svg' });
            }
            if (Slim::Web::HTTP::CSRF->can('protectURI')) {
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/test/start.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/test/status.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/test/mutate.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/test/play.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/live/feed.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/live/replace.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/live/mixfromhere.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/profile/exclude.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/profile/switch.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/backup/export.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/backup/import.json");
            }
            if (Slim::Web::HTTP::CSRF->can('protectCommand')) {
                Slim::Web::HTTP::CSRF->protectCommand(['omniflow']);
            }
        };
        if ($@) {
            $log->error('Error registering web UI routes / CSRF guards: ' . $@);
        }
    }

    $class->SUPER::initPlugin(@_);

    _registerQuickControlMenus($class);

    _applyLogLevel(1);

    if (Slim::Utils::PluginManager->isEnabled('Slim::Plugin::DontStopTheMusic::Plugin')) {
        require Slim::Plugin::DontStopTheMusic::Plugin;
        Slim::Plugin::DontStopTheMusic::Plugin->registerHandler(
            'PLUGIN_OMNIFLOW_DSTM',
            \&dontStopTheMusic
        );
        _registerProfileHandlers();
        _reconcileClientProfiles();
        $log->info('Registered DSTM handler: PLUGIN_OMNIFLOW_DSTM (minRating=' . $prefs->get('minRating') . ')');
    }
    else {
        $log->warn('DontStopTheMusic plugin is not enabled; OmniFlow handler not registered.');
    }

    _refreshTasteCacheForAllProfiles();
    _refreshPopularityCacheForAllProfiles();
}

# Note: LMS calls shutdownPlugin on server/scanner shutdown rather than runtime enable=0 transitions.
sub shutdownPlugin {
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
    $lastfmBadKey             = '';
    %clientLiveFeed           = ();
    %clientLiveFeedLastAccess = ();
    $liveFeedAccessSeq        = 0;
    %clientExplorationOffset  = ();
    %EXPL_GENRE_CACHE         = ();
    for my $st (values %activeStates) {
        _clearStateTimers($st);
    }
    %activeStates = ();
    for my $job (values %profileTestJobs) {
        next unless ref $job eq 'HASH' && $job->{watchdogSub};
        eval { Slim::Utils::Timers::killTimers($job, $job->{watchdogSub}) };
        undef $job->{watchdogSub};
    }
}

sub _registerStateTimer {
    my ($state, $target, $sub) = @_;
    return unless $state && ref $state eq 'HASH' && $sub;
    $state->{_timers} ||= [];
    my $exists = grep { $_->[0] == $target && $_->[1] == $sub } @{$state->{_timers}};
    push @{$state->{_timers}}, [ $target, $sub ] unless $exists;
    $activeStates{"$state"} = $state;
}

sub _unregisterStateTimer {
    my ($state, $target, $sub) = @_;
    return unless $sub;
    eval { Slim::Utils::Timers::killTimers($target, $sub) };
    return unless $state && ref $state eq 'HASH' && ref $state->{_timers} eq 'ARRAY';
    @{$state->{_timers}} = grep { !($_->[0] == $target && $_->[1] == $sub) } @{$state->{_timers}};
    delete $activeStates{"$state"} unless @{$state->{_timers}};
}

sub _clearStateTimers {
    my ($state) = @_;
    return unless $state && ref $state eq 'HASH';
    if (ref $state->{_timers} eq 'ARRAY') {
        for my $entry (@{$state->{_timers}}) {
            next unless ref $entry eq 'ARRAY' && $entry->[1];
            eval { Slim::Utils::Timers::killTimers($entry->[0], $entry->[1]) };
        }
        @{$state->{_timers}} = ();
    }
    delete $activeStates{"$state"};
}

sub _activeStateCount {
    return scalar keys %activeStates;
}

sub _redactSecrets {
    my ($text) = @_;
    return '' unless defined $text;
    my $out = "$text";
    $out =~ s/([?&;]?(?:api_key|token|password|sig)=)([^&\s]+)/${1}[REDACTED]/gi;
    return $out;
}

sub onSettingsSaved {
    $lastfmBadKey = '';
    _applyLogLevel();
    _registerProfileHandlers();
    _reconcileClientProfiles();
    _refreshTasteCacheForAllProfiles();
    _refreshPopularityCacheForAllProfiles();
}

my $lastConfiguredDebugLevel;

sub _applyLogLevel {
    my ($isInit) = @_;
    my $wantDebug = $prefs->get('debugLogging') ? 1 : 0;

    if ($wantDebug) {
        $lastConfiguredDebugLevel = 'DEBUG';
        eval {
            if (Slim::Utils::Log->can('setLogLevelForCategory')) {
                Slim::Utils::Log->setLogLevelForCategory('plugin.omniflow', 'DEBUG');
            }
            my $logger = Slim::Utils::Log::logger('plugin.omniflow') || $log;
            if ($logger && $logger->can('level')) {
                $logger->level('DEBUG');
            }
        };
        return;
    }

    # Only force INFO when debugLogging explicitly transitions from 1 -> 0;
    # on init or unchanged saves, preserve CLI/UI --debug plugin.omniflow overrides.
    if (!$isInit && defined $lastConfiguredDebugLevel && $lastConfiguredDebugLevel eq 'DEBUG') {
        $lastConfiguredDebugLevel = 'INFO';
        eval {
            if (Slim::Utils::Log->can('setLogLevelForCategory')) {
                Slim::Utils::Log->setLogLevelForCategory('plugin.omniflow', 'INFO');
            }
            my $logger = Slim::Utils::Log::logger('plugin.omniflow') || $log;
            if ($logger && $logger->can('level')) {
                $logger->level('INFO');
            }
        };
    }
    elsif (!defined $lastConfiguredDebugLevel) {
        $lastConfiguredDebugLevel = 'INFO';
    }
}

# Wrap async callbacks so unexpected exceptions cannot strand DSTM's active flag or leak timers
sub _runGuarded {
    my ($state, $label, $code) = @_;
    my $ok = eval {
        $code->();
        return 1;
    };
    if (!$ok) {
        my $err = _redactSecrets($@ || 'unknown error');
        $log->error("Unhandled error in $label (resetting DSTM active flag via empty callback): $err");
        if ($state && ref $state eq 'HASH') {
            _clearStateTimers($state);
            if (!$state->{finalized}) {
                $state->{finalized} = 1;
                if ($state->{cb} && $state->{client}) {
                    eval { $state->{cb}->($state->{client}, []) };
                }
            }
        }
    }
    return $ok;
}

sub _normalizeRejectType {
    my ($raw) = @_;
    my $val = lc(defined $raw ? $raw : '');
    return $val if $val eq 'tracks' || $val eq 'min' || $val eq 'mbytes';
    return 'tracks';
}

sub _sanitizeProfileId {
    my ($raw) = @_;
    $raw = '' unless defined $raw;
    $raw = lc($raw);
    $raw =~ s/[^a-z0-9]+/_/g;
    $raw =~ s/^_+|_+$//g;
    return length($raw) ? $raw : 'profile';
}

sub _buildLegacyProfile {
    return {
        id                   => 'default',
        name                 => 'Default Flow',
        mixSource            => 'musicip',
        minRating            => defined $prefs->get('minRating') ? $prefs->get('minRating') : 60,
        unratedMode          => $prefs->get('unratedMode') || 'exclude',
        unratedRatioCount    => defined $prefs->get('unratedRatioCount') ? $prefs->get('unratedRatioCount') : 1,
        unratedRatioInterval => $prefs->get('unratedRatioInterval') || 10,
        trackRepeatDays      => $prefs->get('trackRepeatDays') || 0,
        dedupeSongVersions   => 0,
        excludedGenres       => $prefs->get('excludedGenres') || '',
        excludedArtists      => $prefs->get('excludedArtists') || '',
        excludedPathPatterns => $prefs->get('excludedPathPatterns') || '',
        excludedTitleKeywords => $prefs->get('excludedTitleKeywords') || '',
        excludedTracks       => $prefs->get('excludedTracks') || '',
        excludeCompilations  => $prefs->get('excludeCompilations') ? 1 : 0,
        minDurationSec       => $prefs->get('minDurationSec') || 0,
        maxDurationSec       => $prefs->get('maxDurationSec') || 0,
        minYear              => 0,
        maxYear              => 0,
        unknownYearMode      => 'allow',
        yearSource           => 'tag_then_musicbrainz',
        mixSize              => $prefs->get('mixSize') || 50,
        tracksToAdd          => $prefs->get('tracksToAdd') || 2,
        style                => defined $prefs->get('style') ? $prefs->get('style') : 140,
        variety              => defined $prefs->get('variety') ? $prefs->get('variety') : 3,
        mixGenre             => $prefs->get('mixGenre') ? 1 : 0,
        rejectSize           => defined $prefs->get('rejectSize') ? $prefs->get('rejectSize') : 12,
        rejectType           => _normalizeRejectType($prefs->get('rejectType')),
        artistCooldown       => $prefs->get('artistCooldown') || 0,
        albumCooldown        => $prefs->get('albumCooldown') || 0,
        trackCooldown        => $prefs->get('trackCooldown') || 0,
        genreCooldown        => $prefs->get('genreCooldown') || 0,
        journeyMode          => $prefs->get('journeyMode') || 'off',
        driftStrength        => defined $prefs->get('driftStrength') ? $prefs->get('driftStrength') : 40,
        seedJumpInterval     => defined $prefs->get('seedJumpInterval') ? $prefs->get('seedJumpInterval') : 5,
        genreJourney         => $prefs->get('genreJourney') || '',
        genreJourneySteps    => defined $prefs->get('genreJourneySteps') ? $prefs->get('genreJourneySteps') : 3,
        genreFamilies        => defined $prefs->get('genreFamilies') ? ($prefs->get('genreFamilies') ? 1 : 0) : 1,
        maxRetries           => $prefs->get('maxRetries') || 3,
        fallbackBehavior     => $prefs->get('fallbackBehavior') || 'retry_next_seed',
        tasteSource          => $prefs->get('tasteSource') || 'off',
        tasteWeight          => $prefs->get('tasteWeight') || 0,
        tasteRange           => $prefs->get('tasteRange') || 'year',
        tasteLevel           => $prefs->get('tasteLevel') || 'artist',
        popularityMode       => 'off',
        popularityStrictness => 'normal',
        popularitySource     => 'auto',
        libraryViewMode      => $prefs->get('libraryViewMode') || 'all',
        libraryViewId        => $prefs->get('libraryViewId') || '',
    };
}

my %loggedProfileClamps;

sub _sanitizeProfile {
    my ($item, $forcedId) = @_;
    my $base = _buildLegacyProfile();
    return $base unless $item && ref $item eq 'HASH';
    my $id = defined $forcedId ? $forcedId : _sanitizeProfileId($item->{id} || $item->{name} || 'profile');
    # Derive allowed key whitelist directly from _buildLegacyProfile() so new fields never get dropped silently.
    my %merged = %$base;
    for my $k (keys %$base) {
        $merged{$k} = $item->{$k} if exists $item->{$k};
    }
    $merged{id} = $id;
    $merged{name} = $id unless defined $merged{name} && length $merged{name};
    $merged{mixSource}  = ($merged{mixSource} && $merged{mixSource} eq 'bliss') ? 'bliss' : 'musicip';
    $merged{rejectType} = _normalizeRejectType($merged{rejectType});
    my %bounds = (
        minRating            => [0, 100],
        unratedRatioCount    => [1, 100],
        unratedRatioInterval => [1, 100],
        trackRepeatDays      => [0, 365],
        minDurationSec       => [0, 3600],
        maxDurationSec       => [0, 7200],
        mixSize              => [1, 200],
        tracksToAdd          => [1, 20],
        style                => [0, 200],
        variety              => [0, 9],
        rejectSize           => [0, 50],
        artistCooldown       => [0, 100],
        albumCooldown        => [0, 100],
        trackCooldown        => [0, 200],
        genreCooldown        => [0, 50],
        driftStrength        => [1, 100],
        seedJumpInterval     => [2, 50],
        genreJourneySteps    => [1, 20],
        maxRetries           => [1, 8],
        tasteWeight          => [0, 100],
    );
    for my $numKey (qw(minRating unratedRatioCount unratedRatioInterval trackRepeatDays minDurationSec maxDurationSec minYear maxYear mixSize tracksToAdd style variety rejectSize artistCooldown albumCooldown trackCooldown genreCooldown driftStrength seedJumpInterval genreJourneySteps maxRetries tasteWeight)) {
        my $v = $merged{$numKey};
        my $hadNumeric = (defined $v && $v =~ /^-?\d+(?:\.\d+)?$/) ? 1 : 0;
        my $rawInt = $hadNumeric ? int($v) : ($base->{$numKey} || 0);
        $merged{$numKey} = $rawInt;
        if (my $range = $bounds{$numKey}) {
            $merged{$numKey} = $range->[0] if $merged{$numKey} < $range->[0];
            $merged{$numKey} = $range->[1] if $merged{$numKey} > $range->[1];
            if ($hadNumeric && $merged{$numKey} != $rawInt) {
                my $clampKey = "$id:$numKey:$rawInt->$merged{$numKey}";
                if (!$loggedProfileClamps{$clampKey}) {
                    $loggedProfileClamps{$clampKey} = 1;
                    $log->info(sprintf(
                        "Clamped profile '%s' field %s from %d to %d (allowed %d..%d).",
                        $id, $numKey, $rawInt, $merged{$numKey}, $range->[0], $range->[1]
                    ));
                }
            }
        }
    }
    for my $yrKey (qw(minYear maxYear)) {
        if ($merged{$yrKey} <= 0) {
            $merged{$yrKey} = 0;
        }
        elsif ($merged{$yrKey} < 1900) {
            $merged{$yrKey} = 1900;
        }
        elsif ($merged{$yrKey} > 2100) {
            $merged{$yrKey} = 2100;
        }
    }
    for my $boolKey (qw(dedupeSongVersions excludeCompilations mixGenre genreFamilies)) {
        $merged{$boolKey} = $merged{$boolKey} ? 1 : 0;
    }
    for my $strKey (qw(excludedGenres excludedArtists excludedPathPatterns excludedTitleKeywords excludedTracks fallbackBehavior tasteSource tasteRange tasteLevel popularityMode popularityStrictness popularitySource unknownYearMode yearSource libraryViewMode libraryViewId unratedMode journeyMode genreJourney)) {
        $merged{$strKey} = defined $merged{$strKey} ? "$merged{$strKey}" : ($base->{$strKey} || '');
    }
    $merged{genreJourney} = substr($merged{genreJourney}, 0, 500) if length($merged{genreJourney}) > 500;
    $merged{tasteLevel} = 'artist' unless $merged{tasteLevel} =~ /^(?:artist|track|both)$/;
    $merged{popularityMode} = 'off' unless $merged{popularityMode} =~ /^(?:off|prefer|only)$/;
    $merged{popularityStrictness} = 'normal' unless $merged{popularityStrictness} =~ /^(?:relaxed|normal|strict)$/;
    $merged{popularitySource} = 'auto' unless $merged{popularitySource} =~ /^(?:auto|deezer|lastfm|listenbrainz|both)$/;
    $merged{unknownYearMode} = 'allow' unless $merged{unknownYearMode} =~ /^(?:allow|exclude)$/;
    $merged{yearSource} = 'tag_then_musicbrainz' unless $merged{yearSource} =~ /^(?:tag|tag_then_musicbrainz|musicbrainz_first)$/;
    $merged{journeyMode} = 'off' unless $merged{journeyMode} =~ /^(?:off|drift|seed_jump|genre_journey)$/;
    return \%merged;
}

sub _getProfiles {
    my $raw = $prefs->get('profilesJson');
    my $decoded;
    if (defined $raw && length $raw) {
        $decoded = eval { from_json($raw) };
    }
    if (!$decoded || ref $decoded ne 'ARRAY' || !@$decoded) {
        return [ _buildLegacyProfile() ];
    }

    my @profiles;
    my %seen;
    for my $item (@$decoded) {
        next unless ref $item eq 'HASH';
        my $id = _sanitizeProfileId($item->{id} || $item->{name} || 'profile');
        next if $seen{$id};
        $seen{$id} = 1;
        push @profiles, _sanitizeProfile($item, $id);
    }

    return @profiles ? \@profiles : [ _buildLegacyProfile() ];
}

sub getProfilesJsonForSettings {
    return to_json(_getProfiles());
}

sub _getEffectiveProfile {
    my ($client, $profileIdOverride) = @_;
    my $profiles = _getProfiles();
    my $targetId = defined $profileIdOverride && length $profileIdOverride
        ? _sanitizeProfileId($profileIdOverride)
        : _sanitizeProfileId($prefs->get('defaultProfileId') || '');

    if (length $targetId) {
        for my $p (@$profiles) {
            return $p if $p->{id} eq $targetId;
        }
    }

    return $profiles->[0];
}

sub _registerProfileHandlers {
    return unless Slim::Utils::PluginManager->isEnabled('Slim::Plugin::DontStopTheMusic::Plugin');
    require Slim::Plugin::DontStopTheMusic::Plugin;

    # Unregister previously registered dynamic profile handlers if LMS supports it
    for my $oldToken (@registeredProfileTokens) {
        if (Slim::Plugin::DontStopTheMusic::Plugin->can('unregisterHandler')) {
            eval { Slim::Plugin::DontStopTheMusic::Plugin->unregisterHandler($oldToken) };
        }
    }
    @registeredProfileTokens = ();

    my $profiles = _getProfiles();
    for my $p (@$profiles) {
        my $pid = $p->{id};
        my $pname = $p->{name} || $pid;
        my $token = 'PLUGIN_OMNIFLOW_PROFILE_' . uc($pid);
        my $label = 'OmniFlow: ' . $pname;

        eval { Slim::Utils::Strings::setString($token, $label) };
        Slim::Plugin::DontStopTheMusic::Plugin->registerHandler(
            $token,
            sub {
                my ($client, $cb) = @_;
                return dontStopTheMusic($client, $cb, $pid);
            }
        );
        push @registeredProfileTokens, $token;
        $log->info("Registered profile DSTM handler: $token ($label)");
    }
}

sub _reconcileClientProfiles {
    return unless Slim::Utils::PluginManager->isEnabled('Slim::Plugin::DontStopTheMusic::Plugin');
    my %validTokens = map { $_ => 1 } ('PLUGIN_OMNIFLOW_DSTM', @registeredProfileTokens);
    my $prefix = 'PLUGIN_OMNIFLOW_PROFILE_';

    eval {
        my $dstmPrefs = preferences('plugin.dontstopthemusic');
        return unless $dstmPrefs;
        require Slim::Player::Client;
        my @clients = Slim::Player::Client::clients();
        for my $client (@clients) {
            next unless $client;
            my $cprefs = $dstmPrefs->client($client);
            next unless $cprefs;
            my $current = $cprefs->get('provider') || '';
            if (index($current, $prefix) == 0 && !$validTokens{$current}) {
                $cprefs->set('provider', 'PLUGIN_OMNIFLOW_DSTM');
                $log->info(sprintf(
                    'Reset client %s from deleted DSTM profile %s to PLUGIN_OMNIFLOW_DSTM',
                    $client->id,
                    $current
                ));
            }
        }
    };
}

sub _getActiveLibraryId {
    my ($client, $profile) = @_;
    my $mode = $profile ? ($profile->{libraryViewMode} || 'all') : ($prefs->get('libraryViewMode') || 'all');

    if ($mode eq 'fixed') {
        my $id = $profile ? ($profile->{libraryViewId} || '') : ($prefs->get('libraryViewId') || '');
        $id =~ s/^\s+|\s+$//g;
        return $id;
    }

    if ($mode eq 'follow_player' && $client) {
        my $libId = eval {
            require Slim::Music::VirtualLibraries;
            return Slim::Music::VirtualLibraries->getLibraryIdForClient($client);
        };
        if (defined $libId && length $libId) {
            return $libId;
        }
    }

    return '';
}

sub _isTrackInLibraryView {
    my ($track, $libraryId) = @_;
    return 1 unless defined $libraryId && length $libraryId;
    return 1 unless $track && $track->can('id');

    my $trackId = $track->id;
    return 0 unless defined $trackId && $trackId ne '';

    my $hit;
    my $ok = eval {
        my $dbh = Slim::Schema->dbh;
        my $sth = $dbh->prepare_cached(
            'SELECT 1 FROM library_track WHERE library = ? AND track = ? LIMIT 1'
        );
        $sth->execute($libraryId, $trackId);
        ($hit) = $sth->fetchrow_array;
        $sth->finish;
        return 1;
    };

    if (!$ok) {
        $log->warn("Library View check failed for library '$libraryId': $@");
        return 1;
    }

    return $hit ? 1 : 0;
}

sub _batchFetchLibraryViewTrackIds {
    my ($libraryId, $trackIdsRef) = @_;
    my %inView;
    return \%inView unless defined $libraryId && length $libraryId;
    return \%inView unless $trackIdsRef && ref $trackIdsRef eq 'ARRAY' && @$trackIdsRef;

    my %seen;
    my @unique = grep { defined $_ && $_ ne '' && !$seen{$_}++ } @$trackIdsRef;
    return \%inView unless @unique;

    my $chunkSize = 500;
    my $ok = eval {
        my $dbh = Slim::Schema->dbh;
        for (my $i = 0; $i < @unique; $i += $chunkSize) {
            my $end = $i + $chunkSize - 1;
            $end = $#unique if $end > $#unique;
            my @chunk = @unique[$i .. $end];
            my $placeholders = join(',', ('?') x scalar(@chunk));
            my $sth = $dbh->prepare(
                "SELECT track FROM library_track WHERE library = ? AND track IN ($placeholders)"
            );
            $sth->execute($libraryId, @chunk);
            while (my ($tid) = $sth->fetchrow_array) {
                $inView{$tid} = 1 if defined $tid;
            }
            $sth->finish;
        }
        return 1;
    };

    if (!$ok) {
        $log->warn("Batched Library View lookup failed for library '$libraryId': $@");
        # Fail open to preserve existing behavior on DB error
        $inView{$_} = 1 for @unique;
    }

    return \%inView;
}

sub _getLibraryViewSize {
    my ($libraryId) = @_;
    return 0 unless defined $libraryId && length $libraryId;

    my $count = 0;
    my $ok = eval {
        my $dbh = Slim::Schema->dbh;
        my $sth = $dbh->prepare_cached('SELECT COUNT(*) FROM library_track WHERE library = ?');
        $sth->execute($libraryId);
        ($count) = $sth->fetchrow_array;
        $sth->finish;
        return 1;
    };

    if (!$ok) {
        $log->warn("Library View size lookup failed for library '$libraryId': $@");
        return -1;
    }

    return defined $count ? ($count + 0) : 0;
}

sub _getLibraryViewTrackUrls {
    my ($libraryId, $limit) = @_;
    return [] unless defined $libraryId && length $libraryId;
    $limit = 200 unless defined $limit && $limit > 0;

    my @urls;
    # Intentional random sample for fallback candidates so small Library Views do not repeat the same first tracks.
    # O7 note: kept as ORDER BY RANDOM() until benchmarked on a large LMS SQLite DB (OFFSET + COUNT introduces skew across unequal views).
    my $ok = eval {
        my $dbh = Slim::Schema->dbh;
        my $sth = $dbh->prepare_cached(
            'SELECT t.url FROM library_track lt JOIN tracks t ON t.id = lt.track WHERE lt.library = ? AND t.audio = 1 ORDER BY RANDOM() LIMIT ?'
        );
        $sth->execute($libraryId, $limit);
        while (my ($url) = $sth->fetchrow_array) {
            push @urls, $url if defined $url && length $url;
        }
        $sth->finish;
        return 1;
    };

    if (!$ok) {
        $log->warn("Library View track lookup failed for library '$libraryId': $@");
        return [];
    }

    return \@urls;
}

sub playerMenu {
    return 'PLUGINS';
}

sub modeName {
    return 'PLUGIN_OMNIFLOW';
}

sub getFunctions {
    return {};
}

sub _masterClient {
    my ($client) = @_;
    return undef unless $client;
    if (blessed($client) && $client->can('master')) {
        my $m = eval { $client->master };
        return $m if $m;
    }
    return $client;
}

sub _getClientProfileState {
    my ($client) = @_;
    my $profiles = _getProfiles();
    my $defaultId = _sanitizeProfileId($prefs->get('defaultProfileId') || ($profiles->[0]{id} || 'default'));
    my $provider = '';
    my $mc = _masterClient($client);
    if ($mc) {
        eval {
            my $dstmPrefs = preferences('plugin.dontstopthemusic');
            if ($dstmPrefs) {
                my $cprefs = $dstmPrefs->client($mc);
                $provider = ($cprefs->get('provider') || '') if $cprefs;
            }
        };
    }

    my $activeId = '';
    my $activeName = '';
    my $isEnabled = 0;
    if ($provider =~ /^PLUGIN_OMNIFLOW_PROFILE_(.+)$/i) {
        my $candId = _sanitizeProfileId($1);
        for my $p (@$profiles) {
            if ($p->{id} eq $candId) {
                $activeId = $p->{id};
                $activeName = $p->{name} || $p->{id};
                $isEnabled = 1;
                last;
            }
        }
    }
    elsif ($provider eq 'PLUGIN_OMNIFLOW_DSTM') {
        $isEnabled = 1;
        for my $p (@$profiles) {
            if ($p->{id} eq $defaultId) {
                $activeId = $p->{id};
                $activeName = $p->{name} || $p->{id};
                last;
            }
        }
        if (!length($activeId) && @$profiles) {
            $activeId = $profiles->[0]{id};
            $activeName = $profiles->[0]{name} || $activeId;
        }
    }

    return {
        provider          => $provider,
        enabled           => $isEnabled,
        activeProfileId   => $activeId,
        activeProfileName => $activeName,
        defaultProfileId  => $defaultId,
    };
}

sub _showBrieflySafe {
    my ($client, $line1, $line2) = @_;
    return unless $client && blessed($client) && $client->can('showBriefly');
    eval {
        $client->showBriefly({
            line => [ $line1 || '', $line2 || '' ],
        }, { duration => 3 });
    };
}

sub setPlayerProfile {
    my ($opts) = @_;
    $opts ||= {};
    my $targetClient = $opts->{client};
    my $rawPid = defined $opts->{player} ? "$opts->{player}" : '';
    $rawPid =~ s/^\s+|\s+$//g;
    if (!$targetClient && length $rawPid) {
        $targetClient = eval { Slim::Player::Client::getClient($rawPid) };
    }
    if (!$targetClient && !length $rawPid) {
        my @all = eval { Slim::Player::Client::clients() };
        $targetClient = $all[0] if @all;
    }
    return { status => 'error', error => 'no_player' }
        unless $targetClient && blessed($targetClient) && $targetClient->can('id');

    my $mc = _masterClient($targetClient);
    my $rawProf = defined $opts->{profileId} ? "$opts->{profileId}" : '';
    $rawProf =~ s/^\s+|\s+$//g;
    return { status => 'error', error => 'invalid_profile' } unless length $rawProf;

    my $dstmPrefs = eval { preferences('plugin.dontstopthemusic') };
    return { status => 'error', error => 'dstm_unavailable' } unless $dstmPrefs;
    my $cprefs = eval { $dstmPrefs->client($mc) };
    return { status => 'error', error => 'dstm_unavailable' } unless $cprefs;

    if (lc($rawProf) eq 'off' || lc($rawProf) eq 'disabled' || $rawProf eq '0') {
        $cprefs->set('provider', 0);
        my $msg = eval { Slim::Utils::Strings::cstring($mc, 'PLUGIN_OMNIFLOW_PROFILE_DISABLED_OK') } || 'OmniFlow disabled.';
        _showBrieflySafe($mc, 'OmniFlow', $msg);
        $log->info(sprintf('Disabled DSTM OmniFlow profile on player %s', $mc->id));
        return {
            status            => 'ok',
            playerId          => $mc->id,
            playerName        => ($mc->can('name') && $mc->name) ? $mc->name : $mc->id,
            provider          => '',
            enabled           => 0,
            activeProfileId   => '',
            activeProfileName => '',
        };
    }

    my $wantId = _sanitizeProfileId($rawProf);
    my $profiles = _getProfiles();
    my $match;
    for my $p (@$profiles) {
        if ($p->{id} eq $wantId) {
            $match = $p;
            last;
        }
    }
    return { status => 'error', error => 'profile_not_found' } unless $match;

    my $token = 'PLUGIN_OMNIFLOW_PROFILE_' . uc($match->{id});
    if (Slim::Utils::PluginManager->isEnabled('Slim::Plugin::DontStopTheMusic::Plugin')) {
        eval {
            require Slim::Plugin::DontStopTheMusic::Plugin;
            Slim::Plugin::DontStopTheMusic::Plugin->registerHandler(
                $token,
                sub {
                    my ($c, $cb) = @_;
                    return dontStopTheMusic($c, $cb, $match->{id});
                }
            );
        };
    }
    $cprefs->set('provider', $token);
    $clientExplorationOffset{$mc->id} = ($clientAddedCount{$mc->id} || 0);

    my $label = (eval { Slim::Utils::Strings::cstring($mc, 'PLUGIN_OMNIFLOW_PROFILE_SWITCHED') } || 'Active profile switched to') . ' ' . ($match->{name} || $match->{id});
    _showBrieflySafe($mc, 'OmniFlow', $match->{name} || $match->{id});
    $log->info(sprintf('Switched player %s to DSTM profile "%s" (%s)', $mc->id, ($match->{name} || $match->{id}), $token));

    return {
        status            => 'ok',
        playerId          => $mc->id,
        playerName        => ($mc->can('name') && $mc->name) ? $mc->name : $mc->id,
        provider          => $token,
        enabled           => 1,
        activeProfileId   => $match->{id},
        activeProfileName => $match->{name} || $match->{id},
        message           => $label,
    };
}

sub startMixFromHere {
    my ($opts) = @_;
    $opts ||= {};
    my $targetClient = $opts->{client};
    my $rawPid = defined $opts->{player} ? "$opts->{player}" : '';
    $rawPid =~ s/^\s+|\s+$//g;
    if (!$targetClient && length $rawPid) {
        $targetClient = eval { Slim::Player::Client::getClient($rawPid) };
    }
    if (!$targetClient && !length $rawPid) {
        my @all = eval { Slim::Player::Client::clients() };
        $targetClient = $all[0] if @all;
    }
    return { status => 'error', error => 'no_player' }
        unless $targetClient && blessed($targetClient) && $targetClient->can('id');

    my $mc = _masterClient($targetClient);
    my $track;
    if (defined $opts->{track_id} && length("$opts->{track_id}")) {
        $track = eval { Slim::Schema->find('Track', $opts->{track_id}) };
    }
    if (!$track && defined $opts->{url} && length("$opts->{url}")) {
        $track = eval { Slim::Schema->objectForUrl({ url => $opts->{url} }) };
    }
    if (!$track) {
        $track = _resolveTrackObject(eval { Slim::Player::Playlist::track($mc) })
              || _resolveTrackObject(eval { Slim::Player::Playlist::song($mc) });
    }
    return { status => 'error', error => 'no_seed' } unless $track && $track->can('url');

    my $seedUrl = $track->url || '';
    return { status => 'error', error => 'non_local_track' } unless _isLocalFileUrl($seedUrl);

    my $state = _getClientProfileState($mc);
    my $reqProfileId = defined $opts->{profile_id} ? "$opts->{profile_id}" : (defined $opts->{profileId} ? "$opts->{profileId}" : '');
    $reqProfileId =~ s/^\s+|\s+$//g;
    my $profileId = length($reqProfileId)
        ? _sanitizeProfileId($reqProfileId)
        : (length($state->{activeProfileId}) ? $state->{activeProfileId} : $state->{defaultProfileId});

    if (length($reqProfileId) || !$state->{enabled}) {
        my $sw = setPlayerProfile({ client => $mc, profileId => $profileId });
        if ($sw && ($sw->{status} || '') eq 'ok') {
            $profileId = $sw->{activeProfileId} || $profileId;
        }
    }

    my $profile = _getEffectiveProfile($mc, $profileId);
    my $ok = eval {
        $mc->execute(['playlist', 'clear']);
        $mc->execute(['playlist', 'play', $seedUrl]);
        return 1;
    };
    return { status => 'error', error => 'play_failed' } unless $ok;

    my $seedTitle = ($track->can('title') && $track->title) ? $track->title : $seedUrl;
    my $seedArtist = ($track->can('artistName') && $track->artistName) ? $track->artistName : '';
    _showBrieflySafe($mc, 'OmniFlow: ' . ($profile->{name} || $profile->{id}), $seedArtist ? "$seedArtist - $seedTitle" : $seedTitle);

    $log->info(sprintf(
        'Starting instant mix from track "%s" (profile="%s") on player %s',
        $seedTitle,
        ($profile->{name} || $profile->{id} || 'default'),
        $mc->id
    ));

    dontStopTheMusic($mc, sub {
        my ($cbClient, $urlsRef) = @_;
        return unless $cbClient && ref $urlsRef eq 'ARRAY' && @$urlsRef;
        for my $u (@$urlsRef) {
            next unless defined $u && length $u;
            eval { $cbClient->execute(['playlist', 'add', $u]) };
        }
    }, $profile->{id}, $track);

    return {
        status      => 'ok',
        playerId    => $mc->id,
        playerName  => ($mc->can('name') && $mc->name) ? $mc->name : $mc->id,
        profileId   => $profile->{id},
        profileName => $profile->{name} || $profile->{id},
        seedUrl     => $seedUrl,
        seedTitle   => $seedTitle,
        seedArtist  => $seedArtist,
    };
}

sub _registerQuickControlMenus {
    my ($class) = @_;

    eval {
        require Slim::Control::Request;
        if (Slim::Control::Request->can('addDispatch')) {
            Slim::Control::Request::addDispatch(['omniflow', 'menu', '_index', '_quantity'],                  [0, 1, 1, \&_cliMenu]);
            Slim::Control::Request::addDispatch(['omniflow', 'trackmenu', '_token', '_index', '_quantity'],    [0, 1, 1, \&_cliTrackMenu]);
            Slim::Control::Request::addDispatch(['omniflow', 'profiles', '_index', '_quantity'],              [0, 1, 1, \&_cliProfiles]);
            Slim::Control::Request::addDispatch(['omniflow', 'setprofile', '_profileId'],                     [0, 0, 1, \&_cliSetProfile]);
            Slim::Control::Request::addDispatch(['omniflow', 'mixfromhere', '_index', '_quantity'],           [0, 0, 1, \&_cliMixFromHere]);
            Slim::Control::Request::addDispatch(['omniflow', 'live', '_index', '_quantity'],                  [0, 1, 1, \&_cliLive]);
            Slim::Control::Request::addDispatch(['omniflow', 'liveround', '_token', '_index', '_quantity'],    [0, 1, 1, \&_cliLiveRound]);
            Slim::Control::Request::addDispatch(['omniflow', 'trackactions', '_token', '_index', '_quantity'], [0, 1, 1, \&_cliTrackActions]);
            Slim::Control::Request::addDispatch(['omniflow', 'top5', '_token', '_index', '_quantity'],         [0, 1, 1, \&_cliTop5]);
            Slim::Control::Request::addDispatch(['omniflow', 'replace', '_token', '_index', '_quantity'],      [0, 0, 1, \&_cliReplace]);
            Slim::Control::Request::addDispatch(['omniflow', 'exclude', '_token', '_index', '_quantity'],      [0, 0, 1, \&_cliExclude]);
        }
    };

    eval {
        require Slim::Control::Jive;
        if (Slim::Control::Jive->can('registerPluginMenu')) {
            Slim::Control::Jive::registerPluginMenu([{
                text    => 'PLUGIN_OMNIFLOW_LIVE_MENU',
                id      => 'extrasOmniFlow',
                node    => 'extras',
                weight  => 20,
                actions => {
                    go => {
                        player => 0,
                        cmd    => ['omniflow', 'menu'],
                    },
                },
            }], 'extras');
            Slim::Control::Jive::registerPluginMenu([{
                text    => 'PLUGIN_OMNIFLOW',
                id      => 'settingsOmniFlow',
                node    => 'settings',
                weight  => 20,
                actions => {
                    go => {
                        player => 0,
                        cmd    => ['omniflow', 'menu'],
                    },
                },
            }], 'settings');
        }
    };

    eval {
        require Slim::Menu::TrackInfo;
        if (Slim::Menu::TrackInfo->can('registerInfoProvider')) {
            Slim::Menu::TrackInfo->registerInfoProvider(
                omniflowMixFromHere => (
                    before => 'playitem',
                    func   => \&_trackInfoMixFromHere,
                )
            );
            Slim::Menu::TrackInfo->registerInfoProvider(
                omniflowLiveMenu => (
                    after => 'omniflowMixFromHere',
                    func  => \&_trackInfoLiveMenu,
                )
            );
        }
    };
}

sub _normUrlForMatch {
    my ($u) = @_;
    return '' unless defined $u && length $u;
    my $s = "$u";
    $s =~ s/^\s+|\s+$//g;
    my $unesc = eval { uri_unescape($s) };
    $s = $unesc if defined $unesc;
    my $dec = eval { Encode::decode('UTF-8', $s, Encode::FB_CROAK) };
    $s = $dec if defined $dec;
    return $s;
}

sub _urlsMatch {
    my ($a, $b) = @_;
    return 0 unless defined $a && defined $b;
    return 1 if "$a" eq "$b";
    return 0 unless length("$a") && length("$b");
    my $na = _normUrlForMatch($a);
    my $nb = _normUrlForMatch($b);
    return (length($na) && $na eq $nb) ? 1 : 0;
}

sub _shortUrlToken {
    my ($u) = @_;
    return '' unless defined $u && length $u;
    my $norm = _normUrlForMatch($u);
    return '' unless length $norm;
    my $bytes = eval { Encode::encode('UTF-8', $norm) };
    $bytes = $norm unless defined $bytes;
    my $h = 5381;
    {
        use integer;
        for my $ch (unpack('C*', $bytes)) {
            $h = (($h << 5) + $h + $ch) & 0x7FFFFFFF;
        }
    }
    return sprintf('%08x', $h);
}

sub _emitPagedItemLoop {
    my ($request, $items) = @_;
    $items ||= [];
    my $total = scalar(@$items);
    my $rawIdx = $request->can('getParam') ? $request->getParam('_index') : undef;
    my $rawQty = $request->can('getParam') ? $request->getParam('_quantity') : undef;
    my $offset = (defined $rawIdx && "$rawIdx" =~ /^\d+$/) ? int($rawIdx) : 0;
    $offset = $total if $offset > $total;
    my $limit = (defined $rawQty && "$rawQty" =~ /^\d+$/) ? int($rawQty) : ($total - $offset);
    my $end = $offset + $limit - 1;
    $end = $total - 1 if $end >= $total;

    $request->addResult('offset', $offset);
    my $outIdx = 0;
    if ($end >= $offset) {
        for my $i ($offset .. $end) {
            $request->setResultLoopHash('item_loop', $outIdx++, $items->[$i]);
        }
    }
    $request->addResult('count', $total);
    $request->setStatusDone();
}

sub _findLiveRoundForTrack {
    my ($client, $trackUrl) = @_;
    return unless $client && $client->can('id') && defined $trackUrl && length $trackUrl;
    my $list = $clientLiveFeed{$client->id};
    return unless ref $list eq 'ARRAY' && @$list;
    for my $r (reverse @$list) {
        my $sel = $r->{selected} || [];
        for my $i (0 .. $#$sel) {
            if (_urlsMatch($sel->[$i]{url} || '', $trackUrl)) {
                return ($r, $i, $sel->[$i]);
            }
        }
    }
    return;
}

sub _formatNativeScoreSuffix {
    my ($si, $client) = @_;
    return '' unless ref $si eq 'HASH';
    my $acLbl    = ($client ? eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_SCORE_AC') }    : undef) || 'Acoustic';
    my $tasteLbl = ($client ? eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_SCORE_TASTE') } : undef) || 'Taste';
    my $popLbl   = ($client ? eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_SCORE_POP') }   : undef) || 'Popularity';
    my @parts;
    push @parts, "$acLbl $si->{acoustic}" if defined $si->{acoustic};
    if ($si->{tasteActive} && defined $si->{taste}) {
        my $basis = $si->{tasteBasis} || '';
        my $bTxt = '';
        if ($basis eq 'track') {
            $bTxt = ($client ? eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_TASTE_BASIS_TRACK') } : undef) || 'track';
        }
        elsif ($basis eq 'artist_fallback') {
            $bTxt = ($client ? eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_TASTE_BASIS_FALLBACK') } : undef) || 'artist fallback';
        }
        elsif ($basis eq 'artist') {
            $bTxt = ($client ? eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_TASTE_BASIS_ARTIST') } : undef) || 'artist';
        }
        push @parts, "$tasteLbl $si->{taste}" . ($bTxt ? " ($bTxt)" : '');
    }
    push @parts, "$popLbl $si->{pop}" if $si->{popActive} && defined $si->{pop};
    push @parts, '= ' . $si->{total} if defined $si->{total};
    return @parts ? ' [' . join(' | ', @parts) . ']' : '';
}

sub _formatRoundHeader {
    my ($client, $r) = @_;
    return '' unless ref $r eq 'HASH';
    my @lt = localtime($r->{timestamp} || time);
    my $ts = sprintf('%02d:%02d:%02d', $lt[2], $lt[1], $lt[0]);
    my $profName = $r->{profileName} || $r->{profileId} || 'default';
    my $srcLabel = (($r->{source} || '') eq 'bliss') ? 'Bliss Mixer' : 'MusicIP';
    my $seedLbl = ($client ? eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_SEED') } : undef) || 'Seed';
    my $seedTxt = ($r->{seedTitle} && length $r->{seedTitle})
        ? (($r->{seedArtist} ? $r->{seedArtist} . ' - ' : '') . $r->{seedTitle})
        : '';
    my $head = "$ts | $profName ($srcLabel)";
    if (length $seedTxt) {
        $head .= " | $seedLbl: $seedTxt";
    }
    else {
        my $sel = $r->{selected} || [];
        my $picks = join(', ', map {
            ($_->{artist} ? $_->{artist} . ' - ' : '') . ($_->{title} || $_->{url} || '')
        } @$sel);
        $head .= " - $picks" if length $picks;
    }
    return $head;
}

sub _appendTrackActionItems {
    my ($itemsRef, $client, $round, $selIdx, $tr) = @_;
    return unless ref $itemsRef eq 'ARRAY' && ref $round eq 'HASH' && ref $tr eq 'HASH';
    my $blkArtistLbl = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_TEST_BTN_EXCL_ARTIST') } || 'Block artist';
    my $blkTrackLbl  = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_TEST_BTN_EXCL_TITLE') }  || 'Block track';
    my $altsLbl      = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_TOP5_ALTS') }      || 'Top 5 alternatives';
    my $noAltsLbl    = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_NO_ALTS') }        || 'No alternative candidates recorded.';

    if ($tr->{artist} && length $tr->{artist}) {
        push @$itemsRef, {
            text    => "$blkArtistLbl: $tr->{artist}",
            actions => {
                go => {
                    player => 0,
                    cmd    => ['omniflow', 'exclude', "$round->{seq}_" . $selIdx . "_artist"],
                },
            },
        };
    }
    if ($tr->{title} && length $tr->{title}) {
        my $exactTrack = ($tr->{artist} && length $tr->{artist}) ? ($tr->{artist} . ' - ' . $tr->{title}) : $tr->{title};
        push @$itemsRef, {
            text    => "$blkTrackLbl: $exactTrack",
            actions => {
                go => {
                    player => 0,
                    cmd    => ['omniflow', 'exclude', "$round->{seq}_" . $selIdx . "_track"],
                },
            },
        };
    }

    my $cands = $round->{topCandidates} || [];
    if (@$cands) {
        push @$itemsRef, {
            text    => $altsLbl . ' (' . scalar(@$cands) . ')',
            actions => {
                go => {
                    player => 0,
                    cmd    => ['omniflow', 'top5', "$round->{seq}_$selIdx"],
                },
            },
        };
    }
    else {
        push @$itemsRef, {
            text => $noAltsLbl,
            type => 'textarea',
        };
    }
}

sub _emitNoPlayerResponse {
    my ($request) = @_;
    my $msg = eval { Slim::Utils::Strings::cstring(undef, 'PLUGIN_OMNIFLOW_TEST_NO_PLAYER') } || 'No active player connected.';
    $request->addResult('status', 'error');
    $request->addResult('error', 'no_player');
    $request->addResult('message', $msg);
    _emitPagedItemLoop($request, [{ text => $msg, type => 'textarea' }]);
}

sub _cliMenu {
    my $request = shift;
    my $client = $request->client();
    if (!$client) {
        _emitNoPlayerResponse($request);
        return;
    }
    my $state = _getClientProfileState($client);
    my $switchLabel = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_SWITCH_PROFILE') } || 'Switch profile';
    if ($state->{enabled} && length($state->{activeProfileName})) {
        $switchLabel .= ' (' . $state->{activeProfileName} . ')';
    }
    my $mixLabel = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_MIX_FROM_PLAYING') } || 'Start mix from playing track';
    my $feedCount = ($client->can('id') && $clientLiveFeed{$client->id}) ? scalar(@{$clientLiveFeed{$client->id}}) : 0;
    my $liveLabel = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_TITLE') } || 'Live DSTM feed';
    $liveLabel .= " ($feedCount)" if $feedCount > 0;

    my @items;
    my $ctxUrl = $request->can('getParam') ? ($request->getParam('track_url') || '') : '';
    if (length $ctxUrl) {
        my ($matchedRound, $matchedIdx, $matchedTrack) = _findLiveRoundForTrack($client, $ctxUrl);
        if ($matchedRound) {
            my $actLabel = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_TRACK_ACTIONS') } || 'Actions for this track';
            my $tName = ($matchedTrack->{artist} ? $matchedTrack->{artist} . ' - ' : '') . ($matchedTrack->{title} || $matchedTrack->{url} || '');
            push @items, {
                text    => $actLabel . ($tName ? ': ' . $tName : ''),
                actions => {
                    go => {
                        player => 0,
                        cmd    => ['omniflow', 'trackactions', "$matchedRound->{seq}_$matchedIdx"],
                    },
                },
            };
        }
    }

    push @items, {
        text    => $switchLabel,
        actions => {
            go => {
                player => 0,
                cmd    => ['omniflow', 'profiles'],
            },
        },
    };
    push @items, {
        text    => $mixLabel,
        actions => {
            go => {
                player     => 0,
                cmd        => ['omniflow', 'mixfromhere'],
                nextWindow => 'nowPlaying',
            },
        },
    };
    push @items, {
        text    => $liveLabel,
        actions => {
            go => {
                player => 0,
                cmd    => ['omniflow', 'live'],
            },
        },
    };
    _emitPagedItemLoop($request, \@items);
}

sub _cliTrackMenu {
    my $request = shift;
    my $client = $request->client();
    if (!$client) {
        _emitNoPlayerResponse($request);
        return;
    }
    my $token = $request->can('getParam') ? ($request->getParam('_token') || '') : '';
    my ($seq, $selIdx);
    if ("$token" =~ /^(\d+)_(\d+)$/) {
        ($seq, $selIdx) = ($1, int($2));
    }
    my $matchedRound = defined $seq ? _findRoundBySeq($client, $seq) : undef;
    my $sel = $matchedRound ? ($matchedRound->{selected} || []) : [];
    my $matchedTrack = ($matchedRound && defined $selIdx && $selIdx >= 0 && $selIdx <= $#$sel) ? $sel->[$selIdx] : undef;

    my $state = _getClientProfileState($client);
    my $switchLabel = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_SWITCH_PROFILE') } || 'Switch profile';
    if ($state->{enabled} && length($state->{activeProfileName})) {
        $switchLabel .= ' (' . $state->{activeProfileName} . ')';
    }
    my $mixLabel = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_MIX_FROM_PLAYING') } || 'Start mix from playing track';
    my $feedCount = ($client->can('id') && $clientLiveFeed{$client->id}) ? scalar(@{$clientLiveFeed{$client->id}}) : 0;
    my $liveLabel = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_TITLE') } || 'Live DSTM feed';
    $liveLabel .= " ($feedCount)" if $feedCount > 0;

    my @items;
    if ($matchedRound && $matchedTrack) {
        _appendTrackActionItems(\@items, $client, $matchedRound, $selIdx, $matchedTrack);
    }
    push @items, {
        text    => $switchLabel,
        actions => {
            go => {
                player => 0,
                cmd    => ['omniflow', 'profiles'],
            },
        },
    };
    push @items, {
        text    => $mixLabel,
        actions => {
            go => {
                player     => 0,
                cmd        => ['omniflow', 'mixfromhere'],
                nextWindow => 'nowPlaying',
            },
        },
    };
    push @items, {
        text    => $liveLabel,
        actions => {
            go => {
                player => 0,
                cmd    => ['omniflow', 'live'],
            },
        },
    };
    _emitPagedItemLoop($request, \@items);
}

sub _cliProfiles {
    my $request = shift;
    my $client = $request->client();
    if (!$client) {
        _emitNoPlayerResponse($request);
        return;
    }
    my $profiles = _getProfiles();
    my $state = _getClientProfileState($client);

    $request->addResult('activeProfileId', $state->{activeProfileId});
    $request->addResult('activeProfileName', $state->{activeProfileName});
    $request->addResult('dstmProvider', $state->{provider});

    my @items;
    my $offLabel = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_PROFILE_OFF') } || 'Off (disable OmniFlow)';
    push @items, {
        text    => $offLabel,
        radio   => $state->{enabled} ? 0 : 1,
        actions => {
            do => {
                player => 0,
                cmd    => ['omniflow', 'setprofile', 'off'],
            },
        },
    };

    for my $p (@$profiles) {
        my $isActive = ($state->{enabled} && $state->{activeProfileId} eq $p->{id}) ? 1 : 0;
        push @items, {
            text    => $p->{name} || $p->{id},
            radio   => $isActive,
            actions => {
                do => {
                    player => 0,
                    cmd    => ['omniflow', 'setprofile', $p->{id}],
                },
            },
        };
    }

    _emitPagedItemLoop($request, \@items);
}

sub _cliSetProfile {
    my $request = shift;
    my $client = $request->client();
    if (!$client) {
        _emitNoPlayerResponse($request);
        return;
    }
    my $pid = $request->getParam('_profileId');
    my $res = setPlayerProfile({ client => $client, profileId => $pid });
    if (!$res || ($res->{status} || '') ne 'ok') {
        $request->addResult('status', 'error');
        $request->addResult('error', ($res && $res->{error}) ? $res->{error} : 'invalid_profile');
        $request->setStatusBadParams();
        return;
    }
    $request->addResult('status', 'ok');
    $request->addResult('profileId', $res->{activeProfileId});
    $request->addResult('profileName', $res->{activeProfileName});
    $request->addResult('provider', $res->{provider});
    $request->setStatusDone();
}

sub _cliMixFromHere {
    my $request = shift;
    my $client = $request->client();
    if (!$client) {
        _emitNoPlayerResponse($request);
        return;
    }
    my $res = startMixFromHere({
        client     => $client,
        track_id   => $request->getParam('track_id'),
        url        => $request->getParam('url'),
        profile_id => $request->getParam('profile_id'),
    });
    if (!$res || ($res->{status} || '') ne 'ok') {
        $request->addResult('status', 'error');
        $request->addResult('error', ($res && $res->{error}) ? $res->{error} : 'mix_failed');
        $request->setStatusBadParams();
        return;
    }
    $request->addResult('status', 'ok');
    $request->addResult('profileId', $res->{profileId});
    $request->addResult('profileName', $res->{profileName});
    $request->addResult('seedUrl', $res->{seedUrl});
    $request->setStatusDone();
}

sub _trackInfoMixFromHere {
    my ($client, $url, $obj, $remoteMeta, $tags, $objectType) = @_;
    return unless $client && $obj && blessed($obj) && $obj->can('url');
    my $trackUrl = $obj->url || $url || '';
    return unless _isLocalFileUrl($trackUrl);
    my $trackId = $obj->can('id') ? ($obj->id // '') : '';
    my $label = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_MIX_FROM_HERE') } || 'Start OmniFlow mix from here';

    return {
        type      => 'link',
        name      => $label,
        favorites => 0,
        url       => sub {
            my ($cbClient, $callback) = @_;
            my $res = startMixFromHere({
                client   => $cbClient || $client,
                track_id => $trackId,
                url      => $trackUrl,
            });
            my $ok = ($res && ($res->{status} || '') eq 'ok') ? 1 : 0;
            my $msgKey = $ok ? 'PLUGIN_OMNIFLOW_MIX_STARTED' : 'PLUGIN_OMNIFLOW_MIX_FAILED';
            my $msg = eval { Slim::Utils::Strings::cstring($cbClient || $client, $msgKey) } || ($ok ? 'Mix started.' : 'Mix failed.');
            my $feed = {
                type  => 'opml',
                title => $msg,
                items => [{ type => 'text', name => $msg }],
            };
            if ($callback && ref $callback eq 'CODE') {
                $callback->($feed);
                return;
            }
            return $feed;
        },
        jive => {
            actions => {
                go => {
                    player => 0,
                    cmd    => ['omniflow', 'mixfromhere'],
                    params => {
                        track_id => $trackId,
                        url      => $trackUrl,
                    },
                    nextWindow => 'nowPlaying',
                },
            },
        },
    };
}

sub _cliLive {
    my $request = shift;
    my $client = $request->client();
    if (!$client) {
        _emitNoPlayerResponse($request);
        return;
    }
    my $feed = getLiveDstmFeed($client->id);
    my $rounds = $feed->{rounds} || [];
    my @items;
    if (!@$rounds) {
        my $emptyMsg = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_EMPTY') } || 'No recent DSTM rounds recorded for this player yet.';
        push @items, {
            text => $emptyMsg,
            type => 'textarea',
        };
        _emitPagedItemLoop($request, \@items);
        return;
    }

    for my $r (@$rounds) {
        push @items, {
            text    => _formatRoundHeader($client, $r),
            actions => {
                go => {
                    player => 0,
                    cmd    => ['omniflow', 'liveround', "$r->{seq}"],
                },
            },
        };
    }
    _emitPagedItemLoop($request, \@items);
}

sub _findRoundBySeq {
    my ($client, $seqVal) = @_;
    return undef unless $client && $client->can('id') && defined $seqVal && "$seqVal" =~ /^\d+$/;
    my $want = int($seqVal);
    my $list = $clientLiveFeed{$client->id} || [];
    for my $r (@$list) {
        return $r if int($r->{seq} || 0) == $want;
    }
    return undef;
}

sub _cliLiveRound {
    my $request = shift;
    my $client = $request->client();
    if (!$client) {
        _emitNoPlayerResponse($request);
        return;
    }
    my $token = $request->can('getParam') ? ($request->getParam('_token') || '') : '';
    my $seq = (defined $token && "$token" =~ /^(\d+)$/) ? $1 : $request->getParam('seq');
    my $round = _findRoundBySeq($client, $seq);
    if (!$round) {
        $request->addResult('status', 'error');
        $request->addResult('error', 'not_found');
        $request->setStatusBadParams();
        return;
    }

    my @items;
    my $sel = $round->{selected} || [];
    for my $selIdx (0 .. $#$sel) {
        my $tr = $sel->[$selIdx];
        my $label = '#' . ($selIdx + 1) . ' ' . ($tr->{artist} ? $tr->{artist} . ' - ' : '') . ($tr->{title} || $tr->{url} || '');
        $label .= _formatNativeScoreSuffix($tr->{scoreInfo}, $client);
        push @items, {
            text    => $label,
            actions => {
                go => {
                    player => 0,
                    cmd    => ['omniflow', 'trackactions', "$round->{seq}_$selIdx"],
                },
            },
        };
    }
    my $cands = $round->{topCandidates} || [];
    if (@$cands && @$sel) {
        my $top5Title = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_TOP5_TITLE') } || 'Top 5 alternative candidates';
        push @items, {
            text    => $top5Title . ' (' . scalar(@$cands) . ')',
            actions => {
                go => {
                    player => 0,
                    cmd    => ['omniflow', 'top5', "$round->{seq}"],
                },
            },
        };
    }
    _emitPagedItemLoop($request, \@items);
}

sub _cliTrackActions {
    my $request = shift;
    my $client = $request->client();
    if (!$client) {
        _emitNoPlayerResponse($request);
        return;
    }
    my $token = $request->can('getParam') ? ($request->getParam('_token') || '') : '';
    my ($seq, $rawIdx);
    if (defined $token && "$token" =~ /^(\d+)_(\d+)$/) {
        ($seq, $rawIdx) = ($1, $2);
    }
    else {
        $seq = $request->getParam('seq');
        $rawIdx = defined $request->getParam('replace_index') ? $request->getParam('replace_index') : 0;
    }
    my $round = _findRoundBySeq($client, $seq);
    if (!$round || "$rawIdx" !~ /^\d+$/) {
        my $errMsg = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_TEST_ERROR') } || 'Error.';
        $request->addResult('status', 'error');
        $request->addResult('error', 'not_found');
        _emitPagedItemLoop($request, [{ text => $errMsg, type => 'textarea' }]);
        return;
    }
    my $selIdx = int($rawIdx);
    my $sel = $round->{selected} || [];
    if ($selIdx < 0 || $selIdx > $#$sel) {
        my $errMsg = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_TEST_ERROR') } || 'Error.';
        $request->addResult('status', 'error');
        $request->addResult('error', 'not_found');
        _emitPagedItemLoop($request, [{ text => $errMsg, type => 'textarea' }]);
        return;
    }

    my @items;
    _appendTrackActionItems(\@items, $client, $round, $selIdx, $sel->[$selIdx]);
    _emitPagedItemLoop($request, \@items);
}

sub _cliTop5 {
    my $request = shift;
    my $client = $request->client();
    if (!$client) {
        _emitNoPlayerResponse($request);
        return;
    }
    my $token = $request->can('getParam') ? ($request->getParam('_token') || '') : '';
    my ($seq, $rawIdx);
    if (defined $token && "$token" =~ /^(\d+)_(\d+)$/) {
        ($seq, $rawIdx) = ($1, $2);
    }
    elsif (defined $token && "$token" =~ /^(\d+)$/) {
        $seq = $1;
    }
    else {
        $seq = $request->getParam('seq');
        $rawIdx = $request->getParam('replace_index');
    }

    my $round = _findRoundBySeq($client, $seq);
    if (!$round) {
        my $errMsg = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_TEST_ERROR') } || 'Error.';
        $request->addResult('status', 'error');
        $request->addResult('error', 'not_found');
        _emitPagedItemLoop($request, [{ text => $errMsg, type => 'textarea' }]);
        return;
    }

    my $sel = $round->{selected} || [];
    my $cands = $round->{topCandidates} || [];
    my $noAltsLbl = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_NO_ALTS') } || 'No alternative candidates recorded.';
    if (!@$cands || !@$sel) {
        _emitPagedItemLoop($request, [{ text => $noAltsLbl, type => 'textarea' }]);
        return;
    }

    my @items;
    # Round-level Top 5 with multiple picked tracks: pick which playlist slot to replace first (matches Live DSTM Feed dropdown)
    if (!defined $rawIdx && scalar(@$sel) > 1) {
        my $replaceLbl = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_REPLACE_TARGET') } || 'Replace in playlist';
        for my $selIdx (0 .. $#$sel) {
            my $tr = $sel->[$selIdx];
            my $tName = '#' . ($selIdx + 1) . ' ' . ($tr->{artist} ? $tr->{artist} . ' - ' : '') . ($tr->{title} || $tr->{url} || '');
            push @items, {
                text    => "$replaceLbl: $tName",
                actions => {
                    go => {
                        player => 0,
                        cmd    => ['omniflow', 'top5', "$round->{seq}_$selIdx"],
                    },
                },
            };
        }
        _emitPagedItemLoop($request, \@items);
        return;
    }

    my $selIdx = (defined $rawIdx && "$rawIdx" =~ /^\d+$/) ? int($rawIdx) : 0;
    if ($selIdx < 0 || $selIdx > $#$sel) {
        $selIdx = 0;
    }
    for my $cIdx (0 .. $#$cands) {
        my $cand = $cands->[$cIdx];
        my $cTok = _shortUrlToken($cand->{url} || '');
        next unless length $cTok;
        my $cName = ($cand->{artist} ? $cand->{artist} . ' - ' : '') . ($cand->{title} || $cand->{url} || '');
        my $cLabel = ($cIdx + 1) . '. ' . $cName . _formatNativeScoreSuffix($cand->{scoreInfo}, $client);
        push @items, {
            text    => $cLabel,
            actions => {
                go => {
                    player => 0,
                    cmd    => ['omniflow', 'replace', "$round->{seq}_" . $selIdx . "_$cTok"],
                },
            },
        };
    }
    if (!@items) {
        push @items, { text => $noAltsLbl, type => 'textarea' };
    }
    _emitPagedItemLoop($request, \@items);
}

sub _cliReplace {
    my $request = shift;
    my $client = $request->client();
    if (!$client) {
        _emitNoPlayerResponse($request);
        return;
    }
    my $token = $request->can('getParam') ? ($request->getParam('_token') || '') : '';
    my ($reqSeq, $reqIdx, $reqUrl) = ('', '0', '');
    my $wantTok = '';
    my $round;
    if (defined $token && "$token" =~ /^(\d+)_(\d+)_([0-9a-fA-F]{8})$/) {
        ($reqSeq, $reqIdx) = ($1, $2);
        $wantTok = lc($3);
        $round = _findRoundBySeq($client, $reqSeq);
        if ($round && ref $round->{topCandidates} eq 'ARRAY') {
            for my $cand (@{$round->{topCandidates}}) {
                if (_shortUrlToken($cand->{url} || '') eq $wantTok) {
                    $reqUrl = $cand->{url} || '';
                    last;
                }
            }
        }
        # Idempotent guard: if Material Skin / SqueezeCtrl double-fires or taps an already-swapped item,
        # recognize the track already sitting in selected[] and report clean success instead of Bad params!
        if (!length($reqUrl) && $round && ref $round->{selected} eq 'ARRAY') {
            for my $selEntry (@{$round->{selected}}) {
                next unless ref $selEntry eq 'HASH' && $selEntry->{url};
                if (_shortUrlToken($selEntry->{url}) eq $wantTok) {
                    my $okMsg = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_REPLACED_OK') } || 'Replaced track in active playlist.';
                    _showBrieflySafe($client, 'OmniFlow', $okMsg);
                    $request->addResult('status', 'ok');
                    $request->addResult('replaced', 1);
                    $request->addResult('alreadyReplaced', 1);
                    _emitPagedItemLoop($request, [{ text => $okMsg, type => 'textarea' }]);
                    return;
                }
            }
        }
    }
    else {
        $reqSeq = defined $request->getParam('seq')           ? $request->getParam('seq')           : '';
        $reqIdx = defined $request->getParam('replace_index') ? $request->getParam('replace_index') : '0';
        $reqUrl = defined $request->getParam('candidate_url') ? $request->getParam('candidate_url') : '';
    }
    my $res = replaceLiveDstmTrack({
        player       => $client->id,
        seq          => $reqSeq,
        replaceIndex => $reqIdx,
        candidateUrl => $reqUrl,
    });
    if (!$res || ($res->{status} || '') ne 'ok') {
        my $err = ($res && $res->{error}) ? $res->{error} : 'replace_failed';
        my $avail = '';
        if ($round && ref $round->{topCandidates} eq 'ARRAY') {
            $avail = join(',', map { _shortUrlToken($_->{url} || '') } @{$round->{topCandidates}});
        }
        $log->warn(sprintf(
            'CLI replace failed (player=%s, token=%s, seq=%s, index=%s, error=%s, available=[%s], candidateUrl=%s)',
            $client->id, $token, $reqSeq, $reqIdx, $err, $avail, $reqUrl
        ));
        my $msgKey = $err eq 'shuffle_enabled'
            ? 'PLUGIN_OMNIFLOW_LIVE_SHUFFLE_ENABLED'
            : ($err eq 'not_in_playlist' ? 'PLUGIN_OMNIFLOW_LIVE_NOT_IN_PLAYLIST' : 'PLUGIN_OMNIFLOW_TEST_ERROR');
        my $msg = eval { Slim::Utils::Strings::cstring($client, $msgKey) } || $err;
        _showBrieflySafe($client, 'OmniFlow', $msg);
        $request->addResult('status', 'error');
        $request->addResult('error', $err);
        $request->addResult('message', $msg);
        if ($err eq 'shuffle_enabled' || $err eq 'not_in_playlist' || $err eq 'no_player' || $err eq 'candidate_not_found' || $err eq 'not_found') {
            _emitPagedItemLoop($request, [{ text => $msg, type => 'textarea' }]);
        }
        else {
            $request->setStatusBadParams();
        }
        return;
    }
    my $okMsg = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_REPLACED_OK') } || 'Replaced track in active playlist.';
    _showBrieflySafe($client, 'OmniFlow', $okMsg);
    $request->addResult('status', 'ok');
    $request->addResult('replaced', 1);
    _emitPagedItemLoop($request, [{ text => $okMsg, type => 'textarea' }]);
}

sub _cliExclude {
    my $request = shift;
    my $client = $request->client();
    if (!$client) {
        _emitNoPlayerResponse($request);
        return;
    }
    my $token = $request->can('getParam') ? ($request->getParam('_token') || '') : '';
    my ($field, $value, $profileId) = ('', '', '');
    if (defined $token && "$token" =~ /^(\d+)_(\d+)_(artist|track)$/i) {
        my ($seq, $selIdx, $tokField) = ($1, int($2), lc($3));
        my $round = _findRoundBySeq($client, $seq);
        my $sel = $round ? ($round->{selected} || []) : [];
        if (!$round || $selIdx < 0 || $selIdx > $#$sel) {
            my $errMsg = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_TEST_ERROR') } || 'Error.';
            $log->warn(sprintf('CLI exclude failed (player=%s, token=%s, error=not_found)', $client->id, $token));
            $request->addResult('status', 'error');
            $request->addResult('error', 'not_found');
            _emitPagedItemLoop($request, [{ text => $errMsg, type => 'textarea' }]);
            return;
        }
        my $tr = $sel->[$selIdx];
        $field = $tokField;
        $profileId = $round->{profileId} || '';
        if ($field eq 'artist') {
            $value = $tr->{artist} || '';
        }
        else {
            $value = ($tr->{artist} && length $tr->{artist})
                ? ($tr->{artist} . ' - ' . ($tr->{title} || ''))
                : ($tr->{title} || '');
        }
    }
    else {
        $field = $request->getParam('field') || '';
        $value = $request->getParam('value') || '';
        $profileId = $request->getParam('profile_id') || '';
    }
    my $res = excludeFromProfile({
        player    => $client->id,
        profileId => $profileId,
        field     => $field,
        value     => $value,
        action    => 'add',
    });
    if (!$res || ($res->{status} || '') ne 'ok') {
        my $err = ($res && $res->{error}) ? $res->{error} : 'exclude_failed';
        my $errMsg = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_TEST_ERROR') } || $err;
        $log->warn(sprintf('CLI exclude failed (player=%s, token=%s, field=%s, error=%s)', $client->id, $token, $field, $err));
        $request->addResult('status', 'error');
        $request->addResult('error', $err);
        if ($err eq 'no_player') {
            _emitPagedItemLoop($request, [{ text => $errMsg, type => 'textarea' }]);
        }
        else {
            $request->setStatusBadParams();
        }
        return;
    }
    my $okMsg = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_EXCL_SAVED') } || 'Blocked in profile and saved.';
    _showBrieflySafe($client, 'OmniFlow', $okMsg);
    $request->addResult('status', 'ok');
    $request->addResult('profileId', $res->{profileId});
    $request->addResult('value', $res->{value});
    $request->addResult('added', $res->{added});
    _emitPagedItemLoop($request, [{ text => $okMsg, type => 'textarea' }]);
}

sub _trackInfoLiveMenu {
    my ($client, $url, $obj, $remoteMeta, $tags, $objectType) = @_;
    return unless $client && $client->can('id');
    my $trackUrl = ($obj && blessed($obj) && $obj->can('url')) ? ($obj->url || $url || '') : ($url || '');
    my $label = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_MENU') } || 'OmniFlow Live';

    my $item = {
        type      => 'link',
        name      => $label,
        favorites => 0,
        url       => sub {
            my ($cbClient, $callback) = @_;
            my $c = $cbClient || $client;
            my $feed = getLiveDstmFeed($c->id);
            my $rounds = $feed->{rounds} || [];
            my @items;

            if (length $trackUrl) {
                my ($mRound, $mIdx, $mTrack) = _findLiveRoundForTrack($c, $trackUrl);
                if ($mRound) {
                    my $blkALbl = eval { Slim::Utils::Strings::cstring($c, 'PLUGIN_OMNIFLOW_TEST_BTN_EXCL_ARTIST') } || 'Block artist';
                    my $blkTLbl = eval { Slim::Utils::Strings::cstring($c, 'PLUGIN_OMNIFLOW_TEST_BTN_EXCL_TITLE') }  || 'Block track';
                    if ($mTrack->{artist}) {
                        push @items, {
                            type => 'link',
                            name => "$blkALbl: $mTrack->{artist}",
                            url  => sub {
                                my ($ic, $icb) = @_;
                                my $res = excludeFromProfile({ player => ($ic || $c)->id, profileId => $mRound->{profileId} || '', field => 'artist', value => $mTrack->{artist}, action => 'add' });
                                my $msg = ($res && ($res->{status} || '') eq 'ok')
                                    ? (eval { Slim::Utils::Strings::cstring($ic || $c, 'PLUGIN_OMNIFLOW_LIVE_EXCL_SAVED') } || 'Blocked.')
                                    : (eval { Slim::Utils::Strings::cstring($ic || $c, 'PLUGIN_OMNIFLOW_TEST_ERROR') } || 'Error.');
                                my $out = { type => 'opml', title => $msg, items => [{ type => 'text', name => $msg }] };
                                $icb->($out) if $icb && ref $icb eq 'CODE';
                                return $out;
                            },
                        };
                    }
                    if ($mTrack->{title}) {
                        my $exactTok = $mTrack->{artist} ? "$mTrack->{artist} - $mTrack->{title}" : $mTrack->{title};
                        push @items, {
                            type => 'link',
                            name => "$blkTLbl: $exactTok",
                            url  => sub {
                                my ($ic, $icb) = @_;
                                my $res = excludeFromProfile({ player => ($ic || $c)->id, profileId => $mRound->{profileId} || '', field => 'track', value => $exactTok, action => 'add' });
                                my $msg = ($res && ($res->{status} || '') eq 'ok')
                                    ? (eval { Slim::Utils::Strings::cstring($ic || $c, 'PLUGIN_OMNIFLOW_LIVE_EXCL_SAVED') } || 'Blocked.')
                                    : (eval { Slim::Utils::Strings::cstring($ic || $c, 'PLUGIN_OMNIFLOW_TEST_ERROR') } || 'Error.');
                                my $out = { type => 'opml', title => $msg, items => [{ type => 'text', name => $msg }] };
                                $icb->($out) if $icb && ref $icb eq 'CODE';
                                return $out;
                            },
                        };
                    }
                    my $cands = $mRound->{topCandidates} || [];
                    if (@$cands) {
                        my $altsLbl = eval { Slim::Utils::Strings::cstring($c, 'PLUGIN_OMNIFLOW_MENU_TOP5_ALTS') } || 'Top 5 alternatives';
                        my @altItems;
                        for my $ci (0 .. $#$cands) {
                            my $cand = $cands->[$ci];
                            my $cName = ($cand->{artist} ? $cand->{artist} . ' - ' : '') . ($cand->{title} || $cand->{url} || '');
                            push @altItems, {
                                type => 'link',
                                name => ($ci + 1) . '. ' . $cName . _formatNativeScoreSuffix($cand->{scoreInfo}, $c),
                                url  => sub {
                                    my ($ic, $icb) = @_;
                                    my $res = replaceLiveDstmTrack({ player => ($ic || $c)->id, seq => $mRound->{seq}, replaceIndex => $mIdx, candidateUrl => $cand->{url} });
                                    my $msg;
                                    if ($res && ($res->{status} || '') eq 'ok') {
                                        $msg = eval { Slim::Utils::Strings::cstring($ic || $c, 'PLUGIN_OMNIFLOW_LIVE_REPLACED_OK') } || 'Replaced.';
                                    }
                                    else {
                                        my $err = ($res && $res->{error}) ? $res->{error} : 'replace_failed';
                                        my $mKey = $err eq 'shuffle_enabled'
                                            ? 'PLUGIN_OMNIFLOW_LIVE_SHUFFLE_ENABLED'
                                            : ($err eq 'not_in_playlist' ? 'PLUGIN_OMNIFLOW_LIVE_NOT_IN_PLAYLIST' : 'PLUGIN_OMNIFLOW_TEST_ERROR');
                                        $msg = eval { Slim::Utils::Strings::cstring($ic || $c, $mKey) } || 'Error.';
                                    }
                                    my $out = { type => 'opml', title => $msg, items => [{ type => 'text', name => $msg }] };
                                    $icb->($out) if $icb && ref $icb eq 'CODE';
                                    return $out;
                                },
                            };
                        }
                        push @items, {
                            type => 'link',
                            name => $altsLbl . ' (' . scalar(@$cands) . ')',
                            url  => sub {
                                my ($ic, $icb) = @_;
                                my $out = { type => 'opml', title => $altsLbl, items => \@altItems };
                                $icb->($out) if $icb && ref $icb eq 'CODE';
                                return $out;
                            },
                        };
                    }
                }
            }

            if (!@items) {
                if (@$rounds) {
                    my $r0 = $rounds->[0];
                    my $sel0 = $r0->{selected} || [];
                    for my $tr (@$sel0) {
                        push @items, {
                            type => 'text',
                            name => ($tr->{artist} ? $tr->{artist} . ' - ' : '') . ($tr->{title} || $tr->{url} || '') . _formatNativeScoreSuffix($tr->{scoreInfo}, $c),
                        };
                    }
                }
                else {
                    push @items, {
                        type => 'text',
                        name => eval { Slim::Utils::Strings::cstring($c, 'PLUGIN_OMNIFLOW_LIVE_EMPTY') } || 'No recent DSTM rounds recorded for this player yet.',
                    };
                }
            }

            my $opml = {
                type  => 'opml',
                title => $label,
                items => \@items,
            };
            if ($callback && ref $callback eq 'CODE') {
                $callback->($opml);
                return;
            }
            return $opml;
        },
    };

    my @jiveCmd = ('omniflow', 'menu');
    if (length $trackUrl) {
        my ($mRound, $mIdx) = _findLiveRoundForTrack($client, $trackUrl);
        if ($mRound) {
            @jiveCmd = ('omniflow', 'trackmenu', "$mRound->{seq}_$mIdx");
        }
    }
    $item->{jive} = {
        actions => {
            go => {
                player => 0,
                cmd    => \@jiveCmd,
            },
        },
    };

    return $item;
}

sub setMode {
    my ($class, $client, $method) = @_;
    if (($method || '') eq 'pop') {
        # Trampoline mode pushed INPUT.List; match LMS RandomPlay and pop cleanly.
        eval { Slim::Buttons::Common::popMode($client) };
        return;
    }
    my $profiles = _getProfiles();
    my $state = _getClientProfileState($client);
    my $mixLabel = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_MIX_FROM_PLAYING') } || 'Start mix from playing track';
    my $offLabel = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_PROFILE_OFF') } || 'Off (disable OmniFlow)';

    my @items = (
        {
            name   => $mixLabel,
            action => 'mixfromhere',
        },
        {
            name      => $offLabel,
            action    => 'setprofile',
            profileId => 'off',
            selected  => !$state->{enabled} ? 1 : 0,
        },
        map {
            {
                name      => $_->{name} || $_->{id},
                action    => 'setprofile',
                profileId => $_->{id},
                selected  => ($state->{enabled} && $state->{activeProfileId} eq $_->{id}) ? 1 : 0,
            }
        } @$profiles
    );

    my %params = (
        header   => 'PLUGIN_OMNIFLOW',
        listRef  => \@items,
        name     => sub {
            my ($c, $item) = @_;
            return ($item->{selected} ? '* ' : '') . ($item->{name} || '');
        },
        onRight  => sub {
            my ($c, $item) = @_;
            if (($item->{action} || '') eq 'mixfromhere') {
                startMixFromHere({ client => $c });
                eval { Slim::Buttons::Common::popModeTreeRight($c) };
                return;
            }
            setPlayerProfile({ client => $c, profileId => $item->{profileId} });
            my $nextState = _getClientProfileState($c);
            for my $it (@items) {
                if (($it->{action} || '') eq 'setprofile') {
                    $it->{selected} = ($it->{profileId} eq 'off')
                        ? (!$nextState->{enabled} ? 1 : 0)
                        : ($nextState->{enabled} && $nextState->{activeProfileId} eq $it->{profileId} ? 1 : 0);
                }
            }
            eval { $c->update() };
        },
        onPlay   => sub {
            my ($c, $item) = @_;
            if (($item->{action} || '') eq 'mixfromhere') {
                startMixFromHere({ client => $c });
            }
            else {
                setPlayerProfile({ client => $c, profileId => $item->{profileId} });
            }
        },
    );
    eval { Slim::Buttons::Common::pushModeLeft($client, 'INPUT.List', \%params) };
}

sub getDisplayName {
    return 'PLUGIN_OMNIFLOW';
}

# Main DSTM entrypoint called by LMS when player queue needs more tracks.
sub dontStopTheMusic {
    my ($client, $cb, $profileIdOverride, $seedOverride) = @_;

    my $cbCalled = 0;
    my $safeCb = sub {
        return if $cbCalled;
        $cbCalled = 1;
        my ($retClient, $urlsRef) = @_;
        $urlsRef = [] unless ref $urlsRef eq 'ARRAY';
        $cb->($retClient, $urlsRef) if $cb;
    };

    if (!$client) {
        $safeCb->($client, []);
        return;
    }

    my $ok = eval {
        my $profile = _getEffectiveProfile($client, $profileIdOverride);
        my $activeLibraryId = _getActiveLibraryId($client, $profile);

        # Trigger background taste cache refresh without blocking DSTM
        _refreshTasteCacheIfNeeded($profile);

        my $seedTracks = _collectSeedTracks($client);
        my $overrideUsed = 0;
        if ($seedOverride) {
            my $overrideObj = _resolveTrackObject($seedOverride);
            if ($overrideObj && $overrideObj->can('url') && _isLocalFileUrl($overrideObj->url)) {
                $seedTracks = [ $overrideObj, grep { $_->url ne $overrideObj->url } @$seedTracks ];
                $overrideUsed = 1;
            }
        }
        if (!scalar @$seedTracks) {
            $log->warn('No local seed tracks available on client ' . $client->id);
            $safeCb->($client, []);
            return 1;
        }

        my $cid = $client->id;
        my $baseCount = $clientAddedCount{$cid} || 0;
        my $expBaseCount = $baseCount - ($clientExplorationOffset{$cid} || 0);
        $expBaseCount = 0 if $expBaseCount < 0;
        my $wanted = $profile->{tracksToAdd} || 2;
        $wanted = _getExplorationStepWanted($profile, $expBaseCount, $wanted) unless $overrideUsed;
        my $unratedSlots = 0;
        my $journeyTarget = '';
        my $explorationNote = '';
        my $jMode = $profile->{journeyMode} || 'off';

        if (!$overrideUsed) {
            my $lblJourney  = _explText($client, 'JOURNEY', 'Journey');
            my $lblSkipped  = _explText($client, 'SKIPPED', 'skipped');
            my $lblFallback = _explText($client, 'FALLBACK', 'fallback');
            my $lblSeedJump = _explText($client, 'SEED_JUMP', 'Seed jump');
            my $lblDrift    = _explText($client, 'DRIFT', 'Drift');
            if ($jMode eq 'genre_journey') {
                my $route = _parseGenreJourney($profile->{genreJourney} || '');
                my ($tgt, $stepIn, $stepsTotal) = _getJourneyTargetGenre($profile, $expBaseCount);
                if (defined $tgt && length $tgt && @$route) {
                    my $startIdx = 0;
                    my $tgtNorm = _normalizeGenreKey($tgt);
                    for my $i (0 .. $#$route) {
                        if (_normalizeGenreKey($route->[$i]) eq $tgtNorm) {
                            $startIdx = $i;
                            last;
                        }
                    }
                    my %curSeedSet = map { $_->url => 1 } @$seedTracks;
                    my $seedLimit = ($profile->{maxRetries} && $profile->{maxRetries} > 1) ? int($profile->{maxRetries}) : 3;
                    $seedLimit = 5 if $seedLimit > 5;
                    my $resolvedTarget = $tgt;
                    my $resolvedSeeds = [];
                    my @skippedSteps;
                    my $hopSeedOpts = { client => $client, recentSongKeysCache => {} };
                    for my $hop (0 .. $#$route) {
                        my $candIdx = ($startIdx + $hop) % scalar(@$route);
                        my $candGenre = $route->[$candIdx];
                        my $gSeeds = _findExplorationSeedTracks($profile, $activeLibraryId, $candGenre, '', \%curSeedSet, $seedLimit, $hopSeedOpts);
                        if ($gSeeds && @$gSeeds) {
                            $resolvedTarget = $candGenre;
                            $resolvedSeeds = $gSeeds;
                            last;
                        }
                        push @skippedSteps, $candGenre;
                    }
                    $journeyTarget = $resolvedTarget;
                    if (@$resolvedSeeds) {
                        my %chosenUrls = map { $_->url => 1 } @$resolvedSeeds;
                        $seedTracks = [ @$resolvedSeeds, grep { !$chosenUrls{$_->url} } @$seedTracks ];
                        if (@skippedSteps) {
                            $log->info(sprintf(
                                'Journey step "%s" has no eligible matches; skipping to "%s"',
                                join(', ', @skippedSteps),
                                $resolvedTarget
                            ));
                            $explorationNote = "$lblJourney: $resolvedTarget ($stepIn/$stepsTotal, $lblSkipped " . join(', ', @skippedSteps) . ')';
                        }
                        else {
                            $explorationNote = "$lblJourney: $resolvedTarget ($stepIn/$stepsTotal)";
                        }
                    }
                    else {
                        $log->info(sprintf(
                            'Journey route has no eligible matches starting at "%s"; falling back to current seed',
                            $tgt
                        ));
                        $explorationNote = "$lblJourney: $tgt ($stepIn/$stepsTotal, $lblFallback)";
                    }
                }
            }
            elsif (_isSeedJumpDue($profile, $expBaseCount)) {
                my @curGenres = $seedTracks->[0] ? _getTrackGenreNames($seedTracks->[0]) : ();
                my $curGenre = join('|', @curGenres);
                my %curSeedSet = map { $_->url => 1 } @$seedTracks;
                my $jumpSeed = _findExplorationSeedTrack($profile, $activeLibraryId, '', $curGenre, \%curSeedSet, { client => $client });
                if ($jumpSeed && $jumpSeed->can('url')) {
                    $seedTracks = [ $jumpSeed, grep { $_->url ne $jumpSeed->url } @$seedTracks ];
                    my @jGenres = _getTrackGenreNames($jumpSeed);
                    my $newGenre = @jGenres ? join(', ', @jGenres) : '';
                    $explorationNote = length $newGenre ? "$lblSeedJump: $newGenre" : $lblSeedJump;
                }
            }
            elsif ($jMode eq 'drift') {
                my $ds = defined $profile->{driftStrength} ? int($profile->{driftStrength}) : 40;
                $ds = 1 if $ds < 1;
                $ds = 100 if $ds > 100;
                $explorationNote = "$lblDrift: $ds%";
            }
        }

        if (($profile->{unratedMode} || 'exclude') eq 'ratio') {
            my $uCount = $profile->{unratedRatioCount} || 0;
            my $uInterval = $profile->{unratedRatioInterval} || 10;
            $uInterval = 1 if $uInterval < 1;
            $uCount = $uInterval if $uCount > $uInterval;
            if ($uCount > 0) {
                for my $slot (0 .. ($wanted - 1)) {
                    my $pos = ($baseCount + $slot) % $uInterval;
                    $unratedSlots++ if $pos >= ($uInterval - $uCount);
                }
            }
        }

        my %seedUrlSet = map { $_->url => 1 } @$seedTracks;
        my $viewSize = length $activeLibraryId ? _getLibraryViewSize($activeLibraryId) : 0;
        my @extraViewSeeds;
        if (length $activeLibraryId && $viewSize > 0 && scalar @$seedTracks < 3) {
            my $sampledUrls = _getLibraryViewTrackUrls($activeLibraryId, 8);
            for my $u (@$sampledUrls) {
                next if $seedUrlSet{$u};
                my $t = _resolveTrackObject($u);
                next unless $t && $t->can('url');
                push @extraViewSeeds, $t;
                last if scalar @extraViewSeeds >= 3;
            }
        }

        my $state = {
            client          => $client,
            cb              => $safeCb,
            finalized       => 0,
            profile         => $profile,
            libraryId       => $activeLibraryId,
            libraryViewSize => $viewSize,
            seeds           => $seedTracks,
            extraViewSeeds  => \@extraViewSeeds,
            seedUrlSet      => \%seedUrlSet,
            attempt         => 0,
            maxRetries      => ($profile->{fallbackBehavior} || 'retry_next_seed') eq 'stop_strict'
                ? 1
                : ($profile->{maxRetries} || 3),
            wanted          => $wanted,
            unratedSlots    => $unratedSlots,
            journeyTarget   => $journeyTarget,
            explorationNote => $explorationNote,
            isSeedOverride  => $overrideUsed,
            selected             => [],
            fallbackJourneyRated => [],
            fallbackUnrated      => [],
            seenUrls        => {},
            triedSeeds      => {},
            latin1Retried   => {},
            tasteHits       => 0,
            tasteChecked    => 0,
            tasteCached     => 0,
            elapsedMs       => 0,
            skipStats       => {
                lines         => 0,
                dups          => 0,
                notInDb       => 0,
                libraryView   => 0,
                genre         => 0,
                excluded      => 0,
                duration      => 0,
                year          => 0,
                repeatDays    => 0,
                songVersion   => 0,
                unrated       => 0,
                unratedNoSlot => 0,
                ratingLow     => 0,
                notPopular    => 0,
                cooldown      => 0,
                genreCooldown => 0,
            },
        };

        $log->info(sprintf(
            'Starting DSTM mix (profile="%s", source=%s, libraryView="%s"%s%s) for client %s',
            ($profile->{name} || $profile->{id} || 'default'),
            ($profile->{mixSource} || 'musicip'),
            ($activeLibraryId || 'all'),
            (length $activeLibraryId ? ", libraryViewSize=$viewSize" : ''),
            (length $explorationNote ? ", $explorationNote" : ''),
            $cid
        ));

        # Seed URLs must never be immediately re-added
        $state->{seenUrls}->{$_->url} = 1 for @$seedTracks;

        _fetchNextMixBatch($state);
        return 1;
    };

    if (!$ok) {
        $log->error("Unhandled error in dontStopTheMusic (resetting DSTM active flag via empty callback): $@");
        $safeCb->($client, []);
    }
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
    if (ref $item eq 'HASH') {
        if ($item->{url}) {
            return eval { Slim::Schema->objectForUrl({ url => $item->{url} }) };
        }
        if (defined $item->{id} && length $item->{id}) {
            return eval { Slim::Schema->find('Track', $item->{id}) };
        }
    }
    return undef;
}

sub _isLocalFileUrl {
    my ($url) = @_;
    return 0 unless defined $url && length $url;
    return $url =~ m{^file://}i ? 1 : 0;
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
        if (!_isLocalFileUrl($url)) {
            $log->debug("Skipping non-local seed URL for acoustic mix: $url");
            return;
        }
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

sub _fetchNextMixBatch {
    my ($state) = @_;

    if (scalar @{$state->{selected}} >= $state->{wanted}) {
        _finalizeSelection($state);
        return;
    }

    if ($state->{attempt} >= $state->{maxRetries}) {
        _finalizeSelection($state);
        return;
    }

    my $profile = $state->{profile} || _buildLegacyProfile();
    my $source  = $profile->{mixSource} || 'musicip';

    if ($source eq 'bliss') {
        return _fetchBlissMix($state);
    }

    return _fetchMusicIpMix($state);
}

sub _pickSeedForAttempt {
    my ($state) = @_;
    my $profile  = $state->{profile} || _buildLegacyProfile();
    my $fallback = $profile->{fallbackBehavior} || 'retry_next_seed';
    my @seedPool = @{$state->{seeds}};
    if (length($state->{libraryId} || '') && $state->{extraViewSeeds} && @{$state->{extraViewSeeds}}) {
        push @seedPool, @{$state->{extraViewSeeds}};
    }
    my $seedCount = scalar @seedPool;
    my $seedIdx   = $fallback eq 'retry_next_seed'
        ? ($state->{attempt} % $seedCount)
        : 0;
    return $seedPool[$seedIdx];
}

sub _getAudioMediaDirs {
    my @dirs;
    my $mediaDirs = eval { Slim::Utils::Misc::getMediaDirs('audio') };
    if ($mediaDirs && ref $mediaDirs eq 'ARRAY') {
        for my $d (@$mediaDirs) {
            next unless defined $d && length $d;
            my $clean = $d;
            $clean =~ s{[\\/]+$}{};
            push @dirs, $clean if length $clean;
        }
    }
    my $lmsPrefix = $prefs->get('lmsPathPrefix') || '';
    $lmsPrefix =~ s{[\\/]+$}{};
    if (length $lmsPrefix && !grep { $_ eq $lmsPrefix } @dirs) {
        push @dirs, $lmsPrefix;
    }
    @dirs = sort { length($b) <=> length($a) } @dirs;
    return @dirs;
}

sub _trackToBlissPath {
    my ($track, $mediaDirsRef) = @_;
    return '' unless $track && $track->can('url');
    my $fullPath = _urlToFilePath($track->url);
    return '' unless defined $fullPath && length $fullPath;

    if ($mediaDirsRef && ref $mediaDirsRef eq 'ARRAY') {
        for my $dir (@$mediaDirsRef) {
            next unless defined $dir && length $dir;
            if (index($fullPath, $dir . '/') == 0 || index($fullPath, $dir . '\\') == 0) {
                my $rel = substr($fullPath, length($dir) + 1);
                $rel =~ s{\\}{/}g;
                return $rel;
            }
        }
    }

    if ($fullPath =~ m{^/music/(.+)$}) {
        return $1;
    }

    $fullPath =~ s{^/+}{};
    $fullPath =~ s{\\}{/}g;
    return $fullPath;
}

sub _blissPathToTrack {
    my ($rawPath, $mediaDirsRef) = @_;
    return (undef, '', '') unless defined $rawPath && length $rawPath;

    my $clean = $rawPath;
    $clean =~ s/^\s+|\s+$//g;
    return (undef, '', '') unless length $clean;

    if ($clean =~ m{^file://}) {
        my $tr = eval { Slim::Schema->objectForUrl({ url => $clean }) };
        return ($tr, _urlToFilePath($clean), $clean) if $tr;
        $log->is_debug && $log->debug("Bliss file:// lookup missed in LMS DB: $clean");
        return (undef, _urlToFilePath($clean), $clean);
    }

    if ($clean =~ m{^/} || $clean =~ m{^[A-Za-z]:[\\/]}) {
        my $url = Slim::Utils::Misc::fileURLFromPath($clean);
        my $tr = eval { Slim::Schema->objectForUrl({ url => $url }) };
        $log->is_debug && !$tr && $log->debug("Bliss absolute path lookup missed in LMS DB: $clean -> $url");
        return ($tr, $clean, $url);
    }

    if ($mediaDirsRef && ref $mediaDirsRef eq 'ARRAY') {
        for my $dir (@$mediaDirsRef) {
            next unless defined $dir && length $dir;
            my $sep = ($dir =~ m{\\} && $dir !~ m{/}) ? '\\' : '/';
            my $relNorm = $clean;
            $relNorm =~ s{/}{\\}g if $sep eq '\\';
            my $candPath = $dir . $sep . $relNorm;
            my $url = Slim::Utils::Misc::fileURLFromPath($candPath);
            my $tr = eval { Slim::Schema->objectForUrl({ url => $url }) };
            return ($tr, $candPath, $url) if $tr;
        }
        $log->is_debug && $log->debug("Bliss mediaDirs lookup missed for '$clean' across " . scalar(@$mediaDirsRef) . ' dir(s)');
    }

    my $fallbackPath = '/' . $clean;
    my $fallbackUrl = Slim::Utils::Misc::fileURLFromPath($fallbackPath);
    my $fallbackTrack = eval { Slim::Schema->objectForUrl({ url => $fallbackUrl }) };
    if ($log->is_debug) {
        $log->debug(sprintf(
            'Bliss path fallback for "%s" -> "%s" (found=%d)',
            $clean,
            $fallbackPath,
            ($fallbackTrack ? 1 : 0)
        ));
    }
    return ($fallbackTrack, $fallbackPath, $fallbackUrl);
}

sub _fetchBlissMix {
    my ($state) = @_;

    if (scalar @{$state->{selected}} >= $state->{wanted}) {
        _finalizeSelection($state);
        return;
    }

    if ($state->{attempt} >= $state->{maxRetries}) {
        _finalizeSelection($state);
        return;
    }

    my $profile   = $state->{profile} || _buildLegacyProfile();
    my $seedTrack = _pickSeedForAttempt($state);
    my $seedUrl   = $seedTrack->url;
    my @mediaDirs = _getAudioMediaDirs();

    $state->{triedSeeds}->{$seedUrl} = ($state->{triedSeeds}->{$seedUrl} || 0) + 1;
    $state->{attempt}++;

    my $rawCount = int($profile->{mixSize} || 50);
    my $count = $rawCount;
    if ($count > 50) {
        if (!$state->{blissCountClampLogged}) {
            $state->{blissCountClampLogged} = 1;
            $log->info("Bliss Mixer count clamped from $rawCount to 50 (Bliss API maximum).");
        }
        $count = 50;
    }
    $count = 1 if $count < 1;

    my $seedRel = _trackToBlissPath($seedTrack, \@mediaDirs);
    if (!length $seedRel) {
        $log->warn('Skipping Bliss Mixer seed with empty relative path: ' . ($seedUrl || 'unknown'));
        _fetchNextMixBatch($state);
        return;
    }
    my @previous;
    my $playlist = eval { Slim::Player::Playlist::playList($state->{client}) } || [];
    for my $item (reverse @$playlist) {
        my $t = _resolveTrackObject($item);
        next unless $t && $t->can('url') && $t->url ne $seedUrl;
        my $rel = _trackToBlissPath($t, \@mediaDirs);
        push @previous, $rel if length $rel;
        last if scalar @previous >= 5;
    }

    my $host    = $prefs->get('blissHost') || '127.0.0.1';
    my $port    = $prefs->get('blissPort') || 12000;
    my $timeout = $prefs->get('httpTimeoutSec') || 10;
    if ($state->{dryRun} && $state->{testJobId} && $profileTestJobs{$state->{testJobId}}) {
        my $job = $profileTestJobs{$state->{testJobId}};
        my $rem = ($job->{timeLimitSec} || 30) - tv_interval($job->{startedAt});
        $rem = 1 if $rem < 1;
        $timeout = int($rem) if $rem < $timeout;
        $timeout = 1 if $timeout < 1;
    }
    my $blissPluginEnabled = (
        Slim::Utils::PluginManager->isEnabled('Plugins::BlissMixer::Plugin')
        && $seedTrack->can('id')
        && defined $seedTrack->id
    ) ? 1 : 0;
    my $lmsAddr = eval {
        require Slim::Utils::Network;
        return Slim::Utils::Network::serverAddr();
    } || '';
    my $isLocalBlissHost = (
        $host eq '127.0.0.1'
        || lc($host) eq 'localhost'
        || (length($lmsAddr) && lc($host) eq lc($lmsAddr))
    );
    my $isLocalDefault = $isLocalBlissHost && int($port) == 12000;

    if ($blissPluginEnabled && ($isLocalDefault || $state->{blissHttpUnreachable})) {
        $log->info(sprintf(
            'Attempt %d/%d requesting Bliss Mixer mix via LMS BlissMixer plugin for seed "%s" (count=%d)',
            $state->{attempt},
            $state->{maxRetries},
            ($seedTrack->title || $seedUrl),
            $count
        ));
        _fetchBlissMixerCli($state, $seedTrack, $count, 'list', \@mediaDirs);
        return;
    }

    my $url = sprintf('http://%s:%d/api/mix', $host, $port);

    my $payload = {
        count           => $count + 0,
        tracks          => [ $seedRel ],
        previous        => \@previous,
        filtergenre     => $profile->{mixGenre} ? 1 : 0,
        filterxmas      => 0,
        min             => 0,
        max             => 0,
        shuffle         => 0,
        norepart        => 0,
        norepalb        => 0,
        forest          => 0,
        adaptiveweights => 0,
        genregroups     => [],
        allgenres       => 0,
    };
    my $jsonBody = to_json($payload);

    $log->info(sprintf(
        'Attempt %d/%d requesting Bliss Mixer mix for seed "%s" (count=%d): POST %s',
        $state->{attempt},
        $state->{maxRetries},
        ($seedTrack->title || $seedUrl),
        $count,
        $url
    ));

    my $http = Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $response = shift;
            _runGuarded($state, 'Bliss Mixer HTTP response', sub {
                _handleBlissHttpResponse($state, $seedTrack, $response->content, \@mediaDirs);
            });
        },
        sub {
            my ($httpObj, $error, $response) = @_;
            _runGuarded($state, 'Bliss Mixer HTTP error handler', sub {
                my $errText = defined $error ? "$error" : '';
                my $errCode = (blessed($response) && $response->can('code')) ? eval { $response->code } : undef;
                if (!defined $errCode && $errText =~ /\b([45]\d\d)\b/) {
                    $errCode = $1 + 0;
                }
                my $isHttpStatusError = defined $errCode ? 1 : 0;
                my $isEndpointMissing = (defined $errCode && ($errCode == 404 || $errCode == 405)) ? 1 : 0;
                if ($blissPluginEnabled && (!$isHttpStatusError || $isEndpointMissing)) {
                    $state->{blissHttpUnreachable} = 1;
                    if ($isEndpointMissing) {
                        $log->info("Bliss Mixer HTTP ($url) returned HTTP $errCode; falling back to LMS BlissMixer plugin.");
                    }
                    else {
                        $log->info("Bliss Mixer HTTP ($url) unreachable ($errText); falling back to LMS BlissMixer plugin.");
                    }
                    _fetchBlissMixerCli($state, $seedTrack, $count, 'list', \@mediaDirs);
                    return;
                }
                if ($isHttpStatusError) {
                    $log->error("Bliss Mixer HTTP ($url) returned error status ($errCode: $errText); not switching to LMS CLI fallback.");
                }
                else {
                    $log->error("Bliss Mixer request failed: $errText");
                }
                _fetchNextMixBatch($state);
            });
        },
        {
            timeout => $timeout,
        }
    );

    $http->post($url, 'Content-Type' => 'application/json; charset=utf-8', $jsonBody);
}

sub _handleBlissHttpResponse {
    my ($state, $seedTrack, $body, $mediaDirsRef) = @_;
    my $st = $state->{skipStats};
    my @lines = grep { defined $_ && $_ !~ /^\s*$/ } split(/\r?\n/, $body || '');
    $st->{lines} += scalar(@lines);
    $log->info('Bliss Mixer returned ' . scalar(@lines) . ' candidate path(s).');

    my @resolved;
    for my $rawPath (@lines) {
        $rawPath =~ s/^\s+|\s+$//g;
        my ($track, $lmsPath, $url) = _blissPathToTrack($rawPath, $mediaDirsRef);
        if (!$url) {
            $st->{notInDb}++;
            next;
        }
        if ($state->{seenUrls}->{$url}) {
            $st->{dups}++;
            next;
        }
        $state->{seenUrls}->{$url} = 1;
        if (!$track) {
            $st->{notInDb}++;
            $log->debug("Skip (not in LMS DB): $lmsPath");
            next;
        }
        push @resolved, {
            track   => $track,
            lmsPath => $lmsPath,
            url     => $url,
        };
    }

    _evaluateCandidateTracks($state, $seedTrack, \@resolved, 'Bliss Mixer');
}

sub _findBlissDbPath {
    my @candidates;
    my $prefsDir = eval { Slim::Utils::Prefs::dir() } || eval { require Slim::Utils::OSDetect; Slim::Utils::OSDetect::dirsFor('prefs') } || '';
    push @candidates, ($prefsDir . '/bliss.db') if length $prefsDir;
    my $cacheDir = eval { preferences('server')->get('cachedir') } || '';
    push @candidates, ($cacheDir . '/bliss.db') if length $cacheDir;
    for my $path (@candidates) {
        return $path if defined $path && length($path) && -e $path;
    }
    return '';
}

sub _diagnoseBlissDb {
    my ($state, $seedTrack, $cliCount, $mediaDirsRef) = @_;
    my $dbPath = _findBlissDbPath();
    my $seedRel = _trackToBlissPath($seedTrack, $mediaDirsRef);
    my $dbTracks = -1;
    my $seedInDb = 0;
    my $sampleFile = '';

    if (length $dbPath) {
        eval {
            require DBI;
            my $dbh = DBI->connect(
                "dbi:SQLite:dbname=$dbPath",
                '',
                '',
                { RaiseError => 0, PrintError => 0, ReadOnly => 1 }
            );
            if ($dbh) {
                my $sth = $dbh->prepare('SELECT COUNT(1) FROM TracksV2 WHERE COALESCE(Ignore, 0) = 0');
                if ($sth && $sth->execute()) {
                    ($dbTracks) = $sth->fetchrow_array();
                    $dbTracks = 0 unless defined $dbTracks;
                }
                $sth->finish() if $sth;

                if (length $seedRel) {
                    my $sthSeed = $dbh->prepare('SELECT rowid FROM TracksV2 WHERE File = ? LIMIT 1');
                    if ($sthSeed && $sthSeed->execute($seedRel)) {
                        my ($rid) = $sthSeed->fetchrow_array();
                        $seedInDb = 1 if defined $rid && $rid > 0;
                    }
                    $sthSeed->finish() if $sthSeed;
                }

                my $sthSample = $dbh->prepare('SELECT File FROM TracksV2 WHERE COALESCE(Ignore, 0) = 0 LIMIT 1');
                if ($sthSample && $sthSample->execute()) {
                    ($sampleFile) = $sthSample->fetchrow_array();
                    $sampleFile = '' unless defined $sampleFile;
                }
                $sthSample->finish() if $sthSample;

                $dbh->disconnect();
            }
        };
    }

    $log->info(sprintf(
        'Bliss Mixer diagnostic (read-only): cliCount=%s, blissDb=%s, dbTracks=%s, seedInDb=%d, seedRel="%s", sampleDbFile="%s"',
        (defined $cliCount ? $cliCount : 'undef'),
        (length $dbPath ? $dbPath : 'missing'),
        ($dbTracks >= 0 ? $dbTracks : 'unreadable'),
        $seedInDb,
        $seedRel,
        $sampleFile
    ));
}

sub _fetchBlissViaDstmPlugin {
    my ($state, $seedTrack) = @_;
    my $client = $state->{client};
    my $st = $state->{skipStats};
    my $profile = $state->{profile} || _buildLegacyProfile();

    if ($state->{blissDstmTried} || !Plugins::BlissMixer::Plugin->can('_dstmMix')) {
        return 0;
    }

    $state->{blissDstmTried} = 1;
    $log->info('Trying Plugins::BlissMixer::Plugin::_dstmMix as fallback candidate source.');

    my $called = 0;
    my $watchdogSub;
    my $finishDstm = sub {
        my ($urlsRef, $timedOut) = @_;
        return if $called;
        $called = 1;
        if ($watchdogSub) {
            _unregisterStateTimer($state, $state, $watchdogSub);
            undef $watchdogSub;
        }
        _runGuarded($state, 'Bliss Mixer (_dstmMix)', sub {
            $urlsRef = [] unless ref $urlsRef eq 'ARRAY';
            $st->{lines} += scalar(@$urlsRef);
            if ($timedOut) {
                $log->warn('Bliss Mixer (_dstmMix) timed out waiting for callback; continuing.');
            }
            else {
                $log->info('Bliss Mixer (_dstmMix) returned ' . scalar(@$urlsRef) . ' candidate URL(s).');
            }

            my @resolved;
            for my $u (@$urlsRef) {
                next unless defined $u && length $u;
                if ($state->{seenUrls}->{$u}) {
                    $st->{dups}++;
                    next;
                }
                $state->{seenUrls}->{$u} = 1;
                my $track = eval { Slim::Schema->objectForUrl({ url => $u }) };
                if (!$track) {
                    $st->{notInDb}++;
                    next;
                }
                push @resolved, {
                    track   => $track,
                    lmsPath => _urlToFilePath($u),
                    url     => $u,
                };
            }

            _evaluateCandidateTracks($state, $seedTrack, \@resolved, 'Bliss Mixer');
        });
    };

    my $deadlineSec = ($prefs->get('httpTimeoutSec') || 10) + 15;
    $watchdogSub = sub {
        $finishDstm->([], 1);
    };
    _registerStateTimer($state, $state, $watchdogSub);
    eval { Slim::Utils::Timers::setTimer($state, Time::HiRes::time() + $deadlineSec, $watchdogSub) };

    my $ok = eval {
        Plugins::BlissMixer::Plugin::_dstmMix(
            $client,
            sub {
                my ($retClient, $urlsRef) = @_;
                $finishDstm->($urlsRef, 0);
            },
            ($profile->{mixGenre} ? 1 : 0),
            0
        );
        return 1;
    };

    if (!$ok) {
        if ($watchdogSub) {
            _unregisterStateTimer($state, $state, $watchdogSub);
            undef $watchdogSub;
        }
        $log->warn("Bliss Mixer (_dstmMix) call failed: $@");
        return 0;
    }
    return 1;
}

sub _fetchBlissMixerCli {
    my ($state, $seedTrack, $count, $cliCmd, $mediaDirsRef) = @_;
    my $st = $state->{skipStats};
    my $client = $state->{client};
    $cliCmd ||= 'list';
    if (!$mediaDirsRef || ref $mediaDirsRef ne 'ARRAY') {
        my @dirs = _getAudioMediaDirs();
        $mediaDirsRef = \@dirs;
    }

    my $ok = eval {
        require Slim::Control::Request;
        my $clientId = (blessed($client) && $client->can('id')) ? $client->id : undef;
        my $req = Slim::Control::Request->new(
            $clientId,
            ['blissmixer', $cliCmd, 'track_id:' . $seedTrack->id, 'count:' . $count, 'tags:u']
        );
        my $handled = 0;
        my $pollSub;
        my $onDone = sub {
            return if $handled;
            $handled = 1;
            if ($pollSub) {
                _unregisterStateTimer($state, $state, $pollSub);
                undef $pollSub;
            }
            _runGuarded($state, "Bliss Mixer (LMS plugin $cliCmd)", sub {
                my $loop = $req->getResult('titles_loop');
                $loop = $req->getResult('tracks_loop') unless ref $loop eq 'ARRAY' && @$loop;
                $loop = [] unless ref $loop eq 'ARRAY';
                my $cliCount = $req->getResult('count');
                $st->{lines} += scalar(@$loop);
                if (!@$loop && eval { $req->isStatusError }) {
                    $log->warn('Bliss Mixer (LMS plugin ' . $cliCmd . ') CLI error: ' . (eval { $req->getStatusText } || 'unknown'));
                }
                $log->info("Bliss Mixer (LMS plugin $cliCmd) returned " . scalar(@$loop) . ' candidate track(s).');

                if (!@$loop && $cliCmd eq 'list') {
                    _fetchBlissMixerCli($state, $seedTrack, $count, 'mix', $mediaDirsRef);
                    return;
                }

                my @resolved;
                for my $item (@$loop) {
                    next unless ref $item eq 'HASH';
                    my $u = $item->{url} || '';
                    if (!length($u) && defined $item->{id}) {
                        my $trById = eval { Slim::Schema->find('Track', $item->{id}) };
                        $u = $trById->url if $trById && $trById->can('url');
                    }
                    if (!length($u)) {
                        $st->{notInDb}++;
                        next;
                    }
                    if ($state->{seenUrls}->{$u}) {
                        $st->{dups}++;
                        next;
                    }
                    $state->{seenUrls}->{$u} = 1;
                    my $track = eval { Slim::Schema->objectForUrl({ url => $u }) };
                    if (!$track) {
                        $st->{notInDb}++;
                        next;
                    }
                    push @resolved, {
                        track   => $track,
                        lmsPath => _urlToFilePath($u),
                        url     => $u,
                    };
                }

                if (!@resolved) {
                    if ($cliCmd eq 'list') {
                        _fetchBlissMixerCli($state, $seedTrack, $count, 'mix', $mediaDirsRef);
                        return;
                    }
                    if (!$state->{blissDiagnosed}->{$seedTrack->url}) {
                        $state->{blissDiagnosed}->{$seedTrack->url} = 1;
                        _diagnoseBlissDb($state, $seedTrack, $cliCount, $mediaDirsRef);
                    }
                    if (_fetchBlissViaDstmPlugin($state, $seedTrack)) {
                        return;
                    }
                }

                _evaluateCandidateTracks($state, $seedTrack, \@resolved, 'Bliss Mixer');
            });
        };
        $req->callbackFunction($onDone);
        $req->execute();
        if (!$handled && eval { $req->isStatusDone || $req->isStatusError }) {
            $onDone->();
        }
        elsif (!$handled) {
            my $deadline = Time::HiRes::time() + (($prefs->get('httpTimeoutSec') || 10) + 15);
            $pollSub = sub {
                return if $handled;
                if (eval { $req->isStatusDone || $req->isStatusError }) {
                    $onDone->();
                    return;
                }
                if (Time::HiRes::time() >= $deadline) {
                    $log->warn('Bliss Mixer (LMS plugin) timed out waiting for tracks.');
                    $onDone->();
                    return;
                }
                Slim::Utils::Timers::setTimer($state, Time::HiRes::time() + 0.25, $pollSub);
            };
            _registerStateTimer($state, $state, $pollSub);
            Slim::Utils::Timers::setTimer($state, Time::HiRes::time() + 0.25, $pollSub);
        }
        return 1;
    };

    if (!$ok) {
        $log->error("Bliss Mixer LMS CLI call failed: $@");
        _fetchNextMixBatch($state);
    }
}

sub _fetchMusicIpMix {
    my ($state) = @_;

    if (scalar @{$state->{selected}} >= $state->{wanted}) {
        _finalizeSelection($state);
        return;
    }

    if ($state->{attempt} >= $state->{maxRetries}) {
        _finalizeSelection($state);
        return;
    }

    my $profile   = $state->{profile} || _buildLegacyProfile();
    my $fallback  = $profile->{fallbackBehavior} || 'retry_next_seed';
    my $seedTrack = _pickSeedForAttempt($state);
    my $seedUrl   = $seedTrack->url;

    # Track how many times this exact seed was already queried (crucial for 1-track queues)
    my $seedRetry = $state->{triedSeeds}->{$seedUrl} || 0;
    $state->{triedSeeds}->{$seedUrl} = $seedRetry + 1;

    my $variety = defined $profile->{variety} ? $profile->{variety} : 0;
    my $sizeOverride = undef;
    my $rejectSizeOverride = undef;
    my $viewSize = $state->{libraryViewSize} || 0;
    my $hasSmallView = length($state->{libraryId} || '') && $viewSize > 0 && $viewSize <= 500;

    if ($hasSmallView) {
        my $baseSize = $profile->{mixSize} || 50;
        $sizeOverride = $baseSize < 200 ? 200 : $baseSize;
    }

    if ($fallback eq 'widen_variety') {
        $variety = $variety + ($state->{attempt} * 2);
        $variety = 9 if $variety > 9;
    }
    elsif ($seedRetry > 0 || ($hasSmallView && $state->{attempt} > 0)) {
        # Same seed is being retried or querying a small Library View: widen variety & relax rejectSize
        my $step = $seedRetry > 0 ? $seedRetry : $state->{attempt};
        $variety = $variety + ($step * 2);
        $variety = 9 if $variety > 9;
        my $baseSize = $profile->{mixSize} || 50;
        $sizeOverride = $baseSize * 2;
        $sizeOverride = ($hasSmallView ? 200 : 100) if $sizeOverride < ($hasSmallView ? 200 : 100);
        $sizeOverride = 200 if $sizeOverride > 200;
        $rejectSizeOverride = 0;
    }

    $state->{attempt}++;

    my $mixUrl = _buildMusicIpMixUrl($seedTrack, $variety, $sizeOverride, $rejectSizeOverride, 0, $profile);
    my $timeout = $prefs->get('httpTimeoutSec') || 10;
    if ($state->{dryRun} && $state->{testJobId} && $profileTestJobs{$state->{testJobId}}) {
        my $job = $profileTestJobs{$state->{testJobId}};
        my $rem = ($job->{timeLimitSec} || 30) - tv_interval($job->{startedAt});
        $rem = 1 if $rem < 1;
        $timeout = int($rem) if $rem < $timeout;
        $timeout = 1 if $timeout < 1;
    }

    $log->info(sprintf(
        'Attempt %d/%d requesting MusicIP mix for seed "%s" (variety=%d): %s',
        $state->{attempt},
        $state->{maxRetries},
        ($seedTrack->title || $seedUrl),
        $variety,
        $mixUrl
    ));

    my $sendRequest = sub {
        my ($self, $url, $isLatin1) = @_;
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                my $response = shift;
                _runGuarded($state, 'MusicIP HTTP response', sub {
                    _handleMusicIpResponse($state, $seedTrack, $response->content);
                });
            },
            sub {
                my ($httpObj, $error) = @_;
                _runGuarded($state, 'MusicIP HTTP error handler', sub {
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
                                1,
                                $profile
                            );
                            $log->info("Retrying MusicIP with ISO-8859-1 path encoding: $latin1Url");
                            $self->($self, $latin1Url, 1);
                            return;
                        }
                    }
                    $log->error("MusicIP request failed: $error");
                    _fetchNextMixBatch($state);
                });
            },
            {
                timeout => $timeout,
            }
        );

        $http->get($url);
    };

    $sendRequest->($sendRequest, $mixUrl, 0);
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
        return uri_escape_utf8($chars);
    }

    # Always emit single-encoded UTF-8 (never %C3%83%C2%A2)
    return uri_escape_utf8($chars);
}

sub _buildMusicIpMixUrl {
    my ($seedTrack, $variety, $sizeOverride, $rejectSizeOverride, $useLatin1, $profile) = @_;
    $profile ||= _buildLegacyProfile();

    my $host       = $prefs->get('musicipHost') || '127.0.0.1';
    my $port       = $prefs->get('musicipPort') || 10002;
    my $size       = defined $sizeOverride ? $sizeOverride : ($profile->{mixSize} || 50);
    my $style      = defined $profile->{style} ? $profile->{style} : 140;
    my $mixGenre   = $profile->{mixGenre} ? 1 : 0;
    my $rejectSize = defined $rejectSizeOverride
        ? $rejectSizeOverride
        : (defined $profile->{rejectSize} ? $profile->{rejectSize} : 12);
    my $rejectType = _normalizeRejectType($profile->{rejectType});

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
    my $st = $state->{skipStats};
    my @lines = grep { defined $_ && $_ !~ /^\s*$/ } split(/\r?\n/, $body || '');
    $st->{lines} += scalar(@lines);
    $log->info('MusicIP returned ' . scalar(@lines) . ' candidate path(s).');

    my @resolved;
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
        push @resolved, { lmsPath => $lmsPath, url => $url };
    }

    _evaluateCandidateTracks($state, $seedTrack, \@resolved, 'MusicIP');
}

sub _evaluateCandidateTracks {
    my ($state, $seedTrack, $candidatesRef, $sourceLabel) = @_;
    my $t0          = [gettimeofday];
    my $client      = $state->{client};
    my $profile     = $state->{profile} || _buildLegacyProfile();
    my $libraryId   = $state->{libraryId} || '';
    my $minRating   = defined $profile->{minRating} ? $profile->{minRating} : 0;
    my $unratedMode = $profile->{unratedMode} || 'exclude';
    my $repeatDays  = $profile->{trackRepeatDays} || 0;
    my $dedupeSongs = $profile->{dedupeSongVersions} ? 1 : 0;
    my $mixGenre    = $profile->{mixGenre};
    my $seedGenre   = $mixGenre ? ($seedTrack->genre ? $seedTrack->genre->name : '') : '';
    my $st          = $state->{skipStats};

    my $recentSongKeys;
    if ($dedupeSongs && $repeatDays > 0) {
        $state->{recentSongKeys}{$repeatDays} ||= _batchFetchRecentSongKeys($repeatDays);
        $recentSongKeys = $state->{recentSongKeys}{$repeatDays};
    }

    my $popMode      = $profile->{popularityMode} || 'off';
    my $popActive    = ($popMode ne 'off') ? 1 : 0;
    my $popThreshold = _getPopularityThreshold($profile->{popularityStrictness} || 'normal');
    my $popQueued    = 0;
    my $popChecked   = 0;
    my $popHits      = 0;
    my $popPending   = 0;
    if ($popActive && !$state->{dryRun}) {
        _refreshPopularityCacheIfNeeded($profile);
    }

    $state->{rejectedSamples} ||= [];
    $state->{_rejectedSeen}   ||= {};
    $state->{scoreByUrl}      ||= {};
    $state->{roundRunnerUps}  ||= [];

    $candidatesRef ||= [];
    my @urlsForBatch = map { $_->{url} } grep { $_ && $_->{url} } @$candidatesRef;
    my $metaMap      = _batchFetchPersistentMeta(\@urlsForBatch);
    my @eligibleRated;
    my @eligibleUnrated;

    my @resolvedTracks;
    for my $cand (@$candidatesRef) {
        my $lmsPath = $cand->{lmsPath};
        my $url     = $cand->{url};
        my $track   = $cand->{track} || Slim::Schema->objectForUrl({ url => $url });
        if (!$track) {
            $st->{notInDb}++;
            $log->debug("Skip (not in LMS DB): $lmsPath");
            next;
        }
        push @resolvedTracks, { track => $track, lmsPath => $lmsPath, url => $url };
    }

    my $viewSet;
    if (length $libraryId && @resolvedTracks) {
        my @trackIds = map { $_->{track}->can('id') ? $_->{track}->id : () } @resolvedTracks;
        $viewSet = _batchFetchLibraryViewTrackIds($libraryId, \@trackIds);
    }

    my %evalPopByUrl;
    for my $cand (@resolvedTracks) {
        my $lmsPath = $cand->{lmsPath};
        my $url     = $cand->{url};
        my $track   = $cand->{track};

        # Optional LMS Library View (Virtual Library) restriction (batched lookup)
        if (length $libraryId) {
            my $tid = $track->can('id') ? $track->id : undef;
            my $allowed = (defined $tid && $viewSet) ? $viewSet->{$tid} : _isTrackInLibraryView($track, $libraryId);
            if (!$allowed) {
                $st->{libraryView}++;
                _pushRejectedSample($state, $track, 'libraryView', $libraryId);
                $log->debug("Skip (outside library view '$libraryId'): " . $track->title);
                next;
            }
        }

        # Optional genre guard matching mixGenre behavior
        if ($mixGenre && $seedGenre) {
            my $candGenre = $track->genre ? $track->genre->name : '';
            if (lc($candGenre) ne lc($seedGenre)) {
                $st->{genre}++;
                _pushRejectedSample($state, $track, 'genre', $candGenre || '-');
                $log->debug("Skip (genre mismatch $candGenre != $seedGenre): " . $track->title);
                next;
            }
        }

        # Exclusion list (genres, artists, folders/paths, title/album keywords, compilations)
        if (_isExcludedTrack($track, $lmsPath, $profile)) {
            $st->{excluded}++;
            _pushRejectedSample($state, $track, 'excluded', '');
            next;
        }

        # Track duration filter (seconds, 0 = disabled)
        my $minDur = $profile->{minDurationSec} || 0;
        my $maxDur = $profile->{maxDurationSec} || 0;
        my $secs   = defined $track->secs ? $track->secs : 0;
        if ($minDur > 0 && $secs > 0 && $secs < $minDur) {
            $st->{duration}++;
            _pushRejectedSample($state, $track, 'duration', int($secs) . 's < ' . $minDur . 's');
            $log->debug(sprintf('Skip (too short %.0fs < %ds): %s', $secs, $minDur, $track->title));
            next;
        }
        if ($maxDur > 0 && $secs > 0 && $secs > $maxDur) {
            $st->{duration}++;
            _pushRejectedSample($state, $track, 'duration', int($secs) . 's > ' . $maxDur . 's');
            $log->debug(sprintf('Skip (too long %.0fs > %ds): %s', $secs, $maxDur, $track->title));
            next;
        }

        # Year / decade filter (local LMS tag and/or optional MusicBrainz original year, 0 = disabled)
        my $rawMinYear = int($profile->{minYear} || 0);
        my $rawMaxYear = int($profile->{maxYear} || 0);
        if ($rawMinYear > 0 || $rawMaxYear > 0) {
            my $minYear = ($rawMinYear > 0 && $rawMaxYear > 0 && $rawMinYear > $rawMaxYear) ? $rawMaxYear : $rawMinYear;
            my $maxYear = ($rawMinYear > 0 && $rawMaxYear > 0 && $rawMinYear > $rawMaxYear) ? $rawMinYear : $rawMaxYear;
            my $unkYearMode = $profile->{unknownYearMode} || 'allow';
            my $yrInfo = _resolveEffectiveTrackYear($track, $profile, $state->{dryRun});
            my $trYear = int($yrInfo->{year} || 0);
            if ($trYear <= 0) {
                # While MusicBrainz lookup is still pending on a cold cache, fail open so the mix doesn't deadlock
                if ($unkYearMode eq 'exclude' && !$yrInfo->{pending}) {
                    $st->{year} = ($st->{year} || 0) + 1;
                    _pushRejectedSample($state, $track, 'year', '?');
                    $log->debug('Skip (missing year, excluded): ' . $track->title);
                    next;
                }
            }
            elsif ($minYear > 0 && $trYear < $minYear) {
                $st->{year} = ($st->{year} || 0) + 1;
                _pushRejectedSample($state, $track, 'year', "$trYear < $minYear");
                $log->debug(sprintf('Skip (year %d [%s] < %d): %s', $trYear, ($yrInfo->{source} || 'tag'), $minYear, $track->title));
                next;
            }
            elsif ($maxYear > 0 && $trYear > $maxYear) {
                $st->{year} = ($st->{year} || 0) + 1;
                _pushRejectedSample($state, $track, 'year', "$trYear > $maxYear");
                $log->debug(sprintf('Skip (year %d [%s] > %d): %s', $trYear, ($yrInfo->{source} || 'tag'), $maxYear, $track->title));
                next;
            }
        }

        # Repeat-days guard using batched tracks_persistent.lastPlayed (Unix epoch seconds)
        if ($repeatDays > 0) {
            my $lastPlayed = _getTrackLastPlayed($track, $metaMap);
            if (defined $lastPlayed && $lastPlayed > 0) {
                my $ageSeconds = time() - $lastPlayed;
                if ($ageSeconds < ($repeatDays * 86400)) {
                    $st->{repeatDays}++;
                    _pushRejectedSample($state, $track, 'repeatDays', sprintf('%.1fd < %dd', ($ageSeconds / 86400), $repeatDays));
                    $log->debug(sprintf(
                        'Skip (played %.1f days ago < %d days): %s',
                        ($ageSeconds / 86400),
                        $repeatDays,
                        $track->title
                    ));
                    next;
                }
            }
            if ($dedupeSongs && $recentSongKeys) {
                my $sk = _buildSongVersionKey($track->artistName || '', $track->title || '');
                if ($sk && defined $recentSongKeys->{$sk}) {
                    my $ageSeconds = time() - $recentSongKeys->{$sk};
                    if ($ageSeconds < ($repeatDays * 86400)) {
                        $st->{songVersion}++;
                        _pushRejectedSample($state, $track, 'songVersion', sprintf('%.1fd < %dd', ($ageSeconds / 86400), $repeatDays));
                        $log->debug(sprintf(
                            'Skip (another version played %.1f days ago < %d days): %s',
                            ($ageSeconds / 86400),
                            $repeatDays,
                            $track->title
                        ));
                        next;
                    }
                }
            }
        }

        # Strict rating check against configured minRating (LMS 0-100 scale, 0 = no minimum)
        my $rating = _getTrackRating($track, $metaMap);
        my $isUnratedTrack = (!defined $rating || $rating <= 0) ? 1 : 0;
        if (!$isUnratedTrack && $rating < $minRating) {
            $st->{ratingLow}++;
            _pushRejectedSample($state, $track, 'ratingLow', int($rating) . ' < ' . int($minRating));
            $log->debug(sprintf('Skip (rating %d < %d): %s', $rating, $minRating, $track->title));
            next;
        }

        # Global Hits / Popularity check (works even with minRating=0 and unratedMode='allow')
        if ($popActive) {
            my $popInfo = _getTrackPopularityScore($track, $profile);
            $evalPopByUrl{$url} = int($popInfo->{score} || 0) if defined $url && length $url;
            $popChecked++;
            if ($popInfo->{pending}) {
                $popPending++;
                # Queue bounded async Last.fm / Deezer lookups for uncached tracks without blocking DSTM (skip outbound traffic during dry-run previews)
                if (!$state->{dryRun}) {
                    if ($popQueued < 6 && $popInfo->{needLastFm}) {
                        $popQueued += _queueLastFmArtistPopularityFetch($track->artistName || '');
                    }
                    if ($popQueued < 12 && $popInfo->{needDeezer}) {
                        $popQueued += _queueDeezerTrackPopularityFetch($track);
                    }
                }
                if ($popMode eq 'only' && $popInfo->{score} < $popThreshold) {
                    # Fail-open while any enabled source is still warming so mixes never stall at 0 tracks
                    $log->debug('Popularity cache warming (allowing temporarily): ' . ($track->title || ''));
                }
            }
            elsif ($popInfo->{score} > 0) {
                $popHits++;
            }

            if ($popMode eq 'only' && $popInfo->{hasAnyData} && !$popInfo->{pending} && $popInfo->{score} < $popThreshold) {
                $st->{notPopular} = ($st->{notPopular} || 0) + 1;
                _pushRejectedSample($state, $track, 'notPopular', int($popInfo->{score}) . ' < ' . $popThreshold);
                $log->debug(sprintf(
                    'Skip (not popular: %d < %d, src=%s): %s - %s',
                    $popInfo->{score},
                    $popThreshold,
                    ($popInfo->{source} || 'none'),
                    ($track->artistName || ''),
                    ($track->title || '')
                ));
                next;
            }
        }

        if ($isUnratedTrack) {
            if ($unratedMode eq 'ratio') {
                push @eligibleUnrated, $track;
            }
            elsif ($unratedMode eq 'allow') {
                push @eligibleRated, $track;
            }
            else {
                $st->{unrated}++;
                _pushRejectedSample($state, $track, 'unrated', '');
                $log->debug('Skip (unrated): ' . $track->title);
            }
            next;
        }

        push @eligibleRated, $track;
    }

    if ($popActive) {
        my $popSummaryMsg = sprintf(
            'Popularity summary: mode=%s, source=%s, threshold=%d, hits=%d/%d, skipped=%d, pending=%d, queued=%d',
            $popMode,
            ($profile->{popularitySource} || 'auto'),
            $popThreshold,
            $popHits,
            $popChecked,
            ($st->{notPopular} || 0),
            $popPending,
            $popQueued
        );
        if ($popMode eq 'only' && ($st->{notPopular} || 0) > 0) {
            $log->info($popSummaryMsg);
        }
        else {
            $log->debug($popSummaryMsg);
        }
    }

    # Optional hybrid re-ranking blending source acoustic rank with cached taste profile
    my $tasteSource = $profile->{tasteSource} || 'off';
    my $tasteWeight = $profile->{tasteWeight} || 0;
    my $attemptTasteChecked = 0;
    my $attemptTasteHits    = 0;
    if ($tasteSource ne 'off') {
        $state->{tasteCached} = _getTasteCacheCount($profile);
    }

    # Record pure acoustic rank BEFORE hybrid re-ranking so fallbackUnrated does not double-count taste
    my $unratedCount = scalar @eligibleUnrated;
    my @unratedWithRank;
    for my $i (0 .. ($unratedCount - 1)) {
        my $t = $eligibleUnrated[$i];
        my $acoustic = $unratedCount > 1 ? (100 - int(($i / $unratedCount) * 60)) : 100;
        my $pop = 0;
        if ($popMode eq 'prefer') {
            my $u = ($t->can('url') && defined $t->url) ? $t->url : '';
            $pop = (length($u) && exists $evalPopByUrl{$u}) ? $evalPopByUrl{$u} : (_getTrackPopularityScore($t, $profile)->{score} || 0);
            $evalPopByUrl{$u} = $pop if length $u;
        }
        push @unratedWithRank, {
            track    => $t,
            acoustic => $acoustic,
            pop      => $pop,
        };
    }

    my %evalScoreByUrl;
    my $useHybridSort = (($tasteSource ne 'off' && $tasteWeight > 0) || $popMode eq 'prefer') ? 1 : 0;
    my $w = $tasteWeight > 100 ? 1 : ($tasteWeight / 100);
    my $scoreAndSort = sub {
        my ($listRef) = @_;
        my $total = scalar @$listRef;
        return unless $total > 0;
        my @scored;
        for my $i (0 .. ($total - 1)) {
            my $t = $listRef->[$i];
            my $u = ($t->can('url') && defined $t->url) ? $t->url : '';
            my $acoustic = $total > 1 ? (100 - int(($i / $total) * 60)) : 100;
            my $base = $acoustic;
            my $tasteVal = 0;
            my $tasteBasis = 'off';
            if ($tasteSource ne 'off' && $tasteWeight > 0) {
                my $td = _getTasteScoreDetails($t, $profile);
                $tasteVal   = $td->{score} || 0;
                $tasteBasis = $td->{basis} || 'artist';
                $attemptTasteChecked++;
                $attemptTasteHits++ if $tasteVal > 0;
                $base = ((1 - $w) * $acoustic) + ($w * $tasteVal);
            }
            my $popVal = (length($u) && exists $evalPopByUrl{$u}) ? $evalPopByUrl{$u} : 0;
            my $hybrid = $base;
            if ($popMode eq 'prefer') {
                $popVal = (length($u) && exists $evalPopByUrl{$u})
                    ? $evalPopByUrl{$u}
                    : (_getTrackPopularityScore($t, $profile)->{score} || 0);
                $hybrid = (0.7 * $base) + (0.3 * $popVal);
            }
            if (length $u) {
                $evalScoreByUrl{$u} = {
                    acoustic   => int($acoustic),
                    taste      => int($tasteVal),
                    tasteBasis => $tasteBasis,
                    pop        => int($popVal),
                    total      => int($hybrid + 0.5),
                };
            }
            push @scored, [ $hybrid, $t ];
        }
        if ($useHybridSort && $total > 1) {
            @$listRef = map { $_->[1] } sort { $b->[0] <=> $a->[0] } @scored;
        }
    };
    $scoreAndSort->(\@eligibleUnrated);
    $scoreAndSort->(\@eligibleRated);

    # Apply v1.4.0 Flow Exploration & Journey ordering (hard filters already ran above).
    my $journeyMode = $profile->{journeyMode} || 'off';
    my $journeyTarget = $state->{journeyTarget} || '';
    my (@journeyMatchUnrated, @journeyRestUnrated);
    my (@journeyMatchRated,   @journeyRestRated);
    my $deferJourneyRest = (
        $journeyMode eq 'genre_journey'
        && length $journeyTarget
        && !$state->{dryRun}
    ) ? 1 : 0;
    my $hasMoreAttempts = (($state->{attempt} || 0) < ($state->{maxRetries} || 1)) ? 1 : 0;

    if ($journeyMode eq 'genre_journey' && length $journeyTarget) {
        my $useFamilies = exists $profile->{genreFamilies} ? ($profile->{genreFamilies} ? 1 : 0) : 1;
        my $splitByJourney = sub {
            my ($listRef, $matchRef, $restRef) = @_;
            for my $tr (@$listRef) {
                if (_trackMatchesGenreToken($tr, $journeyTarget, $useFamilies)) {
                    push @$matchRef, $tr;
                }
                else {
                    push @$restRef, $tr;
                }
            }
            @$listRef = (@$matchRef, @$restRef) if @$listRef > 1;
        };
        $splitByJourney->(\@eligibleUnrated, \@journeyMatchUnrated, \@journeyRestUnrated);
        $splitByJourney->(\@eligibleRated,   \@journeyMatchRated,   \@journeyRestRated);
    }
    elsif ($journeyMode eq 'drift') {
        my $ds = defined $profile->{driftStrength} ? int($profile->{driftStrength}) : 40;
        $ds = 1 if $ds < 1;
        $ds = 100 if $ds > 100;
        my $applyDrift = sub {
            my ($listRef) = @_;
            my $n = scalar @$listRef;
            return if $n <= 1;
            my $offset = int((($n - 1) * $ds) / 100 + 0.5);
            $offset = 1 if $offset < 1;
            $offset = $n - 1 if $offset >= $n;
            my @rotated = (@$listRef[$offset .. ($n - 1)], @$listRef[0 .. ($offset - 1)]);
            @$listRef = @rotated;
        };
        $applyDrift->(\@eligibleUnrated);
        $applyDrift->(\@eligibleRated);
    }

    $state->{tasteChecked} += $attemptTasteChecked;
    $state->{tasteHits}    += $attemptTasteHits;

    # Build cooldown snapshot once per response instead of once per candidate
    my $cooldownSnap = _buildCooldownSnapshot(
        $client,
        $state->{selected},
        $state->{seeds},
        $state->{dryRun} ? ($state->{dryRunHistory} || []) : undef
    );

    my %pickedUnratedUrls;
    my %pickedNowUrls;
    # 1. Fill scheduled unrated ratio slots first (matches production order)
    my @unratedPool = ($deferJourneyRest && $hasMoreAttempts) ? @journeyMatchUnrated : @eligibleUnrated;
    for my $track (@unratedPool) {
        last if scalar @{$state->{selected}} >= $state->{wanted};
        last if $state->{unratedSlots} <= 0;
        if (my $cd = _violatesCooldown($client, $track, $state->{selected}, $profile, $cooldownSnap, 0)) {
            my $cdReason = $cd == 3 ? 'genreCooldown' : ($cd == 2 ? 'songVersion' : 'cooldown');
            $st->{$cdReason} = ($st->{$cdReason} || 0) + 1;
            _pushRejectedSample($state, $track, $cdReason, '');
            next;
        }

        my $uGenre = join(', ', _getTrackGenreNames($track));
        $log->info(sprintf(
            'Accepted unrated ratio track "%s" by %s (genre=%s)',
            ($track->title || $track->url),
            ($track->artistName || 'Unknown'),
            (length $uGenre ? $uGenre : 'none')
        ));
        my $u = $track->url;
        my $si = $evalScoreByUrl{$u} ? { %{$evalScoreByUrl{$u}} } : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, total => 50 };
        $si->{route} = 'unrated_ratio';
        $state->{scoreByUrl}{$u} = $si;
        push @{$state->{selected}}, $track;
        _appendCooldownSnapshot($cooldownSnap, $track);
        $pickedUnratedUrls{$u} = 1;
        $pickedNowUrls{$u} = 1;
        $state->{unratedSlots}--;
    }

    # Save unscheduled unrated candidates as fallback in production (avoiding LMS Nummermix)
    if ($unratedMode eq 'ratio') {
        for my $entry (@unratedWithRank) {
            next if $pickedUnratedUrls{$entry->{track}->url};
            $st->{unratedNoSlot}++;
            push @{$state->{fallbackUnrated}}, $entry unless $state->{dryRun};
        }
    }

    # 2. Fill remaining slots with rated >= minRating tracks
    # In Genre Journey live mode, defer non-matching rated candidates across retry attempts
    # so subsequent target-genre seeds get a full chance before falling back to other genres.
    if ($deferJourneyRest && @journeyRestRated) {
        $state->{fallbackJourneyRated} ||= [];
        my %seenDeferredUrls = map {
            ($_ && $_->{track} && $_->{track}->can('url')) ? ($_->{track}->url => 1) : ()
        } @{$state->{fallbackJourneyRated}};
        my $deferredNew = 0;
        for my $rTrack (@journeyRestRated) {
            my $ru = $rTrack->url;
            next if !$ru || $seenDeferredUrls{$ru};
            $seenDeferredUrls{$ru} = 1;
            my $rRating = _getTrackRating($rTrack, $metaMap);
            my $rsi = $evalScoreByUrl{$ru}
                ? { %{$evalScoreByUrl{$ru}} }
                : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, total => 50 };
            $rsi->{route} = 'rated';
            push @{$state->{fallbackJourneyRated}}, {
                track     => $rTrack,
                rating    => $rRating,
                scoreInfo => $rsi,
                acoustic  => (defined $rsi->{acoustic} ? int($rsi->{acoustic}) : 50),
                total     => (defined $rsi->{total}    ? int($rsi->{total})    : 50),
            };
            $deferredNew++;
        }
        if (
            $hasMoreAttempts
            && $deferredNew > 0
            && (scalar(@{$state->{selected}}) + scalar(@journeyMatchRated)) < $state->{wanted}
        ) {
            $log->info(sprintf(
                'Journey "%s": deferring %d non-matching rated candidate(s) while retrying next seed (%d/%d attempts used).',
                $journeyTarget,
                $deferredNew,
                ($state->{attempt} || 0),
                ($state->{maxRetries} || 1)
            ));
        }
    }

    my @ratedPool = $deferJourneyRest ? @journeyMatchRated : @eligibleRated;
    my @genreCooldownBlocked;
    for my $track (@ratedPool) {
        last if scalar @{$state->{selected}} >= $state->{wanted};
        if (my $cd = _violatesCooldown($client, $track, $state->{selected}, $profile, $cooldownSnap, 0)) {
            my $cdReason = $cd == 3 ? 'genreCooldown' : ($cd == 2 ? 'songVersion' : 'cooldown');
            $st->{$cdReason} = ($st->{$cdReason} || 0) + 1;
            _pushRejectedSample($state, $track, $cdReason, '');
            push @genreCooldownBlocked, $track if $cd == 3;
            next;
        }

        my $rating = _getTrackRating($track, $metaMap);
        my $rGenre = join(', ', _getTrackGenreNames($track));
        $log->info(sprintf(
            'Accepted track "%s" by %s (rating=%s, genre=%s)',
            ($track->title || $track->url),
            ($track->artistName || 'Unknown'),
            (defined $rating ? $rating : 'unrated'),
            (length $rGenre ? $rGenre : 'none')
        ));
        my $u = $track->url;
        my $si = $evalScoreByUrl{$u} ? { %{$evalScoreByUrl{$u}} } : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, total => 50 };
        $si->{route} = 'rated';
        $state->{scoreByUrl}{$u} = $si;
        push @{$state->{selected}}, $track;
        _appendCooldownSnapshot($cooldownSnap, $track);
        $pickedNowUrls{$u} = 1;
        if ($state->{unratedSlots} > 0) {
            $state->{unratedSlots}--;
        }
    }

    # Safe fallback: if genreCooldown blocked every otherwise-eligible rated candidate,
    # relax genreCooldown only (never artist/album/track cooldown or hard filters).
    if (scalar(@{$state->{selected}}) < $state->{wanted} && @genreCooldownBlocked && _isGenreCooldownActive($profile)) {
        for my $track (@genreCooldownBlocked) {
            last if scalar @{$state->{selected}} >= $state->{wanted};
            next if $pickedNowUrls{$track->url};
            if (_violatesCooldown($client, $track, $state->{selected}, $profile, $cooldownSnap, 1)) {
                next;
            }
            my $u = $track->url;
            my $si = $evalScoreByUrl{$u} ? { %{$evalScoreByUrl{$u}} } : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, total => 50 };
            $si->{route} = 'rated';
            $state->{scoreByUrl}{$u} = $si;
            push @{$state->{selected}}, $track;
            _appendCooldownSnapshot($cooldownSnap, $track);
            $pickedNowUrls{$u} = 1;
            $state->{unratedSlots}-- if $state->{unratedSlots} > 0;
        }
    }

    # Capture up to 5 unused runner-ups per round for interactive steering & Live Top 5
    {
        $state->{roundRunnerUps} ||= [];
        my %seenRunner = map { ($_ && $_->{url}) ? ($_->{url} => 1) : () } @{$state->{roundRunnerUps}};
        $seenRunner{$_->url} = 1 for grep { $_ && $_->can('url') } @{$state->{selected}};
        my $collectRunnerUps = sub {
            my ($listRef, $routeName) = @_;
            for my $track (@$listRef) {
                last if scalar(@{$state->{roundRunnerUps}}) >= 5;
                next unless $track && $track->can('url');
                my $u = $track->url;
                next if $pickedNowUrls{$u} || $seenRunner{$u};
                next if _violatesCooldown($client, $track, $state->{selected}, $profile, $cooldownSnap);
                $seenRunner{$u} = 1;
                my $rating = _getTrackRating($track, $metaMap);
                my $si = $evalScoreByUrl{$u} ? { %{$evalScoreByUrl{$u}} } : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, total => 50 };
                $si->{route} = $routeName;
                push @{$state->{roundRunnerUps}}, _buildCandidateEntry($track, $si, $rating);
            }
        };
        $collectRunnerUps->(\@eligibleRated, 'rated');
        if (scalar(@{$state->{roundRunnerUps}}) < 5 && $unratedMode eq 'ratio') {
            $collectRunnerUps->(\@eligibleUnrated, 'unrated_ratio');
        }
    }

    $state->{elapsedMs} += int(tv_interval($t0) * 1000);
    _fetchNextMixBatch($state);
}

sub _buildCandidateEntry {
    my ($track, $scoreInfo, $rating) = @_;
    my $u = ($track && $track->can('url')) ? ($track->url || '') : '';
    my $isUnrated = (!defined $rating || $rating <= 0) ? 1 : 0;
    return {
        url       => $u,
        title     => ($track && $track->can('title'))      ? ($track->title || $u)      : $u,
        artist    => ($track && $track->can('artistName')) ? ($track->artistName || '') : '',
        album     => ($track && $track->can('albumname'))  ? ($track->albumname || '')  : '',
        genre     => ($track && $track->can('genre') && $track->genre) ? ($track->genre->name || '') : '',
        genres    => [ _getTrackGenreNames($track) ],
        secs      => ($track && $track->can('secs') && defined $track->secs) ? int($track->secs) : 0,
        rating    => ($isUnrated ? undef : int($rating)),
        unrated   => $isUnrated,
        scoreInfo => ($scoreInfo ? { %$scoreInfo } : { acoustic => 0, taste => 0, tasteBasis => 'off', pop => 0, total => 0, route => 'rated' }),
    };
}

sub _normalizeArtistKey {
    my ($name) = @_;
    return '' unless defined $name && length $name;
    my $s = lc($name);
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    1 while $s =~ s/^the (.+)$/$1/;
    return $s;
}

sub _normalizeAlbumKey {
    my ($name) = @_;
    return '' unless defined $name && length $name;
    my $s = lc($name);
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    return $s;
}

sub _normalizeGenreKey {
    my ($name) = @_;
    return '' unless defined $name && length $name;
    my $s = lc($name);
    $s =~ s/[-_]+/ /g;
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    return $s;
}

my %GENRE_FAMILIES = (
    'hip hop'    => [ 'hip hop', 'rap', 'trap', 'urban', 'boom bap', 'gangsta rap', 'old school hip hop', 'hiphop' ],
    'dance'      => [ 'dance', 'electronic', 'electronica', 'house', 'techno', 'edm', 'club', 'trance', 'eurodance', 'disco', 'electro', 'drum and bass', 'dnb', 'dubstep', 'garage' ],
    'electronic' => [ 'electronic', 'electronica', 'electro', 'house', 'techno', 'idm', 'ambient', 'downtempo', 'synthpop', 'synth pop', 'electropop', 'electro pop', 'drum and bass', 'dnb', 'trance', 'trip hop' ],
    'rock'       => [ 'rock', 'alternative', 'alternative rock', 'alt rock', 'indie', 'indie rock', 'classic rock', 'hard rock', 'punk', 'pop rock', 'grunge', 'garage rock', 'post punk', 'soft rock', 'progressive rock', 'prog rock', 'blues rock' ],
    'pop'        => [ 'pop', 'synthpop', 'synth pop', 'indie pop', 'electropop', 'electro pop', 'pop rock', 'teen pop', 'europop', 'dance pop', 'dream pop' ],
    'soul'       => [ 'soul', 'r&b', 'rnb', 'rhythm and blues', 'funk', 'motown', 'neo soul', 'urban' ],
    'r&b'        => [ 'r&b', 'rnb', 'rhythm and blues', 'soul', 'neo soul', 'motown', 'urban', 'contemporary r&b' ],
    'jazz'       => [ 'jazz', 'smooth jazz', 'fusion', 'bebop', 'swing', 'acid jazz', 'nu jazz', 'jazz fusion' ],
    'metal'      => [ 'metal', 'heavy metal', 'hard rock', 'thrash', 'death metal', 'black metal', 'nu metal', 'power metal' ],
    'country'    => [ 'country', 'americana', 'alt country', 'bluegrass', 'folk rock' ],
    'folk'       => [ 'folk', 'singer songwriter', 'acoustic', 'indie folk', 'americana' ],
    'reggae'     => [ 'reggae', 'dub', 'ska', 'dancehall', 'roots reggae' ],
    'classical'  => [ 'classical', 'orchestral', 'chamber', 'symphonic', 'opera', 'baroque' ],
    'ambient'    => [ 'ambient', 'chillout', 'downtempo', 'new age', 'lo fi', 'lofi' ],
    'blues'      => [ 'blues', 'blues rock', 'electric blues', 'rhythm and blues' ],
);

my @GENRE_SYNONYMS = (
    [ 'hip hop', 'hiphop', 'rap', 'trap', 'boom bap', 'gangsta rap', 'old school hip hop' ],
    [ 'r&b', 'rnb', 'rhythm and blues', 'neo soul', 'contemporary r&b', 'soul' ],
    [ 'synthpop', 'synth pop', 'electropop', 'electro pop', 'synthwave', 'synth wave' ],
    [ 'alternative', 'alternative rock', 'alt rock', 'indie', 'indie rock' ],
    [ 'disco', 'nu disco', 'italo disco', 'euro disco' ],
    [ 'hard rock', 'heavy rock' ],
    [ 'electronic', 'electronica', 'electro' ],
    [ 'dnb', 'drum and bass' ],
    [ 'lofi', 'lo fi' ],
);

my %EXPL_STRING_KEYS = (
    JOURNEY   => 'PLUGIN_OMNIFLOW_EXPL_JOURNEY',
    SEED_JUMP => 'PLUGIN_OMNIFLOW_EXPL_SEED_JUMP',
    DRIFT     => 'PLUGIN_OMNIFLOW_EXPL_DRIFT',
    SKIPPED   => 'PLUGIN_OMNIFLOW_EXPL_SKIPPED',
    FALLBACK  => 'PLUGIN_OMNIFLOW_EXPL_FALLBACK',
);

sub _explText {
    my ($client, $suffix, $defaultEn) = @_;
    my $strKey = $EXPL_STRING_KEYS{$suffix} || ('PLUGIN_OMNIFLOW_EXPL_' . ($suffix || ''));
    my $txt = eval { Slim::Utils::Strings::cstring($client, $strKey) };
    return (defined $txt && length $txt && $txt ne $strKey) ? $txt : $defaultEn;
}

sub _parseGenreJourney {
    my ($raw) = @_;
    return [] unless defined $raw && length $raw;
    my %seen;
    my @out;
    for my $part (split /(?:[,;\n]+|->)/, "$raw") {
        $part =~ s/^\s+|\s+$//g;
        next unless length $part;
        my $k = _normalizeGenreKey($part);
        next unless length $k;
        next if $seen{$k}++;
        push @out, $part;
        last if scalar(@out) >= 20;
    }
    return \@out;
}

sub _splitGenreStepAlternatives {
    my ($step) = @_;
    return [] unless defined $step && length $step;
    my %seen;
    my @out;
    for my $part (split /[|\/]/, "$step") {
        $part =~ s/^\s+|\s+$//g;
        next unless length $part;
        my $k = _normalizeGenreKey($part);
        next unless length $k;
        next if $seen{$k}++;
        push @out, $part;
    }
    return \@out;
}

sub _wordBoundaryIncludes {
    my ($haystack, $needle) = @_;
    return 0 unless defined $haystack && defined $needle && length $haystack && length $needle;
    return 1 if $haystack eq $needle;
    my $q = quotemeta($needle);
    return ($haystack =~ /(?:^|[^a-z0-9])$q(?:$|[^a-z0-9])/) ? 1 : 0;
}

sub _expandGenreToken {
    my ($token, $useFamilies) = @_;
    my $norm = _normalizeGenreKey($token);
    return [] unless length $norm;
    my %set = ($norm => 1);
    $set{'hip hop'}  = 1 if $norm eq 'hiphop';
    $set{'hiphop'}   = 1 if $norm eq 'hip hop';
    $set{'r&b'}      = 1 if $norm eq 'rnb';
    $set{'rnb'}      = 1 if $norm eq 'r&b';
    $set{'synthpop'} = 1 if $norm eq 'synth pop';
    $set{'synth pop'} = 1 if $norm eq 'synthpop';
    return [ keys %set ] unless $useFamilies;

    # Broad parent genres expand downward to their subgenres
    my @lookupKeys = keys %set;
    for my $lk (@lookupKeys) {
        if (my $members = $GENRE_FAMILIES{$lk}) {
            $set{$_} = 1 for @$members;
        }
    }

    # Equal peer synonym clusters expand mutually without pulling in broad parent genres
    for my $group (@GENRE_SYNONYMS) {
        my $hit = 0;
        OUTER_SYN: for my $lk (@lookupKeys) {
            for my $peer (@$group) {
                if ($lk eq $peer) {
                    $hit = 1;
                    last OUTER_SYN;
                }
            }
        }
        if ($hit) {
            $set{$_} = 1 for @$group;
        }
    }
    return [ keys %set ];
}

sub _matchesGenreToken {
    my ($trackGenre, $token, $useFamilies) = @_;
    my $g = _normalizeGenreKey($trackGenre);
    return 0 unless length $g;
    $useFamilies = 1 unless defined $useFamilies;
    my $alts = _splitGenreStepAlternatives($token);
    return 0 unless @$alts;

    for my $alt (@$alts) {
        my $terms = _expandGenreToken($alt, $useFamilies);
        for my $term (@$terms) {
            return 1 if _wordBoundaryIncludes($g, $term);
        }
    }
    return 0;
}

sub _getTrackGenreNames {
    my ($track) = @_;
    return () unless $track;
    my @names;
    my %seen;
    if ($track->can('genres')) {
        my @raw = eval { $track->genres };
        my @gObjs;
        for my $item (@raw) {
            next unless defined $item;
            if (ref($item) eq 'ARRAY') {
                push @gObjs, @$item;
            }
            elsif (blessed($item) && $item->can('all')) {
                my @allObjs = eval { $item->all };
                push @gObjs, @allObjs if @allObjs;
            }
            else {
                push @gObjs, $item;
            }
        }
        for my $g (@gObjs) {
            next unless $g;
            my $n = ref($g) && $g->can('name') ? ($g->name || '') : (!ref($g) ? "$g" : '');
            next unless length $n;
            my $k = lc($n);
            next if $seen{$k}++;
            push @names, $n;
        }
    }
    if (!@names && $track->can('genre') && $track->genre) {
        my $g = $track->genre;
        my $n = ref($g) && $g->can('name') ? ($g->name || '') : (!ref($g) ? "$g" : '');
        if (length $n && !$seen{lc($n)}++) {
            push @names, $n;
        }
    }
    return @names;
}

sub _trackMatchesGenreToken {
    my ($track, $token, $useFamilies) = @_;
    my @names = _getTrackGenreNames($track);
    for my $n (@names) {
        return 1 if _matchesGenreToken($n, $token, $useFamilies);
    }
    return 0;
}

sub _getLibraryGenresWithCounts {
    my ($limit) = @_;
    $limit = defined $limit ? int($limit) : 60;
    $limit = 1 if $limit < 1;
    $limit = 200 if $limit > 200;
    my $dbh = eval { Slim::Schema->dbh };
    return [] unless $dbh;
    my @genres;
    eval {
        my $sql = 'SELECT g.name, COUNT(DISTINCT gt.track) FROM genres g JOIN genre_track gt ON gt.genre = g.id GROUP BY g.id, g.name ORDER BY 2 DESC, g.name ASC LIMIT ?';
        my $rows = $dbh->selectall_arrayref($sql, undef, $limit);
        if ($rows && ref $rows eq 'ARRAY') {
            for my $r (@$rows) {
                next unless ref $r eq 'ARRAY' && defined $r->[0] && length $r->[0];
                push @genres, {
                    name  => "$r->[0]",
                    count => int($r->[1] || 0),
                };
            }
        }
    };
    return \@genres;
}

sub _isGenreCooldownActive {
    my ($profile) = @_;
    return 0 unless $profile && ref $profile eq 'HASH';
    my $cd = $profile->{genreCooldown} || 0;
    return 0 if $cd <= 0;
    return 0 if $profile->{mixGenre};
    return 0 if ($profile->{journeyMode} || 'off') eq 'genre_journey';
    return 1;
}

sub _getJourneyTargetGenre {
    my ($profile, $baseCount) = @_;
    return () unless $profile && ref $profile eq 'HASH';
    return () unless ($profile->{journeyMode} || 'off') eq 'genre_journey';
    my $genres = _parseGenreJourney($profile->{genreJourney} || '');
    return () unless @$genres;
    my $steps = defined $profile->{genreJourneySteps} ? int($profile->{genreJourneySteps}) : 3;
    $steps = 1 if $steps < 1;
    $steps = 20 if $steps > 20;
    my $count = defined $baseCount && $baseCount > 0 ? int($baseCount) : 0;
    my $idx = int($count / $steps) % scalar(@$genres);
    my $stepIn = ($count % $steps) + 1;
    return ($genres->[$idx], $stepIn, $steps);
}

sub _isSeedJumpDue {
    my ($profile, $baseCount) = @_;
    return 0 unless $profile && ref $profile eq 'HASH';
    return 0 unless ($profile->{journeyMode} || 'off') eq 'seed_jump';
    my $interval = defined $profile->{seedJumpInterval} ? int($profile->{seedJumpInterval}) : 5;
    $interval = 2 if $interval < 2;
    $interval = 50 if $interval > 50;
    my $count = defined $baseCount && $baseCount > 0 ? int($baseCount) : 0;
    return ($count > 0 && ($count % $interval) == 0) ? 1 : 0;
}

sub _getExplorationStepWanted {
    my ($profile, $baseCount, $wanted) = @_;
    $wanted = defined $wanted ? int($wanted) : 2;
    $wanted = 1 if $wanted < 1;
    return $wanted unless $profile && ref $profile eq 'HASH';
    my $count = defined $baseCount && $baseCount > 0 ? int($baseCount) : 0;
    my $jMode = $profile->{journeyMode} || 'off';
    if ($jMode eq 'genre_journey') {
        my $genres = _parseGenreJourney($profile->{genreJourney} || '');
        return $wanted unless @$genres;
        my $steps = defined $profile->{genreJourneySteps} ? int($profile->{genreJourneySteps}) : 3;
        $steps = 1 if $steps < 1;
        $steps = 20 if $steps > 20;
        my $stepRem = $steps - ($count % $steps);
        return ($stepRem > 0 && $stepRem < $wanted) ? $stepRem : $wanted;
    }
    elsif ($jMode eq 'seed_jump') {
        my $interval = defined $profile->{seedJumpInterval} ? int($profile->{seedJumpInterval}) : 5;
        $interval = 2 if $interval < 2;
        $interval = 50 if $interval > 50;
        my $toJump = $interval - ($count % $interval);
        return ($toJump > 0 && $toJump < $wanted) ? $toJump : $wanted;
    }
    return $wanted;
}

sub _findExplorationSeedTracks {
    my ($profile, $libraryId, $targetGenre, $avoidGenre, $excludeUrlRef, $limit, $opts) = @_;
    return [] unless $profile && ref $profile eq 'HASH';
    $excludeUrlRef ||= {};
    $opts = {} unless ref $opts eq 'HASH';
    $limit = defined $limit ? int($limit) : 1;
    $limit = 1 if $limit < 1;
    $limit = 10 if $limit > 10;
    my $wantTarget  = defined $targetGenre && length $targetGenre;
    my $wantAvoid   = defined $avoidGenre && length $avoidGenre;
    my $useFamilies = exists $profile->{genreFamilies} ? ($profile->{genreFamilies} ? 1 : 0) : 1;
    my $isDryRun    = $opts->{dryRun} ? 1 : 0;
    my $seedClient  = $opts->{client};
    my $dryRunHist  = (ref($opts->{dryRunHistory}) eq 'ARRAY') ? $opts->{dryRunHistory} : undef;

    my $dbh = eval { Slim::Schema->dbh };
    return [] unless $dbh;

    my @matchIds;
    my $hasGenreTable = 0;
    if ($wantTarget && $dbh->can('selectall_arrayref')) {
        my $dbhKey = (Scalar::Util::refaddr($dbh) || '0');
        my $nowT   = time();
        my $cached = $EXPL_GENRE_CACHE{$dbhKey};
        my $gRows;
        if ($cached && $cached->{dbh} && Scalar::Util::refaddr($cached->{dbh}) == Scalar::Util::refaddr($dbh) && ($nowT - $cached->{ts}) < 300) {
            $gRows = $cached->{rows};
        }
        else {
            my $rawRows = eval { $dbh->selectall_arrayref('SELECT id, name FROM genres') };
            if ($rawRows && ref $rawRows eq 'ARRAY') {
                my @validRows = grep { ref $_ eq 'ARRAY' && defined $_->[0] && $_->[0] =~ /^\d+$/ && defined $_->[1] } @$rawRows;
                $gRows = \@validRows;
                if (@validRows) {
                    $EXPL_GENRE_CACHE{$dbhKey} = { ts => $nowT, rows => $gRows, dbh => $dbh };
                    Scalar::Util::weaken($EXPL_GENRE_CACHE{$dbhKey}{dbh}) if ref $dbh;
                }
            }
        }
        if ($gRows && ref $gRows eq 'ARRAY' && @$gRows) {
            $hasGenreTable = 1;
            for my $gr (@$gRows) {
                next unless ref $gr eq 'ARRAY' && defined $gr->[0] && defined $gr->[1];
                push @matchIds, int($gr->[0]) if _matchesGenreToken($gr->[1], $targetGenre, $useFamilies);
            }
        }
    }
    return [] if $wantTarget && $hasGenreTable && !@matchIds;

    my $minRating      = defined $profile->{minRating} ? $profile->{minRating} : 0;
    my $unratedMode    = $profile->{unratedMode} || 'exclude';
    my $minDur         = $profile->{minDurationSec} || 0;
    my $maxDur         = $profile->{maxDurationSec} || 0;
    my $rawMinYear     = int($profile->{minYear} || 0);
    my $rawMaxYear     = int($profile->{maxYear} || 0);
    my $repeatDays     = int($profile->{trackRepeatDays} || 0);
    my $dedupeSongs    = $profile->{dedupeSongVersions} ? 1 : 0;
    my $popMode        = $profile->{popularityMode} || 'off';
    my $popActive      = ($popMode eq 'only') ? 1 : 0;
    my $popThreshold   = $popActive ? _getPopularityThreshold($profile->{popularityStrictness} || 'normal') : 0;
    my $recentSongKeys;
    if ($repeatDays > 0 && $dedupeSongs) {
        if (ref($opts->{recentSongKeysCache}) eq 'HASH') {
            $recentSongKeys = $opts->{recentSongKeysCache}{$repeatDays} ||= _batchFetchRecentSongKeys($repeatDays);
        }
        elsif (ref($opts->{recentSongKeys}) eq 'HASH') {
            $recentSongKeys = $opts->{recentSongKeys};
        }
        else {
            $recentSongKeys = _batchFetchRecentSongKeys($repeatDays);
        }
    }

    my $cdSnap;
    if ($seedClient && (($profile->{trackCooldown} || 0) > 0 || ($profile->{artistCooldown} || 0) > 0 || ($profile->{albumCooldown} || 0) > 0 || ($profile->{genreCooldown} || 0) > 0 || $dedupeSongs)) {
        if (ref($opts->{cdSnap}) eq 'HASH') {
            $cdSnap = $opts->{cdSnap};
        }
        else {
            $cdSnap = _buildCooldownSnapshot($seedClient, [], [], $dryRunHist);
            $opts->{cdSnap} = $cdSnap if ref($opts) eq 'HASH';
        }
    }

    my @found;
    my %seenFound;
    my %seenCandUrl;

    for my $batchLimit (25, 75, 150) {
        my @rawUrls;
        eval {
            if (@matchIds) {
                my $ph = join(',', ('?') x scalar(@matchIds));
                my $hasLib = (defined $libraryId && length $libraryId) ? 1 : 0;
                my $ratingSource = $prefs->get('ratingSource') || 'lms_persistent';
                my $joinTp = ($ratingSource eq 'lms_persistent' && ($minRating > 0 || $unratedMode eq 'exclude')) ? 1 : 0;
                my @where = ('t.audio = 1', "gt.genre IN ($ph)");
                my @baseArgs = (@matchIds);
                if ($hasLib) {
                    push @where, 'lt.library = ?';
                    push @baseArgs, $libraryId;
                }
                if ($minDur > 0) {
                    push @where, '(t.secs IS NULL OR t.secs = 0 OR t.secs >= ?)';
                    push @baseArgs, $minDur;
                }
                if ($maxDur > 0) {
                    push @where, '(t.secs IS NULL OR t.secs = 0 OR t.secs <= ?)';
                    push @baseArgs, $maxDur;
                }
                my $fromClause = 'tracks t JOIN genre_track gt ON gt.track = t.id'
                    . ($hasLib ? ' JOIN library_track lt ON lt.track = t.id' : '');
                my @prefWhere = @where;
                my @prefArgs  = @baseArgs;
                my $prefFrom  = $fromClause;
                if ($joinTp) {
                    $prefFrom .= ' LEFT JOIN tracks_persistent tp ON tp.url = t.url';
                    if ($minRating > 0 && $unratedMode eq 'exclude') {
                        push @prefWhere, 'tp.rating >= ?';
                        push @prefArgs, $minRating;
                    }
                    elsif ($minRating == 0 && $unratedMode eq 'exclude') {
                        push @prefWhere, 'tp.rating IS NOT NULL AND tp.rating > 0';
                    }
                    elsif ($minRating > 0) {
                        push @prefWhere, '(tp.rating IS NULL OR tp.rating <= 0 OR tp.rating >= ?)';
                        push @prefArgs, $minRating;
                    }
                }
                my $prefSql = "SELECT DISTINCT t.url FROM $prefFrom WHERE " . join(' AND ', @prefWhere) . ' ORDER BY RANDOM() LIMIT ?';
                my $tRows = eval { $dbh->selectall_arrayref($prefSql, undef, @prefArgs, $batchLimit) };
                if ($@ || !defined $tRows) {
                    my $fbSql = "SELECT DISTINCT t.url FROM $fromClause WHERE " . join(' AND ', @where) . ' ORDER BY RANDOM() LIMIT ?';
                    $tRows = eval { $dbh->selectall_arrayref($fbSql, undef, @baseArgs, $batchLimit) };
                }
                if ($tRows && ref $tRows eq 'ARRAY') {
                    for my $tr (@$tRows) {
                        push @rawUrls, $tr->[0] if ref $tr eq 'ARRAY' && defined $tr->[0] && length $tr->[0];
                    }
                }
            }
            else {
                my ($sql, @args);
                if (defined $libraryId && length $libraryId) {
                    $sql = 'SELECT t.url FROM library_track lt JOIN tracks t ON t.id = lt.track WHERE lt.library = ? AND t.audio = 1 ORDER BY RANDOM() LIMIT ?';
                    @args = ($libraryId, $batchLimit);
                }
                else {
                    $sql = 'SELECT t.url FROM tracks t WHERE t.audio = 1 ORDER BY RANDOM() LIMIT ?';
                    @args = ($batchLimit);
                }
                my $sth = $dbh->prepare_cached($sql);
                $sth->execute(@args);
                while (my ($u) = $sth->fetchrow_array) {
                    push @rawUrls, $u if defined $u && length $u;
                }
                $sth->finish;
            }
        };

        my @batchUrls;
        for my $u (@rawUrls) {
            next if $seenCandUrl{$u}++;
            next if $excludeUrlRef->{$u} || $seenFound{$u};
            push @batchUrls, $u;
        }
        last unless @batchUrls;

        my @localBatch = grep { _isLocalFileUrl($_) } @batchUrls;
        next unless @localBatch;

        my $metaMap = eval { _batchFetchPersistentMeta(\@localBatch) } || {};
        for my $u (@localBatch) {
            next if $excludeUrlRef->{$u} || $seenFound{$u};
            my $tr = _resolveTrackObject($u);
            next unless $tr && $tr->can('url');
            next if $wantTarget && !_trackMatchesGenreToken($tr, $targetGenre, $useFamilies);
            next if $wantAvoid && _trackMatchesGenreToken($tr, $avoidGenre, $useFamilies);
            my $lmsPath = $u;
            $lmsPath =~ s{^file://}{};
            $lmsPath = eval { uri_unescape($lmsPath) } || $lmsPath;
            next if _isExcludedTrack($tr, $lmsPath, $profile);
            my $secs = ($tr->can('secs') && defined $tr->secs) ? $tr->secs : 0;
            next if $minDur > 0 && $secs > 0 && $secs < $minDur;
            next if $maxDur > 0 && $secs > 0 && $secs > $maxDur;
            if ($rawMinYear > 0 || $rawMaxYear > 0) {
                my $minYear = ($rawMinYear > 0 && $rawMaxYear > 0 && $rawMinYear > $rawMaxYear) ? $rawMaxYear : $rawMinYear;
                my $maxYear = ($rawMinYear > 0 && $rawMaxYear > 0 && $rawMinYear > $rawMaxYear) ? $rawMinYear : $rawMaxYear;
                my $yrInfo = _resolveEffectiveTrackYear($tr, $profile, $isDryRun);
                my $trYear = int(($yrInfo && $yrInfo->{year}) || 0);
                if ($trYear <= 0) {
                    next if ($profile->{unknownYearMode} || 'allow') eq 'exclude' && !($yrInfo && $yrInfo->{pending});
                }
                else {
                    next if $minYear > 0 && $trYear < $minYear;
                    next if $maxYear > 0 && $trYear > $maxYear;
                }
            }
            if ($repeatDays > 0) {
                my $lastPlayed = _getTrackLastPlayed($tr, $metaMap);
                next if defined $lastPlayed && $lastPlayed > 0 && (time() - $lastPlayed) < ($repeatDays * 86400);
                if ($dedupeSongs && $recentSongKeys) {
                    my $sk = _buildSongVersionKey(($tr->can('artistName') ? ($tr->artistName || '') : ''), ($tr->can('title') ? ($tr->title || '') : ''));
                    next if $sk && defined $recentSongKeys->{$sk} && (time() - $recentSongKeys->{$sk}) < ($repeatDays * 86400);
                }
            }
            if ($minRating > 0 || $unratedMode eq 'exclude') {
                my $rt = _getTrackRating($tr, $metaMap);
                if (!defined $rt || $rt <= 0) {
                    next if $unratedMode eq 'exclude';
                }
                elsif ($minRating > 0 && $rt < $minRating) {
                    next;
                }
            }
            if ($popActive) {
                my $popInfo = _getTrackPopularityScore($tr, $profile);
                next if $popInfo->{hasAnyData} && !$popInfo->{pending} && ($popInfo->{score} || 0) < $popThreshold;
            }
            if ($cdSnap) {
                next if _violatesCooldown($seedClient, $tr, [], $profile, $cdSnap, 0) > 0;
            }
            $seenFound{$u} = 1;
            push @found, $tr;
            last if scalar(@found) >= $limit;
        }
        last if scalar(@found) >= $limit;
    }
    return \@found;
}

sub _findExplorationSeedTrack {
    my ($profile, $libraryId, $targetGenre, $avoidGenre, $excludeUrlRef, $opts) = @_;
    my $list = _findExplorationSeedTracks($profile, $libraryId, $targetGenre, $avoidGenre, $excludeUrlRef, 1, $opts);
    return ($list && @$list) ? $list->[0] : undef;
}

my $HAVE_NFD = eval { require Unicode::Normalize; 1 } ? 1 : 0;
my $SONG_PART_MARKER_RE = qr/^(?:part|pt\.?)\s+(?:\d+|[ivx]+)$/i;

my $SONG_VERSION_QUALIFIER = qr/(?:the|a|an|(?:19|20)\d{2}|\d+(?:st|nd|rd|th)|super|special|limited|collector'?s|extended|expanded|deluxe|anniversary|original|album|single|radio|club|dub|vip|official|full|short|long|clean|explicit|uncensored|instrumental|acoustic|unplugged|live|studio|demo|alternate|alt\.?|early|rough|re-?recorded|new|classic|mono|stereo|remaster(?:ed)?|re-?master(?:ed)?|remix(?:ed)?|rework(?:ed)?|remake|redo|redux|stripped|orchestral|symphonic|vocal|a\s+cappella|acappella|bonus|hidden|uk|us|eu|jp|international|japanese|american|british|european|digital|vinyl|cd|lp|ep|7"?|12"?|bbc|peel|mtv|npr|tiny\s+desk|kexp)/i;

my $SONG_VERSION_CORE = qr/(?:remaster(?:ed)?|re-?master(?:ed)?|remix(?:ed)?|mix|edit|version|ver\.?|cut|demo|take|alt\.?|alternate|live|acoustic|unplugged|instrumental|karaoke|mono|stereo|re-?recorded|rework(?:ed)?|remake|redo|redux|stripped|vocal|a\s+cappella|acappella|bonus\s+track|bonus|hidden\s+track|sessions?|edition|reissue|explicit|clean|ost|soundtrack)/i;

my $SONG_VERSION_TAIL_RE = qr/(?:^(?:$SONG_VERSION_QUALIFIER\s+)*$SONG_VERSION_CORE(?:\s+(?:(?:19|20)\d{2}|\d+|edition|reissue|version|ver\.?|mix|edit|remaster(?:ed)?|re-?master(?:ed)?|mono|stereo|deluxe|expanded|anniversary|bonus|track))*$|^(?:(?:recorded|performed)\s+)?(?:live|acoustic|unplugged|demo|session|sessions|re-?recorded)\s+(?:at|in|from|on|@)\s+.+$|^(?:19|20)\d{2}(?:\s+(?:edition|reissue|version|mix|master|remaster(?:ed)?|re-?master(?:ed)?))?$|^(?:feat\.?|ft\.?|featuring)\s+.+$|^(?:.+\s+)?(?:remix(?:ed)?|rework(?:ed)?|remaster(?:ed)?|re-?master(?:ed)?)(?:\s+(?:19|20)\d{2})?$)/i;

sub _normalizeSongTitle {
    my ($title) = @_;
    return '' unless defined $title && length $title;

    my $s = lc($title);
    if ($HAVE_NFD) {
        $s = Unicode::Normalize::NFD($s);
        $s =~ s/\pM//g;
    }
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    return '' unless length $s;

    my $fallback = $s;
    $fallback =~ s/[^\p{Alnum}\s]+/ /g;
    $fallback =~ s/\s+/ /g;
    $fallback =~ s/^\s+|\s+$//g;

    for (1 .. 6) {
        my $prev = $s;

        if ($s =~ /^(.*?)\s*[\(\[]\s*([^()\[\]]+?)\s*[\)\]]\s*$/) {
            my ($base, $inner) = ($1, $2);
            $base  =~ s/\s+$//;
            $inner =~ s/^\s+|\s+$//g;
            if (
                length($base)
                && $inner !~ $SONG_PART_MARKER_RE
                && $inner =~ $SONG_VERSION_TAIL_RE
            ) {
                $s = $base;
                next;
            }
        }

        if ($s =~ /^(.*?)\s+(?:-|\x{2013}|\x{2014})\s+([^-\x{2013}\x{2014}]+)$/) {
            my ($base, $tail) = ($1, $2);
            $base =~ s/\s+$//;
            $tail =~ s/^\s+|\s+$//g;
            if (
                length($base)
                && $tail !~ $SONG_PART_MARKER_RE
                && $tail =~ $SONG_VERSION_TAIL_RE
            ) {
                $s = $base;
                next;
            }
        }

        if ($s =~ /^(.*?)\s+(?:feat\.?|ft\.?|featuring)\s+.+$/i) {
            my $base = $1;
            $base =~ s/\s+$//;
            if (length($base)) {
                $s = $base;
                next;
            }
        }

        last if $s eq $prev;
    }

    my $norm = $s;
    $norm =~ s/[^\p{Alnum}\s]+/ /g;
    $norm =~ s/\s+/ /g;
    $norm =~ s/^\s+|\s+$//g;

    return length($norm) ? $norm : $fallback;
}

sub _buildSongVersionKey {
    my ($artist, $title) = @_;
    my $normTitle = _normalizeSongTitle($title);
    return '' unless length $normTitle;
    my $normArtist = _normalizeArtistKey($artist);
    return $normArtist . '::' . $normTitle;
}

sub _batchFetchRecentSongKeys {
    my ($repeatDays) = @_;
    my %recent;
    return \%recent unless $repeatDays && $repeatDays > 0;

    my $dbh = eval { Slim::Schema->dbh };
    return \%recent unless $dbh;

    my $cutoff = time() - ($repeatDays * 86400);

    # Fast single-query join avoiding N+1 objectForUrl calls on large histories
    my $joinedOk = eval {
        my $rows = $dbh->selectall_arrayref(
            'SELECT t.title, c.name, tp.lastPlayed FROM tracks_persistent tp JOIN tracks t ON t.url = tp.url LEFT JOIN contributors c ON c.id = t.primary_artist WHERE tp.lastPlayed >= ?',
            undef,
            $cutoff
        );
        return 0 unless $rows && ref $rows eq 'ARRAY';
        for my $row (@$rows) {
            next unless $row && defined $row->[0] && defined $row->[2] && $row->[2] > 0;
            my ($title, $artist, $lp) = ($row->[0], defined $row->[1] ? $row->[1] : '', $row->[2]);
            my $sk = _buildSongVersionKey($artist, $title);
            next unless $sk;
            if (!defined $recent{$sk} || $lp > $recent{$sk}) {
                $recent{$sk} = $lp;
            }
        }
        return 1;
    };
    my $joinErr = $@ || 'unavailable';
    return \%recent if $joinedOk;

    $log->debug("Recent song-key SQL join unavailable ($joinErr); falling back to per-URL lookup.");
    # Fallback for older/custom schemas where the join fails
    eval {
        my $rows = $dbh->selectall_arrayref(
            'SELECT url, lastPlayed FROM tracks_persistent WHERE lastPlayed >= ?',
            undef,
            $cutoff
        );
        if ($rows && ref $rows eq 'ARRAY') {
            for my $row (@$rows) {
                next unless $row && defined $row->[0] && defined $row->[1] && $row->[1] > 0;
                my ($url, $lp) = ($row->[0], $row->[1]);
                my $track = eval { Slim::Schema->objectForUrl({ url => $url }) };
                next unless $track && $track->can('title');
                my $artist = $track->can('artistName') ? ($track->artistName || '') : '';
                my $title  = $track->title || '';
                my $sk = _buildSongVersionKey($artist, $title);
                next unless $sk;
                if (!defined $recent{$sk} || $lp > $recent{$sk}) {
                    $recent{$sk} = $lp;
                }
            }
        }
    };

    return \%recent;
}

sub _refreshTasteCacheForAllProfiles {
    my $profiles = _getProfiles();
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
    return $cache->get($safeKey);
}

sub _cacheSet {
    my ($key, $val, $ttl) = @_;
    my $safeKey = _safeCacheKey($key);
    return unless length $safeKey;
    return $cache->set($safeKey, $val, $ttl);
}

sub _normalizeTasteLevel {
    my ($profile) = @_;
    my $level = $profile ? ($profile->{tasteLevel} || 'artist') : ($prefs->get('tasteLevel') || 'artist');
    return ($level eq 'track' || $level eq 'both') ? $level : 'artist';
}

sub _getTasteCacheCount {
    my ($profile) = @_;
    my $source = $profile ? ($profile->{tasteSource} || 'off') : ($prefs->get('tasteSource') || 'off');
    return 0 if $source eq 'off';
    my $range = $profile ? ($profile->{tasteRange} || 'year') : ($prefs->get('tasteRange') || 'year');
    my $level = _normalizeTasteLevel($profile);
    my $needArtists = ($level eq 'artist' || $level eq 'both') ? 1 : 0;
    my $needTracks  = ($level eq 'track'  || $level eq 'both') ? 1 : 0;
    my $count = 0;

    if ($source eq 'listenbrainz' || $source eq 'both') {
        my $lbUser = $prefs->get('listenbrainzUsername') || '';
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
        my $lfmUser = $prefs->get('lastfmUsername') || '';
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
            _runGuarded(undef, "$label cache response", sub {
                delete $tasteFetchInFlight{$ck};
                my $body = $res->content;
                if (!defined $body || $body !~ /\S/) {
                    _cacheSet($ck, {}, $emptyTtl);
                    $log->info(sprintf('Cached empty %s response (no content/204 for %ds) for key=%s', $label, $emptyTtl, $ck));
                    return;
                }
                my $data = eval { from_json($body) };
                if (!$data) {
                    _cacheSet($ck, {}, $errTtl);
                    $log->warn(sprintf('%s cache returned invalid JSON (caching empty for %ds)', $label, $errTtl));
                    return;
                }
                if (ref $data ne 'HASH') {
                    _cacheSet($ck, {}, $errTtl);
                    $log->warn(sprintf('%s cache returned non-object JSON (caching empty for %ds)', $label, $errTtl));
                    return;
                }
                if (defined $data->{error}) {
                    my $errMsg = ref $data->{error} eq 'HASH'
                        ? ($data->{error}{message} || $data->{error}{code} || 'unknown')
                        : ($data->{message} || $data->{error});
                    _cacheSet($ck, {}, $errTtl);
                    $log->warn(sprintf('%s cache returned API error (caching empty for %ds): %s', $label, $errTtl, _redactSecrets($errMsg)));
                    return;
                }
                my $scores = $opts->{parse}->($data);
                if (ref $scores ne 'HASH') {
                    _cacheSet($ck, {}, $errTtl);
                    $log->warn(sprintf('%s cache returned unexpected payload (caching empty for %ds)', $label, $errTtl));
                    return;
                }
                _cacheSet($ck, $scores, $ttlSec);
                $log->info($opts->{formatDone}->(scalar(keys %$scores)));
            });
        },
        sub {
            my ($httpErr, $error) = @_;
            _runGuarded(undef, "$label cache error", sub {
                delete $tasteFetchInFlight{$ck};
                _cacheSet($ck, {}, $errTtl);
                $log->warn("$label cache refresh failed (backing off for ${errTtl}s): " . _redactSecrets($error));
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
    my $source = $profile ? ($profile->{tasteSource} || 'off') : ($prefs->get('tasteSource') || 'off');
    return if $source eq 'off';

    my $ttlHours = $prefs->get('tasteCacheHours') || 24;
    $ttlHours = 1 if $ttlHours < 1;
    my $ttlSec = int($ttlHours * 3600);
    my $range  = $profile ? ($profile->{tasteRange} || 'year') : ($prefs->get('tasteRange') || 'year');
    my $level  = _normalizeTasteLevel($profile);
    my $needArtists = ($level eq 'artist' || $level eq 'both') ? 1 : 0;
    my $needTracks  = ($level eq 'track'  || $level eq 'both') ? 1 : 0;
    my $now    = time();

    if ($source eq 'listenbrainz' || $source eq 'both') {
        my $lbUser = $prefs->get('listenbrainzUsername') || '';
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
                            sub { $_[0]->{artist_name} ? _normalizeArtistKey($_[0]->{artist_name}) : '' }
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
                                    ? _buildSongVersionKey($_[0]->{artist_name}, $_[0]->{track_name})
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
        my $lfmUser = $prefs->get('lastfmUsername') || '';
        my $lfmKey  = $prefs->get('lastfmApiKey') || '';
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
                            sub { $_[0]->{name} ? _normalizeArtistKey($_[0]->{name}) : '' }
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
                                    ? _buildSongVersionKey($artistName, $trackName)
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
    my $source = $profile ? ($profile->{tasteSource} || 'off') : ($prefs->get('tasteSource') || 'off');
    return 0 if $source eq 'off';

    my $range = $profile ? ($profile->{tasteRange} || 'year') : ($prefs->get('tasteRange') || 'year');
    my $keyName = _normalizeArtistKey($artistName);
    my $rawKey  = lc($artistName);
    $rawKey =~ s/^\s+|\s+$//g;
    my $lbScore = 0;
    my $lfmScore = 0;

    if ($source eq 'listenbrainz' || $source eq 'both') {
        my $lbUser = $prefs->get('listenbrainzUsername') || '';
        $lbUser =~ s/^\s+|\s+$//g;
        if (length $lbUser) {
            my $map = _cacheGet("lb_artists_${lbUser}_${range}_500");
            if (ref $map eq 'HASH') {
                $lbScore = $map->{$keyName} || $map->{$rawKey} || 0;
            }
        }
    }

    if ($source eq 'lastfm' || $source eq 'both') {
        my $lfmUser = $prefs->get('lastfmUsername') || '';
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
    my $source = $profile ? ($profile->{tasteSource} || 'off') : ($prefs->get('tasteSource') || 'off');
    return 0 if $source eq 'off';

    my $range = $profile ? ($profile->{tasteRange} || 'year') : ($prefs->get('tasteRange') || 'year');
    my $songKey = _buildSongVersionKey($artistName, $title);
    return 0 unless length $songKey;
    my $lbScore = 0;
    my $lfmScore = 0;

    if ($source eq 'listenbrainz' || $source eq 'both') {
        my $lbUser = $prefs->get('listenbrainzUsername') || '';
        $lbUser =~ s/^\s+|\s+$//g;
        if (length $lbUser) {
            my $map = _cacheGet("lb_tracks_${lbUser}_${range}_1000");
            if (ref $map eq 'HASH') {
                $lbScore = $map->{$songKey} || 0;
            }
        }
    }

    if ($source eq 'lastfm' || $source eq 'both') {
        my $lfmUser = $prefs->get('lastfmUsername') || '';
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
    my $source = $profile ? ($profile->{tasteSource} || 'off') : ($prefs->get('tasteSource') || 'off');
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
    my $days = $prefs->get('popularityCacheDays');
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
    my $profiles = _getProfiles();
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
                my $data = eval { from_json($res->content) };
                return unless $data && ref $data->{payload} eq 'HASH' && ref $data->{payload}->{recordings} eq 'ARRAY';
                my %scores;
                my $list = $data->{payload}->{recordings};
                my $total = scalar(@$list) || 1;
                for my $i (0 .. $#$list) {
                    my $r = $list->[$i] or next;
                    my $artist = $r->{artist_name} || '';
                    my $title  = $r->{track_name} || '';
                    my $key = _buildSongVersionKey($artist, $title);
                    next unless length $key;
                    my $score = 100 - int(($i / $total) * 65);
                    $score = 35 if $score < 35;
                    $scores{$key} = $score if !defined $scores{$key} || $score > $scores{$key};
                }
                _cacheSet($recKey, \%scores, $ttlSec);
                $log->info(sprintf('Cached %d ListenBrainz global hit recordings (ttl=%dd)', scalar(keys %scores), int($ttlSec / 86400)));
            },
            sub {
                delete $popularityFetchInFlight{$recKey};
                my ($httpErr, $error) = @_;
                $log->warn("ListenBrainz global recordings refresh failed: $error");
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
                my $data = eval { from_json($res->content) };
                return unless $data && ref $data->{payload} eq 'HASH' && ref $data->{payload}->{artists} eq 'ARRAY';
                my %scores;
                my $list = $data->{payload}->{artists};
                my $total = scalar(@$list) || 1;
                for my $i (0 .. $#$list) {
                    my $a = $list->[$i] or next;
                    my $norm = _normalizeArtistKey($a->{artist_name} || '');
                    next unless length $norm;
                    my $score = 100 - int(($i / $total) * 65);
                    $score = 35 if $score < 35;
                    $scores{$norm} = $score if !defined $scores{$norm} || $score > $scores{$norm};
                }
                _cacheSet($artKey, \%scores, $ttlSec);
                $log->info(sprintf('Cached %d ListenBrainz global hit artists (ttl=%dd)', scalar(keys %scores), int($ttlSec / 86400)));
            },
            sub {
                delete $popularityFetchInFlight{$artKey};
                my ($httpErr, $error) = @_;
                $log->warn("ListenBrainz global artists refresh failed: $error");
            },
            { timeout => 10 }
        );
        $http->get($url);
    }
}

sub _queueLastFmArtistPopularityFetch {
    my ($artistName) = @_;
    return 0 unless defined $artistName && length $artistName;
    my $lfmKey = $prefs->get('lastfmApiKey') || '';
    $lfmKey =~ s/^\s+|\s+$//g;
    return 0 unless length $lfmKey;
    return 0 if $lfmKey eq $lastfmBadKey;

    my $normArtist = _normalizeArtistKey($artistName);
    return 0 unless length $normArtist;
    my $ck = "lfm_toptracks_${normArtist}";
    my $now = time();
    return 0 if defined _cacheGet($ck);
    return 0 if ($now - ($popularityFetchInFlight{$ck} || 0)) <= 120;

    $popularityFetchInFlight{$ck} = $now;
    my $ttlSec = _getPopularityCacheTtlSec();
    my $url = 'https://ws.audioscrobbler.com/2.0/';
    my $formBody = sprintf(
        'method=artist.gettoptracks&artist=%s&limit=25&autocorrect=1&api_key=%s&format=json',
        uri_escape_utf8($artistName),
        uri_escape_utf8($lfmKey)
    );
    my $http = Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $res = shift;
            _runGuarded(undef, 'Last.fm top tracks response', sub {
                my $data = eval { from_json($res->content) };
                my $lfmErr = (ref $data eq 'HASH' && defined $data->{error} && $data->{error} =~ /^\d+$/) ? int($data->{error}) : 0;
                if ($lfmErr == 10 || $lfmErr == 26) {
                    $lastfmBadKey = $lfmKey;
                    delete $popularityFetchInFlight{$ck};
                    $log->warn('Last.fm rejected the API key; skipping Last.fm until the key is changed.');
                    return;
                }
                unless (ref $data eq 'HASH' && (ref $data->{toptracks} eq 'HASH' || $lfmErr == 6)) {
                    # Leave $popularityFetchInFlight{$ck} set so transient errors back off for 120s
                    $log->debug("Last.fm top tracks returned invalid/error payload for '$artistName'; skipping cache.");
                    return;
                }
                delete $popularityFetchInFlight{$ck};
                my %scores;
                if (ref $data->{toptracks} eq 'HASH' && ref $data->{toptracks}->{track} eq 'ARRAY') {
                    my $list = $data->{toptracks}->{track};
                    my $total = scalar(@$list) || 1;
                    for my $i (0 .. $#$list) {
                        my $tr = $list->[$i] or next;
                        my $normTitle = _normalizeSongTitle($tr->{name} || '');
                        next unless length $normTitle;
                        # Rank 1 = 100, top 5 >= 80 (strict), top 10 >= 60 (normal), top 25 >= 35 (relaxed)
                        my $score = 100 - int(($i / ($total > 1 ? $total - 1 : 1)) * 65);
                        $score = 100 if $i == 0;
                        $score = 35 if $score < 35;
                        $scores{$normTitle} = $score if !defined $scores{$normTitle} || $score > $scores{$normTitle};
                    }
                }
                # Cache empty only on valid response or error 6 ("artist not found")
                _cacheSet($ck, \%scores, $ttlSec);
                $log->debug(sprintf('Cached %d Last.fm top tracks for "%s"', scalar(keys %scores), $artistName));
            });
        },
        sub {
            my ($httpErr, $error, $response) = @_;
            _runGuarded(undef, 'Last.fm top tracks error', sub {
                delete $popularityFetchInFlight{$ck};
                my $errText = defined $error ? "$error" : '';
                my $errCode = (blessed($response) && $response->can('code')) ? eval { $response->code } : undef;
                if ((defined $errCode && "$errCode" eq '403') || $errText =~ /\b403\b/) {
                    $lastfmBadKey = $lfmKey;
                    $log->warn('Last.fm rejected the API key (HTTP 403); skipping Last.fm until the key is changed.');
                }
                else {
                    $log->warn("Last.fm top tracks lookup failed for '$artistName': " . _redactSecrets($errText));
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

sub _extractDeezerTrackScore {
    my ($data, $normArtist, $normTitle) = @_;
    return { score => 0, rank => 0 } unless $data && ref $data eq 'HASH' && ref $data->{data} eq 'ARRAY';
    my $bestRank = 0;
    for my $item (@{$data->{data}}) {
        next unless ref $item eq 'HASH';
        my $itemArtist = (ref $item->{artist} eq 'HASH') ? ($item->{artist}{name} || '') : '';
        my $itemTitle  = defined $item->{title} ? $item->{title} : '';
        my $nItemArtist = _normalizeArtistKey($itemArtist);
        my $nItemTitle  = _normalizeSongTitle($itemTitle);
        next unless length($nItemArtist) && length($nItemTitle);

        if (length $normArtist) {
            next unless $nItemArtist eq $normArtist
                || (length($nItemArtist) >= 3 && index($normArtist, $nItemArtist) == 0)
                || (length($normArtist) >= 3 && index($nItemArtist, $normArtist) == 0);
        }
        if (length $normTitle) {
            next unless $nItemTitle eq $normTitle
                || (length($normTitle) >= 4 && index($nItemTitle, $normTitle) == 0)
                || (length($nItemTitle) >= 4 && index($normTitle, $nItemTitle) == 0);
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

    my $songKey    = _buildSongVersionKey($artist, $title);
    my $normArtist = _normalizeArtistKey($artist);
    my $normTitle  = _normalizeSongTitle($title);
    return 0 unless length $songKey;

    my $ck = "deezer_pop_${songKey}";
    return 0 if defined _cacheGet($ck);
    return 0 if $deezerPopInFlight{$ck};
    return 0 if scalar(@deezerPopQueue) >= 60;

    my $cleanTitle = $title;
    $cleanTitle =~ s/\s*[(\[](?:[^)\]]*\b(?:remaster(?:ed)?|remix|edit|live|demo|acoustic|mono|stereo|version|extended|instrumental|bonus|deluxe|anniversary|reissue)\b[^)\]]*)[)\]]\s*$//i;
    $cleanTitle =~ s/\s+-\s+.*\b(?:remaster(?:ed)?|remix|radio edit|live|demo|acoustic|extended|version)\b.*$//i;
    $cleanTitle = $title unless $cleanTitle =~ /\S/;
    (my $qArtist = $artist) =~ s/"/ /g;
    (my $qTitle  = $cleanTitle) =~ s/"/ /g;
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
                my $data = eval { from_json($res->content) };
                if (ref $data eq 'HASH' && ref $data->{error} eq 'HASH' && ($data->{error}{code} || 0) == 4) {
                    $deezerPopBackoffUntil = Time::HiRes::time() + $DEEZER_BACKOFF_SEC;
                    $log->debug("Deezer rate limit reached (code 4) for $item->{label}; backing off ${DEEZER_BACKOFF_SEC}s.");
                    delete $deezerPopInFlight{$ck};
                    _finishDeezerPopRequest($DEEZER_BACKOFF_SEC);
                    return;
                }
                delete $deezerPopInFlight{$ck};
                unless (ref $data eq 'HASH' && ref $data->{data} eq 'ARRAY') {
                    $log->debug("Deezer returned malformed/error payload for $item->{label}; skipping cache.");
                    _finishDeezerPopRequest($DEEZER_MIN_INTERVAL_SEC);
                    return;
                }
                my $parsed = _extractDeezerTrackScore($data, $item->{normArtist}, $item->{normTitle});
                _cacheSet($ck, $parsed, $ttlSec);
                $log->debug(sprintf('Cached Deezer popularity score=%d (rank=%d) for %s', $parsed->{score}, $parsed->{rank}, $item->{label}));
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
                    $log->debug("Deezer rate-limited ($errText) for $item->{label}; backing off ${DEEZER_BACKOFF_SEC}s.");
                    _finishDeezerPopRequest($DEEZER_BACKOFF_SEC);
                    return;
                }
                $log->debug("Deezer lookup failed for $item->{label}: $errText");
                _finishDeezerPopRequest($DEEZER_MIN_INTERVAL_SEC);
            },
            { timeout => 8 }
        );
        $http->get($item->{url});
    };
    if ($@ && !$handled++) {
        delete $deezerPopInFlight{$ck};
        $log->debug("Deezer request exception for $item->{label}: $@");
        _finishDeezerPopRequest($DEEZER_MIN_INTERVAL_SEC);
    }
}

sub _getTrackPopularityScore {
    my ($track, $profile) = @_;
    return { score => 0, source => '', hasAnyData => 0, pending => 0, needLastFm => 0, needDeezer => 0 } unless $track;
    my $artist = $track->can('artistName') ? ($track->artistName || '') : '';
    my $title  = $track->can('title')      ? ($track->title || '')      : '';
    my $normArtist = _normalizeArtistKey($artist);
    my $normTitle  = _normalizeSongTitle($title);
    my $songKey    = _buildSongVersionKey($artist, $title);

    my $eff = _effectivePopularitySource($profile);
    my $lfmKey = $prefs->get('lastfmApiKey') || '';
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

sub _getYearCacheTtlSec {
    my $days = $prefs->get('yearCacheDays');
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
    my $songKey = _buildSongVersionKey($artist, $title);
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
    my $ua       = 'Lyrion-OmniFlow/1.4.0 (https://github.com/CypherMK/Lyrion-OmniFlow)';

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
                my $data = eval { from_json($res->content) };
                unless (ref $data eq 'HASH' && !defined $data->{error}) {
                    $log->debug("MusicBrainz returned invalid/error payload for $item->{label}; skipping cache.");
                    _finishMusicBrainzRequest($MB_MIN_INTERVAL_SEC);
                    return;
                }
                my $yr = _extractEarliestYearFromMusicBrainz($data);
                _cacheSet($cacheKey, { year => $yr }, $ttlSec);
                if ($yr > 0) {
                    $log->debug(sprintf('Cached MusicBrainz original year %d for %s', $yr, $item->{label}));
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
                    if ($retries < $MB_MAX_RETRIES) {
                        $item->{retries} = $retries + 1;
                        push @musicbrainzYearQueue, $item;
                        $log->debug(sprintf(
                            'MusicBrainz rate-limited (%s) for %s; pausing %ds (retry %d/%d, streak=%d).',
                            $errText, $item->{label}, $musicbrainzBackoffSec, $item->{retries}, $MB_MAX_RETRIES, $musicbrainzConsecutive503
                        ));
                    }
                    else {
                        delete $musicbrainzYearInFlight{$cacheKey};
                        $log->debug(sprintf(
                            'MusicBrainz rate-limited (%s) for %s; max retries reached, pausing %ds (streak=%d).',
                            $errText, $item->{label}, $musicbrainzBackoffSec, $musicbrainzConsecutive503
                        ));
                    }
                    _finishMusicBrainzRequest($musicbrainzBackoffSec);
                    return;
                }

                delete $musicbrainzYearInFlight{$cacheKey};
                $log->debug("MusicBrainz year lookup failed for $item->{label}: $errText");
                _finishMusicBrainzRequest($MB_MIN_INTERVAL_SEC);
            },
            { timeout => 10 }
        );
        $http->get($item->{url}, 'User-Agent' => $ua);
    };
    if ($@) {
        if (!$handled++) {
            delete $musicbrainzYearInFlight{$cacheKey};
            $log->debug("MusicBrainz queue error: $@");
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
        _queueMusicBrainzYearFetch($track) unless $dryRun;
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
    _queueMusicBrainzYearFetch($track) unless $dryRun;
    return { year => 0, source => '', pending => 1 };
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

sub _parseLineList {
    my ($raw) = @_;
    return () unless defined $raw && $raw ne '';
    return grep { length $_ > 0 } map {
        my $s = $_;
        $s =~ s/^\s+|\s+$//g;
        $s;
    } split(/[\r\n]+/, $raw);
}

sub _normalizeExactText {
    my ($val) = @_;
    return '' unless defined $val && length $val;
    my $s = lc($val);
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    return $s;
}

sub _isExcludedTrack {
    my ($track, $lmsPath, $profile) = @_;
    $profile ||= _buildLegacyProfile();

    my @genres = _parseList($profile->{excludedGenres});
    if (@genres) {
        my @gList = map { lc($_) } _getTrackGenreNames($track);
        for my $g (@gList) {
            for my $entry (@genres) {
                if ($g eq $entry || index($g, $entry) >= 0) {
                    $log->debug("Skip (excluded genre '$entry'): " . $track->title);
                    return 1;
                }
            }
        }
    }

    my @artists = _parseList($profile->{excludedArtists});
    if (@artists) {
        my $a = lc($track->artistName || '');
        for my $entry (@artists) {
            if ($a eq $entry || index($a, $entry) >= 0) {
                $log->debug("Skip (excluded artist '$entry'): " . $track->title);
                return 1;
            }
        }
    }

    my @paths = _parseList($profile->{excludedPathPatterns});
    if (@paths) {
        my $p = lc($lmsPath || '');
        for my $entry (@paths) {
            if (index($p, $entry) >= 0) {
                $log->debug("Skip (excluded path '$entry'): " . $track->title);
                return 1;
            }
        }
    }

    my @exclTracks = _parseLineList($profile->{excludedTracks});
    if (@exclTracks) {
        my $candArtist = _normalizeArtistKey($track->artistName || '');
        my $candTitle  = _normalizeExactText($track->title || '');
        for my $rawEntry (@exclTracks) {
            if ($rawEntry =~ /^(.+?)\s+-\s+(.+)$/) {
                my $entryArtist = _normalizeArtistKey($1);
                my $entryTitle  = _normalizeExactText($2);
                if ($candArtist eq $entryArtist && $candTitle eq $entryTitle) {
                    $log->debug("Skip (excluded exact track '$rawEntry'): " . $track->title);
                    return 1;
                }
            }
            my $entryTitle = _normalizeExactText($rawEntry);
            if ($candTitle eq $entryTitle) {
                $log->debug("Skip (excluded exact track title '$rawEntry'): " . $track->title);
                return 1;
            }
        }
    }

    my @keywords = _parseList($profile->{excludedTitleKeywords});
    if (@keywords) {
        my $haystack = lc(($track->title || '') . ' ' . ($track->albumname || ''));
        for my $entry (@keywords) {
            if (index($haystack, $entry) >= 0) {
                $log->debug("Skip (excluded keyword '$entry'): " . $track->title);
                return 1;
            }
        }
    }

    if ($profile->{excludeCompilations}) {
        my $album = eval { $track->album };
        if ($album && eval { $album->compilation }) {
            $log->debug('Skip (compilation album): ' . $track->title);
            return 1;
        }
    }

    return 0;
}

sub _batchFetchPersistentMeta {
    my ($urlsRef) = @_;
    my %meta;
    return \%meta unless $urlsRef && @$urlsRef;

    my $dbh = eval { Slim::Schema->dbh };
    return \%meta unless $dbh;

    my $chunkSize = 250;
    for (my $i = 0; $i < @$urlsRef; $i += $chunkSize) {
        my $end = $i + $chunkSize - 1;
        $end = $#$urlsRef if $end > $#$urlsRef;
        my @slice = @{$urlsRef}[$i .. $end];
        next unless @slice;
        my $placeholders = join(',', ('?') x @slice);
        eval {
            my $rows = $dbh->selectall_arrayref(
                "SELECT url, rating, lastPlayed FROM tracks_persistent WHERE url IN ($placeholders)",
                undef,
                @slice
            );
            if ($rows && ref $rows eq 'ARRAY') {
                for my $row (@$rows) {
                    next unless $row && defined $row->[0];
                    $meta{$row->[0]} = {
                        rating     => $row->[1],
                        lastPlayed => $row->[2],
                    };
                }
            }
        };
    }

    return \%meta;
}

sub _getTrackLastPlayed {
    my ($track, $metaMap) = @_;
    my $url = $track->url;

    if ($metaMap && exists $metaMap->{$url}) {
        my $lp = $metaMap->{$url}->{lastPlayed};
        return (defined $lp && $lp > 0) ? $lp : undef;
    }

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
    my ($track, $metaMap) = @_;
    my $source = $prefs->get('ratingSource') || 'lms_persistent';
    my $url    = $track->url;

    if ($metaMap && exists $metaMap->{$url}) {
        my $r = $metaMap->{$url}->{rating};
        return $r if defined $r && $r > 0;
    }
    elsif (!$metaMap) {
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
    }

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

sub _buildCooldownSnapshot {
    my ($client, $pendingTracks, $seedTracks, $dryRunHistory) = @_;

    my @combined;
    my %seen;
    my %songKeys;

    if (defined $dryRunHistory && ref $dryRunHistory eq 'ARRAY') {
        for my $h (@$dryRunHistory) {
            next unless $h && $h->{url};
            $seen{$h->{url}} = 1;
            $songKeys{$h->{songKey}} = 1 if $h->{songKey};
            push @combined, $h;
        }
    }
    elsif ($client && $client->can('id')) {
        my $cid = $client->id;
        my $history = $clientHistory{$cid} || [];
        my $playlist = Slim::Player::Playlist::playList($client) || [];

        # Keep true chronological order (oldest -> newest):
        # 1) History entries that already left the live queue
        # 2) The live LMS playlist in playback order
        # This prevents pre-existing tracks at the top of a long queue from pushing
        # newly queued OmniFlow tracks out of the artist/album/track cooldown window.
        my @plEntries;
        my %plUrls;
        my %plSeen;
        # Walk backwards so duplicate queue URLs keep only their latest position and
        # never consume multiple slots inside the cooldown window.
        for my $rawItem (reverse @$playlist) {
            my $item = _resolveTrackObject($rawItem);
            next unless $item && $item->can('url');
            my $u = $item->url;
            my $artist = $item->artistName || '';
            my $title  = $item->can('title') ? ($item->title || '') : '';
            my $sk = _buildSongVersionKey($artist, $title);
            $songKeys{$sk} = 1 if $sk;
            next unless $u;
            next if $plSeen{$u}++;
            $plUrls{$u} = 1;
            my @gNorms = map { _normalizeGenreKey($_) } _getTrackGenreNames($item);
            my $gName  = @gNorms ? $gNorms[0] : '';
            unshift @plEntries, {
                url     => $u,
                artist  => _normalizeArtistKey($artist),
                album   => _normalizeAlbumKey($item->albumname || ''),
                genre   => $gName,
                genres  => \@gNorms,
                songKey => $sk,
            };
        }

        for my $h (@$history) {
            next unless $h && $h->{url};
            $seen{$h->{url}} = 1;
            $songKeys{$h->{songKey}} = 1 if $h->{songKey};
            next if $plUrls{$h->{url}};
            push @combined, $h;
        }

        for my $e (@plEntries) {
            $seen{$e->{url}} = 1;
            push @combined, $e;
        }
    }
    if ($seedTracks) {
        for my $s (@$seedTracks) {
            next unless $s && $s->can('url');
            my $artist = $s->can('artistName') ? ($s->artistName || '') : '';
            my $title  = $s->can('title') ? ($s->title || '') : '';
            my $sk = _buildSongVersionKey($artist, $title);
            $songKeys{$sk} = 1 if $sk;
        }
    }
    if ($pendingTracks) {
        for my $p (@$pendingTracks) {
            my $u = $p->url;
            my $artist = $p->artistName || '';
            my $title  = $p->can('title') ? ($p->title || '') : '';
            my $sk = _buildSongVersionKey($artist, $title);
            $songKeys{$sk} = 1 if $sk;
            next if !$u || $seen{$u};
            $seen{$u} = 1;
            my @gNorms = map { _normalizeGenreKey($_) } _getTrackGenreNames($p);
            my $gName  = @gNorms ? $gNorms[0] : '';
            push @combined, {
                url     => $u,
                artist  => _normalizeArtistKey($artist),
                album   => _normalizeAlbumKey($p->albumname || ''),
                genre   => $gName,
                genres  => \@gNorms,
                songKey => $sk,
            };
        }
    }

    return {
        combined => \@combined,
        seen     => \%seen,
        songKeys => \%songKeys,
    };
}

sub _appendCooldownSnapshot {
    my ($snap, $track) = @_;
    return unless $snap && $track && $track->can('url');
    my $u = $track->url;
    my $artist = $track->artistName || '';
    my $title  = $track->can('title') ? ($track->title || '') : '';
    my $sk = _buildSongVersionKey($artist, $title);
    $snap->{songKeys}->{$sk} = 1 if $sk;
    return if !$u || $snap->{seen}->{$u};
    $snap->{seen}->{$u} = 1;
    my @gNorms = map { _normalizeGenreKey($_) } _getTrackGenreNames($track);
    my $gName  = @gNorms ? $gNorms[0] : '';
    push @{$snap->{combined}}, {
        url     => $u,
        artist  => _normalizeArtistKey($artist),
        album   => _normalizeAlbumKey($track->albumname || ''),
        genre   => $gName,
        genres  => \@gNorms,
        songKey => $sk,
    };
}

sub _violatesCooldown {
    my ($client, $track, $pendingTracks, $profile, $snap, $ignoreGenreCooldown) = @_;
    $profile ||= _buildLegacyProfile();
    $snap    ||= _buildCooldownSnapshot($client, $pendingTracks);
    my $combined = $snap->{combined};

    my $trackCd     = $profile->{trackCooldown}  || 0;
    my $artistCd    = $profile->{artistCooldown} || 0;
    my $albumCd     = $profile->{albumCooldown}  || 0;
    my $genreCd     = (!$ignoreGenreCooldown && _isGenreCooldownActive($profile)) ? ($profile->{genreCooldown} || 0) : 0;
    my $dedupeSongs = $profile->{dedupeSongVersions} ? 1 : 0;

    my $candUrl     = $track->url;
    my $candArtist  = _normalizeArtistKey($track->artistName || '');
    my $candAlbum   = _normalizeAlbumKey($track->albumname  || '');
    my @candGenres  = grep { length $_ } map { _normalizeGenreKey($_) } _getTrackGenreNames($track);

    if ($dedupeSongs) {
        my $title = $track->can('title') ? ($track->title || '') : '';
        my $candSongKey = _buildSongVersionKey($track->artistName || '', $title);
        if ($candSongKey && $snap->{songKeys} && $snap->{songKeys}->{$candSongKey}) {
            $log->debug("Skip (duplicate song version in playlist): $title");
            return 2;
        }
    }

    if ($trackCd > 0) {
        my $start = @$combined > $trackCd ? @$combined - $trackCd : 0;
        for my $i ($start .. $#$combined) {
            return 1 if $combined->[$i]->{url} eq $candUrl;
        }
    }

    if ($artistCd > 0 && $candArtist) {
        my $start = @$combined > $artistCd ? @$combined - $artistCd : 0;
        for my $i ($start .. $#$combined) {
            my $histArtist = _normalizeArtistKey($combined->[$i]->{artist} || '');
            return 1 if $histArtist && $histArtist eq $candArtist;
        }
    }

    if ($albumCd > 0 && $candAlbum) {
        my $start = @$combined > $albumCd ? @$combined - $albumCd : 0;
        for my $i ($start .. $#$combined) {
            my $histAlbum = _normalizeAlbumKey($combined->[$i]->{album} || '');
            return 1 if $histAlbum && $histAlbum eq $candAlbum;
        }
    }

    if ($genreCd > 0 && @candGenres) {
        my %candGSet = map { $_ => 1 } @candGenres;
        my $start = @$combined > $genreCd ? @$combined - $genreCd : 0;
        for my $i ($start .. $#$combined) {
            my $entry = $combined->[$i];
            my @histGenres = ($entry->{genres} && ref $entry->{genres} eq 'ARRAY' && @{$entry->{genres}})
                ? @{$entry->{genres}}
                : (defined $entry->{genre} && length $entry->{genre} ? ($entry->{genre}) : ());
            for my $hg (@histGenres) {
                my $hgNorm = _normalizeGenreKey($hg || '');
                return 3 if $hgNorm && $candGSet{$hgNorm};
            }
        }
    }

    return 0;
}

sub _finalizeSelection {
    my ($state) = @_;
    return if !$state || $state->{finalized};
    $state->{finalized} = 1;
    _clearStateTimers($state);
    my $client = $state->{client};
    my $ok = eval {
        _finalizeSelectionImpl($state);
        return 1;
    };
    if (!$ok) {
        my $err = _redactSecrets($@ || 'unknown error');
        $log->error("Unhandled error in _finalizeSelection (resetting DSTM active flag via empty callback): $err");
        if ($state->{cb} && $client) {
            eval { $state->{cb}->($client, []) };
        }
    }
}

sub _finalizeSelectionImpl {
    my ($state) = @_;
    if ($state->{dryRun}) {
        _finalizeDryRunRound($state);
        return;
    }
    my $client      = $state->{client};
    my $cid         = $client->id;
    my $profile     = $state->{profile} || _buildLegacyProfile();
    my $libraryId   = $state->{libraryId} || '';
    my $st          = $state->{skipStats};
    my $unratedMode = $profile->{unratedMode} || 'exclude';
    my $fallback    = $profile->{fallbackBehavior} || 'retry_next_seed';
    my $minRating   = defined $profile->{minRating} ? $profile->{minRating} : 0;

    my $mixSource   = ($profile->{mixSource} && $profile->{mixSource} eq 'bliss') ? 'bliss' : 'musicip';
    my $sourceLabel = $mixSource eq 'bliss' ? 'Bliss Mixer' : 'MusicIP';

    # Journey deferred rated fallback: if retries finished without filling wanted with target-genre
    # matches, select the highest-scored non-matching rated candidates across all attempts before
    # falling back to unrated tracks or Library View fallback.
    if (
        ($profile->{journeyMode} || 'off') eq 'genre_journey'
        && length($state->{journeyTarget} || '')
        && scalar @{$state->{selected}} < $state->{wanted}
        && $state->{fallbackJourneyRated}
        && scalar @{$state->{fallbackJourneyRated}}
    ) {
        my @rankedDeferred = sort {
            ($b->{total} || 0) <=> ($a->{total} || 0)
            || ($b->{acoustic} || 0) <=> ($a->{acoustic} || 0)
        } @{$state->{fallbackJourneyRated}};
        my $jFbCooldownSnap = _buildCooldownSnapshot($client, $state->{selected}, $state->{seeds});
        my %alreadySelected = map { $_->url => 1 } @{$state->{selected}};
        $state->{roundRunnerUps} ||= [];
        my %seenDeferredRunner = map { ($_ && $_->{url}) ? ($_->{url} => 1) : () } @{$state->{roundRunnerUps}};
        $seenDeferredRunner{$_->url} = 1 for @{$state->{selected}};

        my @fbJourneyGenreBlocked;
        for my $cand (@rankedDeferred) {
            my $needSelect = scalar(@{$state->{selected}}) < $state->{wanted};
            last if !$needSelect && scalar(@{$state->{roundRunnerUps}}) >= 5;
            my $track = $cand->{track};
            next if !$track || $alreadySelected{$track->url};
            if (my $cd = _violatesCooldown($client, $track, $state->{selected}, $profile, $jFbCooldownSnap, 0)) {
                if ($needSelect) {
                    my $cdReason = $cd == 3 ? 'genreCooldown' : ($cd == 2 ? 'songVersion' : 'cooldown');
                    $st->{$cdReason}++;
                    _pushRejectedSample($state, $track, $cdReason, '');
                    push @fbJourneyGenreBlocked, $cand if $cd == 3;
                }
                next;
            }
            my $si = $cand->{scoreInfo}
                ? { %{$cand->{scoreInfo}} }
                : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, total => 50, route => 'rated' };
            if ($needSelect) {
                my $fbGenre = join(', ', _getTrackGenreNames($track));
                $log->info(sprintf(
                    'Accepted %s Journey fallback rated track "%s" by %s (rating=%s, genre=%s, score=%d) after retries found insufficient "%s" matches',
                    $sourceLabel,
                    ($track->title || $track->url),
                    ($track->artistName || 'Unknown'),
                    (defined $cand->{rating} ? $cand->{rating} : 'unrated'),
                    (length $fbGenre ? $fbGenre : 'none'),
                    ($cand->{total} || 0),
                    $state->{journeyTarget}
                ));
                $state->{scoreByUrl} ||= {};
                $state->{scoreByUrl}{$track->url} = $si;
                push @{$state->{selected}}, $track;
                _appendCooldownSnapshot($jFbCooldownSnap, $track);
                $alreadySelected{$track->url} = 1;
                $seenDeferredRunner{$track->url} = 1;
            }
            elsif (!$seenDeferredRunner{$track->url} && scalar(@{$state->{roundRunnerUps}}) < 5) {
                $seenDeferredRunner{$track->url} = 1;
                push @{$state->{roundRunnerUps}}, _buildCandidateEntry($track, $si, $cand->{rating});
            }
        }
        if (scalar(@{$state->{selected}}) < $state->{wanted} && @fbJourneyGenreBlocked && _isGenreCooldownActive($profile)) {
            for my $cand (@fbJourneyGenreBlocked) {
                last if scalar(@{$state->{selected}}) >= $state->{wanted};
                my $track = $cand->{track};
                next if !$track || $alreadySelected{$track->url};
                next if _violatesCooldown($client, $track, $state->{selected}, $profile, $jFbCooldownSnap, 1);
                my $si = $cand->{scoreInfo}
                    ? { %{$cand->{scoreInfo}} }
                    : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, total => 50, route => 'rated' };
                $state->{scoreByUrl} ||= {};
                $state->{scoreByUrl}{$track->url} = $si;
                push @{$state->{selected}}, $track;
                _appendCooldownSnapshot($jFbCooldownSnap, $track);
                $alreadySelected{$track->url} = 1;
                $seenDeferredRunner{$track->url} = 1;
            }
        }
    }

    # Ratio fallback: prefer unrated mixer matches over LMS Nummermix when no rated tracks remain
    # Low-rated tracks (< minRating) are NEVER added. Next DSTM trigger retries the normal ratio.
    if (
        $unratedMode eq 'ratio'
        && $fallback ne 'stop_strict'
        && scalar @{$state->{selected}} < $state->{wanted}
        && scalar @{$state->{fallbackUnrated}}
    ) {
        my $tasteSource = $profile->{tasteSource} || 'off';
        my $tasteWeight = $profile->{tasteWeight} || 0;
        my $popMode     = $profile->{popularityMode} || 'off';
        my $boostPct = $tasteWeight + 25;
        $boostPct = 100 if $boostPct > 100;
        my $wBoost = $boostPct / 100;

        my @rankedFallback;
        for my $entry (@{$state->{fallbackUnrated}}) {
            my $track = $entry->{track};
            my $acoustic = defined $entry->{acoustic} ? $entry->{acoustic} : 50;
            my $td = $tasteSource ne 'off' ? _getTasteScoreDetails($track, $profile) : { score => 0, basis => 'off' };
            my $taste = $td->{score} || 0;
            # Apply hybrid weighting once on pure acoustic rank so taste is not double-counted
            my $base = $tasteSource ne 'off'
                ? (((1 - $wBoost) * $acoustic) + ($wBoost * $taste))
                : $acoustic;
            my $pop = 0;
            my $score = $base;
            if ($popMode eq 'prefer') {
                $pop = defined $entry->{pop} ? $entry->{pop} : (_getTrackPopularityScore($track, $profile)->{score} || 0);
                $score = (0.7 * $base) + (0.3 * $pop);
            }
            push @rankedFallback, {
                track      => $track,
                acoustic   => $acoustic,
                taste      => $taste,
                tasteBasis => ($td->{basis} || 'off'),
                pop        => $pop,
                score      => $score,
            };
        }

        @rankedFallback = sort { $b->{score} <=> $a->{score} } @rankedFallback;

        my $fbJourneyTarget = $state->{journeyTarget} || '';
        if (($profile->{journeyMode} || 'off') eq 'genre_journey' && length $fbJourneyTarget && @rankedFallback > 1) {
            my $useFamilies = exists $profile->{genreFamilies} ? ($profile->{genreFamilies} ? 1 : 0) : 1;
            my (@fbMatch, @fbRest);
            for my $cand (@rankedFallback) {
                my $tr = $cand->{track};
                if (_trackMatchesGenreToken($tr, $fbJourneyTarget, $useFamilies)) {
                    push @fbMatch, $cand;
                }
                else {
                    push @fbRest, $cand;
                }
            }
            @rankedFallback = (@fbMatch, @fbRest);
        }

        my $fbCooldownSnap = _buildCooldownSnapshot($client, $state->{selected}, $state->{seeds});
        my %alreadySelected = map { $_->url => 1 } @{$state->{selected}};
        $state->{roundRunnerUps} ||= [];
        my %seenFbRunner = map { ($_ && $_->{url}) ? ($_->{url} => 1) : () } @{$state->{roundRunnerUps}};
        $seenFbRunner{$_->url} = 1 for @{$state->{selected}};
        my @fbUnratedGenreBlocked;
        for my $cand (@rankedFallback) {
            my $needSelect = scalar(@{$state->{selected}}) < $state->{wanted};
            last if !$needSelect && scalar(@{$state->{roundRunnerUps}}) >= 5;
            my $track = $cand->{track};
            next if !$track || $alreadySelected{$track->url};
            if (my $cd = _violatesCooldown($client, $track, $state->{selected}, $profile, $fbCooldownSnap)) {
                if ($needSelect) {
                    my $cdReason = $cd == 3 ? 'genreCooldown' : ($cd == 2 ? 'songVersion' : 'cooldown');
                    $st->{$cdReason}++;
                    _pushRejectedSample($state, $track, $cdReason, '');
                    push @fbUnratedGenreBlocked, $cand if $cd == 3;
                }
                next;
            }
            my $si = {
                acoustic   => int($cand->{acoustic}),
                taste      => int($cand->{taste}),
                tasteBasis => ($cand->{tasteBasis} || 'off'),
                pop        => int($cand->{pop} || 0),
                total      => int(($cand->{score} || 0) + 0.5),
                route      => 'fallback_unrated',
            };
            if ($needSelect) {
                my $fbGenre = join(', ', _getTrackGenreNames($track));
                $log->info(sprintf(
                    'Accepted unrated %s fallback track "%s" by %s (genre=%s, acoustic=%d, taste=%d, score=%.1f) to avoid Nummermix',
                    $sourceLabel,
                    ($track->title || $track->url),
                    ($track->artistName || 'Unknown'),
                    (length $fbGenre ? $fbGenre : 'none'),
                    $cand->{acoustic},
                    $cand->{taste},
                    $cand->{score}
                ));
                $state->{scoreByUrl} ||= {};
                $state->{scoreByUrl}{$track->url} = $si;
                push @{$state->{selected}}, $track;
                _appendCooldownSnapshot($fbCooldownSnap, $track);
                $alreadySelected{$track->url} = 1;
                $seenFbRunner{$track->url} = 1;
            }
            elsif (!$seenFbRunner{$track->url} && scalar(@{$state->{roundRunnerUps}}) < 5) {
                $seenFbRunner{$track->url} = 1;
                push @{$state->{roundRunnerUps}}, _buildCandidateEntry($track, $si, undef);
            }
        }
        if (scalar(@{$state->{selected}}) < $state->{wanted} && @fbUnratedGenreBlocked && _isGenreCooldownActive($profile)) {
            for my $cand (@fbUnratedGenreBlocked) {
                last if scalar(@{$state->{selected}}) >= $state->{wanted};
                my $track = $cand->{track};
                next if !$track || $alreadySelected{$track->url};
                next if _violatesCooldown($client, $track, $state->{selected}, $profile, $fbCooldownSnap, 1);
                my $si = {
                    acoustic   => int($cand->{acoustic}),
                    taste      => int($cand->{taste}),
                    tasteBasis => ($cand->{tasteBasis} || 'off'),
                    pop        => int($cand->{pop} || 0),
                    total      => int(($cand->{score} || 0) + 0.5),
                    route      => 'fallback_unrated',
                };
                $state->{scoreByUrl} ||= {};
                $state->{scoreByUrl}{$track->url} = $si;
                push @{$state->{selected}}, $track;
                _appendCooldownSnapshot($fbCooldownSnap, $track);
                $alreadySelected{$track->url} = 1;
                $seenFbRunner{$track->url} = 1;
            }
        }
    }

    # Small Library View fallback: external mixers match from the full collection and do not know
    # about LMS Virtual Libraries. When mixer candidates were skipped by libraryView and
    # slots remain, pick strictly filtered tracks directly from the active Library View so
    # LMS does not fall back to unfiltered Song Mix (Nummermix). Low-rated tracks are NEVER added.
    my $viewSize = defined $state->{libraryViewSize} ? $state->{libraryViewSize} : 0;
    if (
        length $libraryId
        && $st->{libraryView} > 0
        && $fallback ne 'stop_strict'
        && scalar @{$state->{selected}} < $state->{wanted}
    ) {
        $log->info(sprintf(
            '%s returned %d candidate(s) outside libraryView "%s" (libraryViewSize=%d); checking eligible tracks inside the Library View.',
            $sourceLabel,
            $st->{libraryView},
            $libraryId,
            $viewSize
        ));

        my $seedUrlSet = $state->{seedUrlSet} || {};
        my %alreadySelected = map { $_->url => 1 } @{$state->{selected}};
        my $mixGenre = $profile->{mixGenre};
        my $primarySeed = $state->{seeds}->[0];
        my $seedGenre = ($mixGenre && $primarySeed && $primarySeed->genre) ? $primarySeed->genre->name : '';
        my $repeatDays = $profile->{trackRepeatDays} || 0;
        my $dedupeSongs = $profile->{dedupeSongVersions} ? 1 : 0;
        my $minDur = $profile->{minDurationSec} || 0;
        my $maxDur = $profile->{maxDurationSec} || 0;
        my $tasteSource = $profile->{tasteSource} || 'off';
        my $tasteWeight = $profile->{tasteWeight} || 0;

        my $recentSongKeys;
        if ($dedupeSongs && $repeatDays > 0) {
            $state->{recentSongKeys}{$repeatDays} ||= _batchFetchRecentSongKeys($repeatDays);
            $recentSongKeys = $state->{recentSongKeys}{$repeatDays};
        }

        my $lvUrls = _getLibraryViewTrackUrls($libraryId, 200);
        my $lvMetaMap = _batchFetchPersistentMeta($lvUrls);
        my $lvCooldownSnap = _buildCooldownSnapshot($client, $state->{selected}, $state->{seeds});
        my @lvRated;
        my @lvUnrated;

        for my $url (@$lvUrls) {
            next if $seedUrlSet->{$url} || $alreadySelected{$url};
            my $track = Slim::Schema->objectForUrl({ url => $url });
            next unless $track;

            if ($mixGenre && $seedGenre) {
                my $candGenre = $track->genre ? $track->genre->name : '';
                if (lc($candGenre) ne lc($seedGenre)) {
                    $st->{genre}++;
                    _pushRejectedSample($state, $track, 'genre', $candGenre || '-');
                    next;
                }
            }

            my $lmsPath = _urlToFilePath($url);
            if (_isExcludedTrack($track, $lmsPath, $profile)) {
                $st->{excluded}++;
                _pushRejectedSample($state, $track, 'excluded', '');
                next;
            }

            my $secs = defined $track->secs ? $track->secs : 0;
            if ($minDur > 0 && $secs > 0 && $secs < $minDur) {
                $st->{duration}++;
                _pushRejectedSample($state, $track, 'duration', int($secs) . 's < ' . $minDur . 's');
                next;
            }
            if ($maxDur > 0 && $secs > 0 && $secs > $maxDur) {
                $st->{duration}++;
                _pushRejectedSample($state, $track, 'duration', int($secs) . 's > ' . $maxDur . 's');
                next;
            }

            if ($repeatDays > 0) {
                my $lastPlayed = _getTrackLastPlayed($track, $lvMetaMap);
                if (defined $lastPlayed && $lastPlayed > 0 && (time() - $lastPlayed) < ($repeatDays * 86400)) {
                    $st->{repeatDays}++;
                    _pushRejectedSample($state, $track, 'repeatDays', sprintf('%.1fd < %dd', ((time() - $lastPlayed) / 86400), $repeatDays));
                    next;
                }
                if ($dedupeSongs && $recentSongKeys) {
                    my $sk = _buildSongVersionKey($track->artistName || '', $track->title || '');
                    if ($sk && defined $recentSongKeys->{$sk} && (time() - $recentSongKeys->{$sk}) < ($repeatDays * 86400)) {
                        $st->{songVersion}++;
                        _pushRejectedSample($state, $track, 'songVersion', sprintf('%.1fd < %dd', ((time() - $recentSongKeys->{$sk}) / 86400), $repeatDays));
                        next;
                    }
                }
            }

            my $rating = _getTrackRating($track, $lvMetaMap);
            if (!defined $rating || $rating <= 0) {
                if ($unratedMode eq 'allow') {
                    push @lvRated, $track;
                }
                elsif ($unratedMode eq 'ratio') {
                    push @lvUnrated, $track;
                }
                else {
                    $st->{unrated}++;
                    _pushRejectedSample($state, $track, 'unrated', '');
                }
                next;
            }
            elsif ($rating < $minRating) {
                $st->{ratingLow}++;
                _pushRejectedSample($state, $track, 'ratingLow', int($rating) . ' < ' . int($minRating));
                next;
            }

            push @lvRated, $track;
        }

        my %lvTasteDetails;
        if ($tasteSource ne 'off' && $tasteWeight > 0) {
            for my $tr (@lvRated, @lvUnrated) {
                next if exists $lvTasteDetails{$tr->url};
                $lvTasteDetails{$tr->url} = _getTasteScoreDetails($tr, $profile);
            }
            my $sortByTaste = sub {
                my ($listRef) = @_;
                return unless @$listRef > 1;
                @$listRef = map { $_->[1] }
                    sort { $b->[0] <=> $a->[0] }
                    map { [ ($lvTasteDetails{$_->url}{score} || 0), $_ ] }
                    @$listRef;
            };
            $sortByTaste->(\@lvRated);
            $sortByTaste->(\@lvUnrated);
        }

        my $lvJourneyTarget = $state->{journeyTarget} || '';
        if (($profile->{journeyMode} || 'off') eq 'genre_journey' && length $lvJourneyTarget) {
            my $useFamilies = exists $profile->{genreFamilies} ? ($profile->{genreFamilies} ? 1 : 0) : 1;
            my $prioritizeLvGenre = sub {
                my ($listRef) = @_;
                return unless @$listRef > 1;
                my (@m, @r);
                for my $tr (@$listRef) {
                    if (_trackMatchesGenreToken($tr, $lvJourneyTarget, $useFamilies)) {
                        push @m, $tr;
                    }
                    else {
                        push @r, $tr;
                    }
                }
                @$listRef = (@m, @r);
            };
            $prioritizeLvGenre->(\@lvRated);
            $prioritizeLvGenre->(\@lvUnrated);
        }

        $state->{roundRunnerUps} ||= [];
        my %seenLvRunner = map { ($_ && $_->{url}) ? ($_->{url} => 1) : () } @{$state->{roundRunnerUps}};
        $seenLvRunner{$_->url} = 1 for @{$state->{selected}};

        my @lvRatedGenreBlocked;
        for my $track (@lvRated) {
            my $needSelect = scalar(@{$state->{selected}}) < $state->{wanted};
            last if !$needSelect && scalar(@{$state->{roundRunnerUps}}) >= 5;
            next if $alreadySelected{$track->url};
            if (my $cd = _violatesCooldown($client, $track, $state->{selected}, $profile, $lvCooldownSnap)) {
                if ($needSelect) {
                    my $cdReason = $cd == 3 ? 'genreCooldown' : ($cd == 2 ? 'songVersion' : 'cooldown');
                    $st->{$cdReason}++;
                    _pushRejectedSample($state, $track, $cdReason, '');
                    push @lvRatedGenreBlocked, $track if $cd == 3;
                }
                next;
            }
            my $td = $lvTasteDetails{$track->url} || ($tasteSource ne 'off' ? _getTasteScoreDetails($track, $profile) : { score => 0, basis => 'off' });
            my $tScore = int($td->{score} || 0);
            my $si = {
                acoustic   => 0,
                taste      => $tScore,
                tasteBasis => ($td->{basis} || 'off'),
                pop        => 0,
                total      => $tScore,
                route      => 'library_view',
            };
            if ($needSelect) {
                my $lvG = join(', ', _getTrackGenreNames($track));
                $log->info(sprintf(
                    'Accepted Library View fallback track "%s" by %s (libraryView=%s, genre=%s, taste-aware).',
                    ($track->title || $track->url),
                    ($track->artistName || 'Unknown'),
                    $libraryId,
                    (length $lvG ? $lvG : 'none')
                ));
                $state->{scoreByUrl} ||= {};
                $state->{scoreByUrl}{$track->url} = $si;
                push @{$state->{selected}}, $track;
                _appendCooldownSnapshot($lvCooldownSnap, $track);
                $alreadySelected{$track->url} = 1;
                $seenLvRunner{$track->url} = 1;
            }
            elsif (!$seenLvRunner{$track->url} && scalar(@{$state->{roundRunnerUps}}) < 5) {
                $seenLvRunner{$track->url} = 1;
                my $lvRt = _getTrackRating($track, $lvMetaMap);
                push @{$state->{roundRunnerUps}}, _buildCandidateEntry($track, $si, $lvRt);
            }
        }
        if (scalar(@{$state->{selected}}) < $state->{wanted} && @lvRatedGenreBlocked && _isGenreCooldownActive($profile)) {
            for my $track (@lvRatedGenreBlocked) {
                last if scalar(@{$state->{selected}}) >= $state->{wanted};
                next if $alreadySelected{$track->url};
                next if _violatesCooldown($client, $track, $state->{selected}, $profile, $lvCooldownSnap, 1);
                my $td = $lvTasteDetails{$track->url} || ($tasteSource ne 'off' ? _getTasteScoreDetails($track, $profile) : { score => 0, basis => 'off' });
                my $tScore = int($td->{score} || 0);
                my $si = {
                    acoustic   => 0,
                    taste      => $tScore,
                    tasteBasis => ($td->{basis} || 'off'),
                    pop        => 0,
                    total      => $tScore,
                    route      => 'library_view',
                };
                $state->{scoreByUrl} ||= {};
                $state->{scoreByUrl}{$track->url} = $si;
                push @{$state->{selected}}, $track;
                _appendCooldownSnapshot($lvCooldownSnap, $track);
                $alreadySelected{$track->url} = 1;
                $seenLvRunner{$track->url} = 1;
            }
        }

        if ($unratedMode eq 'ratio') {
            my @lvUnratedGenreBlocked;
            for my $track (@lvUnrated) {
                my $needSelect = scalar(@{$state->{selected}}) < $state->{wanted};
                last if !$needSelect && scalar(@{$state->{roundRunnerUps}}) >= 5;
                next if $alreadySelected{$track->url};
                if (my $cd = _violatesCooldown($client, $track, $state->{selected}, $profile, $lvCooldownSnap)) {
                    if ($needSelect) {
                        my $cdReason = $cd == 3 ? 'genreCooldown' : ($cd == 2 ? 'songVersion' : 'cooldown');
                        $st->{$cdReason}++;
                        _pushRejectedSample($state, $track, $cdReason, '');
                        push @lvUnratedGenreBlocked, $track if $cd == 3;
                    }
                    next;
                }
                my $td = $lvTasteDetails{$track->url} || ($tasteSource ne 'off' ? _getTasteScoreDetails($track, $profile) : { score => 0, basis => 'off' });
                my $tScore = int($td->{score} || 0);
                my $si = {
                    acoustic   => 0,
                    taste      => $tScore,
                    tasteBasis => ($td->{basis} || 'off'),
                    pop        => 0,
                    total      => $tScore,
                    route      => 'library_view',
                };
                if ($needSelect) {
                    $log->info(sprintf(
                        'Accepted unrated Library View fallback track "%s" by %s (libraryView=%s, no low-rated fallback).',
                        ($track->title || $track->url),
                        ($track->artistName || 'Unknown'),
                        $libraryId
                    ));
                    $state->{scoreByUrl} ||= {};
                    $state->{scoreByUrl}{$track->url} = $si;
                    push @{$state->{selected}}, $track;
                    _appendCooldownSnapshot($lvCooldownSnap, $track);
                    $alreadySelected{$track->url} = 1;
                    $seenLvRunner{$track->url} = 1;
                }
                elsif (!$seenLvRunner{$track->url} && scalar(@{$state->{roundRunnerUps}}) < 5) {
                    $seenLvRunner{$track->url} = 1;
                    push @{$state->{roundRunnerUps}}, _buildCandidateEntry($track, $si, undef);
                }
            }
            if (scalar(@{$state->{selected}}) < $state->{wanted} && @lvUnratedGenreBlocked && _isGenreCooldownActive($profile)) {
                for my $track (@lvUnratedGenreBlocked) {
                    last if scalar(@{$state->{selected}}) >= $state->{wanted};
                    next if $alreadySelected{$track->url};
                    next if _violatesCooldown($client, $track, $state->{selected}, $profile, $lvCooldownSnap, 1);
                    my $td = $lvTasteDetails{$track->url} || ($tasteSource ne 'off' ? _getTasteScoreDetails($track, $profile) : { score => 0, basis => 'off' });
                    my $tScore = int($td->{score} || 0);
                    my $si = {
                        acoustic   => 0,
                        taste      => $tScore,
                        tasteBasis => ($td->{basis} || 'off'),
                        pop        => 0,
                        total      => $tScore,
                        route      => 'library_view',
                    };
                    $state->{scoreByUrl} ||= {};
                    $state->{scoreByUrl}{$track->url} = $si;
                    push @{$state->{selected}}, $track;
                    _appendCooldownSnapshot($lvCooldownSnap, $track);
                    $alreadySelected{$track->url} = 1;
                    $seenLvRunner{$track->url} = 1;
                }
            }
        }
    }

    my $finalTasteSrc = $profile->{tasteSource} || 'off';
    $log->info(sprintf(
        'Taste summary: source=%s, level=%s, range=%s, cached=%d, hits=%d/%d, elapsed=%dms',
        $finalTasteSrc,
        _normalizeTasteLevel($profile),
        ($profile->{tasteRange} || 'year'),
        ($state->{tasteCached} || 0),
        ($state->{tasteHits} || 0),
        ($state->{tasteChecked} || 0),
        ($state->{elapsedMs} || 0)
    ));

    if (!scalar @{$state->{selected}}) {
        $log->warn(sprintf(
            'OmniFlow found 0/%d tracks after %d attempt(s) (profile=%s, libraryView=%s%s, minRating=%d, seeds=%d, lines=%d, dups=%d, notInDb=%d, libraryViewSkipped=%d, genre=%d, excluded=%d, duration=%d, year=%d, repeatDays=%d, songVersion=%d, unrated=%d, unratedNoSlot=%d, ratingLow=%d, notPopular=%d, cooldown=%d, genreCooldown=%d, elapsed=%dms). LMS may fall back to Song Mix (Nummermix).',
            $state->{wanted},
            $state->{attempt},
            ($profile->{name} || $profile->{id} || 'default'),
            ($libraryId || 'all'),
            (length $libraryId ? ", libraryViewSize=$viewSize" : ''),
            $minRating,
            scalar @{$state->{seeds}},
            ($st->{lines} || 0),
            ($st->{dups} || 0),
            ($st->{notInDb} || 0),
            ($st->{libraryView} || 0),
            ($st->{genre} || 0),
            ($st->{excluded} || 0),
            ($st->{duration} || 0),
            ($st->{year} || 0),
            ($st->{repeatDays} || 0),
            ($st->{songVersion} || 0),
            ($st->{unrated} || 0),
            ($st->{unratedNoSlot} || 0),
            ($st->{ratingLow} || 0),
            ($st->{notPopular} || 0),
            ($st->{cooldown} || 0),
            ($st->{genreCooldown} || 0),
            ($state->{elapsedMs} || 0)
        ));
    }
    elsif (scalar @{$state->{selected}} < $state->{wanted}) {
        $log->info(sprintf(
            'DSTM finished after %d attempt(s) with %d/%d tracks (profile=%s, minRating=%d, elapsed=%dms, no low-rated fallback).',
            $state->{attempt},
            scalar @{$state->{selected}},
            $state->{wanted},
            ($profile->{name} || $profile->{id} || 'default'),
            $minRating,
            ($state->{elapsedMs} || 0)
        ));
    }

    my @urls;
    $clientHistory{$cid} ||= [];
    for my $track (@{$state->{selected}}) {
        push @urls, $track->url;
        my @tGenres = _getTrackGenreNames($track);
        my $gName   = @tGenres ? $tGenres[0] : '';
        my @gNorms  = grep { length $_ } map { _normalizeGenreKey($_) } @tGenres;
        push @{$clientHistory{$cid}}, {
            url     => $track->url,
            artist  => _normalizeArtistKey($track->artistName || ''),
            album   => _normalizeAlbumKey($track->albumname  || ''),
            genre   => _normalizeGenreKey($gName),
            genres  => \@gNorms,
            songKey => _buildSongVersionKey($track->artistName || '', $track->can('title') ? ($track->title || '') : ''),
        };
    }

    $clientAddedCount{$cid} = ($clientAddedCount{$cid} || 0) + scalar(@urls);
    if ($state->{isSeedOverride} && @urls) {
        $clientExplorationOffset{$cid} = ($clientExplorationOffset{$cid} || 0) + scalar(@urls);
    }

    # Trim ring buffer
    my $maxKeep = 100;
    if (@{$clientHistory{$cid}} > $maxKeep) {
        splice @{$clientHistory{$cid}}, 0, @{$clientHistory{$cid}} - $maxKeep;
    }

    # Record live DSTM round explanation for interactive inspection & steering
    if (!$state->{dryRun} && !$state->{testJobId} && (@{$state->{selected}} || ($state->{rejectedSamples} && @{$state->{rejectedSamples}}))) {
        my $selMeta = @urls ? _batchFetchPersistentMeta(\@urls) : {};
        my @liveSelected;
        for my $tr (@{$state->{selected}}) {
            next unless $tr && $tr->can('url');
            my $u = $tr->url;
            my $rt = _getTrackRating($tr, $selMeta);
            my $isUnr = (!defined $rt || $rt <= 0) ? 1 : 0;
            my $si = ($state->{scoreByUrl} && $state->{scoreByUrl}{$u})
                ? { %{$state->{scoreByUrl}{$u}} }
                : { acoustic => 0, taste => 0, tasteBasis => 'off', pop => 0, total => 0, route => 'rated' };
            push @liveSelected, {
                url       => $u,
                title     => ($tr->can('title')      ? ($tr->title || $u)      : $u),
                artist    => ($tr->can('artistName') ? ($tr->artistName || '') : ''),
                album     => ($tr->can('albumname')  ? ($tr->albumname || '')  : ''),
                genre     => ($tr->can('genre') && $tr->genre) ? ($tr->genre->name || '') : '',
                secs      => ($tr->can('secs') && defined $tr->secs) ? int($tr->secs) : 0,
                rating    => ($isUnr ? undef : int($rt)),
                unrated   => $isUnr,
                scoreInfo => $si,
            };
        }
        my %selUrls = map { ($_ && $_->{url}) ? ($_->{url} => 1) : () } @liveSelected;
        my %seenTop;
        my @topCandidates;
        my @sortedRunners = sort {
            (($b && $b->{scoreInfo} && $b->{scoreInfo}{total}) || 0) <=> (($a && $a->{scoreInfo} && $a->{scoreInfo}{total}) || 0)
        } @{$state->{roundRunnerUps} || []};
        for my $cand (@sortedRunners) {
            last if scalar(@topCandidates) >= 5;
            next unless ref $cand eq 'HASH' && $cand->{url};
            next if $selUrls{$cand->{url}} || $seenTop{$cand->{url}};
            $seenTop{$cand->{url}} = 1;
            push @topCandidates, {
                %$cand,
                scoreInfo => ($cand->{scoreInfo} ? { %{$cand->{scoreInfo}} } : { acoustic => 0, taste => 0, tasteBasis => 'off', pop => 0, total => 0, route => 'rated' }),
            };
        }
        my $primarySeed = $state->{seeds} && $state->{seeds}[0];
        $clientLiveFeed{$cid} ||= [];
        $clientLiveFeedLastAccess{$cid} = ++$liveFeedAccessSeq;
        $profileTestSeq++;
        my %skCopy = map { $_ => ($st->{$_} || 0) } keys %$st;
        push @{$clientLiveFeed{$cid}}, {
            seq             => $profileTestSeq,
            timestamp       => time(),
            profileId       => ($profile->{id}   || 'default'),
            profileName     => ($profile->{name} || $profile->{id} || 'default'),
            source          => $mixSource,
            seedTitle       => ($primarySeed && $primarySeed->can('title'))      ? ($primarySeed->title || '')      : '',
            seedArtist      => ($primarySeed && $primarySeed->can('artistName')) ? ($primarySeed->artistName || '') : '',
            explorationNote => ($state->{explorationNote} || ''),
            selected        => \@liveSelected,
            topCandidates   => \@topCandidates,
            rejectedSamples => [ @{$state->{rejectedSamples} || []} ],
            skipSummary     => \%skCopy,
        };
        if (@{$clientLiveFeed{$cid}} > 10) {
            splice @{$clientLiveFeed{$cid}}, 0, @{$clientLiveFeed{$cid}} - 10;
        }
        if (scalar(keys %clientLiveFeed) > $MAX_LIVE_FEED_CLIENTS) {
            my @byAge = sort {
                ($clientLiveFeedLastAccess{$a} || 0) <=> ($clientLiveFeedLastAccess{$b} || 0)
                    || ($a cmp $b)
            } grep { $_ ne $cid } keys %clientLiveFeed;
            while (scalar(keys %clientLiveFeed) > $MAX_LIVE_FEED_CLIENTS && @byAge) {
                my $oldCid = shift @byAge;
                delete $clientLiveFeed{$oldCid};
                delete $clientLiveFeedLastAccess{$oldCid};
            }
        }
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

# ------------------------------------------------------------------------------
# Dry-run profile test builder (Test profile tab + future daily playlist maker)
# ------------------------------------------------------------------------------

sub _trimProfileTestJobs {
    my $byAge = sub {
        my ($ja, $jb) = ($profileTestJobs{$_[0]}, $profileTestJobs{$_[1]});
        my $ca = $ja->{createdAt} || 0;
        my $cb = $jb->{createdAt} || 0;
        return ($ca <=> $cb) || (($ja->{seq} || 0) <=> ($jb->{seq} || 0));
    };

    my @finished = sort { $byAge->($a, $b) }
        grep { ($profileTestJobs{$_}->{status} || '') ne 'running' } keys %profileTestJobs;

    while (scalar(keys %profileTestJobs) >= 5 && @finished) {
        my $old = shift @finished;
        delete $profileTestJobs{$old};
    }

    if (scalar(keys %profileTestJobs) >= 5) {
        my @running = sort { $byAge->($a, $b) } keys %profileTestJobs;
        while (scalar(keys %profileTestJobs) >= 5 && @running) {
            my $old = shift @running;
            my $job = delete $profileTestJobs{$old};
            if ($job && $job->{watchdogSub}) {
                eval { Slim::Utils::Timers::killTimers($job, $job->{watchdogSub}) };
                undef $job->{watchdogSub};
            }
        }
    }
}

sub _escapeLikePattern {
    my ($s) = @_;
    $s =~ s/([\\%_])/\\$1/g;
    return $s;
}

sub _findSeedTrackByQuery {
    my ($artistQuery, $titleQuery) = @_;
    $artistQuery = defined $artistQuery ? $artistQuery : '';
    $titleQuery  = defined $titleQuery  ? $titleQuery  : '';
    $artistQuery =~ s/^\s+|\s+$//g;
    $titleQuery  =~ s/^\s+|\s+$//g;
    return undef unless length($artistQuery) || length($titleQuery);

    my $aq = lc($artistQuery);
    my $tq = lc($titleQuery);
    my @conds = ('t.audio = 1');
    my @binds;
    if (length $aq) {
        push @conds, "LOWER(COALESCE(c.name, '')) LIKE ? ESCAPE '\\'";
        push @binds, '%' . _escapeLikePattern($aq) . '%';
    }
    if (length $tq) {
        push @conds, "LOWER(COALESCE(t.title, '')) LIKE ? ESCAPE '\\'";
        push @binds, '%' . _escapeLikePattern($tq) . '%';
    }

    my $bestTrack;
    my $bestScore = -1;
    my $dbh = eval { Slim::Schema->dbh };
    if ($dbh) {
        my $sql = "SELECT t.url, t.title, COALESCE(c.name, ''), COALESCE(tp.playCount, 0) "
            . 'FROM tracks t '
            . 'LEFT JOIN contributors c ON c.id = t.primary_artist '
            . 'LEFT JOIN tracks_persistent tp ON tp.url = t.url '
            . 'WHERE ' . join(' AND ', @conds) . ' '
            . 'ORDER BY COALESCE(tp.playCount, 0) DESC LIMIT 40';
        eval {
            my $sth = $dbh->prepare($sql);
            $sth->execute(@binds);
            while (my ($url, $title, $artist, $playCount) = $sth->fetchrow_array) {
                next unless defined $url && length $url && _isLocalFileUrl($url);
                my $lt = lc(defined $title ? $title : '');
                my $la = lc(defined $artist ? $artist : '');
                my $score = 0;
                if (length $aq) {
                    $score += ($la eq $aq) ? 40 : (index($la, $aq) == 0 ? 25 : 15);
                }
                if (length $tq) {
                    $score += ($lt eq $tq) ? 40 : (index($lt, $tq) == 0 ? 25 : 15);
                }
                $score += ($playCount && $playCount > 20 ? 20 : int($playCount || 0));
                if ($score > $bestScore) {
                    my $tr = eval { Slim::Schema->objectForUrl({ url => $url }) };
                    if ($tr) {
                        $bestScore = $score;
                        $bestTrack = $tr;
                    }
                }
            }
            $sth->finish;
        };
    }

    return $bestTrack;
}

sub _getFrequentSeedTracks {
    my ($libraryId, $limit) = @_;
    $limit = int($limit || 100);
    $limit = 100 if $limit < 1;

    my @tracks;
    my $dbh = eval { Slim::Schema->dbh };
    if ($dbh) {
        eval {
            my ($sql, @binds);
            if (length($libraryId || '')) {
                $sql = 'SELECT t.url FROM tracks_persistent tp '
                    . 'JOIN tracks t ON t.url = tp.url '
                    . 'JOIN library_track lt ON lt.track = t.id '
                    . 'WHERE lt.library = ? AND t.audio = 1 AND COALESCE(tp.playCount, 0) > 0 '
                    . 'ORDER BY tp.playCount DESC LIMIT ?';
                @binds = ($libraryId, $limit);
            }
            else {
                $sql = 'SELECT t.url FROM tracks_persistent tp '
                    . 'JOIN tracks t ON t.url = tp.url '
                    . 'WHERE t.audio = 1 AND COALESCE(tp.playCount, 0) > 0 '
                    . 'ORDER BY tp.playCount DESC LIMIT ?';
                @binds = ($limit);
            }
            my $sth = $dbh->prepare($sql);
            $sth->execute(@binds);
            while (my ($url) = $sth->fetchrow_array) {
                next unless defined $url && length $url && _isLocalFileUrl($url);
                my $tr = eval { Slim::Schema->objectForUrl({ url => $url }) };
                push @tracks, $tr if $tr && $tr->can('url');
            }
            $sth->finish;
        };
    }

    return \@tracks;
}

sub _finishDryRunJob {
    my ($job, $stopReason) = @_;
    return if !$job || $job->{status} eq 'done' || $job->{status} eq 'error';
    if ($job->{watchdogSub}) {
        eval { Slim::Utils::Timers::killTimers($job, $job->{watchdogSub}) };
        undef $job->{watchdogSub};
    }
    $job->{stopReason} = $stopReason || 'no_more_tracks';
    $job->{status}     = 'done';
    $job->{elapsedMs}  = int(tv_interval($job->{startedAt}) * 1000);

    my $sk = $job->{skipSummary} || {};
    $log->info(sprintf(
        'Test profile finished (profile="%s", source=%s, found=%d/%d, rounds=%d, reason=%s, elapsed=%dms, ratingLow=%d, notPopular=%d, unrated=%d, unratedNoSlot=%d, repeatDays=%d, songVersion=%d, cooldown=%d, excluded=%d, duration=%d, year=%d, genre=%d, libraryView=%d).',
        ($job->{profileName} || 'default'),
        ($job->{source} || 'musicip'),
        scalar(@{$job->{tracks}}),
        $job->{targetCount},
        $job->{rounds},
        $job->{stopReason},
        $job->{elapsedMs},
        ($sk->{ratingLow} || 0),
        ($sk->{notPopular} || 0),
        ($sk->{unrated} || 0),
        ($sk->{unratedNoSlot} || 0),
        ($sk->{repeatDays} || 0),
        ($sk->{songVersion} || 0),
        ($sk->{cooldown} || 0),
        ($sk->{excluded} || 0),
        ($sk->{duration} || 0),
        ($sk->{year} || 0),
        ($sk->{genre} || 0),
        ($sk->{libraryView} || 0),
    ));

    if ($job->{onComplete} && ref $job->{onComplete} eq 'CODE') {
        eval { $job->{onComplete}->($job) };
    }
}

sub _startNextDryRunRound {
    my ($job) = @_;
    return unless $job && $job->{status} eq 'running';

    if (scalar(@{$job->{tracks}}) >= $job->{targetCount}) {
        _finishDryRunJob($job, 'target_reached');
        return;
    }
    if (tv_interval($job->{startedAt}) >= $job->{timeLimitSec}) {
        _finishDryRunJob($job, 'time_limit');
        return;
    }
    if ($job->{rounds} >= $job->{maxRounds}) {
        _finishDryRunJob($job, 'max_rounds');
        return;
    }

    my $remaining = $job->{targetCount} - scalar(@{$job->{tracks}});
    my $profile   = $job->{profile};
    my $source    = $profile->{mixSource} || 'musicip';

    my $baseStep = $profile->{tracksToAdd} || 2;
    $baseStep = 10 if $baseStep < 10;
    $baseStep = 15 if $baseStep > 15;
    my $stepWanted = $remaining < $baseStep ? $remaining : $baseStep;

    my $baseCount       = scalar(@{$job->{tracks}});
    $stepWanted         = _getExplorationStepWanted($profile, $baseCount, $stepWanted);
    my $jMode           = $profile->{journeyMode} || 'off';
    my $journeyTarget   = '';
    my $explorationNote = '';
    my $seed;
    my $seedClient  = $job->{client};
    $job->{recentSongKeysCache} ||= {};
    my $seedOpts    = { dryRun => 1, client => $seedClient, dryRunHistory => $job->{dryRunHistory}, recentSongKeysCache => $job->{recentSongKeysCache} };
    my $lblJourney  = _explText($seedClient, 'JOURNEY', 'Journey');
    my $lblSkipped  = _explText($seedClient, 'SKIPPED', 'skipped');
    my $lblFallback = _explText($seedClient, 'FALLBACK', 'fallback');
    my $lblSeedJump = _explText($seedClient, 'SEED_JUMP', 'Seed jump');
    my $lblDrift    = _explText($seedClient, 'DRIFT', 'Drift');

    if ($jMode eq 'genre_journey') {
        my $route = _parseGenreJourney($profile->{genreJourney} || '');
        my ($tgt, $stepIn, $stepsTotal) = _getJourneyTargetGenre($profile, $baseCount);
        if (defined $tgt && length $tgt && @$route) {
            my $startIdx = 0;
            my $tgtNorm = _normalizeGenreKey($tgt);
            for my $i (0 .. $#$route) {
                if (_normalizeGenreKey($route->[$i]) eq $tgtNorm) {
                    $startIdx = $i;
                    last;
                }
            }
            my $resolvedTarget = $tgt;
            my @skippedSteps;
            my $allowJourneySeedSwitch = ($job->{rounds} > 0 || ($job->{seedOrigin} || '') ne 'custom') ? 1 : 0;
            if ($allowJourneySeedSwitch) {
                for my $hop (0 .. $#$route) {
                    my $candIdx   = ($startIdx + $hop) % scalar(@$route);
                    my $candGenre = $route->[$candIdx];
                    my $gSeed     = _findExplorationSeedTrack($profile, $job->{libraryId}, $candGenre, '', $job->{usedSeedUrls}, $seedOpts);
                    if ($gSeed && $gSeed->can('url') && !$job->{usedSeedUrls}{$gSeed->url}) {
                        $resolvedTarget = $candGenre;
                        $seed = $gSeed;
                        last;
                    }
                    push @skippedSteps, $candGenre;
                }
            }
            $journeyTarget = $resolvedTarget;
            if ($seed) {
                $explorationNote = @skippedSteps
                    ? "$lblJourney: $resolvedTarget ($stepIn/$stepsTotal, $lblSkipped " . join(', ', @skippedSteps) . ')'
                    : "$lblJourney: $resolvedTarget ($stepIn/$stepsTotal)";
            }
            else {
                $explorationNote = "$lblJourney: $tgt ($stepIn/$stepsTotal, $lblFallback)";
            }
        }
    }
    elsif ($jMode eq 'seed_jump') {
        if (_isSeedJumpDue($profile, $baseCount)) {
            my $curGenre = '';
            if (@{$job->{tracks}} && defined $job->{tracks}[-1]{genre} && length $job->{tracks}[-1]{genre}) {
                $curGenre = $job->{tracks}[-1]{genre};
            }
            elsif (@{$job->{seedsUsed}}) {
                $curGenre = join('|', _getTrackGenreNames($job->{seedsUsed}[-1]));
            }
            my $jumpSeed = _findExplorationSeedTrack($profile, $job->{libraryId}, '', $curGenre, $job->{usedSeedUrls}, $seedOpts);
            if ($jumpSeed && $jumpSeed->can('url') && !$job->{usedSeedUrls}{$jumpSeed->url}) {
                $seed = $jumpSeed;
                my @jGenres = _getTrackGenreNames($jumpSeed);
                my $newGenre = @jGenres ? join(', ', @jGenres) : '';
                $explorationNote = length $newGenre ? "$lblSeedJump: $newGenre" : $lblSeedJump;
            }
        }
    }
    elsif ($jMode eq 'drift') {
        my $ds = defined $profile->{driftStrength} ? int($profile->{driftStrength}) : 40;
        $ds = 1 if $ds < 1;
        $ds = 100 if $ds > 100;
        $explorationNote = "$lblDrift: $ds%";
    }

    if (!$seed) {
        while (@{$job->{seedQueue}}) {
            my $cand = shift @{$job->{seedQueue}};
            if ($cand && $cand->can('url') && !$job->{usedSeedUrls}{$cand->url}) {
                $seed = $cand;
                last;
            }
        }
    }
    if (!$seed) {
        for my $cand (@{$job->{backupSeeds}}) {
            if ($cand && $cand->can('url') && !$job->{usedSeedUrls}{$cand->url}) {
                $seed = $cand;
                last;
            }
        }
    }
    if (!$seed) {
        _finishDryRunJob($job, 'no_more_tracks');
        return;
    }

    $job->{usedSeedUrls}{$seed->url} = 1;
    push @{$job->{seedsUsed}}, $seed;
    $job->{rounds}++;
    $job->{lastExplorationNote} = $explorationNote;
    $job->{lastJourneyTarget}   = $journeyTarget;

    my $unratedSlots = 0;
    if (($profile->{unratedMode} || 'exclude') eq 'ratio') {
        my $uCount    = $profile->{unratedRatioCount} || 0;
        my $uInterval = $profile->{unratedRatioInterval} || 10;
        $uInterval = 1 if $uInterval < 1;
        $uCount    = $uInterval if $uCount > $uInterval;
        if ($uCount > 0) {
            for my $slot (0 .. ($stepWanted - 1)) {
                my $pos = ($baseCount + $slot) % $uInterval;
                $unratedSlots++ if $pos >= ($uInterval - $uCount);
            }
        }
    }

    my %seenUrls = map { $_ => 1 } keys %{$job->{addedUrlMap}};
    $seenUrls{$seed->url} = 1;

    my $state = {
        client               => $job->{client},
        cb                   => undef,
        finalized            => 0,
        dryRun               => 1,
        testJobId            => $job->{id},
        dryRunHistory        => $job->{dryRunHistory},
        profile              => $profile,
        libraryId            => $job->{libraryId},
        libraryViewSize      => $job->{libraryViewSize},
        seeds                => [$seed],
        extraViewSeeds       => [],
        seedUrlSet           => { $seed->url => 1 },
        attempt              => 0,
        maxRetries           => 1,
        wanted               => $stepWanted,
        unratedSlots         => $unratedSlots,
        journeyTarget        => $journeyTarget,
        explorationNote      => $explorationNote,
        selected             => [],
        fallbackJourneyRated => [],
        fallbackUnrated      => [],
        seenUrls             => \%seenUrls,
        triedSeeds           => {},
        latin1Retried        => {},
        tasteHits            => 0,
        tasteChecked         => 0,
        tasteCached          => 0,
        elapsedMs            => 0,
        skipStats            => {
            lines         => 0,
            dups          => 0,
            notInDb       => 0,
            libraryView   => 0,
            genre         => 0,
            excluded      => 0,
            duration      => 0,
            year          => 0,
            repeatDays    => 0,
            songVersion   => 0,
            unrated       => 0,
            unratedNoSlot => 0,
            ratingLow     => 0,
            notPopular    => 0,
            cooldown      => 0,
            genreCooldown => 0,
        },
    };

    if ($source eq 'bliss') {
        _fetchBlissMix($state);
    }
    else {
        _fetchMusicIpMix($state);
    }
}

sub _finalizeDryRunRound {
    my ($state) = @_;
    my $jobId = $state->{testJobId};
    my $job = $jobId ? $profileTestJobs{$jobId} : undef;
    return unless $job && $job->{status} eq 'running';

    my $st = $state->{skipStats} || {};
    my $sk = $job->{skipSummary};
    for my $k (qw(lines dups notInDb libraryView genre excluded duration year repeatDays songVersion unrated unratedNoSlot ratingLow notPopular cooldown genreCooldown)) {
        $sk->{$k} = ($sk->{$k} || 0) + ($st->{$k} || 0);
    }

    # Accumulate up to 15 unique rejected track examples across dry-run rounds
    $job->{rejectedSamples} ||= [];
    $job->{rejectedKeys}    ||= {};
    for my $rs (@{$state->{rejectedSamples} || []}) {
        last if scalar(@{$job->{rejectedSamples}}) >= 15;
        next unless ref $rs eq 'HASH';
        my $rk = lc($rs->{title} || '') . '|' . lc($rs->{artist} || '') . '|' . ($rs->{reason} || '');
        next if $job->{rejectedKeys}{$rk};
        $job->{rejectedKeys}{$rk} = 1;
        push @{$job->{rejectedSamples}}, { %$rs };
    }

    my $seed = $state->{seeds}->[0];
    my $seedTitle = ($seed && $seed->can('title')) ? ($seed->title || '') : '';
    my $selected = $state->{selected} || [];

    # Store up to 5 unused runner-up alternatives for this round
    $job->{roundAlternatives} ||= {};
    my @alts;
    for my $cand (@{$state->{roundRunnerUps} || []}) {
        last if scalar(@alts) >= 5;
        next unless ref $cand eq 'HASH' && $cand->{url};
        next if $job->{addedUrlMap}{$cand->{url}};
        my $copy = { %$cand };
        $copy->{round}     = $job->{rounds};
        $copy->{seedTitle} = $seedTitle;
        $copy->{scoreInfo} = $cand->{scoreInfo} ? { %{$cand->{scoreInfo}} } : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, total => 50, route => 'rated' };
        push @alts, $copy;
    }
    $job->{roundAlternatives}{$job->{rounds}} = \@alts;

    my $urlList = [ map { $_->url } grep { $_ && $_->can('url') } @$selected ];
    my $metaMap = _batchFetchPersistentMeta($urlList);

    for my $track (@$selected) {
        last if scalar(@{$job->{tracks}}) >= $job->{targetCount};
        next unless $track && $track->can('url');
        my $u = $track->url;
        next if $job->{addedUrlMap}{$u};
        $job->{addedUrlMap}{$u} = 1;

        my $title  = $track->can('title')      ? ($track->title || $u)          : $u;
        my $artist = $track->can('artistName') ? ($track->artistName || '')     : '';
        my $album  = $track->can('albumname')  ? ($track->albumname || '')      : '';
        my $genre  = ($track->can('genre') && $track->genre) ? ($track->genre->name || '') : '';
        my $secs   = ($track->can('secs') && defined $track->secs) ? int($track->secs) : 0;
        my $rating = _getTrackRating($track, $metaMap);
        my $isUnrated = (!defined $rating || $rating <= 0) ? 1 : 0;
        my $si = ($state->{scoreByUrl} && $state->{scoreByUrl}{$u})
            ? { %{$state->{scoreByUrl}{$u}} }
            : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, total => 50, route => 'rated' };

        push @{$job->{tracks}}, {
            url             => $u,
            title           => $title,
            artist          => $artist,
            album           => $album,
            genre           => $genre,
            secs            => $secs,
            rating          => ($isUnrated ? undef : int($rating)),
            unrated         => $isUnrated,
            round           => $job->{rounds},
            seedTitle       => $seedTitle,
            journeyTarget   => ($state->{journeyTarget}   || ''),
            explorationNote => ($state->{explorationNote} || ''),
            scoreInfo       => $si,
        };
        push @{$job->{dryRunHistory}}, {
            url     => $u,
            artist  => _normalizeArtistKey($artist),
            album   => _normalizeAlbumKey($album),
            genre   => _normalizeGenreKey($genre),
            genres  => [ grep { length $_ } map { _normalizeGenreKey($_) } _getTrackGenreNames($track) ],
            songKey => _buildSongVersionKey($artist, $title),
        };
        push @{$job->{seedQueue}}, $track;
    }

    _startNextDryRunRound($job);
}

sub startProfileTestRun {
    my ($opts) = @_;
    $opts ||= {};
    _trimProfileTestJobs();

    $profileTestSeq++;
    my $jobId = sprintf('test_%d_%d', time(), $profileTestSeq);
    my $profile = $opts->{profile} || _buildLegacyProfile();
    my $targetCount = int($opts->{targetCount} || 50);
    $targetCount = 1 if $targetCount < 1;
    $targetCount = 50 if $targetCount > 50;

    my $timeLimitSec = $opts->{timeLimitSec} || 60;
    $timeLimitSec = 1 if $timeLimitSec < 1;
    $timeLimitSec = 120 if $timeLimitSec > 120;

    my $maxRounds = int($opts->{maxRounds} || 100);
    $maxRounds = 1 if $maxRounds < 1;
    $maxRounds = 100 if $maxRounds > 100;

    my $client = $opts->{client};
    if (!$client && defined $opts->{player} && length $opts->{player}) {
        $client = eval { Slim::Player::Client::getClient($opts->{player}) };
    }
    my $libraryId = _getActiveLibraryId($client, $profile);
    my $viewSize  = length($libraryId) ? _getLibraryViewSize($libraryId) : 0;
    $viewSize = 0 if !defined($viewSize) || $viewSize < 0;

    my $artist = defined $opts->{artist} ? $opts->{artist} : '';
    my $title  = defined $opts->{title}  ? $opts->{title}  : '';
    $artist =~ s/^\s+|\s+$//g;
    $title  =~ s/^\s+|\s+$//g;

    my $source = ($profile->{mixSource} && $profile->{mixSource} eq 'bliss') ? 'bliss' : 'musicip';

    my $job = {
        id              => $jobId,
        status          => 'running',
        error           => '',
        stopReason      => '',
        profile         => $profile,
        profileId       => $profile->{id} || 'default',
        profileName     => $profile->{name} || $profile->{id} || 'default',
        source          => $source,
        client          => $client,
        libraryId       => $libraryId,
        libraryViewSize => $viewSize,
        targetCount        => $targetCount,
        timeLimitSec       => $timeLimitSec,
        maxRounds          => $maxRounds,
        rounds             => 0,
        startedAt          => [gettimeofday],
        createdAt          => time(),
        seq                => $profileTestSeq,
        elapsedMs          => 0,
        seedOrigin         => 'frequent',
        seedTrack          => undef,
        seedsUsed          => [],
        seedQueue          => [],
        backupSeeds        => [],
        usedSeedUrls       => {},
        addedUrlMap        => {},
        removedUrls        => {},
        roundAlternatives  => {},
        rejectedSamples    => [],
        rejectedKeys       => {},
        dryRunHistory      => [],
        tracks             => [],
        onComplete         => $opts->{onComplete},
        watchdogSub        => undef,
        skipSummary        => {
            lines         => 0,
            dups          => 0,
            notInDb       => 0,
            libraryView   => 0,
            genre         => 0,
            excluded      => 0,
            duration      => 0,
            year          => 0,
            repeatDays    => 0,
            songVersion   => 0,
            unrated       => 0,
            unratedNoSlot => 0,
            ratingLow     => 0,
            notPopular    => 0,
            cooldown      => 0,
            genreCooldown => 0,
        },
    };
    $profileTestJobs{$jobId} = $job;

    my $initialSeed;
    my $frequent = _getFrequentSeedTracks($libraryId, 100);
    $job->{backupSeeds} = $frequent;

    if (length($artist) || length($title)) {
        $initialSeed = _findSeedTrackByQuery($artist, $title);
        if (!$initialSeed) {
            $job->{status} = 'error';
            $job->{error}  = 'no_seed_match';
            $job->{elapsedMs} = int(tv_interval($job->{startedAt}) * 1000);
            return $jobId;
        }
        $job->{seedOrigin} = 'custom';
    }
    elsif (@$frequent) {
        my $poolSize = scalar(@$frequent) > 20 ? 20 : scalar(@$frequent);
        my $pickIdx = $opts->{deterministicSeed} ? 0 : int(rand($poolSize));
        $initialSeed = $frequent->[$pickIdx];
        $job->{seedOrigin} = 'frequent';
    }
    else {
        $job->{status} = 'error';
        $job->{error}  = 'no_seed_match';
        $job->{elapsedMs} = int(tv_interval($job->{startedAt}) * 1000);
        return $jobId;
    }

    $job->{seedTrack} = $initialSeed;
    $job->{addedUrlMap}{$initialSeed->url} = 1;
    push @{$job->{seedQueue}}, $initialSeed;

    my $watchdogSub = sub {
        if ($job && $job->{status} eq 'running') {
            $log->warn("Dry-run job $jobId hit hard watchdog deadline; finalizing.");
            _finishDryRunJob($job, 'time_limit');
        }
    };
    $job->{watchdogSub} = $watchdogSub;
    eval { Slim::Utils::Timers::setTimer($job, Time::HiRes::time() + $timeLimitSec + 2, $watchdogSub) };

    _startNextDryRunRound($job);
    return $jobId;
}

sub _countAvailableAltsForRound {
    my ($job, $round, $inListRef) = @_;
    return 0 unless $job && defined $round;
    my $alts = ($job->{roundAlternatives} && $job->{roundAlternatives}{$round}) || [];
    my $removed = $job->{removedUrls} || {};
    my $count = 0;
    for my $cand (@$alts) {
        next unless ref $cand eq 'HASH' && $cand->{url};
        next if ($inListRef && $inListRef->{$cand->{url}}) || $removed->{$cand->{url}};
        $count++;
    }
    return $count;
}

sub getProfileTestStatus {
    my ($jobId) = @_;
    my $job = defined $jobId ? $profileTestJobs{$jobId} : undef;
    return { status => 'not_found', error => 'not_found' } unless $job;

    my $seed = $job->{seedTrack};
    my $timeLimitSec = $job->{timeLimitSec} || 60;
    my $elapsed = $job->{status} eq 'running'
        ? int(tv_interval($job->{startedAt}) * 1000)
        : ($job->{elapsedMs} || 0);
    my $remainingSec = 0;
    if ($job->{status} eq 'running') {
        my $rem = $timeLimitSec - ($elapsed / 1000);
        $remainingSec = $rem > 0 ? int($rem + 0.999) : 0;
    }

    my $rawTracks = $job->{tracks} || [];
    my %inList = map { ($_ && $_->{url}) ? ($_->{url} => 1) : () } @$rawTracks;
    my @tracksView = map {
        my $copy = { %$_ };
        $copy->{altCount} = _countAvailableAltsForRound($job, $copy->{round}, \%inList);
        $copy;
    } @$rawTracks;

    return {
        id              => $job->{id},
        status          => $job->{status},
        error           => $job->{error} || '',
        stopReason      => $job->{stopReason} || '',
        profileId       => $job->{profileId} || ($job->{profile} ? ($job->{profile}{id} || 'default') : 'default'),
        profileName     => $job->{profileName} || '',
        source          => $job->{source} || 'musicip',
        seedOrigin      => $job->{seedOrigin} || 'frequent',
        seedTitle       => ($seed && $seed->can('title')) ? ($seed->title || '') : '',
        seedArtist      => ($seed && $seed->can('artistName')) ? ($seed->artistName || '') : '',
        seedsUsedCount  => scalar(@{$job->{seedsUsed} || []}),
        rounds          => $job->{rounds} || 0,
        maxRounds       => $job->{maxRounds} || 100,
        elapsedMs       => $elapsed,
        timeLimitSec    => $timeLimitSec,
        remainingSec    => $remainingSec,
        targetCount     => $job->{targetCount} || 50,
        foundCount      => scalar(@tracksView),
        tracks          => \@tracksView,
        journeyTarget   => ($job->{lastJourneyTarget}   || ''),
        explorationNote => ($job->{lastExplorationNote} || ''),
        rejectedSamples => $job->{rejectedSamples} || [],
        skipSummary     => $job->{skipSummary} || {},
    };
}

sub mutateProfileTestRun {
    my ($opts) = @_;
    $opts ||= {};
    my $jobId  = $opts->{jobId};
    my $action = $opts->{action} || '';
    my $rawIdx = $opts->{index};

    my $job = defined $jobId ? $profileTestJobs{$jobId} : undef;
    return { status => 'not_found', error => 'not_found' } unless $job;
    return { status => 'error', error => ($job->{status} eq 'running' ? 'not_ready' : 'job_failed') }
        unless ($job->{status} || '') eq 'done';
    return { status => 'error', error => 'invalid_index' }
        unless defined $rawIdx && $rawIdx =~ /^\d+$/;

    my $idx = int($rawIdx);
    my $tracks = $job->{tracks} || [];
    return { status => 'error', error => 'invalid_index' } if $idx < 0 || $idx > $#$tracks;

    my $cur = $tracks->[$idx];
    $job->{removedUrls} ||= {};

    if ($action eq 'remove') {
        $job->{removedUrls}{$cur->{url}} = 1 if $cur && $cur->{url};
        splice @$tracks, $idx, 1;
        my $status = getProfileTestStatus($jobId);
        $status->{lastAction} = 'removed';
        return $status;
    }

    if ($action eq 'replace') {
        my %inList = map { ($_ && $_->{url}) ? ($_->{url} => 1) : () } @$tracks;
        my $alts = ($job->{roundAlternatives} && $job->{roundAlternatives}{$cur->{round}}) || [];
        my $picked;
        for my $cand (@$alts) {
            next unless ref $cand eq 'HASH' && $cand->{url};
            next if $inList{$cand->{url}} || $job->{removedUrls}{$cand->{url}};
            $picked = $cand;
            last;
        }
        return { status => 'error', error => 'no_alternative' } unless $picked;

        $job->{removedUrls}{$cur->{url}} = 1 if $cur && $cur->{url};
        $job->{addedUrlMap}{$picked->{url}} = 1;
        $tracks->[$idx] = {
            %$picked,
            scoreInfo => ($picked->{scoreInfo} ? { %{$picked->{scoreInfo}} } : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, total => 50, route => 'rated' }),
        };
        my $status = getProfileTestStatus($jobId);
        $status->{lastAction} = 'replaced';
        return $status;
    }

    return { status => 'error', error => 'invalid_action' };
}

sub getLiveDstmFeed {
    my ($playerId) = @_;
    my @clients = eval { Slim::Player::Client::clients() };
    my @players;
    for my $c (sort { lc(($a->can('name') ? ($a->name || '') : '') || $a->id) cmp lc(($b->can('name') ? ($b->name || '') : '') || $b->id) } grep { $_ && $_->can('id') } @clients) {
        push @players, {
            id   => $c->id,
            name => ($c->can('name') && $c->name) ? $c->name : $c->id,
        };
    }

    my $cid = defined $playerId ? "$playerId" : '';
    $cid =~ s/^\s+|\s+$//g;
    if (!length($cid) && @players) {
        $cid = $players[0]->{id};
    }

    my $pname = $cid;
    if (length $cid) {
        my $targetClient = eval { Slim::Player::Client::getClient($cid) };
        if ($targetClient && $targetClient->can('name') && $targetClient->name) {
            $pname = $targetClient->name;
        }
    }

    my $targetClient = length $cid ? eval { Slim::Player::Client::getClient($cid) } : undef;
    my $profiles = _getProfiles();
    my @profileOptions = map { { id => $_->{id}, name => ($_->{name} || $_->{id}) } } @$profiles;
    my $pState = _getClientProfileState($targetClient);

    my $shuffleEnabled = 0;
    if ($targetClient) {
        my $sv = eval { Slim::Player::Playlist::shuffle($targetClient) };
        $shuffleEnabled = (!$@ && $sv) ? 1 : 0;
    }

    my $rounds = [];
    if ($cid && $clientLiveFeed{$cid}) {
        $clientLiveFeedLastAccess{$cid} = ++$liveFeedAccessSeq;
        $rounds = [ reverse @{$clientLiveFeed{$cid}} ];
    }
    return {
        status            => 'ok',
        playerId          => $cid,
        playerName        => $pname,
        players           => \@players,
        profiles          => \@profileOptions,
        activeProfileId   => $pState->{activeProfileId},
        activeProfileName => $pState->{activeProfileName},
        dstmEnabled       => $pState->{enabled},
        dstmProvider      => $pState->{provider},
        shuffleEnabled    => $shuffleEnabled,
        rounds            => $rounds,
    };
}

sub replaceLiveDstmTrack {
    my ($opts) = @_;
    $opts ||= {};
    my $rawPid = defined $opts->{player} ? "$opts->{player}" : '';
    $rawPid =~ s/^\s+|\s+$//g;

    my $targetClient = length($rawPid) ? eval { Slim::Player::Client::getClient($rawPid) } : undef;
    if (!$targetClient) {
        my @all = eval { Slim::Player::Client::clients() };
        $targetClient = $all[0] if @all && !length($rawPid);
    }
    return { status => 'error', error => 'no_player' }
        unless $targetClient && $targetClient->can('id');

    my $cid = $targetClient->id;
    my $feedList = $clientLiveFeed{$cid} || [];
    my $rawSeq = defined $opts->{seq} ? "$opts->{seq}" : '';
    return { status => 'error', error => 'not_found' } unless $rawSeq =~ /^\d+$/;
    my $seq = int($rawSeq);

    my $round;
    for my $r (@$feedList) {
        if (ref $r eq 'HASH' && defined($r->{seq}) && int($r->{seq}) == $seq) {
            $round = $r;
            last;
        }
    }
    return { status => 'error', error => 'not_found' } unless $round;

    my $selList = $round->{selected} || [];
    my $rawIdx = defined $opts->{replaceIndex} ? "$opts->{replaceIndex}" : '0';
    return { status => 'error', error => 'invalid_index' } unless $rawIdx =~ /^\d+$/;
    my $selIdx = int($rawIdx);
    return { status => 'error', error => 'invalid_index' } if $selIdx < 0 || $selIdx > $#$selList;

    my $candUrl = defined $opts->{candidateUrl} ? "$opts->{candidateUrl}" : '';
    $candUrl =~ s/^\s+|\s+$//g;
    return { status => 'error', error => 'candidate_not_found' } unless length $candUrl;

    my $topList = $round->{topCandidates} || [];
    my $cand;
    for my $c (@$topList) {
        if (ref $c eq 'HASH' && _urlsMatch($c->{url} || '', $candUrl)) {
            $cand = $c;
            last;
        }
    }
    return { status => 'error', error => 'candidate_not_found' } unless $cand;

    my $oldEntry = $selList->[$selIdx];
    my $oldUrl = ($oldEntry && ref $oldEntry eq 'HASH') ? ($oldEntry->{url} || '') : '';
    return { status => 'error', error => 'not_in_playlist' } unless length $oldUrl;

    my $shuffleMode = 0;
    my $shuffleOk = eval { $shuffleMode = Slim::Player::Playlist::shuffle($targetClient) || 0; 1 };
    if (!$shuffleOk) {
        $log->warn("Could not read shuffle mode for player $cid (failing closed): $@");
        return { status => 'error', error => 'shuffle_check_failed' };
    }
    if ($shuffleMode) {
        return { status => 'error', error => 'shuffle_enabled' };
    }

    my $pl = eval { Slim::Player::Playlist::playList($targetClient) } || [];
    my $foundIdx = -1;
    for (my $i = $#$pl; $i >= 0; $i--) {
        my $item = $pl->[$i];
        my $u = (blessed($item) && $item->can('url')) ? ($item->url || '') : (defined $item ? "$item" : '');
        if (_urlsMatch($u, $oldUrl)) {
            $foundIdx = $i;
            last;
        }
    }
    return { status => 'error', error => 'not_in_playlist' } if $foundIdx < 0;

    my $playingIdx = eval { Slim::Player::Source::playingSongIndex($targetClient) };
    my $isCurrent = (defined($playingIdx) && $playingIdx =~ /^\d+$/ && int($playingIdx) == $foundIdx) ? 1 : 0;
    if (!defined $playingIdx) {
        my $curSong = eval { Slim::Player::Playlist::song($targetClient) };
        my $curUrl = (blessed($curSong) && $curSong->can('url')) ? ($curSong->url || '') : '';
        if (length($curUrl) && _urlsMatch($curUrl, $oldUrl)) {
            $isCurrent = 1;
        }
    }

    my $newUrl = $cand->{url};
    my $endIdx = scalar(@$pl);
    $targetClient->execute(['playlist', 'add', $newUrl]);
    if ($isCurrent) {
        my $targetIdx = $foundIdx + 1;
        if ($endIdx > $targetIdx) {
            $targetClient->execute(['playlist', 'move', $endIdx, $targetIdx]);
        }
        $targetClient->execute(['playlist', 'index', $targetIdx]);
        $targetClient->execute(['playlist', 'delete', $foundIdx]);
    }
    else {
        if ($endIdx != $foundIdx) {
            $targetClient->execute(['playlist', 'move', $endIdx, $foundIdx]);
            $targetClient->execute(['playlist', 'delete', $foundIdx + 1]);
        }
        else {
            $targetClient->execute(['playlist', 'delete', $foundIdx]);
        }
    }

    my $clonedCand = {
        %$cand,
        scoreInfo => ($cand->{scoreInfo} ? { %{$cand->{scoreInfo}} } : { acoustic => 0, taste => 0, tasteBasis => 'off', pop => 0, total => 0, route => 'rated' }),
    };
    $selList->[$selIdx] = $clonedCand;

    my @nextTop = grep { ref $_ eq 'HASH' && ($_->{url} || '') ne $newUrl } @$topList;
    if (length($oldUrl) && !grep { ($_->{url} || '') eq $oldUrl } @nextTop) {
        push @nextTop, {
            %$oldEntry,
            scoreInfo => ($oldEntry->{scoreInfo} ? { %{$oldEntry->{scoreInfo}} } : { acoustic => 0, taste => 0, tasteBasis => 'off', pop => 0, total => 0, route => 'rated' }),
        };
    }
    splice @nextTop, 5 if @nextTop > 5;
    $round->{topCandidates} = \@nextTop;

    $clientHistory{$cid} ||= [];
    my @candGenres = (ref($cand->{genres}) eq 'ARRAY' && @{$cand->{genres}})
        ? @{$cand->{genres}}
        : (length($cand->{genre} || '') ? ($cand->{genre}) : ());
    if (!@candGenres && length($newUrl)) {
        my $newTrack = eval { Slim::Schema->objectForUrl({ url => $newUrl }) };
        @candGenres = _getTrackGenreNames($newTrack) if $newTrack;
    }
    my @candNorms = grep { length $_ } map { _normalizeGenreKey($_) } @candGenres;
    push @{$clientHistory{$cid}}, {
        url     => $newUrl,
        artist  => _normalizeArtistKey($cand->{artist} || ''),
        album   => _normalizeAlbumKey($cand->{album}  || ''),
        genre   => _normalizeGenreKey($cand->{genre} || ($candGenres[0] || '')),
        genres  => \@candNorms,
        songKey => _buildSongVersionKey($cand->{artist} || '', $cand->{title} || ''),
    };
    if (@{$clientHistory{$cid}} > 100) {
        splice @{$clientHistory{$cid}}, 0, @{$clientHistory{$cid}} - 100;
    }

    $log->info(sprintf(
        'Replaced live DSTM playlist slot #%d (%s -> %s) on player %s',
        $selIdx + 1,
        ($oldEntry->{title} || $oldUrl),
        ($cand->{title} || $newUrl),
        ($targetClient->name || $cid)
    ));

    my $feed = getLiveDstmFeed($cid);
    $feed->{replaced} = 1;
    return $feed;
}

sub _appendExclusionToken {
    my ($existing, $value) = @_;
    $existing = defined $existing ? "$existing" : '';
    $value    = defined $value    ? "$value"    : '';
    $value =~ s/^\s+|\s+$//g;
    return ($existing, 0) unless length $value;

    my @parts = grep { length $_ } map { my $t = $_; $t =~ s/^\s+|\s+$//g; $t } split(/,/, $existing);
    my $lcVal = lc($value);
    for my $part (@parts) {
        return ($existing, 0) if lc($part) eq $lcVal;
    }
    if (scalar(@parts) >= $MAX_EXCLUDED_TOKENS) {
        $log->warn(sprintf('Exclusion token cap (%d) reached; refusing new entry: %s', $MAX_EXCLUDED_TOKENS, $value));
        return ($existing, 0, 'limit_reached');
    }
    push @parts, $value;
    return (join(', ', @parts), 1);
}

sub _removeExclusionToken {
    my ($existing, $value) = @_;
    $existing = defined $existing ? "$existing" : '';
    $value    = defined $value    ? "$value"    : '';
    $value =~ s/^\s+|\s+$//g;
    return ($existing, 0) unless length $value;

    my @parts = grep { length $_ } map { my $t = $_; $t =~ s/^\s+|\s+$//g; $t } split(/,/, $existing);
    my $lcVal = lc($value);
    my @kept;
    my $removed = 0;
    for my $part (@parts) {
        if (lc($part) eq $lcVal) {
            $removed = 1;
            next;
        }
        push @kept, $part;
    }
    return ($removed ? join(', ', @kept) : $existing, $removed);
}

sub _trackLineEntryKey {
    my ($line) = @_;
    $line = defined $line ? "$line" : '';
    $line =~ s/^\s+|\s+$//g;
    return '' unless length $line;
    if ($line =~ /^(.+?)\s+[-\x{2013}\x{2014}]\s+(.+)$/) {
        return _normalizeArtistKey($1) . '::' . _normalizeExactText($2);
    }
    return '::' . _normalizeExactText($line);
}

sub _appendLineExclusionToken {
    my ($existing, $value) = @_;
    $existing = defined $existing ? "$existing" : '';
    $value    = defined $value    ? "$value"    : '';
    $value =~ s/[\r\n]+/ /g;
    $value =~ s/^\s+|\s+$//g;
    return ($existing, 0) unless length $value;

    my @lines = _parseLineList($existing);
    my $targetKey = _trackLineEntryKey($value);
    for my $line (@lines) {
        return ($existing, 0) if _trackLineEntryKey($line) eq $targetKey;
    }
    if (scalar(@lines) >= $MAX_EXCLUDED_TRACKS) {
        $log->warn(sprintf('excludedTracks cap (%d) reached; refusing new entry: %s', $MAX_EXCLUDED_TRACKS, $value));
        return ($existing, 0, 'limit_reached');
    }
    push @lines, $value;
    return (join("\n", @lines), 1);
}

sub _removeLineExclusionToken {
    my ($existing, $value) = @_;
    $existing = defined $existing ? "$existing" : '';
    $value    = defined $value    ? "$value"    : '';
    $value =~ s/[\r\n]+/ /g;
    $value =~ s/^\s+|\s+$//g;
    return ($existing, 0) unless length $value;

    my @lines = _parseLineList($existing);
    my $targetKey = _trackLineEntryKey($value);
    my @kept;
    my $removed = 0;
    for my $line (@lines) {
        if (_trackLineEntryKey($line) eq $targetKey) {
            $removed = 1;
            next;
        }
        push @kept, $line;
    }
    return ($removed ? join("\n", @kept) : $existing, $removed);
}

sub excludeFromProfile {
    my ($opts) = @_;
    $opts ||= {};
    my $rawField = lc($opts->{field} || '');
    my $prefKey = $rawField eq 'artist'
        ? 'excludedArtists'
        : $rawField eq 'track'
            ? 'excludedTracks'
            : $rawField eq 'title'
                ? 'excludedTitleKeywords'
                : '';
    return { status => 'error', error => 'invalid_field' } unless length $prefKey;

    my $action = lc(defined $opts->{action} && length($opts->{action}) ? $opts->{action} : 'add');
    return { status => 'error', error => 'invalid_action' } unless $action eq 'add' || $action eq 'remove';

    my $val = defined $opts->{value} ? "$opts->{value}" : '';
    $val =~ s/^\s+|\s+$//g;
    return { status => 'error', error => 'empty_value' } unless length $val;

    my $profiles = _getProfiles();
    return { status => 'error', error => 'profile_not_found' } unless @$profiles;

    my $targetId = defined $opts->{profileId} && length($opts->{profileId})
        ? _sanitizeProfileId($opts->{profileId})
        : '';

    if (!length($targetId) && defined $opts->{player} && length($opts->{player})) {
        eval {
            my $dstmPrefs = preferences('plugin.dontstopthemusic');
            my $c = Slim::Player::Client::getClient($opts->{player});
            if ($dstmPrefs && $c) {
                my $prov = $dstmPrefs->client($c)->get('provider') || '';
                if ($prov =~ /^PLUGIN_OMNIFLOW_PROFILE_(.+)$/) {
                    $targetId = _sanitizeProfileId($1);
                }
            }
        };
    }
    $targetId = _sanitizeProfileId($prefs->get('defaultProfileId') || ($profiles->[0]{id} || 'default'))
        unless length $targetId;

    my $foundIdx = -1;
    for my $i (0 .. $#$profiles) {
        if (($profiles->[$i]{id} || '') eq $targetId) {
            $foundIdx = $i;
            last;
        }
    }
    $foundIdx = 0 if $foundIdx < 0 && !length($opts->{profileId});
    return { status => 'error', error => 'profile_not_found' } if $foundIdx < 0;

    my $target = { %{$profiles->[$foundIdx]} };
    my ($updatedStr, $changed, $exclErr) = ($target->{$prefKey}, 0, undef);
    if ($action eq 'remove') {
        ($updatedStr, $changed) = ($prefKey eq 'excludedTracks')
            ? _removeLineExclusionToken($target->{$prefKey}, $val)
            : _removeExclusionToken($target->{$prefKey}, $val);
    }
    else {
        ($updatedStr, $changed, $exclErr) = ($prefKey eq 'excludedTracks')
            ? _appendLineExclusionToken($target->{$prefKey}, $val)
            : _appendExclusionToken($target->{$prefKey}, $val);
    }
    return { status => 'error', error => $exclErr } if $exclErr;

    my $sanitized = _sanitizeProfile({ %$target, $prefKey => $updatedStr }, $target->{id});
    if ($changed) {
        my @updated;
        for my $i (0 .. $#$profiles) {
            push @updated, ($i == $foundIdx ? $sanitized : _sanitizeProfile($profiles->[$i], $profiles->[$i]{id}));
        }
        $prefs->set('profilesJson', to_json(\@updated));

        my $defId = _sanitizeProfileId($prefs->get('defaultProfileId') || ($updated[0]{id} || 'default'));
        if ($sanitized->{id} eq $defId) {
            $prefs->set($prefKey, $sanitized->{$prefKey});
        }
    }

    my $added   = ($action eq 'add' && $changed) ? 1 : 0;
    my $removed = ($action eq 'remove' && $changed) ? 1 : 0;
    $log->info(sprintf(
        "Profile '%s' %s exclusion for '%s': %s",
        $sanitized->{id},
        ($action eq 'remove' ? ($removed ? 'removed' : 'unchanged') : ($added ? 'added' : 'kept existing')),
        $prefKey,
        $val
    ));

    return {
        status       => 'ok',
        action       => $action,
        added        => $added,
        removed      => $removed,
        profileId    => $sanitized->{id},
        profileName  => $sanitized->{name},
        field        => $prefKey,
        value        => $val,
        updatedValue => $sanitized->{$prefKey},
    };
}

sub playProfileTestRun {
    my ($opts) = @_;
    $opts ||= {};
    my $jobId = $opts->{jobId};
    my $job = defined $jobId ? $profileTestJobs{$jobId} : undef;
    return { status => 'not_found', error => 'not_found' } unless $job;
    my $jobStatus = $job->{status} || '';
    return { status => 'error', error => ($jobStatus eq 'running' ? 'not_ready' : 'job_failed') }
        unless $jobStatus eq 'done';

    my $tracks = $job->{tracks} || [];
    my @urls = map { $_->{url} } grep { $_ && $_->{url} } @$tracks;
    return { status => 'error', error => 'empty_tracks' } unless @urls;

    my $targetClient;
    my $playerId = defined $opts->{player} ? $opts->{player} : '';
    $playerId =~ s/^\s+|\s+$//g;
    if (length $playerId) {
        $targetClient = eval { Slim::Player::Client::getClient($playerId) };
    }
    elsif (!exists $opts->{player} && $opts->{client} && blessed($opts->{client})) {
        $targetClient = $opts->{client};
    }
    return { status => 'error', error => 'no_player' } unless $targetClient && $targetClient->can('execute');

    my $ok = eval {
        $targetClient->execute(['playlist', 'clear']);
        $targetClient->execute(['playlist', 'play', $urls[0]]);
        for my $i (1 .. $#urls) {
            $targetClient->execute(['playlist', 'add', $urls[$i]]);
        }
        return 1;
    };
    if (!$ok) {
        $log->error('Error queuing test playlist on player: ' . ($@ || 'unknown'));
        return { status => 'error', error => 'play_failed' };
    }

    my $playerName = ($targetClient->can('name') && $targetClient->name)
        ? $targetClient->name
        : ($targetClient->can('id') ? $targetClient->id : '');

    $log->info(sprintf(
        'Queued %d test track(s) for immediate playback on player "%s".',
        scalar(@urls),
        $playerName
    ));

    return {
        status      => 'ok',
        playedCount => scalar(@urls),
        playerId    => ($targetClient->can('id') ? $targetClient->id : ''),
        playerName  => $playerName,
    };
}

sub _isNonPostHttpRequest {
    my ($httpClient, $response) = @_;
    my $req;
    if ($response && blessed($response) && $response->can('request')) {
        $req = eval { $response->request };
    }
    if (!$req && $httpClient && blessed($httpClient) && $httpClient->can('request')) {
        $req = eval { $httpClient->request };
    }
    return 0 unless $req && blessed($req) && $req->can('method');
    my $m = uc($req->method || '');
    return ($m && $m ne 'POST') ? 1 : 0;
}

sub _sendJsonResponse {
    my ($client, $params, $callback, $httpClient, $response, $payload, $httpCode) = @_;
    my $json = eval { to_json($payload) } || '{"status":"error","error":"json_encode"}';
    if (!$httpCode && ref $payload eq 'HASH') {
        my $st = $payload->{status} || '';
        my $er = $payload->{error} || '';
        if ($st eq 'not_found') {
            $httpCode = 404;
        }
        elsif ($er eq 'method_not_allowed') {
            $httpCode = 405;
        }
        elsif ($er eq 'internal_error') {
            $httpCode = 500;
        }
    }
    $httpCode ||= 200;
    if ($response) {
        $response->code($httpCode) if $response->can('code');
        $response->content_type('application/json; charset=utf-8') if $response->can('content_type');
        $response->header('Cache-Control' => 'no-store') if $response->can('header');
    }
    if ($callback && ref $callback eq 'CODE') {
        $callback->($client, $params, \$json, $httpClient, $response);
        return;
    }
    return \$json;
}

sub _handleWebTestStart {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (_isNonPostHttpRequest($httpClient, $response)) {
        return _sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $payload;
    my $ok = eval {
        my $profile;
        if ($params->{profileJson}) {
            my $parsed = eval { from_json($params->{profileJson}) };
            $profile = _sanitizeProfile($parsed) if ref $parsed eq 'HASH';
        }
        if (!$profile && $params->{profileId}) {
            my $profiles = _getProfiles();
            for my $p (@$profiles) {
                if (($p->{id} || '') eq $params->{profileId}) {
                    $profile = $p;
                    last;
                }
            }
        }
        $profile ||= _buildLegacyProfile();

        my $startClient = (!exists $params->{player}) ? $client : undef;
        my $reqTimeLimit = (defined $params->{timeLimitSec} && $params->{timeLimitSec} =~ /^(\d+)$/) ? int($1) : 60;
        my $jobId = startProfileTestRun({
            profile      => $profile,
            artist       => $params->{artist} || '',
            title        => $params->{title} || '',
            player       => defined $params->{player} ? $params->{player} : '',
            targetCount  => 50,
            timeLimitSec => $reqTimeLimit,
            client       => $startClient,
        });
        $payload = getProfileTestStatus($jobId);
        return 1;
    };
    if (!$ok) {
        $log->error('Error starting profile test run: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
    }
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload);
}

sub _handleWebTestStatus {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    my $payload = eval { getProfileTestStatus($params->{jobId} || '') }
        || { status => 'error', error => 'internal_error' };
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload);
}

sub _handleWebTestMutate {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (_isNonPostHttpRequest($httpClient, $response)) {
        return _sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $payload = eval {
        mutateProfileTestRun({
            jobId  => $params->{jobId} || '',
            action => $params->{action} || '',
            index  => $params->{index},
        });
    };
    if (!$payload) {
        $log->error('Error mutating profile test run: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
    }
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload);
}

sub _handleWebTestPlay {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (_isNonPostHttpRequest($httpClient, $response)) {
        return _sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $payload = eval {
        playProfileTestRun({
            jobId  => $params->{jobId} || '',
            player => defined $params->{player} ? $params->{player} : '',
        });
    };
    if (!$payload) {
        $log->error('Error queuing test playlist: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
    }
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload);
}

sub _handleWebLivePage {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    $params ||= {};
    my $profiles = _getProfiles();
    $params->{profilesJson}      = to_json($profiles);
    $params->{defaultProfileId}  = $prefs->get('defaultProfileId') || ($profiles->[0]{id} || 'default');
    $params->{selectedPlayer}    = defined $params->{player} && length($params->{player})
        ? $params->{player}
        : (($client && $client->can('id')) ? $client->id : '');
    return Slim::Web::HTTP::filltemplatefile('plugins/OmniFlow/live.html', $params);
}

sub _handleWebLiveFeed {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    my $pid = defined $params->{player} && length($params->{player})
        ? $params->{player}
        : (($client && $client->can('id')) ? $client->id : '');
    my $payload = eval { getLiveDstmFeed($pid) }
        || { status => 'error', error => 'internal_error' };
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload);
}

sub _handleWebProfileSwitch {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (_isNonPostHttpRequest($httpClient, $response)) {
        return _sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $pid = defined $params->{player} && length($params->{player})
        ? $params->{player}
        : (($client && $client->can('id')) ? $client->id : '');
    my $payload = eval {
        setPlayerProfile({
            player    => $pid,
            profileId => defined $params->{profileId} ? $params->{profileId} : '',
        });
    };
    my $httpCode;
    if (!$payload) {
        $log->error('Error switching player profile: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
        $httpCode = 500;
    }
    elsif ($payload->{status} && $payload->{status} eq 'error') {
        $httpCode = 400;
    }
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload, $httpCode);
}

sub _handleWebLiveMixFromHere {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (_isNonPostHttpRequest($httpClient, $response)) {
        return _sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $pid = defined $params->{player} && length($params->{player})
        ? $params->{player}
        : (($client && $client->can('id')) ? $client->id : '');
    my $payload = eval {
        startMixFromHere({
            player     => $pid,
            track_id   => $params->{track_id},
            url        => $params->{url},
            profile_id => $params->{profileId},
        });
    };
    my $httpCode;
    if (!$payload) {
        $log->error('Error starting mix from here: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
        $httpCode = 500;
    }
    elsif ($payload->{status} && $payload->{status} eq 'error') {
        $httpCode = 400;
    }
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload, $httpCode);
}

sub _handleWebLiveReplace {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (_isNonPostHttpRequest($httpClient, $response)) {
        return _sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $pid = defined $params->{player} && length($params->{player})
        ? $params->{player}
        : (($client && $client->can('id')) ? $client->id : '');
    my $payload = eval {
        replaceLiveDstmTrack({
            player       => $pid,
            seq          => defined $params->{seq}          ? $params->{seq}          : '',
            replaceIndex => defined $params->{replaceIndex} ? $params->{replaceIndex} : '0',
            candidateUrl => defined $params->{candidateUrl} ? $params->{candidateUrl} : '',
        });
    };
    my $httpCode;
    if (!$payload) {
        $log->error('Error replacing live DSTM track: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
        $httpCode = 500;
    }
    elsif ($payload->{status} && $payload->{status} eq 'error') {
        $httpCode = 400;
    }
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload, $httpCode);
}

sub _handleWebProfileExclude {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (_isNonPostHttpRequest($httpClient, $response)) {
        return _sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $payload = eval {
        excludeFromProfile({
            profileId => defined $params->{profileId} ? $params->{profileId} : '',
            player    => defined $params->{player}    ? $params->{player}    : (($client && $client->can('id')) ? $client->id : ''),
            field     => defined $params->{field}     ? $params->{field}     : '',
            action    => defined $params->{action}    ? $params->{action}    : 'add',
            value     => defined $params->{value}     ? $params->{value}     : '',
        });
    };
    my $httpCode;
    if (!$payload) {
        $log->error('Error excluding token from profile: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
        $httpCode = 500;
    }
    elsif ($payload->{status} && $payload->{status} eq 'error') {
        $httpCode = 400;
    }
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload, $httpCode);
}

sub exportBackupData {
    my ($opts) = @_;
    $opts ||= {};
    my $includeSecrets = (defined $opts->{includeSecrets} && "$opts->{includeSecrets}" =~ /^1$/) ? 1 : 0;
    my $profiles = _getProfiles();
    my $defaultId = _sanitizeProfileId($prefs->get('defaultProfileId') || ($profiles->[0]{id} || 'default'));
    my @gmt = gmtime(time);
    my $exportedAt = sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ', $gmt[5] + 1900, $gmt[4] + 1, $gmt[3], $gmt[2], $gmt[1], $gmt[0]);

    my $lbUser  = defined $prefs->get('listenbrainzUsername') ? ($prefs->get('listenbrainzUsername') . '') : '';
    my $lfmUser = defined $prefs->get('lastfmUsername')       ? ($prefs->get('lastfmUsername') . '')       : '';
    my $lfmKey  = defined $prefs->get('lastfmApiKey')         ? ($prefs->get('lastfmApiKey') . '')         : '';
    my $mipHost = defined $prefs->get('musicipHost')          ? ($prefs->get('musicipHost') . '')          : '127.0.0.1';
    my $blsHost = defined $prefs->get('blissHost')            ? ($prefs->get('blissHost') . '')            : '127.0.0.1';
    my $mipPre  = defined $prefs->get('musicipPathPrefix')    ? ($prefs->get('musicipPathPrefix') . '')    : '';
    my $lmsPre  = defined $prefs->get('lmsPathPrefix')        ? ($prefs->get('lmsPathPrefix') . '')        : '';

    my %general = (
        musicipHost          => $mipHost,
        musicipPort          => int($prefs->get('musicipPort') || 10002),
        blissHost            => $blsHost,
        blissPort            => int($prefs->get('blissPort') || 12000),
        httpTimeoutSec       => int($prefs->get('httpTimeoutSec') || 10),
        ratingSource         => ($prefs->get('ratingSource') || 'lms_persistent') . '',
        musicipPathPrefix    => $mipPre,
        lmsPathPrefix        => $lmsPre,
        tasteCacheHours      => int($prefs->get('tasteCacheHours') || 24),
        popularityCacheDays  => int($prefs->get('popularityCacheDays') || 30),
        yearCacheDays        => int($prefs->get('yearCacheDays') || 90),
        listenbrainzUsername => $lbUser,
        lastfmUsername       => $lfmUser,
        debugLogging         => $prefs->get('debugLogging') ? 1 : 0,
    );
    if ($includeSecrets && length($lfmKey)) {
        $general{lastfmApiKey} = $lfmKey;
    }

    return {
        schema           => 'omniflow-backup-v1',
        pluginVersion    => $VERSION,
        exportedAt       => $exportedAt,
        defaultProfileId => $defaultId,
        general          => \%general,
        profiles         => $profiles,
    };
}

sub _clampBackupInt {
    my ($val, $fallback, $min, $max) = @_;
    return $fallback unless defined $val && $val =~ /^-?\d+(?:\.\d+)?$/;
    my $n = int($val);
    $n = $min if $n < $min;
    $n = $max if $n > $max;
    return $n;
}

sub importBackupData {
    my ($opts) = @_;
    $opts ||= {};
    my $raw = defined $opts->{json} ? "$opts->{json}" : '';
    $raw =~ s/^\s+|\s+$//g;
    return { status => 'error', error => 'empty' } unless length $raw;

    my $mode = defined $opts->{mode} ? "$opts->{mode}" : 'full';
    return { status => 'error', error => 'invalid_mode' }
        unless $mode =~ /^(?:full|replace_profiles|merge_profiles)$/;

    my $decoded = eval { from_json($raw) };
    return { status => 'error', error => 'invalid_json' } unless defined $decoded && (ref $decoded eq 'HASH' || ref $decoded eq 'ARRAY');

    my $rawProfiles = [];
    my $rawGeneral;
    my $incomingDefaultId;
    if (ref $decoded eq 'ARRAY') {
        $rawProfiles = $decoded;
    }
    else {
        if (defined $decoded->{schema} && length "$decoded->{schema}") {
            return { status => 'error', error => 'unsupported_schema' } unless "$decoded->{schema}" =~ /^omniflow-backup/;
        }
        $rawProfiles = $decoded->{profiles} if ref $decoded->{profiles} eq 'ARRAY';
        $rawGeneral  = $decoded->{general}  if ref $decoded->{general} eq 'HASH';
        $incomingDefaultId = $decoded->{defaultProfileId} if defined $decoded->{defaultProfileId} && length "$decoded->{defaultProfileId}";
    }

    my @imported;
    my %seen;
    for my $item (@$rawProfiles) {
        next unless ref $item eq 'HASH';
        my $baseId = _sanitizeProfileId($item->{id} || $item->{name} || 'profile');
        my $uniqueId = $baseId;
        my $suffix = 2;
        while ($seen{$uniqueId}) {
            $uniqueId = $baseId . '_' . $suffix++;
        }
        $seen{$uniqueId} = 1;
        push @imported, _sanitizeProfile($item, $uniqueId);
    }

    return { status => 'error', error => 'no_profiles' } unless @imported;

    my $generalRestored = 0;
    if ($mode eq 'full' && $rawGeneral) {
        my $trim = sub {
            my ($v, $fb) = @_;
            return $fb unless defined $v;
            my $s = "$v";
            $s =~ s/^\s+|\s+$//g;
            return $s;
        };

        my $mipHost = $trim->($rawGeneral->{musicipHost}, $prefs->get('musicipHost') // '127.0.0.1');
        $mipHost = '127.0.0.1' unless length $mipHost;
        my $blsHost = $trim->($rawGeneral->{blissHost}, $prefs->get('blissHost') // '127.0.0.1');
        $blsHost = '127.0.0.1' unless length $blsHost;

        $prefs->set('musicipHost', $mipHost);
        $prefs->set('musicipPort', _clampBackupInt($rawGeneral->{musicipPort}, int($prefs->get('musicipPort') || 10002), 1, 65535));
        $prefs->set('blissHost', $blsHost);
        $prefs->set('blissPort', _clampBackupInt($rawGeneral->{blissPort}, int($prefs->get('blissPort') || 12000), 1, 65535));
        $prefs->set('httpTimeoutSec', _clampBackupInt($rawGeneral->{httpTimeoutSec}, int($prefs->get('httpTimeoutSec') || 10), 1, 120));

        my $rs = defined $rawGeneral->{ratingSource} ? "$rawGeneral->{ratingSource}" : ($prefs->get('ratingSource') || 'lms_persistent');
        $rs = ($prefs->get('ratingSource') || 'lms_persistent') unless $rs =~ /^(?:lms_persistent|ratings_light|trackstat)$/;
        $prefs->set('ratingSource', $rs);

        $prefs->set('musicipPathPrefix', $trim->($rawGeneral->{musicipPathPrefix}, $prefs->get('musicipPathPrefix') // ''));
        $prefs->set('lmsPathPrefix', $trim->($rawGeneral->{lmsPathPrefix}, $prefs->get('lmsPathPrefix') // ''));
        $prefs->set('tasteCacheHours', _clampBackupInt($rawGeneral->{tasteCacheHours}, int($prefs->get('tasteCacheHours') || 24), 1, 168));
        $prefs->set('popularityCacheDays', _clampBackupInt($rawGeneral->{popularityCacheDays}, int($prefs->get('popularityCacheDays') || 30), 1, 180));
        $prefs->set('yearCacheDays', _clampBackupInt($rawGeneral->{yearCacheDays}, int($prefs->get('yearCacheDays') || 90), 1, 365));
        $prefs->set('listenbrainzUsername', $trim->($rawGeneral->{listenbrainzUsername}, $prefs->get('listenbrainzUsername') // ''));
        $prefs->set('lastfmUsername', $trim->($rawGeneral->{lastfmUsername}, $prefs->get('lastfmUsername') // ''));
        if (exists $rawGeneral->{debugLogging}) {
            $prefs->set('debugLogging', $rawGeneral->{debugLogging} ? 1 : 0);
        }
        my $incomingKey = $trim->($rawGeneral->{lastfmApiKey}, '');
        if (length $incomingKey) {
            $prefs->set('lastfmApiKey', $incomingKey);
        }
        $generalRestored = 1;
    }

    my @final;
    my $addedCount = 0;
    my $replacedCount = 0;
    if ($mode eq 'merge_profiles') {
        my $existing = _getProfiles();
        my %byId;
        my @order;
        for my $p (@$existing) {
            $byId{$p->{id}} = $p;
            push @order, $p->{id};
        }
        for my $p (@imported) {
            if (exists $byId{$p->{id}}) {
                $replacedCount++;
            }
            else {
                $addedCount++;
                push @order, $p->{id};
            }
            $byId{$p->{id}} = $p;
        }
        @final = map { $byId{$_} } @order;
    }
    else {
        @final = @imported;
        $addedCount = scalar(@imported);
    }

    my $defaultId = $mode eq 'merge_profiles'
        ? _sanitizeProfileId($prefs->get('defaultProfileId') || $final[0]{id})
        : (defined $incomingDefaultId ? _sanitizeProfileId($incomingDefaultId) : $final[0]{id});
    unless (grep { $_->{id} eq $defaultId } @final) {
        $defaultId = $final[0]{id};
    }

    $prefs->set('profilesJson', to_json(\@final));
    $prefs->set('defaultProfileId', $defaultId);
    onSettingsSaved();

    $log->info(sprintf(
        'Backup restored (mode=%s, imported=%d, added=%d, replaced=%d, totalProfiles=%d, generalRestored=%d).',
        $mode,
        scalar(@imported),
        $addedCount,
        $replacedCount,
        scalar(@final),
        $generalRestored
    ));

    return {
        status           => 'ok',
        mode             => $mode,
        importedCount    => scalar(@imported),
        addedCount       => $addedCount,
        replacedCount    => $replacedCount,
        profileCount     => scalar(@final),
        generalRestored  => $generalRestored,
        defaultProfileId => $defaultId,
        general          => exportBackupData({ includeSecrets => 0 })->{general},
        profiles         => \@final,
    };
}

sub _handleWebBackupExport {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (_isNonPostHttpRequest($httpClient, $response)) {
        return _sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $payload = eval {
        my @gmt = gmtime(time);
        my $stamp = sprintf('%04d-%02d-%02d', $gmt[5] + 1900, $gmt[4] + 1, $gmt[3]);
        my $incFlag = (defined $params->{includeSecrets} && "$params->{includeSecrets}" =~ /^1$/) ? 1 : 0;
        my $data = exportBackupData({ includeSecrets => $incFlag });
        return {
            status   => 'ok',
            filename => 'omniflow-backup-' . $stamp . '.json',
            backup   => $data,
        };
    };
    if (!$payload) {
        $log->error('Error exporting backup: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
    }
    my $httpCode = ($payload->{status} && $payload->{status} eq 'ok') ? 200 : 500;
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload, $httpCode);
}

sub _handleWebBackupImport {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (_isNonPostHttpRequest($httpClient, $response)) {
        return _sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $payload = eval {
        importBackupData({
            json => defined $params->{backupJson} ? $params->{backupJson} : '',
            mode => defined $params->{mode} ? $params->{mode} : 'full',
        });
    };
    if (!$payload) {
        $log->error('Error importing backup: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
    }
    my $httpCode = ($payload->{status} && $payload->{status} eq 'ok') ? 200 : ($payload->{error} && $payload->{error} eq 'internal_error' ? 500 : 400);
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload, $httpCode);
}

1;
