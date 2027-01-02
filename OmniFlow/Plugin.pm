package Plugins::OmniFlow::Plugin;

# OmniFlow
# Lyrion Music Server (LMS) DSTM plugin supporting MusicIP, Bliss Mixer, and AudioMuse-AI mix sources.
# Filters candidates against the configured minimum persistent track rating (0-100, 0 = no minimum),
# optional LMS Library Views (Virtual Libraries), and multiple per-player Mix Profiles.

use strict;
use warnings;
use base qw(Slim::Plugin::Base);

our $VERSION = '1.9.0';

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

require Plugins::OmniFlow::MixSource::Bliss;
require Plugins::OmniFlow::MixSource::MusicIP;
require Plugins::OmniFlow::MixSource::AudioMuse;
require Plugins::OmniFlow::Exploration;
require Plugins::OmniFlow::Filters;
require Plugins::OmniFlow::Bias;
require Plugins::OmniFlow::Albums;
require Plugins::OmniFlow::ExternalData;
require Plugins::OmniFlow::Backup;
require Plugins::OmniFlow::EzMode;
require Plugins::OmniFlow::HitsMix;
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
# Per-client counter of completed album rounds (used for X unrated per Y ratio in Album Mode)
my %clientAlbumRoundCount;
# Per-client offset subtracted from clientAddedCount for exploration phase (resets on profile switch, skips seedOverride rounds)
my %clientExplorationOffset;
# Per-client ring buffer of recent live DSTM selection rounds (max 10 rounds per player)
my %clientLiveFeed;
my %clientLiveFeedLastAccess;
my $liveFeedAccessSeq = 0;
my $MAX_LIVE_FEED_CLIENTS = 32;
my $MAX_EXCLUDED_TRACKS = 500;
my $MAX_EXCLUDED_TOKENS = 500;
# Dynamic per-profile DSTM handler tokens currently registered with LMS
my @registeredProfileTokens;
# Active & recent dry-run profile test jobs (reusable by future daily playlist maker)
my %profileTestJobs;
# Active DSTM mix states holding watchdog/poll timers so shutdown & exceptions clean up deterministically
my %activeStates;
my $profileTestSeq = 0;

sub _log             { return $log; }
sub _prefs           { return $prefs; }
sub _cache           { return $cache; }
sub _profileTestJobs { return \%profileTestJobs; }
sub _clientHistory   { return \%clientHistory; }

sub initPlugin {
    my $class = shift;

    $prefs->init({
        musicipHost          => '127.0.0.1',
        musicipPort          => 10002,
        blissHost            => '127.0.0.1',
        blissPort            => 12000,
        audiomuseHost        => '127.0.0.1',
        audiomusePort        => 8000,
        audiomuseUseHttps    => 0,
        audiomuseApiToken    => '',
        audiomuseServer      => '',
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
        musicipPathPrefix    => '',
        lmsPathPrefix        => '',
        debugLogging         => 1,
        tasteSource          => 'off',
        tasteWeight          => 25,
        tasteCacheHours      => 24,
        popularityCacheDays  => 30,
        yearCacheDays        => 90,
        tasteRange           => 'year',
        tasteLevel           => 'artist',
        listenbrainzUsername => '',
        listenbrainzToken    => '',
        lastfmUsername       => '',
        lastfmApiKey         => '',
        libraryViewMode      => 'all',
        libraryViewId        => '',
        defaultProfileId     => 'default',
        ezMode               => 0,
        ezLevel              => 4,
        hitsBasketJson       => '[]',
        profilesJson         => '[{"id":"default","name":"Default Flow","ezMode":false,"ezLevel":4,"mixSource":"musicip","minRating":60,"unratedMode":"exclude","unratedRatioCount":1,"unratedRatioInterval":10,"trackRepeatDays":7,"dedupeSongVersions":false,"excludedGenres":"","excludedArtists":"","excludedPathPatterns":"","excludedTitleKeywords":"","excludedTracks":"","excludeCompilations":false,"minDurationSec":90,"maxDurationSec":720,"minYear":0,"maxYear":0,"unknownYearMode":"allow","yearSource":"tag_then_musicbrainz","mixSize":50,"tracksToAdd":2,"style":140,"variety":3,"mixGenre":false,"rejectSize":12,"rejectType":"tracks","artistCooldown":6,"albumCooldown":4,"trackCooldown":20,"genreCooldown":0,"journeyMode":"off","driftStrength":40,"seedJumpInterval":5,"genreJourney":"","genreJourneySteps":3,"genreFamilies":true,"maxRetries":3,"fallbackBehavior":"retry_next_seed","tasteSource":"off","tasteWeight":25,"tasteRange":"year","tasteLevel":"artist","popularityMode":"off","popularityStrictness":"normal","popularitySource":"auto","artistTrackFocus":"off","artistTopLimit":5,"libraryViewMode":"all","libraryViewId":"","ratingBiasTarget":80,"ratingBiasPct":0,"lastPlayedBiasMode":"off","lastPlayedBiasStrength":0,"playCountBiasMode":"off","playCountBiasStrength":0,"addedBiasMode":"off","addedBiasStrength":0,"addedWindowValue":0,"addedWindowUnit":"years","playbackMode":"tracks","albumMinTracks":3,"albumMaxTracks":25,"albumMaxSeedTracks":20,"albumLibraryViewMode":"all","albumRepeatMaxPct":0,"albumFallbackMode":"auto_then_genre","albumsToAdd":1,"albumHighlightsCount":4,"albumHighlightsOrder":"album_order","hitsSimilarCount":12,"hitsPlaylistLength":40,"songVersionPreference":"none","audiomuseEngine":"musicnn","audiomuseMoodSimilarity":true,"audiomuseVocalMode":"mixed","audiomuseRadiusSimilarity":false,"audiomuseRadialSpread":0.35,"audiomuseTextQuery":"","audiomuseAlchemyTemp":1,"audiomuseAlchemySubtractExcluded":false,"audiomuseAlchemySubtractDist":0.2},{"id":"focus","name":"Focus","ezMode":false,"ezLevel":4,"mixSource":"musicip","minRating":70,"unratedMode":"exclude","unratedRatioCount":1,"unratedRatioInterval":10,"trackRepeatDays":14,"dedupeSongVersions":false,"excludedGenres":"","excludedArtists":"","excludedPathPatterns":"","excludedTitleKeywords":"demo, live, interlude, soundcheck","excludedTracks":"","excludeCompilations":true,"minDurationSec":180,"maxDurationSec":600,"minYear":0,"maxYear":0,"unknownYearMode":"allow","yearSource":"tag_then_musicbrainz","mixSize":60,"tracksToAdd":2,"style":170,"variety":2,"mixGenre":true,"rejectSize":14,"rejectType":"tracks","artistCooldown":8,"albumCooldown":5,"trackCooldown":25,"genreCooldown":0,"journeyMode":"off","driftStrength":40,"seedJumpInterval":5,"genreJourney":"","genreJourneySteps":3,"genreFamilies":true,"maxRetries":3,"fallbackBehavior":"retry_next_seed","tasteSource":"off","tasteWeight":20,"tasteRange":"year","tasteLevel":"artist","popularityMode":"off","popularityStrictness":"normal","popularitySource":"auto","artistTrackFocus":"off","artistTopLimit":5,"libraryViewMode":"all","libraryViewId":"","ratingBiasTarget":80,"ratingBiasPct":0,"lastPlayedBiasMode":"off","lastPlayedBiasStrength":0,"playCountBiasMode":"off","playCountBiasStrength":0,"addedBiasMode":"off","addedBiasStrength":0,"addedWindowValue":0,"addedWindowUnit":"years","playbackMode":"tracks","albumMinTracks":3,"albumMaxTracks":25,"albumMaxSeedTracks":20,"albumLibraryViewMode":"all","albumRepeatMaxPct":0,"albumFallbackMode":"auto_then_genre","albumsToAdd":1,"albumHighlightsCount":4,"albumHighlightsOrder":"album_order","hitsSimilarCount":12,"hitsPlaylistLength":40,"songVersionPreference":"none","audiomuseEngine":"musicnn","audiomuseMoodSimilarity":true,"audiomuseVocalMode":"mixed","audiomuseRadiusSimilarity":false,"audiomuseRadialSpread":0.35,"audiomuseTextQuery":"","audiomuseAlchemyTemp":1,"audiomuseAlchemySubtractExcluded":false,"audiomuseAlchemySubtractDist":0.2},{"id":"discovery","name":"Discovery","ezMode":false,"ezLevel":4,"mixSource":"musicip","minRating":60,"unratedMode":"ratio","unratedRatioCount":1,"unratedRatioInterval":4,"trackRepeatDays":7,"dedupeSongVersions":false,"excludedGenres":"","excludedArtists":"","excludedPathPatterns":"","excludedTitleKeywords":"","excludedTracks":"","excludeCompilations":false,"minDurationSec":90,"maxDurationSec":720,"minYear":0,"maxYear":0,"unknownYearMode":"allow","yearSource":"tag_then_musicbrainz","mixSize":80,"tracksToAdd":2,"style":110,"variety":5,"mixGenre":false,"rejectSize":10,"rejectType":"tracks","artistCooldown":6,"albumCooldown":4,"trackCooldown":20,"genreCooldown":2,"journeyMode":"drift","driftStrength":45,"seedJumpInterval":5,"genreJourney":"","genreJourneySteps":3,"genreFamilies":true,"maxRetries":3,"fallbackBehavior":"widen_variety","tasteSource":"off","tasteWeight":30,"tasteRange":"month","tasteLevel":"artist","popularityMode":"off","popularityStrictness":"normal","popularitySource":"auto","artistTrackFocus":"off","artistTopLimit":5,"libraryViewMode":"all","libraryViewId":"","ratingBiasTarget":80,"ratingBiasPct":0,"lastPlayedBiasMode":"off","lastPlayedBiasStrength":0,"playCountBiasMode":"off","playCountBiasStrength":0,"addedBiasMode":"off","addedBiasStrength":0,"addedWindowValue":0,"addedWindowUnit":"years","playbackMode":"tracks","albumMinTracks":3,"albumMaxTracks":25,"albumMaxSeedTracks":20,"albumLibraryViewMode":"all","albumRepeatMaxPct":0,"albumFallbackMode":"auto_then_genre","albumsToAdd":1,"albumHighlightsCount":4,"albumHighlightsOrder":"album_order","hitsSimilarCount":12,"hitsPlaylistLength":40,"songVersionPreference":"none","audiomuseEngine":"musicnn","audiomuseMoodSimilarity":true,"audiomuseVocalMode":"mixed","audiomuseRadiusSimilarity":false,"audiomuseRadialSpread":0.35,"audiomuseTextQuery":"","audiomuseAlchemyTemp":1,"audiomuseAlchemySubtractExcluded":false,"audiomuseAlchemySubtractDist":0.2}]',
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
            $registerPage->(qr{^plugins/OmniFlow/live/replace-album\.json$}, \&_handleWebLiveReplaceAlbum);
            $registerPage->(qr{^plugins/OmniFlow/live/mixfromhere\.json$}, \&_handleWebLiveMixFromHere);
            $registerPage->(qr{^plugins/OmniFlow/profile/exclude\.json$}, \&_handleWebProfileExclude);
            $registerPage->(qr{^plugins/OmniFlow/profile/switch\.json$},  \&_handleWebProfileSwitch);
            $registerPage->(qr{^plugins/OmniFlow/profile/ez\.json$},      \&_handleWebProfileEz);
            $registerPage->(qr{^plugins/OmniFlow/backup/export\.json$}, \&_handleWebBackupExport);
            $registerPage->(qr{^plugins/OmniFlow/backup/import\.json$}, \&_handleWebBackupImport);
            $registerPage->(qr{^plugins/OmniFlow/audiomuse/test\.json$}, \&_handleWebAudioMuseTest);
            $registerPage->(qr{^plugins/OmniFlow/hitsmix/basket\.json$}, \&_handleWebHitsBasket);
            $registerPage->(qr{^plugins/OmniFlow/hitsmix/artists\.json$}, \&_handleWebHitsArtists);
            $registerPage->(qr{^plugins/OmniFlow/hitsmix/build\.json$},  \&_handleWebHitsBuild);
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
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/live/replace-album.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/live/mixfromhere.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/profile/exclude.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/profile/switch.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/profile/ez.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/backup/export.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/backup/import.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/audiomuse/test.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/hitsmix/basket.json");
                Slim::Web::HTTP::CSRF->protectURI("plugins/OmniFlow/hitsmix/build.json");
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
    Plugins::OmniFlow::ExternalData::shutdownTimers();
    Plugins::OmniFlow::Exploration::resetState();
    Plugins::OmniFlow::Bias::resetState();
    %clientLiveFeed           = ();
    %clientLiveFeedLastAccess = ();
    $liveFeedAccessSeq        = 0;
    %clientExplorationOffset  = ();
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
    Plugins::OmniFlow::ExternalData::resetLastFmKeyState();
    Plugins::OmniFlow::MixSource::AudioMuse::_clearSimilarArtistsCache() if Plugins::OmniFlow::MixSource::AudioMuse->can('_clearSimilarArtistsCache');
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

sub _finishFailedState {
    my ($state) = @_;
    return unless $state && ref $state eq 'HASH';
    _clearStateTimers($state);
    $state->{pendingAsyncFinalize} = 0;
    $state->{finalizing} = 0;
    return if $state->{finalized};
    $state->{finalized} = 1;
    if ($state->{dryRun}) { eval { _finalizeDryRunRound($state) }; }
    elsif ($state->{cb} && $state->{client}) { eval { $state->{cb}->($state->{client}, []) }; }
}

# Wrap async callbacks so unexpected exceptions cannot strand DSTM's active flag or leak timers
sub _runGuarded {
    my ($state, $label, $code) = @_;
    my $ok = eval { $code->(); return 1; };
    if (!$ok) {
        $log->error("Unhandled error in $label (resetting DSTM active flag via empty callback): " . _redactSecrets($@ || 'unknown error'));
        _finishFailedState($state);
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
        artistTrackFocus     => 'off',
        artistTopLimit       => 5,
        libraryViewMode      => $prefs->get('libraryViewMode') || 'all',
        libraryViewId        => $prefs->get('libraryViewId') || '',
        ratingBiasTarget     => 80,
        ratingBiasPct        => 0,
        lastPlayedBiasMode   => 'off',
        lastPlayedBiasStrength => 0,
        playCountBiasMode    => 'off',
        playCountBiasStrength => 0,
        addedBiasMode        => 'off',
        addedBiasStrength    => 0,
        addedWindowValue     => 0,
        addedWindowUnit      => 'years',
        playbackMode         => 'tracks',
        albumMinTracks       => 3,
        albumMaxTracks       => 25,
        albumMaxSeedTracks   => 20,
        albumLibraryViewMode => 'all',
        albumRepeatMaxPct    => 0,
        albumFallbackMode    => 'auto_then_genre',
        albumsToAdd          => 1,
        albumHighlightsCount => 4,
        albumHighlightsOrder => 'album_order',
        hitsSimilarCount => 12, hitsPlaylistLength => 40, songVersionPreference => 'none',
        ezMode => 0, ezLevel => 4,
        audiomuseEngine => 'musicnn', audiomuseMoodSimilarity => 1, audiomuseVocalMode => 'mixed',
        audiomuseRadiusSimilarity => 0, audiomuseRadialSpread => 0.35, audiomuseTextQuery => '',
        audiomuseAlchemyTemp => 1.0, audiomuseAlchemySubtractExcluded => 0, audiomuseAlchemySubtractDist => 0.2,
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
    $merged{mixSource}  = _normalizeMixSource($merged{mixSource});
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
        ratingBiasTarget     => [0, 100],
        ratingBiasPct        => [0, 100],
        lastPlayedBiasStrength=> [0, 100],
        playCountBiasStrength=> [0, 100],
        addedBiasStrength    => [0, 100],
        addedWindowValue     => [0, 120],
        albumMinTracks       => [1, 50],
        albumMaxTracks       => [0, 200],
        albumMaxSeedTracks   => [1, 30],
        albumRepeatMaxPct    => [0, 100],
        albumsToAdd          => [1, 5],
        albumHighlightsCount => [1, 12],
        artistTopLimit       => [1, 100],
        hitsSimilarCount     => [0, 100],
        hitsPlaylistLength   => [5, 500],
    );
    for my $numKey (qw(minRating unratedRatioCount unratedRatioInterval trackRepeatDays minDurationSec maxDurationSec minYear maxYear mixSize tracksToAdd style variety rejectSize artistCooldown albumCooldown trackCooldown genreCooldown driftStrength seedJumpInterval genreJourneySteps maxRetries tasteWeight ratingBiasTarget ratingBiasPct lastPlayedBiasStrength playCountBiasStrength addedBiasStrength addedWindowValue albumMinTracks albumMaxTracks albumMaxSeedTracks albumRepeatMaxPct albumsToAdd albumHighlightsCount artistTopLimit)) {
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
    for my $strKey (qw(excludedGenres excludedArtists excludedPathPatterns excludedTitleKeywords excludedTracks fallbackBehavior tasteSource tasteRange tasteLevel popularityMode popularityStrictness popularitySource artistTrackFocus unknownYearMode yearSource libraryViewMode libraryViewId unratedMode journeyMode genreJourney lastPlayedBiasMode playCountBiasMode addedBiasMode addedWindowUnit playbackMode albumLibraryViewMode albumFallbackMode albumHighlightsOrder songVersionPreference)) {
        $merged{$strKey} = defined $merged{$strKey} ? "$merged{$strKey}" : ($base->{$strKey} || '');
    }
    $merged{genreJourney} = substr($merged{genreJourney}, 0, 500) if length($merged{genreJourney}) > 500;
    $merged{tasteLevel} = 'artist' unless $merged{tasteLevel} =~ /^(?:artist|track|both)$/;
    $merged{popularityMode} = 'off' unless $merged{popularityMode} =~ /^(?:off|prefer|only)$/;
    $merged{popularityStrictness} = 'normal' unless $merged{popularityStrictness} =~ /^(?:relaxed|normal|strict)$/;
    $merged{popularitySource} = 'auto' unless $merged{popularitySource} =~ /^(?:auto|deezer|lastfm|listenbrainz|both)$/;
    $merged{artistTrackFocus} = 'off' unless $merged{artistTrackFocus} =~ /^(?:off|artist_hits|deep_cuts)$/;
    $merged{unknownYearMode} = 'allow' unless $merged{unknownYearMode} =~ /^(?:allow|exclude)$/;
    $merged{yearSource} = 'tag_then_musicbrainz' unless $merged{yearSource} =~ /^(?:tag|tag_then_musicbrainz|musicbrainz_first)$/;
    $merged{journeyMode} = 'off' unless $merged{journeyMode} =~ /^(?:off|drift|seed_jump|genre_journey)$/;
    $merged{lastPlayedBiasMode} = 'off' unless $merged{lastPlayedBiasMode} =~ /^(?:off|least_recent|most_recent)$/;
    $merged{playCountBiasMode} = 'off' unless $merged{playCountBiasMode} =~ /^(?:off|lower|higher)$/;
    $merged{addedBiasMode} = 'off' unless $merged{addedBiasMode} =~ /^(?:off|newer|older)$/;
    $merged{addedWindowUnit} = 'years' unless $merged{addedWindowUnit} =~ /^(?:months|years)$/;
    $merged{playbackMode} = 'tracks' unless $merged{playbackMode} =~ /^(?:tracks|albums|album_highlights|artist_highlights)$/;
    $merged{albumLibraryViewMode} = 'all' unless $merged{albumLibraryViewMode} =~ /^(?:all|any)$/;
    $merged{albumFallbackMode} = 'auto_then_genre' unless $merged{albumFallbackMode} =~ /^(?:off|genre|lastfm_then_genre|listenbrainz_then_genre|auto_then_genre)$/;
    $merged{albumHighlightsOrder} = 'album_order' unless $merged{albumHighlightsOrder} =~ /^(?:album_order|score)$/;
    $merged{songVersionPreference} = Plugins::OmniFlow::HitsMix::normalizeSongVersionPreference($merged{songVersionPreference});
    $merged{audiomuseEngine} = Plugins::OmniFlow::MixSource::AudioMuse::_normalizeEngine($merged{audiomuseEngine});
    $merged{audiomuseVocalMode} = Plugins::OmniFlow::MixSource::AudioMuse::_normalizeVocalMode($merged{audiomuseVocalMode});
    $merged{audiomuseRadialSpread} = Plugins::OmniFlow::MixSource::AudioMuse::_normalizeRadialSpread($merged{audiomuseRadialSpread});
    $merged{audiomuseMoodSimilarity} = $merged{audiomuseMoodSimilarity} ? 1 : 0;
    $merged{audiomuseRadiusSimilarity} = $merged{audiomuseRadiusSimilarity} ? 1 : 0;
    $merged{audiomuseTextQuery} = substr(defined $merged{audiomuseTextQuery} ? "$merged{audiomuseTextQuery}" : '', 0, 200);
    $merged{audiomuseAlchemyTemp} = Plugins::OmniFlow::MixSource::AudioMuse::_normalizeAlchemyTemp($merged{audiomuseAlchemyTemp});
    $merged{audiomuseAlchemySubtractExcluded} = $merged{audiomuseAlchemySubtractExcluded} ? 1 : 0;
    $merged{audiomuseAlchemySubtractDist} = Plugins::OmniFlow::MixSource::AudioMuse::_normalizeAlchemySubtractDist($merged{audiomuseAlchemySubtractDist});
    $merged{ezMode}  = $merged{ezMode} ? 1 : 0;
    $merged{ezLevel} = Plugins::OmniFlow::EzMode::clampLevel($merged{ezLevel});
    if ($merged{ezMode}) {
        if (ref $item->{ezBackup} eq 'HASH') {
            my $bak = Plugins::OmniFlow::EzMode::sanitizeBackupHash($item->{ezBackup});
            $merged{ezBackup} = $bak if $bak;
        }
        Plugins::OmniFlow::EzMode::applyPreset(\%merged, $merged{ezLevel});
    }
    else {
        delete $merged{ezBackup};
    }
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
            message           => $msg,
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
    Plugins::OmniFlow::Bias::resetClient($mc->id);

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
            Slim::Control::Request::addDispatch(['omniflow', 'setprofile', '_profileId', '_index', '_quantity'],  [0, 0, 1, \&_cliSetProfile]);
            Slim::Control::Request::addDispatch(['omniflow', 'mixfromhere', '_index', '_quantity'],           [0, 0, 1, \&_cliMixFromHere]);
            Slim::Control::Request::addDispatch(['omniflow', 'live', '_index', '_quantity'],                  [0, 1, 1, \&_cliLive]);
            Slim::Control::Request::addDispatch(['omniflow', 'liveround', '_token', '_index', '_quantity'],    [0, 1, 1, \&_cliLiveRound]);
            Slim::Control::Request::addDispatch(['omniflow', 'trackactions', '_token', '_index', '_quantity'], [0, 1, 1, \&_cliTrackActions]);
            Slim::Control::Request::addDispatch(['omniflow', 'top5', '_token', '_index', '_quantity'],         [0, 1, 1, \&_cliTop5]);
            Slim::Control::Request::addDispatch(['omniflow', 'replace', '_token', '_index', '_quantity'],      [0, 0, 1, \&_cliReplace]);
            Slim::Control::Request::addDispatch(['omniflow', 'replacealbum', '_token', '_index', '_quantity'], [0, 0, 1, \&_cliReplaceAlbum]);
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
            Slim::Menu::TrackInfo->registerInfoProvider(
                omniflowHitsMixMenu => (after => 'omniflowLiveMenu', func => \&_trackInfoHitsMixMenu)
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
    my $biasLbl  = ($client ? eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_SCORE_BIAS') }  : undef) || 'Bias';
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
    push @parts, "$biasLbl $si->{bias}" if $si->{biasActive} && defined $si->{bias};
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

    my $albCands = ($round->{albumMode} && ref $round->{topAlbumCandidates} eq 'ARRAY') ? $round->{topAlbumCandidates} : [];
    my $cands = $round->{topCandidates} || [];
    if (@$albCands) {
        my $albAltsLbl = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_TOP5_ALBUMS') } || 'Top 5 alternative albums';
        my $albIdx = Plugins::OmniFlow::Albums::_findAlbumBlockIndexForTrack($round, $tr->{url} || '');
        push @$itemsRef, {
            text    => $albAltsLbl . ' (' . scalar(@$albCands) . ')',
            actions => {
                go => {
                    player => 0,
                    cmd    => ['omniflow', 'top5', "$round->{seq}_$albIdx"],
                },
            },
        };
    }
    elsif (@$cands) {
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
    my $offActive = $state->{enabled} ? 0 : 1;
    my $offLabel = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_PROFILE_OFF') } || 'Off (disable OmniFlow)';
    push @items, {
        text    => ($offActive ? "\x{2713} " : '') . $offLabel,
        radio   => $offActive,
        actions => {
            go => {
                player => 0,
                cmd    => ['omniflow', 'setprofile', 'off'],
            },
        },
    };

    for my $p (@$profiles) {
        my $isActive = ($state->{enabled} && $state->{activeProfileId} eq $p->{id}) ? 1 : 0;
        my $pName = $p->{name} || $p->{id};
        push @items, {
            text    => ($isActive ? "\x{2713} " : '') . $pName,
            radio   => $isActive,
            actions => {
                go => {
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
    $pid = $request->getParam('profile_id') if !defined $pid || !length $pid;
    my $res = setPlayerProfile({ client => $client, profileId => $pid });
    if (!$res || ($res->{status} || '') ne 'ok') {
        my $errCode = ($res && $res->{error}) ? $res->{error} : 'invalid_profile';
        my $errMsg = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_TEST_ERROR') } || "Error: $errCode";
        $request->addResult('status', 'error');
        $request->addResult('error', $errCode);
        $request->addResult('message', $errMsg);
        _emitPagedItemLoop($request, [{ text => $errMsg, type => 'textarea' }]);
        $request->setStatusBadParams();
        return;
    }
    my $okMsg = ($res && length($res->{message} || ''))
        ? $res->{message}
        : ($res->{enabled}
            ? ((eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_PROFILE_SWITCHED') } || 'Active profile switched to') . ' ' . ($res->{activeProfileName} || $res->{activeProfileId} || ''))
            : (eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_PROFILE_DISABLED_OK') } || 'OmniFlow disabled.'));
    $request->addResult('status', 'ok');
    $request->addResult('profileId', $res->{activeProfileId});
    $request->addResult('profileName', $res->{activeProfileName});
    $request->addResult('provider', $res->{provider});
    $request->addResult('message', $okMsg);
    _emitPagedItemLoop($request, [{ text => $okMsg, type => 'textarea' }]);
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
    my $albCands = ($round->{albumMode} && ref $round->{topAlbumCandidates} eq 'ARRAY') ? $round->{topAlbumCandidates} : [];
    my $cands = $round->{topCandidates} || [];
    if (@$albCands && $round->{selectedAlbums} && @{$round->{selectedAlbums}}) {
        my $top5AlbTitle = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_TOP5_ALBUMS_TITLE') } || 'Top 5 alternative albums';
        push @items, {
            text    => $top5AlbTitle . ' (' . scalar(@$albCands) . ')',
            actions => {
                go => {
                    player => 0,
                    cmd    => ['omniflow', 'top5', "$round->{seq}"],
                },
            },
        };
    }
    elsif (@$cands && @$sel) {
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
    my $albCands = ($round->{albumMode} && ref $round->{topAlbumCandidates} eq 'ARRAY') ? $round->{topAlbumCandidates} : [];
    my $selAlbums = ($round->{albumMode} && ref $round->{selectedAlbums} eq 'ARRAY') ? $round->{selectedAlbums} : [];
    my $cands = $round->{topCandidates} || [];
    my $noAltsLbl = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_MENU_NO_ALTS') } || 'No alternative candidates recorded.';

    if (@$albCands && @$selAlbums) {
        my $items = Plugins::OmniFlow::Albums::_buildAlbumTop5Items($client, $round, $rawIdx);
        $items = [{ text => $noAltsLbl, type => 'textarea' }] unless $items && @$items;
        _emitPagedItemLoop($request, $items);
        return;
    }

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

sub _cliReplaceAlbum {
    my $request = shift;
    my $client = $request->client();
    if (!$client) {
        _emitNoPlayerResponse($request);
        return;
    }
    my $token = $request->can('getParam') ? ($request->getParam('_token') || '') : '';
    my ($reqSeq, $reqAlbIdx, $reqAlbKey, $reqUrl) = ('', '0', '', '');
    my $wantTok = '';
    my $round;
    if (defined $token && "$token" =~ /^(\d+)_(\d+)_([0-9a-fA-F]{8})$/) {
        ($reqSeq, $reqAlbIdx) = ($1, $2);
        $wantTok = lc($3);
        $round = _findRoundBySeq($client, $reqSeq);
        if ($round && ref $round->{topAlbumCandidates} eq 'ARRAY') {
            for my $cand (@{$round->{topAlbumCandidates}}) {
                if (_shortUrlToken($cand->{url} || $cand->{albumKey} || '') eq $wantTok) {
                    $reqAlbKey = $cand->{albumKey} || '';
                    $reqUrl    = $cand->{url} || '';
                    last;
                }
            }
        }
        if (!length($reqAlbKey) && !length($reqUrl) && $round && ref $round->{selectedAlbums} eq 'ARRAY') {
            for my $selAlb (@{$round->{selectedAlbums}}) {
                next unless ref $selAlb eq 'HASH';
                my $firstUrl = ($selAlb->{tracks} && $selAlb->{tracks}[0]) ? ($selAlb->{tracks}[0]{url} || '') : '';
                if (_shortUrlToken($firstUrl || $selAlb->{albumKey} || '') eq $wantTok) {
                    my $okMsg = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_ALBUM_REPLACED_OK') } || 'Replaced album in active playlist.';
                    _showBrieflySafe($client, 'OmniFlow', $okMsg);
                    $request->addResult('status', 'ok');
                    $request->addResult('replaced', 1);
                    $request->addResult('replacedAlbum', 1);
                    $request->addResult('alreadyReplaced', 1);
                    _emitPagedItemLoop($request, [{ text => $okMsg, type => 'textarea' }]);
                    return;
                }
            }
        }
    }
    else {
        $reqSeq    = defined $request->getParam('seq')                 ? $request->getParam('seq')                 : '';
        $reqAlbIdx = defined $request->getParam('album_index')         ? $request->getParam('album_index')         : '0';
        $reqAlbKey = defined $request->getParam('candidate_album_key') ? $request->getParam('candidate_album_key') : '';
        $reqUrl    = defined $request->getParam('candidate_url')       ? $request->getParam('candidate_url')       : '';
    }
    my $res = replaceLiveDstmAlbum({
        player            => $client->id,
        seq               => $reqSeq,
        albumIndex        => $reqAlbIdx,
        candidateAlbumKey => $reqAlbKey,
        candidateUrl      => $reqUrl,
    });
    if (!$res || ($res->{status} || '') ne 'ok') {
        my $err = ($res && $res->{error}) ? $res->{error} : 'replace_failed';
        my $msgKey = $err eq 'shuffle_enabled'
            ? 'PLUGIN_OMNIFLOW_LIVE_SHUFFLE_ENABLED'
            : ($err eq 'not_in_playlist' ? 'PLUGIN_OMNIFLOW_LIVE_ALBUM_NOT_IN_PLAYLIST' : 'PLUGIN_OMNIFLOW_TEST_ERROR');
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
    my $okMsg = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_ALBUM_REPLACED_OK') } || 'Replaced album in active playlist.';
    _showBrieflySafe($client, 'OmniFlow', $okMsg);
    $request->addResult('status', 'ok');
    $request->addResult('replaced', 1);
    $request->addResult('replacedAlbum', 1);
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
                    my $albCands = ($mRound->{albumMode} && ref $mRound->{topAlbumCandidates} eq 'ARRAY') ? $mRound->{topAlbumCandidates} : [];
                    my $cands = $mRound->{topCandidates} || [];
                    if (@$albCands) {
                        my $albAltsLbl = eval { Slim::Utils::Strings::cstring($c, 'PLUGIN_OMNIFLOW_MENU_TOP5_ALBUMS') } || 'Top 5 alternative albums';
                        my $trWord = eval { Slim::Utils::Strings::cstring($c, 'PLUGIN_OMNIFLOW_LIVE_ALBUM_TRACKS_LABEL') } || 'tracks';
                        my $mAlbIdx = Plugins::OmniFlow::Albums::_findAlbumBlockIndexForTrack($mRound, $trackUrl);
                        my @altItems;
                        for my $ci (0 .. $#$albCands) {
                            my $cand = $albCands->[$ci];
                            my $cCnt = $cand->{trackCount} || scalar(@{$cand->{tracks} || []});
                            my $cName = ($cand->{artist} ? $cand->{artist} . ' - ' : '') . ($cand->{title} || 'Album') . " ($cCnt $trWord)";
                            push @altItems, {
                                type => 'link',
                                name => ($ci + 1) . '. ' . $cName . _formatNativeScoreSuffix($cand->{scoreInfo}, $c),
                                url  => sub {
                                    my ($ic, $icb) = @_;
                                    my $res = replaceLiveDstmAlbum({ player => ($ic || $c)->id, seq => $mRound->{seq}, albumIndex => $mAlbIdx, candidateAlbumKey => ($cand->{albumKey} || ''), candidateUrl => ($cand->{url} || '') });
                                    my $msg;
                                    if ($res && ($res->{status} || '') eq 'ok') {
                                        $msg = eval { Slim::Utils::Strings::cstring($ic || $c, 'PLUGIN_OMNIFLOW_LIVE_ALBUM_REPLACED_OK') } || 'Replaced album.';
                                    }
                                    else {
                                        my $err = ($res && $res->{error}) ? $res->{error} : 'replace_failed';
                                        my $mKey = $err eq 'shuffle_enabled'
                                            ? 'PLUGIN_OMNIFLOW_LIVE_SHUFFLE_ENABLED'
                                            : ($err eq 'not_in_playlist' ? 'PLUGIN_OMNIFLOW_LIVE_ALBUM_NOT_IN_PLAYLIST' : 'PLUGIN_OMNIFLOW_TEST_ERROR');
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
                            name => $albAltsLbl . ' (' . scalar(@$albCands) . ')',
                            url  => sub {
                                my ($ic, $icb) = @_;
                                my $out = { type => 'opml', title => $albAltsLbl, items => \@altItems };
                                $icb->($out) if $icb && ref $icb eq 'CODE';
                                return $out;
                            },
                        };
                    }
                    elsif (@$cands) {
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

        # Trigger background taste and popularity cache refresh without blocking DSTM
        _refreshTasteCacheIfNeeded($profile);
        if (($profile->{popularityMode} || 'off') ne 'off' || ($profile->{playbackMode} || 'tracks') eq 'album_highlights' || ($profile->{playbackMode} || 'tracks') eq 'artist_highlights') {
            _refreshPopularityCacheIfNeeded($profile);
        }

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
        my $explorationSwitchedSeed = 0;

        # Detect played album context on the actual player queue BEFORE exploration injects jump seeds.
        my ($isAlbumMode, $albumSeedMode, $seedAlbumKey, $effSeeds, $computedMaxRetries) =
            Plugins::OmniFlow::Albums::_prepareAlbumContext($seedTracks, $profile);
        my $isArtistHighlightsMode = (($profile->{playbackMode} || 'tracks') eq 'artist_highlights') ? 1 : 0;
        my $isHitsMixMode = ((_normalizeMixSource($profile->{mixSource})) eq 'hits_mix') ? 1 : 0;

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
                        $explorationSwitchedSeed = 1;
                        if ($isAlbumMode) {
                            $seedTracks = [ $resolvedSeeds->[0] ];
                        }
                        else {
                            my %chosenUrls = map { $_->url => 1 } @$resolvedSeeds;
                            $seedTracks = [ @$resolvedSeeds, grep { !$chosenUrls{$_->url} } @$seedTracks ];
                        }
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
                    $explorationSwitchedSeed = 1;
                    $seedTracks = $isAlbumMode
                        ? [ $jumpSeed ]
                        : [ $jumpSeed, grep { $_->url ne $jumpSeed->url } @$seedTracks ];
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

        ($isAlbumMode, $albumSeedMode, $seedAlbumKey, $effSeeds, $computedMaxRetries) =
            Plugins::OmniFlow::Albums::_resolvePostExplorationAlbumContext(
                $seedTracks, $profile, $explorationSwitchedSeed,
                $isAlbumMode, $albumSeedMode, $seedAlbumKey, $effSeeds, $computedMaxRetries
            );
        if ($isAlbumMode && $effSeeds && @$effSeeds) {
            $seedTracks = $effSeeds;
            %seedUrlSet = map { $_->url => 1 } @$seedTracks;
        }

        my $state = {
            client               => $client,
            cb                   => $safeCb,
            finalized            => 0,
            profile              => $profile,
            libraryId            => $activeLibraryId,
            libraryViewSize      => $viewSize,
            seeds                => $seedTracks,
            extraViewSeeds       => \@extraViewSeeds,
            seedUrlSet           => \%seedUrlSet,
            attempt              => 0,
            maxRetries           => $computedMaxRetries,
            wanted               => $wanted,
            unratedSlots         => $unratedSlots,
            albumRoundIndex      => ($clientAlbumRoundCount{$cid} || 0),
            journeyTarget        => $journeyTarget,
            explorationNote      => $explorationNote,
            isSeedOverride       => $overrideUsed,
            albumMode            => $isAlbumMode,
            artistHighlightsMode => $isArtistHighlightsMode,
            albumSeedMode        => $albumSeedMode,
            seedAlbumKey         => $seedAlbumKey,
            albumVotes           => {},
            artistVotes          => {},
            selected                   => [],
            fallbackJourneyRated       => [],
            deferredArtistFocusRated   => [],
            deferredArtistFocusUnrated => [],
            fallbackUnrated            => [],
            seenUrls             => {},
            triedSeeds           => {},
            latin1Retried        => {},
            tasteHits            => 0,
            tasteChecked         => 0,
            tasteCached          => 0,
            elapsedMs            => 0,
            skipStats            => _newSkipStats(),
        };

        $log->info(sprintf(
            'Starting DSTM mix (profile="%s", source=%s, mode=%s, libraryView="%s"%s%s%s) for client %s',
            ($profile->{name} || $profile->{id} || 'default'),
            ($profile->{mixSource} || 'musicip'),
            ($isAlbumMode ? "albums:$albumSeedMode" : ($isArtistHighlightsMode ? 'artist_highlights' : 'tracks')),
            ($activeLibraryId || 'all'),
            (length $activeLibraryId ? ", libraryViewSize=$viewSize" : ''),
            ($isAlbumMode ? sprintf(', seedTracks=%d', scalar(@$seedTracks)) : ''),
            (length $explorationNote ? ", $explorationNote" : ''),
            $cid
        ));

        # Seed URLs must never be immediately re-added
        $state->{seenUrls}->{$_->url} = 1 for @$seedTracks;
        if ($isHitsMixMode) { $state->{cooldownSnap} = _buildCooldownSnapshot($client, [], $seedTracks); _finalizeHitsMixSelection($state); return 1; }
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
        return eval { Slim::Schema->objectForUrl({ url => $item, checkMTime => 0 }) };
    }
    if (ref $item eq 'HASH') {
        if ($item->{url}) {
            return eval { Slim::Schema->objectForUrl({ url => $item->{url}, checkMTime => 0 }) };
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

    if (!$state->{albumMode} && !$state->{artistHighlightsMode} && scalar @{$state->{selected}} >= $state->{wanted}) {
        _finalizeSelection($state);
        return;
    }

    if ($state->{attempt} >= $state->{maxRetries}) {
        _finalizeSelection($state);
        return;
    }

    my $profile = $state->{profile} || _buildLegacyProfile();
    my $source  = _normalizeMixSource($profile->{mixSource});
    return _fetchBlissMix($state) if $source eq 'bliss';
    return _fetchAudioMuseMix($state) if $source eq 'audiomuse';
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
    my $seedCount   = scalar @seedPool;
    my $rotateSeeds = ($state->{albumMode} && ($state->{albumSeedMode} || '') eq 'album')
        || $fallback eq 'retry_next_seed';
    my $seedIdx = 0;
    if ($rotateSeeds && $seedCount > 1) {
        if ($state->{albumMode} && ($state->{albumSeedMode} || '') eq 'album' && ($state->{maxRetries} || 1) > 1 && $state->{maxRetries} < $seedCount) {
            $seedIdx = int(($state->{attempt} * ($seedCount - 1)) / ($state->{maxRetries} - 1) + 0.5);
            $seedIdx = $seedCount - 1 if $seedIdx >= $seedCount;
        }
        else {
            $seedIdx = $state->{attempt} % $seedCount;
        }
    }
    return $seedPool[$seedIdx];
}

sub _getAudioMediaDirs { return Plugins::OmniFlow::MixSource::Bliss::_getAudioMediaDirs(@_); }
sub _trackToBlissPath { return Plugins::OmniFlow::MixSource::Bliss::_trackToBlissPath(@_); }
sub _blissPathToTrack { return Plugins::OmniFlow::MixSource::Bliss::_blissPathToTrack(@_); }
sub _fetchBlissMix { return Plugins::OmniFlow::MixSource::Bliss::_fetchBlissMix(@_); }
sub _handleBlissHttpResponse { return Plugins::OmniFlow::MixSource::Bliss::_handleBlissHttpResponse(@_); }
sub _findBlissDbPath { return Plugins::OmniFlow::MixSource::Bliss::_findBlissDbPath(@_); }
sub _diagnoseBlissDb { return Plugins::OmniFlow::MixSource::Bliss::_diagnoseBlissDb(@_); }
sub _fetchBlissViaDstmPlugin { return Plugins::OmniFlow::MixSource::Bliss::_fetchBlissViaDstmPlugin(@_); }
sub _fetchBlissMixerCli { return Plugins::OmniFlow::MixSource::Bliss::_fetchBlissMixerCli(@_); }

sub _fetchMusicIpMix { return Plugins::OmniFlow::MixSource::MusicIP::_fetchMusicIpMix(@_); }
sub _encodeSongPath { return Plugins::OmniFlow::MixSource::MusicIP::_encodeSongPath(@_); }
sub _buildMusicIpMixUrl { return Plugins::OmniFlow::MixSource::MusicIP::_buildMusicIpMixUrl(@_); }
sub _handleMusicIpResponse { return Plugins::OmniFlow::MixSource::MusicIP::_handleMusicIpResponse(@_); }
sub _normalizeMixSource { my $s = lc(shift // ''); return ($s eq 'bliss' || $s eq 'audiomuse' || $s eq 'hits_mix') ? $s : 'musicip'; }
sub _mixSourceLabel { my $s = _normalizeMixSource(shift); return $s eq 'bliss' ? 'Bliss Mixer' : $s eq 'audiomuse' ? 'AudioMuse-AI' : $s eq 'hits_mix' ? 'Hits Mix' : 'MusicIP'; }
sub _fetchAudioMuseMix { return Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseMix(@_); }
sub _handleWebAudioMuseTest { return Plugins::OmniFlow::MixSource::AudioMuse::_handleWebAudioMuseTest(@_); }

# Resolve many URLs in batches of 250. objectForUrl() defaults to checkMTime => 1,
# which validates every file on disk and can cost hundreds of ms per track on slow storage.
sub _batchFetchTracksByUrl {
    my ($urlsRef) = @_;
    my %byUrl;
    my %seen;
    my @urls;
    for my $u (@{ $urlsRef || [] }) {
        next unless defined $u && !ref $u && length $u;
        next if $seen{$u}++;
        push @urls, $u;
    }
    while (my @slice = splice(@urls, 0, 250)) {
        eval {
            for my $track (Slim::Schema->rs('Track')->search({ url => { -in => \@slice } })->all) {
                $byUrl{ $track->url } = $track;
            }
        };
        $log->debug("Batch track lookup failed: $@") if $@;
    }
    return \%byUrl;
}

# Single lookup skipping on-disk checkMTime validation. Falls back to
# objectForUrl(checkMTime => 0) for URL canonicalization, lastTrack cache, and remote/db URLs.
sub _findTrackByUrl {
    my ($url) = @_;
    return undef unless defined $url && !ref $url && length $url;
    my $track = eval { Slim::Schema->rs('Track')->single({ url => $url }) };
    return $track || eval { Slim::Schema->objectForUrl({ url => $url, checkMTime => 0 }) };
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

    my $artistFocus    = $profile->{artistTrackFocus} || 'off';
    my $artistFocusOn  = ($artistFocus eq 'artist_hits' || $artistFocus eq 'deep_cuts') ? 1 : 0;
    my $artistTopLimit = defined $profile->{artistTopLimit} ? int($profile->{artistTopLimit}) : 5;
    $artistTopLimit = 1   if $artistTopLimit < 1;
    $artistTopLimit = 100 if $artistTopLimit > 100;
    my ($focusLbQueued, $focusDzQueued, $focusLfmQueued) = (0, 0, 0);
    my ($focusChecked, $focusHits, $focusOutside, $focusUnknown, $focusPending, $focusQueued) = (0, 0, 0, 0, 0, 0);
    my %focusQueuedArtist;
    my %rankConsCache;
    my %evalArtistRankByUrl;
    my (@deferredFocusRated, @deferredFocusUnrated);

    $state->{rejectedSamples} ||= [];
    $state->{_rejectedSeen}   ||= {};
    $state->{scoreByUrl}      ||= {};
    $state->{roundRunnerUps}  ||= [];

    $candidatesRef ||= [];
    my @urlsForBatch = map { $_->{url} } grep { $_ && $_->{url} } @$candidatesRef;
    my $metaMap      = _batchFetchPersistentMeta(\@urlsForBatch);
    my $tracksByUrl  = _batchFetchTracksByUrl([ map { $_->{url} } grep { $_ && $_->{url} && !$_->{track} } @$candidatesRef ]);
    my @eligibleRated;
    my @eligibleUnrated;

    my @resolvedTracks;
    for my $cand (@$candidatesRef) {
        my $lmsPath = $cand->{lmsPath};
        my $url     = $cand->{url};
        my $track   = $cand->{track} || $tracksByUrl->{$url} || eval { Slim::Schema->objectForUrl({ url => $url, checkMTime => 0 }) };
        if (!$track) {
            $st->{notInDb}++;
            $log->debug("Skip (not in LMS DB): $lmsPath");
            next;
        }
        push @resolvedTracks, { track => $track, lmsPath => $lmsPath, url => $url };
    }

    if ($state->{albumMode}) {
        Plugins::OmniFlow::Albums::_collectAlbumVotes($state, \@resolvedTracks, $seedTrack);
        $state->{elapsedMs} += int(tv_interval($t0) * 1000);
        _fetchNextMixBatch($state);
        return;
    }
    if ($state->{artistHighlightsMode}) {
        my $votedArtists = Plugins::OmniFlow::Albums::_collectArtistHighlightVotes($state, \@resolvedTracks);
        $state->{elapsedMs} += int(tv_interval($t0) * 1000);
        if ($votedArtists >= 5 || $state->{attempt} >= $state->{maxRetries}) {
            _finalizeSelection($state);
        }
        else {
            _fetchNextMixBatch($state);
        }
        return;
    }

    my $viewSet;
    if (length $libraryId && @resolvedTracks) {
        my @trackIds = map { $_->{track}->can('id') ? $_->{track}->id : () } @resolvedTracks;
        $viewSet = _batchFetchLibraryViewTrackIds($libraryId, \@trackIds);
    }

    @resolvedTracks = @{ Plugins::OmniFlow::HitsMix::sortResolvedByVersionPref(\@resolvedTracks, $profile) } if ($profile->{songVersionPreference} || 'none') ne 'none';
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

        if ($isUnratedTrack && $unratedMode eq 'exclude') {
            $st->{unrated}++;
            _pushRejectedSample($state, $track, 'unrated', '');
            $log->debug('Skip (unrated): ' . $track->title);
            next;
        }

        my $deferFocus = 0;
        my $deferTier  = 0;
        if ($artistFocusOn) {
            $focusChecked++;
            my $rankInfo = _getArtistTrackRank($track, $profile, $state->{dryRun}, \%rankConsCache);
            $evalArtistRankByUrl{$url} = $rankInfo if defined $url && length $url;
            if (!$state->{dryRun} && $rankInfo->{pending}) {
                my $artName = $track->can('artistName') ? ($track->artistName || '') : '';
                my $artKey  = _normalizeArtistKey($artName);
                if (length($artKey) && !$focusQueuedArtist{$artKey}) {
                    $focusQueuedArtist{$artKey} = 1;
                    my $qCount = 0;
                    if ($rankInfo->{needLb} && $focusLbQueued < 14) {
                        my $q = _queueListenBrainzArtistTopFetch($artName);
                        $focusLbQueued += $q;
                        $qCount += $q;
                    }
                    if ($rankInfo->{needDz} && $focusDzQueued < 14) {
                        my $q = _queueDeezerArtistTopFetch($artName);
                        $focusDzQueued += $q;
                        $qCount += $q;
                    }
                    if ($rankInfo->{needLfm} && $focusLfmQueued < 10) {
                        my $q = _queueLastFmArtistPopularityFetch($artName);
                        $focusLfmQueued += $q;
                        $qCount += $q;
                    }
                    $focusQueued += $qCount;
                }
            }
            if ($artistFocus eq 'artist_hits') {
                if ($rankInfo->{artistKnown} && $rankInfo->{inTopN}) {
                    $focusHits++;
                }
                elsif (!$rankInfo->{artistKnown} && $rankInfo->{pending}) {
                    # Defer cold-cache / warming artists behind verified Top-N hits & similar artists
                    $focusPending++;
                    $deferFocus = 1;
                    $deferTier  = 1;
                    $st->{artistFocus} = ($st->{artistFocus} || 0) + 1;
                    _pushRejectedSample($state, $track, 'artistFocus', 'cache warming');
                }
                elsif (!$rankInfo->{artistKnown}) {
                    # Small / unknown artist absent from cached sources -> Tier 2 safe fallback
                    $focusUnknown++;
                    $deferFocus = 1;
                    $deferTier  = 2;
                    $st->{artistFocus} = ($st->{artistFocus} || 0) + 1;
                    _pushRejectedSample($state, $track, 'artistFocus', 'artist unknown');
                }
                else {
                    # Known artist, track outside Top-N -> Tier 3 safe fallback (closest rank first)
                    $focusOutside++;
                    $deferFocus = 1;
                    $deferTier  = 3;
                    $st->{artistFocus} = ($st->{artistFocus} || 0) + 1;
                    my $rDetail = defined($rankInfo->{rank}) ? ('#' . int($rankInfo->{rank}) . ' > #' . $artistTopLimit) : ('> #' . $artistTopLimit);
                    _pushRejectedSample($state, $track, 'artistFocus', $rDetail);
                }
            }
            elsif ($artistFocus eq 'deep_cuts') {
                if ($rankInfo->{artistKnown} && $rankInfo->{inTopN}) {
                    $focusHits++;
                    $deferFocus = 1;
                    $deferTier  = 2;
                    $st->{artistFocus} = ($st->{artistFocus} || 0) + 1;
                    _pushRejectedSample($state, $track, 'artistFocus', '#' . int($rankInfo->{rank}) . ' <= #' . $artistTopLimit);
                }
                elsif (!$rankInfo->{artistKnown} && $rankInfo->{pending}) {
                    # Defer cold-cache / warming artists behind confirmed deep cuts / small artists
                    $focusPending++;
                    $deferFocus = 1;
                    $deferTier  = 1;
                    $st->{artistFocus} = ($st->{artistFocus} || 0) + 1;
                    _pushRejectedSample($state, $track, 'artistFocus', 'cache warming');
                }
                elsif ($rankInfo->{artistKnown}) {
                    $focusOutside++;
                }
                else {
                    $focusUnknown++;
                }
            }
        }

        if ($deferFocus) {
            my $pcVal = _getTrackPlayCount($track, $metaMap);
            my $rInfo = (defined($url) && length($url)) ? $evalArtistRankByUrl{$url} : undef;
            my $entry = {
                track             => $track,
                url               => ($url || ''),
                isUnrated         => $isUnratedTrack,
                rating            => $rating,
                deferTier         => $deferTier,
                artistRank        => ($rInfo && defined $rInfo->{rank}) ? int($rInfo->{rank}) : undef,
                artistFocus       => $artistFocus,
                artistFocusSource => ($rInfo ? ($rInfo->{source} || '') : ''),
                playCount         => defined($pcVal) ? int($pcVal) : 0,
            };
            if ($isUnratedTrack && $unratedMode eq 'ratio') {
                push @deferredFocusUnrated, $entry;
            }
            else {
                push @deferredFocusRated, $entry;
            }
            next;
        }

        if ($isUnratedTrack) {
            if ($unratedMode eq 'ratio') {
                push @eligibleUnrated, $track;
            }
            else {
                push @eligibleRated, $track;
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

    if ($artistFocusOn) {
        $log->info(sprintf(
            'Artist Focus summary: mode=%s, topN=%d, source=%s, checked=%d, hits=%d, outside=%d, unknown=%d, pending=%d, queued=%d',
            $artistFocus,
            $artistTopLimit,
            ($profile->{popularitySource} || 'auto'),
            $focusChecked,
            $focusHits,
            $focusOutside,
            $focusUnknown,
            $focusPending,
            $focusQueued
        ));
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
    my %evalRatingByUrl;
    my $biasNow = time();
    my $metaBiasActive = Plugins::OmniFlow::Bias::_isMetadataBiasActive($profile);
    my $ratingBiasActive = Plugins::OmniFlow::Bias::_isRatingBiasActive($profile);
    my $biasScoredCount = 0;
    my $biasScoreSum = 0;
    my $biasBlendPct = 0;
    my $ratingBiasPrio = 0;
    my $ratingBiasHighLog = 0;
    my $ratingBiasTotalLog = 0;
    if ($ratingBiasActive) {
        for my $rt (@eligibleRated) {
            next unless $rt && $rt->can('url');
            my $ru = $rt->url;
            $evalRatingByUrl{$ru} = _getTrackRating($rt, $metaMap) if defined $ru && length $ru;
        }
    }
    my $useHybridSort = (($tasteSource ne 'off' && $tasteWeight > 0) || $popMode eq 'prefer' || $metaBiasActive) ? 1 : 0;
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
            my $tasteActiveFlag = 0;
            if ($tasteSource ne 'off' && $tasteWeight > 0) {
                $tasteActiveFlag = 1;
                my $td = _getTasteScoreDetails($t, $profile);
                $tasteVal   = $td->{score} || 0;
                $tasteBasis = $td->{basis} || 'artist';
                $attemptTasteChecked++;
                $attemptTasteHits++ if $tasteVal > 0;
                $base = ((1 - $w) * $acoustic) + ($w * $tasteVal);
            }
            my $popVal = (length($u) && exists $evalPopByUrl{$u}) ? $evalPopByUrl{$u} : 0;
            my $popActiveFlag = ($popMode eq 'prefer') ? 1 : 0;
            my $hybrid = $base;
            if ($popMode eq 'prefer') {
                $popVal = (length($u) && exists $evalPopByUrl{$u})
                    ? $evalPopByUrl{$u}
                    : (_getTrackPopularityScore($t, $profile)->{score} || 0);
                $hybrid = (0.7 * $base) + (0.3 * $popVal);
            }
            my $biasVal = 0;
            my $biasActiveFlag = 0;
            my ($biasLp, $biasPc, $biasAdd);
            if ($metaBiasActive) {
                my $tMeta = {
                    lastPlayed => _getTrackLastPlayed($t, $metaMap),
                    playCount  => _getTrackPlayCount($t, $metaMap),
                    added      => _getTrackAdded($t, $metaMap),
                };
                my $bi = Plugins::OmniFlow::Bias::_computeTrackBiasScore($tMeta, $profile, $biasNow);
                if ($bi && $bi->{active}) {
                    $biasActiveFlag = 1;
                    $biasVal = int($bi->{score} || 0);
                    $biasLp  = $bi->{lpScore};
                    $biasPc  = $bi->{pcScore};
                    $biasAdd = $bi->{addScore};
                    my $bw = $bi->{blendWeight} || 0;
                    $biasScoredCount++;
                    $biasScoreSum += $biasVal;
                    $biasBlendPct = int($bw * 100 + 0.5);
                    $hybrid = ((1 - $bw) * $hybrid) + ($bw * $biasVal);
                }
            }
            if (length $u) {
                my $rInfo = $evalArtistRankByUrl{$u};
                $evalScoreByUrl{$u} = {
                    acoustic          => int($acoustic),
                    taste             => int($tasteVal),
                    tasteBasis        => $tasteBasis,
                    tasteActive       => $tasteActiveFlag,
                    pop               => int($popVal),
                    popActive         => $popActiveFlag,
                    bias              => int($biasVal),
                    biasActive        => $biasActiveFlag,
                    biasLp            => $biasLp,
                    biasPc            => $biasPc,
                    biasAdd           => $biasAdd,
                    artistRank        => ($rInfo && defined $rInfo->{rank}) ? int($rInfo->{rank}) : undef,
                    artistFocus       => ($artistFocusOn ? $artistFocus : 'off'),
                    artistFocusSource => ($rInfo ? ($rInfo->{source} || '') : ''),
                    total             => int($hybrid + 0.5),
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

    # Compute rating bias summary before exploration; actual quota reorder runs after Drift/Journey.
    if ($ratingBiasActive) {
        my $rbCounters = $state->{dryRun}
            ? ($state->{ratingBiasCounters} ||= { ratedTotal => 0, ratedHigh => 0 })
            : Plugins::OmniFlow::Bias::_getClientCounters(($client && $client->can('id') ? $client->id : ''), ($profile->{id} || ''));
        $ratingBiasHighLog  = int($rbCounters->{ratedHigh} || 0);
        $ratingBiasTotalLog = int($rbCounters->{ratedTotal} || 0);
        $ratingBiasPrio = Plugins::OmniFlow::Bias::_shouldPrioritizeRatingBias($rbCounters, $profile) ? 1 : 0;
    }
    if ($ratingBiasActive || $metaBiasActive) {
        my @bParts;
        if ($ratingBiasActive) {
            push @bParts, sprintf(
                'rating=%d%%>=%d (%d/%d, prio=%d)',
                int($profile->{ratingBiasPct} || 0),
                int($profile->{ratingBiasTarget} || 0),
                $ratingBiasHighLog,
                $ratingBiasTotalLog,
                $ratingBiasPrio
            );
        }
        if ($metaBiasActive) {
            my $lpM = $profile->{lastPlayedBiasMode} || 'off';
            my $lpS = int($profile->{lastPlayedBiasStrength} || 0);
            push @bParts, sprintf('lp=%s(%d%%)', $lpM, $lpS) if $lpM ne 'off' && $lpS > 0;
            my $pcM = $profile->{playCountBiasMode} || 'off';
            my $pcS = int($profile->{playCountBiasStrength} || 0);
            push @bParts, sprintf('pc=%s(%d%%)', $pcM, $pcS) if $pcM ne 'off' && $pcS > 0;
            my $adM = $profile->{addedBiasMode} || 'off';
            my $adS = int($profile->{addedBiasStrength} || 0);
            if ($adM ne 'off' && $adS > 0) {
                my $awV = int($profile->{addedWindowValue} || 0);
                my $awU = ($profile->{addedWindowUnit} || 'years') eq 'months' ? 'm' : 'y';
                push @bParts, sprintf('added=%s(%d%%, win=%s)', $adM, $adS, ($awV > 0 ? ($awV . $awU) : 'all'));
            }
            my $avgBias = $biasScoredCount > 0 ? int(($biasScoreSum / $biasScoredCount) + 0.5) : 0;
            push @bParts, sprintf('scored=%d, avg=%d, blend=%d%%', $biasScoredCount, $avgBias, $biasBlendPct);
        }
        $log->info('Bias summary: ' . join(', ', @bParts));
    }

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

    # Rating quota runs LAST so Drift and Genre Journey ordering cannot undo it.
    if ($ratingBiasActive) {
        my $rbCounters = $state->{dryRun}
            ? ($state->{ratingBiasCounters} ||= { ratedTotal => 0, ratedHigh => 0 })
            : Plugins::OmniFlow::Bias::_getClientCounters(($client && $client->can('id') ? $client->id : ''), ($profile->{id} || ''));
        my @quota = (\%evalRatingByUrl, int($profile->{ratingBiasTarget} || 0), $rbCounters, int($profile->{ratingBiasPct} || 0));
        if (@journeyMatchRated || @journeyRestRated) {
            Plugins::OmniFlow::Bias::_reorderByRatingBias(\@journeyMatchRated, @quota);
            Plugins::OmniFlow::Bias::_reorderByRatingBias(\@journeyRestRated, @quota);
            @eligibleRated = (@journeyMatchRated, @journeyRestRated);
        }
        else {
            Plugins::OmniFlow::Bias::_reorderByRatingBias(\@eligibleRated, @quota);
        }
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
        last if ($state->{unratedSlots} || 0) <= 0;
        if (my $cd = _violatesCooldown($client, $track, $state->{selected}, $profile, $cooldownSnap, 0)) {
            my $cdReason = $cd == 3 ? 'genreCooldown' : ($cd == 2 ? 'songVersion' : 'cooldown');
            $st->{$cdReason} = ($st->{$cdReason} || 0) + 1;
            _pushRejectedSample($state, $track, $cdReason, '');
            next;
        }

        my $uGenre = join(', ', _getTrackGenreNames($track));
        my $u = $track->url;
        my $uSi = $evalScoreByUrl{$u} ? { %{$evalScoreByUrl{$u}} } : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, total => 50 };
        my $uBiasLog = '';
        if ($uSi->{biasActive}) {
            my @sub;
            push @sub, 'lp=' . int($uSi->{biasLp}) if defined $uSi->{biasLp};
            push @sub, 'pc=' . int($uSi->{biasPc}) if defined $uSi->{biasPc};
            push @sub, 'add=' . int($uSi->{biasAdd}) if defined $uSi->{biasAdd};
            $uBiasLog = sprintf(', bias=%d%s', int($uSi->{bias} || 0), (@sub ? ' [' . join('/', @sub) . ']' : ''));
        }
        my $uFocusLog = '';
        if ($artistFocusOn) {
            my $uRankLog = defined($uSi->{artistRank}) ? ('#' . int($uSi->{artistRank})) : 'unranked';
            my $uSrcLog  = length($uSi->{artistFocusSource} || '') ? ('/' . $uSi->{artistFocusSource}) : '';
            $uFocusLog = sprintf(', focus=%s:%s%s', $artistFocus, $uRankLog, $uSrcLog);
        }
        $log->info(sprintf(
            'Accepted unrated ratio track "%s" by %s (genre=%s%s%s)',
            ($track->title || $track->url),
            ($track->artistName || 'Unknown'),
            (length $uGenre ? $uGenre : 'none'),
            $uBiasLog,
            $uFocusLog
        ));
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
        my $u = $track->url;
        my $si = $evalScoreByUrl{$u} ? { %{$evalScoreByUrl{$u}} } : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, total => 50 };
        my $rBiasLog = '';
        if ($si->{biasActive}) {
            my @sub;
            push @sub, 'lp=' . int($si->{biasLp}) if defined $si->{biasLp};
            push @sub, 'pc=' . int($si->{biasPc}) if defined $si->{biasPc};
            push @sub, 'add=' . int($si->{biasAdd}) if defined $si->{biasAdd};
            $rBiasLog = sprintf(', bias=%d%s', int($si->{bias} || 0), (@sub ? ' [' . join('/', @sub) . ']' : ''));
        }
        my $rFocusLog = '';
        if ($artistFocusOn) {
            my $rRankLog = defined($si->{artistRank}) ? ('#' . int($si->{artistRank})) : 'unranked';
            my $rSrcLog  = length($si->{artistFocusSource} || '') ? ('/' . $si->{artistFocusSource}) : '';
            $rFocusLog = sprintf(', focus=%s:%s%s', $artistFocus, $rRankLog, $rSrcLog);
        }
        $log->info(sprintf(
            'Accepted track "%s" by %s (rating=%s, genre=%s%s%s)',
            ($track->title || $track->url),
            ($track->artistName || 'Unknown'),
            (defined $rating ? $rating : 'unrated'),
            (length $rGenre ? $rGenre : 'none'),
            $rBiasLog,
            $rFocusLog
        ));
        $si->{route} = 'rated';
        $state->{scoreByUrl}{$u} = $si;
        push @{$state->{selected}}, $track;
        if ($ratingBiasActive && defined $rating && $rating > 0) {
            my $rbCounters = $state->{dryRun}
                ? ($state->{ratingBiasCounters} ||= { ratedTotal => 0, ratedHigh => 0 })
                : Plugins::OmniFlow::Bias::_getClientCounters(($client && $client->can('id') ? $client->id : ''), ($profile->{id} || ''));
            Plugins::OmniFlow::Bias::_recordRatingBiasPick($rbCounters, $rating, $profile);
        }
        _appendCooldownSnapshot($cooldownSnap, $track);
        $pickedNowUrls{$u} = 1;
        if (($state->{unratedSlots} || 0) > 0) {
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
            $state->{unratedSlots}-- if ($state->{unratedSlots} || 0) > 0;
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

    if ($artistFocusOn && (@deferredFocusRated || @deferredFocusUnrated)) {
        my $attachDeferred = sub {
            my ($srcListRef, $targetKey) = @_;
            return unless $srcListRef && @$srcListRef;
            $state->{$targetKey} ||= [];
            my %seenDef = map {
                ($_ && $_->{url}) ? ($_->{url} => 1) : ()
            } @{$state->{$targetKey}};
            my $n = scalar @$srcListRef;
            for my $i (0 .. ($n - 1)) {
                my $entry = $srcListRef->[$i];
                my $tr = $entry->{track};
                next unless $tr && $tr->can('url');
                my $u = $tr->url;
                next if !$u || $seenDef{$u};
                $seenDef{$u} = 1;
                my $acoustic = $n > 1 ? (100 - int(($i / $n) * 60)) : 80;
                my $tVal = 0;
                my $tBasis = 'off';
                my $tAct = 0;
                my $base = $acoustic;
                if ($tasteSource ne 'off' && $tasteWeight > 0) {
                    $tAct = 1;
                    my $td = _getTasteScoreDetails($tr, $profile);
                    $tVal = $td->{score} || 0;
                    $tBasis = $td->{basis} || 'artist';
                    $base = ((1 - $w) * $acoustic) + ($w * $tVal);
                }
                my $pVal = ($popActive || $popMode eq 'prefer') ? (_getTrackPopularityScore($tr, $profile)->{score} || 0) : 0;
                my $pAct = ($popMode eq 'prefer') ? 1 : 0;
                my $hyb = ($popMode eq 'prefer') ? ((0.7 * $base) + (0.3 * $pVal)) : $base;
                my $rRank = $entry->{artistRank};
                $entry->{acoustic} = int($acoustic);
                $entry->{total}    = int($hyb + 0.5);
                $entry->{scoreInfo} = {
                    acoustic          => int($acoustic),
                    taste             => int($tVal),
                    tasteBasis        => $tBasis,
                    tasteActive       => $tAct,
                    pop               => int($pVal),
                    popActive         => $pAct,
                    artistRank        => (defined $rRank ? int($rRank) : undef),
                    artistFocus       => $artistFocus,
                    artistFocusSource => ($entry->{artistFocusSource} || ''),
                    total             => int($hyb + 0.5),
                    route             => 'focus_fallback',
                };
                push @{$state->{$targetKey}}, $entry;
            }
        };
        $attachDeferred->(\@deferredFocusRated,   'deferredArtistFocusRated');
        $attachDeferred->(\@deferredFocusUnrated, 'deferredArtistFocusUnrated');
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

sub _normalizeAlbumKey { return Plugins::OmniFlow::Exploration::_normalizeAlbumKey(@_); }
sub _normalizeGenreKey { return Plugins::OmniFlow::Exploration::_normalizeGenreKey(@_); }
sub _explText { return Plugins::OmniFlow::Exploration::_explText(@_); }
sub _parseGenreJourney { return Plugins::OmniFlow::Exploration::_parseGenreJourney(@_); }
sub _splitGenreStepAlternatives { return Plugins::OmniFlow::Exploration::_splitGenreStepAlternatives(@_); }
sub _wordBoundaryIncludes { return Plugins::OmniFlow::Exploration::_wordBoundaryIncludes(@_); }
sub _expandGenreToken { return Plugins::OmniFlow::Exploration::_expandGenreToken(@_); }
sub _matchesGenreToken { return Plugins::OmniFlow::Exploration::_matchesGenreToken(@_); }
sub _getTrackGenreNames { return Plugins::OmniFlow::Exploration::_getTrackGenreNames(@_); }
sub _trackMatchesGenreToken { return Plugins::OmniFlow::Exploration::_trackMatchesGenreToken(@_); }
sub _getLibraryGenresWithCounts { return Plugins::OmniFlow::Exploration::_getLibraryGenresWithCounts(@_); }
sub _isGenreCooldownActive { return Plugins::OmniFlow::Exploration::_isGenreCooldownActive(@_); }
sub _getJourneyTargetGenre { return Plugins::OmniFlow::Exploration::_getJourneyTargetGenre(@_); }
sub _isSeedJumpDue { return Plugins::OmniFlow::Exploration::_isSeedJumpDue(@_); }
sub _getExplorationStepWanted { return Plugins::OmniFlow::Exploration::_getExplorationStepWanted(@_); }
sub _findExplorationSeedTracks { return Plugins::OmniFlow::Exploration::_findExplorationSeedTracks(@_); }
sub _findExplorationSeedTrack { return Plugins::OmniFlow::Exploration::_findExplorationSeedTrack(@_); }

sub _normalizeSongTitle { return Plugins::OmniFlow::Filters::_normalizeSongTitle(@_); }
sub _buildSongVersionKey { return Plugins::OmniFlow::Filters::_buildSongVersionKey(@_); }
sub _batchFetchRecentSongKeys { return Plugins::OmniFlow::Filters::_batchFetchRecentSongKeys(@_); }

sub _refreshTasteCacheForAllProfiles { return Plugins::OmniFlow::ExternalData::_refreshTasteCacheForAllProfiles(@_); }
sub _safeCacheKey { return Plugins::OmniFlow::ExternalData::_safeCacheKey(@_); }
sub _cacheGet { return Plugins::OmniFlow::ExternalData::_cacheGet(@_); }
sub _cacheSet { return Plugins::OmniFlow::ExternalData::_cacheSet(@_); }
sub _normalizeTasteLevel { return Plugins::OmniFlow::ExternalData::_normalizeTasteLevel(@_); }
sub _getTasteCacheCount { return Plugins::OmniFlow::ExternalData::_getTasteCacheCount(@_); }
sub _normalizeTasteCountMap { return Plugins::OmniFlow::ExternalData::_normalizeTasteCountMap(@_); }
sub _fetchTasteEndpoint { return Plugins::OmniFlow::ExternalData::_fetchTasteEndpoint(@_); }
sub _refreshTasteCacheIfNeeded { return Plugins::OmniFlow::ExternalData::_refreshTasteCacheIfNeeded(@_); }
sub _getArtistTasteScore { return Plugins::OmniFlow::ExternalData::_getArtistTasteScore(@_); }
sub _getTrackTasteScore { return Plugins::OmniFlow::ExternalData::_getTrackTasteScore(@_); }
sub _getTasteScoreDetails { return Plugins::OmniFlow::ExternalData::_getTasteScoreDetails(@_); }
sub _getTasteScore { return Plugins::OmniFlow::ExternalData::_getTasteScore(@_); }
sub _pushRejectedSample { return Plugins::OmniFlow::ExternalData::_pushRejectedSample(@_); }
sub _getPopularityThreshold { return Plugins::OmniFlow::ExternalData::_getPopularityThreshold(@_); }
sub _getPopularityCacheTtlSec { return Plugins::OmniFlow::ExternalData::_getPopularityCacheTtlSec(@_); }
sub _effectivePopularitySource { return Plugins::OmniFlow::ExternalData::_effectivePopularitySource(@_); }
sub _refreshPopularityCacheForAllProfiles { return Plugins::OmniFlow::ExternalData::_refreshPopularityCacheForAllProfiles(@_); }
sub _refreshPopularityCacheIfNeeded { return Plugins::OmniFlow::ExternalData::_refreshPopularityCacheIfNeeded(@_); }
sub _refreshListenBrainzGlobalCache { return Plugins::OmniFlow::ExternalData::_refreshListenBrainzGlobalCache(@_); }
sub _queueLastFmArtistPopularityFetch { return Plugins::OmniFlow::ExternalData::_queueLastFmArtistPopularityFetch(@_); }
sub _normalizeDeezerRank { return Plugins::OmniFlow::ExternalData::_normalizeDeezerRank(@_); }
sub _extractDeezerTrackScore { return Plugins::OmniFlow::ExternalData::_extractDeezerTrackScore(@_); }
sub _scheduleNextDeezerPop { return Plugins::OmniFlow::ExternalData::_scheduleNextDeezerPop(@_); }
sub _finishDeezerPopRequest { return Plugins::OmniFlow::ExternalData::_finishDeezerPopRequest(@_); }
sub _queueDeezerTrackPopularityFetch { return Plugins::OmniFlow::ExternalData::_queueDeezerTrackPopularityFetch(@_); }
sub _processDeezerPopQueue { return Plugins::OmniFlow::ExternalData::_processDeezerPopQueue(@_); }
sub _getTrackPopularityScore { return Plugins::OmniFlow::ExternalData::_getTrackPopularityScore(@_); }
sub _queueDeezerArtistTopFetch { return Plugins::OmniFlow::ExternalData::_queueDeezerArtistTopFetch(@_); }
sub _queueListenBrainzArtistTopFetch { return Plugins::OmniFlow::ExternalData::_queueListenBrainzArtistTopFetch(@_); }
sub _computeConsensusArtistRanks { return Plugins::OmniFlow::ExternalData::_computeConsensusArtistRanks(@_); }
sub _getArtistTrackRank { return Plugins::OmniFlow::ExternalData::_getArtistTrackRank(@_); }
sub _getCachedSimilarArtists { return Plugins::OmniFlow::ExternalData::_getCachedSimilarArtists(@_); }
sub _getYearCacheTtlSec { return Plugins::OmniFlow::ExternalData::_getYearCacheTtlSec(@_); }
sub _isSecondaryReleaseGroup { return Plugins::OmniFlow::ExternalData::_isSecondaryReleaseGroup(@_); }
sub _extractEarliestYearFromMusicBrainz { return Plugins::OmniFlow::ExternalData::_extractEarliestYearFromMusicBrainz(@_); }
sub _getMusicBrainzYearCacheKey { return Plugins::OmniFlow::ExternalData::_getMusicBrainzYearCacheKey(@_); }
sub _computeMusicBrainzBackoff { return Plugins::OmniFlow::ExternalData::_computeMusicBrainzBackoff(@_); }
sub _scheduleNextMusicBrainzYear { return Plugins::OmniFlow::ExternalData::_scheduleNextMusicBrainzYear(@_); }
sub _queueMusicBrainzYearFetch { return Plugins::OmniFlow::ExternalData::_queueMusicBrainzYearFetch(@_); }
sub _finishMusicBrainzRequest { return Plugins::OmniFlow::ExternalData::_finishMusicBrainzRequest(@_); }
sub _processMusicBrainzYearQueue { return Plugins::OmniFlow::ExternalData::_processMusicBrainzYearQueue(@_); }
sub _resolveEffectiveTrackYear { return Plugins::OmniFlow::ExternalData::_resolveEffectiveTrackYear(@_); }

sub _parseList { return Plugins::OmniFlow::Filters::_parseList(@_); }
sub _parseLineList { return Plugins::OmniFlow::Filters::_parseLineList(@_); }
sub _normalizeExactText { return Plugins::OmniFlow::Filters::_normalizeExactText(@_); }
sub _isExcludedTrack { return Plugins::OmniFlow::Filters::_isExcludedTrack(@_); }
sub _batchFetchPersistentMeta { return Plugins::OmniFlow::Filters::_batchFetchPersistentMeta(@_); }
sub _getTrackLastPlayed { return Plugins::OmniFlow::Filters::_getTrackLastPlayed(@_); }
sub _getTrackPlayCount { return Plugins::OmniFlow::Filters::_getTrackPlayCount(@_); }
sub _getTrackAdded { return Plugins::OmniFlow::Filters::_getTrackAdded(@_); }
sub _getTrackRating { return Plugins::OmniFlow::Filters::_getTrackRating(@_); }
sub _buildCooldownSnapshot { return Plugins::OmniFlow::Filters::_buildCooldownSnapshot(@_); }
sub _appendCooldownSnapshot { return Plugins::OmniFlow::Filters::_appendCooldownSnapshot(@_); }
sub _violatesCooldown { return Plugins::OmniFlow::Filters::_violatesCooldown(@_); }

sub _finalizeSelection {
    my ($state, $opts) = @_;
    my $resuming = ($opts && ref $opts eq 'HASH' && $opts->{resume}) ? 1 : 0;
    return if !$state || $state->{finalized} || $state->{finalizing} || ($state->{pendingAsyncFinalize} && !$resuming);
    $state->{pendingAsyncFinalize} = 0 if $resuming;
    $state->{finalizing} = 1;
    _clearStateTimers($state);
    my $ok = eval { _finalizeSelectionImpl($state); return 1; };
    $state->{finalizing} = 0;
    if (!$ok) {
        $log->error("Unhandled error in _finalizeSelection (resetting DSTM active flag via empty callback): " . _redactSecrets($@ || 'unknown error'));
        _finishFailedState($state);
        return;
    }
    if ($state->{pendingAsyncFinalize} && delete $state->{_asyncResumeReady}) {
        _finalizeSelection($state, { resume => 1 });
        return;
    }
    $state->{finalized} = 1 if !$state->{pendingAsyncFinalize};
}

sub _collectTrackModeSimilarArtists {
    my ($state) = @_;
    return 0 unless $state && $state->{selected};
    my $wanted = $state->{wanted} || 1;
    return 0 if scalar(@{$state->{selected}}) >= $wanted;

    my $profile     = $state->{profile} || _buildLegacyProfile();
    my $artistFocus = $profile->{artistTrackFocus} || 'off';
    return 0 unless $artistFocus eq 'artist_hits' || $artistFocus eq 'deep_cuts';

    my $client      = $state->{client};
    my $libraryId   = $state->{libraryId} || '';
    my $st          = $state->{skipStats} ||= {};
    my $minRating   = defined $profile->{minRating} ? $profile->{minRating} : 0;
    my $unratedMode = $profile->{unratedMode} || 'exclude';
    my $repeatDays  = $profile->{trackRepeatDays} || 0;
    my $dedupeSongs = $profile->{dedupeSongVersions} ? 1 : 0;
    my $popMode     = $profile->{popularityMode} || 'off';
    my $popThresh   = _getPopularityThreshold($profile->{popularityStrictness} || 'normal');
    my $minDur      = $profile->{minDurationSec} || 0;
    my $maxDur      = $profile->{maxDurationSec} || 0;
    my $rawMinYear  = int($profile->{minYear} || 0);
    my $rawMaxYear  = int($profile->{maxYear} || 0);
    my $unkYearMode = $profile->{unknownYearMode} || 'allow';
    my $seedTrack   = $state->{seeds} && $state->{seeds}[0];
    my $mixGenre    = $profile->{mixGenre};
    my $seedGenre   = ($mixGenre && $seedTrack && $seedTrack->can('genre') && $seedTrack->genre) ? ($seedTrack->genre->name || '') : '';
    my $cacheOnly   = $state->{dryRun} ? 1 : 0;

    my (%simRank, @simNames, %seenSimArt);
    for my $seed (@{$state->{seeds} || []}) {
        next unless $seed && $seed->can('artistName');
        my $sArt = $seed->artistName || '';
        next unless length $sArt;
        my $list = _getCachedSimilarArtists('auto_then_genre', $sArt, $cacheOnly) || [];
        for my $nm (@$list) {
            my $ak = _normalizeArtistKey($nm);
            next unless length $ak;
            next if $seenSimArt{$ak}++;
            $simRank{$ak} = scalar(@simNames);
            push @simNames, $nm;
        }
        last if scalar(@simNames) >= 25;
    }
    return 0 unless @simNames;

    my %alreadyUrls = map { ($_ && $_->can('url')) ? ($_->url => 1) : () } @{$state->{selected}};
    if ($state->{seenUrls} && ref $state->{seenUrls} eq 'HASH') {
        for my $su (keys %{$state->{seenUrls}}) {
            $alreadyUrls{$su} = 1;
        }
    }
    for my $seed (@{$state->{seeds} || []}) {
        $alreadyUrls{$seed->url} = 1 if $seed && $seed->can('url') && defined $seed->url;
    }

    my @poolTracks;
    my $dbh = eval { Slim::Schema->dbh };
    if ($dbh) {
        my %seenPoolUrls;
        my $artistsWithTracks = 0;
        for my $rawArt (@simNames) {
            my $artTracks = Plugins::OmniFlow::Albums::_getLocalTracksForArtist($rawArt, $libraryId, $profile) || [];
            my $addedForArtist = 0;
            for my $tr (@$artTracks) {
                next unless $tr && $tr->can('url') && defined $tr->url;
                my $u = $tr->url;
                next if !length($u) || $alreadyUrls{$u} || $seenPoolUrls{$u}++ || !_isLocalFileUrl($u);
                push @poolTracks, $tr;
                $addedForArtist++;
            }
            $artistsWithTracks++ if $addedForArtist > 0;
            last if $artistsWithTracks >= 8 || ($artistsWithTracks >= 3 && scalar(@poolTracks) >= 1500);
        }
    }
    else {
        my $rs = eval { Slim::Schema->can('search') ? Slim::Schema->search('Track') : undef };
        if ($rs && $rs->can('next')) {
            while (my $tr = $rs->next) {
                next unless $tr && $tr->can('url') && defined $tr->url;
                next if $alreadyUrls{$tr->url} || !_isLocalFileUrl($tr->url);
                my $ak = _normalizeArtistKey($tr->can('artistName') ? ($tr->artistName || '') : '');
                next unless length($ak) && exists $simRank{$ak};
                push @poolTracks, $tr;
                last if scalar(@poolTracks) >= 150;
            }
        }
    }
    return 0 unless @poolTracks;

    my @urls = map { $_->url } @poolTracks;
    my $metaMap = _batchFetchPersistentMeta(\@urls);
    my $viewSet = (length $libraryId) ? _batchFetchLibraryViewTrackIds($libraryId, [ map { $_->can('id') ? $_->id : () } @poolTracks ]) : undef;
    my $recentSongKeys = ($dedupeSongs && $repeatDays > 0)
        ? ($state->{recentSongKeys}{$repeatDays} ||= _batchFetchRecentSongKeys($repeatDays))
        : undef;

    my ($qLb, $qDz, $qLfm, %queuedSimArt) = (0, 0, 0);
    my (@eligRated, @eligUnrated);
    my $useFamilies = exists $profile->{genreFamilies} ? ($profile->{genreFamilies} ? 1 : 0) : 1;
    my $jTarget = (($profile->{journeyMode} || 'off') eq 'genre_journey') ? ($state->{journeyTarget} || '') : '';
    my %rankConsCache;

    for my $tr (@poolTracks) {
        my $u = $tr->url;
        next if $alreadyUrls{$u};
        my $lmsPath = _urlToFilePath($u);
        if (length $libraryId) {
            my $tid = $tr->can('id') ? $tr->id : undef;
            my $allowed = (defined $tid && $viewSet) ? $viewSet->{$tid} : _isTrackInLibraryView($tr, $libraryId);
            next unless $allowed;
        }
        if ($mixGenre && $seedGenre) {
            my $cg = $tr->genre ? $tr->genre->name : '';
            next if lc($cg) ne lc($seedGenre);
        }
        next if _isExcludedTrack($tr, $lmsPath, $profile);
        my $secs = ($tr->can('secs') && defined $tr->secs) ? $tr->secs : 0;
        next if $minDur > 0 && $secs > 0 && $secs < $minDur;
        next if $maxDur > 0 && $secs > 0 && $secs > $maxDur;
        if ($rawMinYear > 0 || $rawMaxYear > 0) {
            my $minY = ($rawMinYear > 0 && $rawMaxYear > 0 && $rawMinYear > $rawMaxYear) ? $rawMaxYear : $rawMinYear;
            my $maxY = ($rawMinYear > 0 && $rawMaxYear > 0 && $rawMinYear > $rawMaxYear) ? $rawMinYear : $rawMaxYear;
            my $yi = _resolveEffectiveTrackYear($tr, $profile, $cacheOnly);
            my $ty = int($yi->{year} || 0);
            next if $ty <= 0 && $unkYearMode eq 'exclude' && !$yi->{pending};
            next if $ty > 0 && $minY > 0 && $ty < $minY;
            next if $ty > 0 && $maxY > 0 && $ty > $maxY;
        }
        if ($repeatDays > 0) {
            my $lp = _getTrackLastPlayed($tr, $metaMap);
            next if defined $lp && $lp > 0 && (time() - $lp) < ($repeatDays * 86400);
            if ($dedupeSongs && $recentSongKeys) {
                my $sk = _buildSongVersionKey($tr->artistName || '', $tr->title || '');
                next if $sk && defined $recentSongKeys->{$sk} && (time() - $recentSongKeys->{$sk}) < ($repeatDays * 86400);
            }
        }
        my $rating = _getTrackRating($tr, $metaMap);
        my $isUnrated = (!defined $rating || $rating <= 0) ? 1 : 0;
        next if !$isUnrated && $rating < $minRating;
        next if $isUnrated && $unratedMode eq 'exclude';

        if ($popMode ne 'off') {
            my $pi = _getTrackPopularityScore($tr, $profile);
            next if $popMode eq 'only' && $pi->{hasAnyData} && !$pi->{pending} && $pi->{score} < $popThresh;
        }

        my $ri = _getArtistTrackRank($tr, $profile, $cacheOnly, \%rankConsCache);
        if (!$cacheOnly && $ri->{pending}) {
            my $ak = _normalizeArtistKey($tr->can('artistName') ? ($tr->artistName || '') : '');
            if (length($ak) && !$queuedSimArt{$ak}) {
                $queuedSimArt{$ak} = 1;
                $qLb  += _queueListenBrainzArtistTopFetch($tr->artistName)  if $ri->{needLb}  && $qLb < 4;
                $qDz  += _queueDeezerArtistTopFetch($tr->artistName)        if $ri->{needDz}  && $qDz < 4;
                $qLfm += _queueLastFmArtistPopularityFetch($tr->artistName) if $ri->{needLfm} && $qLfm < 4;
            }
        }

        if ($artistFocus eq 'artist_hits') {
            next unless $ri->{artistKnown} && $ri->{inTopN};
        }
        elsif ($artistFocus eq 'deep_cuts') {
            next if $ri->{artistKnown} && $ri->{inTopN};
            next if !$ri->{artistKnown} && $ri->{pending};
        }

        my $ak = _normalizeArtistKey($tr->can('artistName') ? ($tr->artistName || '') : '');
        my $sPos = exists $simRank{$ak} ? $simRank{$ak} : 999;
        my $jMatch = (length $jTarget && _trackMatchesGenreToken($tr, $jTarget, $useFamilies)) ? 1 : 0;
        my $pc = _getTrackPlayCount($tr, $metaMap) || 0;
        my $item = {
            track     => $tr,
            isUnrated => $isUnrated,
            rating    => $rating,
            rankInfo  => $ri,
            sPos      => $sPos,
            jMatch    => $jMatch,
            playCount => int($pc),
        };
        if ($isUnrated && $unratedMode eq 'ratio') {
            push @eligUnrated, $item;
        }
        else {
            push @eligRated, $item;
        }
    }

    my $sortSim = sub {
        my ($listRef) = @_;
        return unless @$listRef > 1;
        @$listRef = sort {
            ($b->{jMatch} <=> $a->{jMatch})
            || ($a->{sPos} <=> $b->{sPos})
            || (($b->{rating} || 0) <=> ($a->{rating} || 0))
            || ($b->{playCount} <=> $a->{playCount})
        } @$listRef;
    };
    $sortSim->(\@eligRated);
    $sortSim->(\@eligUnrated);

    my $cooldownSnap = _buildCooldownSnapshot(
        $client,
        $state->{selected},
        $state->{seeds},
        $state->{dryRun} ? ($state->{dryRunHistory} || []) : undef
    );
    my $added = 0;
    my $pickSim = sub {
        my ($item) = @_;
        my $tr = $item->{track};
        my $u  = $tr->url;
        return 0 if $alreadyUrls{$u};
        if (my $cd = _violatesCooldown($client, $tr, $state->{selected}, $profile, $cooldownSnap, 0)) {
            my $cdReason = $cd == 3 ? 'genreCooldown' : ($cd == 2 ? 'songVersion' : 'cooldown');
            $st->{$cdReason} = ($st->{$cdReason} || 0) + 1;
            _pushRejectedSample($state, $tr, $cdReason, '');
            return 0;
        }
        my $ri = $item->{rankInfo} || {};
        my $si = {
            acoustic          => 50,
            taste             => 0,
            tasteBasis        => 'off',
            pop               => 0,
            artistRank        => (defined $ri->{rank} ? int($ri->{rank}) : undef),
            artistFocus       => $artistFocus,
            artistFocusSource => ($ri->{source} || ''),
            total             => 50,
            route             => 'similar_artist',
        };
        $state->{scoreByUrl} ||= {};
        $state->{scoreByUrl}{$u} = $si;
        push @{$state->{selected}}, $tr;
        _appendCooldownSnapshot($cooldownSnap, $tr);
        $alreadyUrls{$u} = 1;
        $added++;
        return 1;
    };

    for my $item (@eligRated) {
        last if scalar(@{$state->{selected}}) >= $wanted;
        if ($pickSim->($item)) {
            $state->{unratedSlots}-- if ($state->{unratedSlots} || 0) > 0;
        }
    }
    if (scalar(@{$state->{selected}}) < $wanted && $unratedMode eq 'ratio') {
        for my $item (@eligUnrated) {
            last if scalar(@{$state->{selected}}) >= $wanted || ($state->{unratedSlots} || 0) <= 0;
            if ($pickSim->($item)) {
                $state->{unratedSlots}--;
            }
        }
    }
    return $added;
}

sub _applyTrackModeFocusAndSimilarFallback {
    my ($state, $opts) = @_;
    return unless $state && !$state->{albumMode} && !$state->{artistHighlightsMode};
    my $wanted = $state->{wanted} || 1;
    return if scalar(@{$state->{selected} || []}) >= $wanted;

    my $profile     = $state->{profile} || _buildLegacyProfile();
    my $artistFocus = $profile->{artistTrackFocus} || 'off';
    return unless $artistFocus eq 'artist_hits' || $artistFocus eq 'deep_cuts';

    my $fallback = $profile->{fallbackBehavior} || 'retry_next_seed';
    return if $fallback eq 'stop_strict';

    my $unratedFallbackOnly = ($opts && $opts->{unratedFallbackOnly}) ? 1 : 0;

    # 1. Try similar local artists adhering strictly to Artist Hits / Deep Cuts before relaxing focus
    if (!$unratedFallbackOnly) {
        _collectTrackModeSimilarArtists($state);
        return if scalar(@{$state->{selected} || []}) >= $wanted;
    }

    # 2. Safe fallback using deferred candidates from the mixer batches
    my $client      = $state->{client};
    my $unratedMode = $profile->{unratedMode} || 'exclude';
    my $st          = $state->{skipStats} ||= {};
    my $fbCooldownSnap = _buildCooldownSnapshot(
        $client,
        $state->{selected},
        $state->{seeds},
        $state->{dryRun} ? ($state->{dryRunHistory} || []) : undef
    );
    my %alreadySelected = map { ($_ && $_->can('url')) ? ($_->url => 1) : () } @{$state->{selected}};
    $state->{roundRunnerUps} ||= [];
    my %seenRunner = map { ($_ && $_->{url}) ? ($_->{url} => 1) : () } @{$state->{roundRunnerUps}};
    $seenRunner{$_->url} = 1 for grep { $_ && $_->can('url') } @{$state->{selected}};

    my $sortDeferred = sub {
        my ($listRef) = @_;
        return () unless $listRef && @$listRef;
        if ($artistFocus eq 'deep_cuts') {
            return sort {
                (($a->{deferTier} || 9) <=> ($b->{deferTier} || 9))
                || (($b->{artistRank} || 0) <=> ($a->{artistRank} || 0))
                || (($b->{total} || 0) <=> ($a->{total} || 0))
            } @$listRef;
        }
        return sort {
            (($a->{deferTier} || 9) <=> ($b->{deferTier} || 9))
            || (
                (($a->{deferTier} || 9) == 2 && ($b->{deferTier} || 9) == 2)
                    ? (($b->{playCount} || 0) <=> ($a->{playCount} || 0))
                    : ((defined $a->{artistRank} ? $a->{artistRank} : 9999) <=> (defined $b->{artistRank} ? $b->{artistRank} : 9999))
            )
            || (($b->{total} || 0) <=> ($a->{total} || 0))
        } @$listRef;
    };

    my $consumeList = sub {
        my ($entriesRef, $isUnratedList) = @_;
        my @sorted = $sortDeferred->($entriesRef);
        for my $entry (@sorted) {
            my $needSelect = scalar(@{$state->{selected}}) < $wanted;
            last if !$needSelect && scalar(@{$state->{roundRunnerUps}}) >= 5;
            if ($isUnratedList && $needSelect && !$unratedFallbackOnly && $unratedMode eq 'ratio' && ($state->{unratedSlots} || 0) <= 0) {
                $needSelect = 0;
            }
            my $track = $entry->{track};
            next unless $track && $track->can('url');
            my $u = $track->url;
            next if !$u || $alreadySelected{$u};
            if (my $cd = _violatesCooldown($client, $track, $state->{selected}, $profile, $fbCooldownSnap, 0)) {
                if ($needSelect) {
                    my $cdReason = $cd == 3 ? 'genreCooldown' : ($cd == 2 ? 'songVersion' : 'cooldown');
                    $st->{$cdReason} = ($st->{$cdReason} || 0) + 1;
                    _pushRejectedSample($state, $track, $cdReason, '');
                }
                next;
            }
            my $si = $entry->{scoreInfo}
                ? { %{$entry->{scoreInfo}} }
                : { acoustic => 50, taste => 0, tasteBasis => 'off', pop => 0, artistFocus => $artistFocus, total => 50 };
            $si->{route} = 'focus_fallback';
            if ($needSelect) {
                my $fbRankLabel = defined($entry->{artistRank})
                    ? ('#' . int($entry->{artistRank}))
                    : (($entry->{deferTier} || 0) == 1 ? 'warming' : 'unknown');
                $log->info(sprintf(
                    'Accepted Artist Focus safe fallback track "%s" by %s (focus=%s, tier=%d, rank=%s)',
                    ($track->title || $u),
                    ($track->artistName || 'Unknown'),
                    $artistFocus,
                    int($entry->{deferTier} || 0),
                    $fbRankLabel
                ));
                $state->{scoreByUrl} ||= {};
                $state->{scoreByUrl}{$u} = $si;
                push @{$state->{selected}}, $track;
                _appendCooldownSnapshot($fbCooldownSnap, $track);
                $alreadySelected{$u} = 1;
                $seenRunner{$u} = 1;
                $state->{unratedSlots}-- if ($state->{unratedSlots} || 0) > 0;
            }
            elsif (!$seenRunner{$u} && scalar(@{$state->{roundRunnerUps}}) < 5) {
                $seenRunner{$u} = 1;
                push @{$state->{roundRunnerUps}}, _buildCandidateEntry($track, $si, $entry->{rating});
            }
        }
    };

    $consumeList->($state->{deferredArtistFocusRated}, 0)
        if !$unratedFallbackOnly && $state->{deferredArtistFocusRated};
    if (
        scalar(@{$state->{selected}}) < $wanted
        && $state->{deferredArtistFocusUnrated}
        && @{$state->{deferredArtistFocusUnrated}}
        && ($unratedFallbackOnly || $unratedMode eq 'allow' || ($unratedMode eq 'ratio' && ($state->{unratedSlots} || 0) > 0))
    ) {
        $consumeList->($state->{deferredArtistFocusUnrated}, 1);
    }
}

sub _finalizeAlbumSelection { return Plugins::OmniFlow::Albums::_finalizeAlbumSelection(@_); }
sub _finalizeArtistHighlightsSelection { return Plugins::OmniFlow::Albums::_finalizeArtistHighlightsSelection(@_); }

sub _finalizeSelectionImpl {
    my ($state) = @_;
    if ($state->{albumMode}) { _finalizeAlbumSelection($state); return; }
    if ($state->{artistHighlightsMode}) { _finalizeArtistHighlightsSelection($state); return; }
    _applyTrackModeFocusAndSimilarFallback($state);
    if ($state->{dryRun})    { _finalizeDryRunRound($state);    return; }
    my $client      = $state->{client};
    my $cid         = $client->id;
    my $profile     = $state->{profile} || _buildLegacyProfile();
    my $libraryId   = $state->{libraryId} || '';
    my $st          = $state->{skipStats};
    my $unratedMode = $profile->{unratedMode} || 'exclude';
    my $fallback    = $profile->{fallbackBehavior} || 'retry_next_seed';
    my $minRating   = defined $profile->{minRating} ? $profile->{minRating} : 0;

    my $mixSource   = _normalizeMixSource($profile->{mixSource});
    my $sourceLabel = _mixSourceLabel($mixSource);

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
        my $lvTracksByUrl = _batchFetchTracksByUrl($lvUrls);
        my $lvCooldownSnap = _buildCooldownSnapshot($client, $state->{selected}, $state->{seeds});
        my @lvRated;
        my @lvUnrated;

        for my $url (@$lvUrls) {
            next if $seedUrlSet->{$url} || $alreadySelected{$url};
            my $track = $lvTracksByUrl->{$url} || _findTrackByUrl($url);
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

    # Deferred Artist Focus unrated fallback (ratio mode, non-strict): runs after rated
    # Library View fallback so rated tracks inside a restricted view always take priority.
    # Low-rated tracks (< minRating) stay blocked; stop_strict disables this relaxation.
    if (
        $unratedMode eq 'ratio'
        && $fallback ne 'stop_strict'
        && scalar(@{$state->{selected}}) < $state->{wanted}
        && $state->{deferredArtistFocusUnrated}
        && @{$state->{deferredArtistFocusUnrated}}
    ) {
        _applyTrackModeFocusAndSimilarFallback($state, { unratedFallbackOnly => 1 });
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
            'OmniFlow found 0/%d tracks after %d attempt(s) (profile=%s, libraryView=%s%s, minRating=%d, seeds=%d, lines=%d, dups=%d, notInDb=%d, libraryViewSkipped=%d, genre=%d, excluded=%d, duration=%d, year=%d, repeatDays=%d, songVersion=%d, unrated=%d, unratedNoSlot=%d, ratingLow=%d, notPopular=%d, artistFocus=%d, cooldown=%d, genreCooldown=%d, elapsed=%dms). LMS may fall back to Song Mix (Nummermix).',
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
            ($st->{artistFocus} || 0),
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

    my $urls = _recordFinalizedRound($state);
    $state->{cb}->($client, $urls);
}

sub _recordFinalizedRound {
    my ($state) = @_;
    my $client    = $state->{client};
    my $cid       = ($client && $client->can('id')) ? $client->id : '';
    my $profile   = $state->{profile} || _buildLegacyProfile();
    my $st        = $state->{skipStats} || {};
    my $mixSource = _normalizeMixSource($profile->{mixSource});

    my @urls;
    $clientHistory{$cid} ||= [] if length $cid;
    for my $track (@{$state->{selected} || []}) {
        next unless $track && $track->can('url');
        push @urls, $track->url;
        next unless length $cid;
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

    if (length $cid) {
        $clientAddedCount{$cid} = ($clientAddedCount{$cid} || 0) + scalar(@urls);
        $clientAlbumRoundCount{$cid} = ($clientAlbumRoundCount{$cid} || 0) + 1 if $state->{albumMode};
        $clientExplorationOffset{$cid} = ($clientExplorationOffset{$cid} || 0) + scalar(@urls) if $state->{isSeedOverride} && @urls;
        splice @{$clientHistory{$cid}}, 0, @{$clientHistory{$cid}} - 100 if @{$clientHistory{$cid}} > 100;
    }

    # Record live DSTM round explanation for interactive inspection & steering
    if (length($cid) && !$state->{dryRun} && !$state->{testJobId} && (@{$state->{selected} || []} || ($state->{rejectedSamples} && @{$state->{rejectedSamples}}))) {
        my $selMeta = @urls ? _batchFetchPersistentMeta(\@urls) : {};
        my @liveSelected;
        for my $tr (@{$state->{selected} || []}) {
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
        my ($roundPm, $roundIsAlbumMode, $liveSelAlbsRef, $topAlbCandsRef) = Plugins::OmniFlow::Albums::_buildLiveAlbumRoundData($state, $profile, \@liveSelected);
        my $primarySeed = $state->{seeds} && $state->{seeds}[0];
        $clientLiveFeed{$cid} ||= [];
        $clientLiveFeedLastAccess{$cid} = ++$liveFeedAccessSeq;
        $profileTestSeq++;
        my %skCopy = map { $_ => ($st->{$_} || 0) } keys %$st;
        push @{$clientLiveFeed{$cid}}, {
            seq                => $profileTestSeq,
            timestamp          => time(),
            profileId          => ($profile->{id}   || 'default'),
            profileName        => ($profile->{name} || $profile->{id} || 'default'),
            source             => $mixSource,
            playbackMode       => $roundPm,
            albumMode          => $roundIsAlbumMode,
            seedTitle          => ($primarySeed && $primarySeed->can('title'))      ? ($primarySeed->title || '')      : '',
            seedArtist         => ($primarySeed && $primarySeed->can('artistName')) ? ($primarySeed->artistName || '') : '',
            explorationNote    => ($state->{explorationNote} || ''),
            selected           => \@liveSelected,
            selectedAlbums     => $liveSelAlbsRef,
            topCandidates      => \@topCandidates,
            topAlbumCandidates => $topAlbCandsRef,
            rejectedSamples    => [ @{$state->{rejectedSamples} || []} ],
            skipSummary        => \%skCopy,
        };
        splice @{$clientLiveFeed{$cid}}, 0, @{$clientLiveFeed{$cid}} - 10 if @{$clientLiveFeed{$cid}} > 10;
        if (scalar(keys %clientLiveFeed) > $MAX_LIVE_FEED_CLIENTS) {
            my @byAge = sort {
                ($clientLiveFeedLastAccess{$a} || 0) <=> ($clientLiveFeedLastAccess{$b} || 0) || ($a cmp $b)
            } grep { $_ ne $cid } keys %clientLiveFeed;
            while (scalar(keys %clientLiveFeed) > $MAX_LIVE_FEED_CLIENTS && @byAge) {
                my $oldCid = shift @byAge;
                delete $clientLiveFeed{$oldCid};
                delete $clientLiveFeedLastAccess{$oldCid};
            }
        }
    }
    return \@urls;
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
                    my $tr = _findTrackByUrl($url);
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
                my $tr = _findTrackByUrl($url);
                push @tracks, $tr if $tr && $tr->can('url');
            }
            $sth->finish;
        };
    }

    return \@tracks;
}

sub _newSkipStats {
    return {
        lines         => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0,
        excluded      => 0, duration => 0, year => 0, repeatDays => 0,
        songVersion   => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0,
        notPopular    => 0, artistFocus => 0, cooldown => 0, genreCooldown => 0,
    };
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
        'Test profile finished (profile="%s", source=%s, found=%d/%d, rounds=%d, reason=%s, elapsed=%dms, ratingLow=%d, notPopular=%d, artistFocus=%d, unrated=%d, unratedNoSlot=%d, repeatDays=%d, songVersion=%d, cooldown=%d, excluded=%d, duration=%d, year=%d, genre=%d, libraryView=%d).',
        ($job->{profileName} || 'default'),
        ($job->{source} || 'musicip'),
        scalar(@{$job->{tracks}}),
        $job->{targetCount},
        $job->{rounds},
        $job->{stopReason},
        $job->{elapsedMs},
        ($sk->{ratingLow} || 0),
        ($sk->{notPopular} || 0),
        ($sk->{artistFocus} || 0),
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
    my $pm        = $profile->{playbackMode} || 'tracks';
    my $isAlbModeCfg = ($pm eq 'albums' || $pm eq 'album_highlights') ? 1 : 0;
    my $isArtHlCfg   = ($pm eq 'artist_highlights') ? 1 : 0;

    my $baseStep = $profile->{tracksToAdd} || 2;
    $baseStep = 10 if $baseStep < 10;
    $baseStep = 15 if $baseStep > 15;
    my $stepWanted = ($isAlbModeCfg || $isArtHlCfg)
        ? $remaining
        : ($remaining < $baseStep ? $remaining : $baseStep);

    my $baseCount       = scalar(@{$job->{tracks}});
    $stepWanted         = _getExplorationStepWanted($profile, $baseCount, $stepWanted) unless ($isAlbModeCfg || $isArtHlCfg);
    my $jMode           = $profile->{journeyMode} || 'off';
    my $journeyTarget   = '';
    my $explorationNote = '';
    my $explorationSwitchedSeed = 0;
    my $seed;
    my @albumSeedTracks;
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
                        $explorationSwitchedSeed = 1;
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
                $explorationSwitchedSeed = 1;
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

    if (!$seed && $isAlbModeCfg && !$explorationSwitchedSeed && $job->{lastAlbumSeeds} && @{$job->{lastAlbumSeeds}}) {
        my $albSeedList = delete $job->{lastAlbumSeeds};
        @albumSeedTracks = grep { $_ && $_->can('url') } @$albSeedList;
        $seed = $albumSeedTracks[0] if @albumSeedTracks;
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

    @albumSeedTracks = ($seed) unless @albumSeedTracks;
    for my $sTr (@albumSeedTracks) {
        next unless $sTr && $sTr->can('url');
        $job->{usedSeedUrls}{$sTr->url} = 1;
    }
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

    my ($ctxAlbum, $albumSeedMode, $seedAlbumKey, $effSeeds, $computedMaxRetries) =
        Plugins::OmniFlow::Albums::_prepareAlbumContext(\@albumSeedTracks, $profile);
    ($ctxAlbum, $albumSeedMode, $seedAlbumKey, $effSeeds, $computedMaxRetries) =
        Plugins::OmniFlow::Albums::_resolvePostExplorationAlbumContext(
            \@albumSeedTracks, $profile, $explorationSwitchedSeed,
            $ctxAlbum, $albumSeedMode, $seedAlbumKey, $effSeeds, $computedMaxRetries
        );
    my $finalSeeds = ($ctxAlbum && $effSeeds && @$effSeeds) ? $effSeeds : \@albumSeedTracks;
    $finalSeeds = [$seed] unless @$finalSeeds;
    my $finalMaxRetries = $ctxAlbum ? $computedMaxRetries : 1;

    my %seenUrls = map { $_ => 1 } keys %{$job->{addedUrlMap}};
    my %seedUrlSet = map { $_->url => 1 } @$finalSeeds;
    $seenUrls{$_} = 1 for keys %seedUrlSet;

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
        seeds                => $finalSeeds,
        extraViewSeeds       => [],
        seedUrlSet           => \%seedUrlSet,
        attempt              => 0,
        maxRetries           => $finalMaxRetries,
        wanted               => $stepWanted,
        unratedSlots         => $unratedSlots,
        albumRoundIndex      => ($job->{rounds} - 1),
        journeyTarget        => $journeyTarget,
        explorationNote      => $explorationNote,
        albumMode            => $ctxAlbum,
        artistHighlightsMode => $isArtHlCfg,
        albumSeedMode        => $albumSeedMode,
        seedAlbumKey         => $seedAlbumKey,
        albumVotes           => {},
        artistVotes          => {},
        selected                   => [],
        fallbackJourneyRated       => [],
        deferredArtistFocusRated   => [],
        deferredArtistFocusUnrated => [],
        fallbackUnrated            => [],
        ratingBiasCounters   => ($job->{ratingBiasCounters} ||= { ratedTotal => 0, ratedHigh => 0 }),
        seenUrls             => \%seenUrls,
        triedSeeds           => {},
        latin1Retried        => {},
        tasteHits            => 0,
        tasteChecked         => 0,
        tasteCached          => 0,
        elapsedMs            => 0,
        skipStats            => _newSkipStats(),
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
    for my $k (qw(lines dups notInDb libraryView genre excluded duration year repeatDays songVersion unrated unratedNoSlot ratingLow notPopular artistFocus cooldown genreCooldown)) {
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

    Plugins::OmniFlow::Albums::_recordDryRunAlbumSeeds($job, $state, $selected);
    if (!length($job->{lastExplorationNote} || '') && length($state->{explorationNote} || '')) {
        $job->{lastExplorationNote} = $state->{explorationNote};
    }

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

    my $source = _normalizeMixSource($profile->{mixSource});

    my $job = {
        id              => $jobId,
        status          => 'running',
        error           => '',
        stopReason      => '',
        profile         => $profile,
        profileId       => $profile->{id} || 'default',
        profileName     => $profile->{name} || $profile->{id} || 'default',
        playbackMode    => $profile->{playbackMode} || 'tracks',
        source          => $source,
        lastAlbumSeeds  => [],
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
        ratingBiasCounters => { ratedTotal => 0, ratedHigh => 0 },
        tracks             => [],
        onComplete         => $opts->{onComplete},
        watchdogSub        => undef,
        skipSummary        => _newSkipStats(),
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
        playbackMode    => $job->{playbackMode} || ($job->{profile} ? ($job->{profile}{playbackMode} || 'tracks') : 'tracks'),
        albumMode       => ((($job->{playbackMode} || ($job->{profile} ? ($job->{profile}{playbackMode} || '') : '')) =~ /^(?:albums|album_highlights)$/) ? 1 : 0),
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
    my @profileOptions = map { { id => $_->{id}, name => ($_->{name} || $_->{id}), ezMode => ($_->{ezMode} ? 1 : 0), ezLevel => int($_->{ezLevel} || 4), mixSource => ($_->{mixSource} || 'musicip') } } @$profiles;
    my $pState = _getClientProfileState($targetClient);
    my $activeProf;
    my $lookupId = length($pState->{activeProfileId} || '') ? $pState->{activeProfileId} : ($pState->{defaultProfileId} || '');
    for my $p (@$profiles) { if (($p->{id} || '') eq $lookupId) { $activeProf = $p; last; } }
    $activeProf ||= $profiles->[0];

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
        activeEzMode      => ($activeProf && $activeProf->{ezMode}) ? 1 : 0,
        activeEzLevel     => int(($activeProf && $activeProf->{ezLevel}) || 4),
        activeMixSource   => ($activeProf && $activeProf->{mixSource}) || 'musicip',
        activePlaybackMode => ($activeProf && $activeProf->{playbackMode}) || 'tracks',
        hitsBasket        => Plugins::OmniFlow::HitsMix::getBasket($targetClient),
        hitsSimilarCount  => Plugins::OmniFlow::HitsMix::clampHitsSimilarCount($activeProf ? $activeProf->{hitsSimilarCount} : 12),
        hitsPlaylistLength => Plugins::OmniFlow::HitsMix::clampHitsPlaylistLength($activeProf ? $activeProf->{hitsPlaylistLength} : 40),
        songVersionPreference => Plugins::OmniFlow::HitsMix::normalizeSongVersionPreference($activeProf ? $activeProf->{songVersionPreference} : 'none'),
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

sub replaceLiveDstmAlbum {
    my ($opts) = @_;
    return Plugins::OmniFlow::Albums::_replaceLiveDstmAlbumImpl($opts, \%clientLiveFeed, \%clientHistory);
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

sub _resolveWebPlayerId {
    my ($client, $params) = @_;
    return defined $params->{player} && length($params->{player})
        ? $params->{player}
        : (($client && $client->can('id')) ? $client->id : '');
}

sub _runWebPostAction {
    my ($client, $params, $callback, $httpClient, $response, $errLabel, $mapHttpStatus, $fn) = @_;
    if (_isNonPostHttpRequest($httpClient, $response)) {
        return _sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $payload = eval { $fn->() };
    my $httpCode;
    if (!$payload) {
        $log->error($errLabel . ': ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
        $httpCode = 500 if $mapHttpStatus;
    }
    elsif ($mapHttpStatus && $payload->{status} && $payload->{status} eq 'error') {
        $httpCode = 400;
    }
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload, $httpCode);
}

sub _handleWebTestStart {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    return _runWebPostAction($client, $params, $callback, $httpClient, $response, 'Error starting profile test run', 0, sub {
        my $profile;
        if ($params->{profileJson}) {
            my $parsed = eval { from_json($params->{profileJson}) };
            $profile = _sanitizeProfile($parsed) if ref $parsed eq 'HASH';
        }
        if (!$profile && $params->{profileId}) {
            for my $p (@{ _getProfiles() }) {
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
        return getProfileTestStatus($jobId);
    });
}

sub _handleWebTestStatus {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    my $payload = eval { getProfileTestStatus($params->{jobId} || '') }
        || { status => 'error', error => 'internal_error' };
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload);
}

sub _handleWebTestMutate {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    return _runWebPostAction($client, $params, $callback, $httpClient, $response, 'Error mutating profile test run', 0, sub {
        return mutateProfileTestRun({
            jobId  => $params->{jobId} || '',
            action => $params->{action} || '',
            index  => $params->{index},
        });
    });
}

sub _handleWebTestPlay {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    return _runWebPostAction($client, $params, $callback, $httpClient, $response, 'Error queuing test playlist', 0, sub {
        return playProfileTestRun({
            jobId  => $params->{jobId} || '',
            player => defined $params->{player} ? $params->{player} : '',
        });
    });
}

sub _handleWebLivePage {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    $params ||= {};
    my $profiles = _getProfiles();
    $params->{profilesJson}     = to_json($profiles);
    $params->{defaultProfileId} = $prefs->get('defaultProfileId') || ($profiles->[0]{id} || 'default');
    $params->{selectedPlayer}   = _resolveWebPlayerId($client, $params);
    return Slim::Web::HTTP::filltemplatefile('plugins/OmniFlow/live.html', $params);
}

sub _handleWebLiveFeed {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    my $pid = _resolveWebPlayerId($client, $params);
    my $payload = eval { getLiveDstmFeed($pid) }
        || { status => 'error', error => 'internal_error' };
    return _sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload);
}

sub _handleWebProfileSwitch {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    return _runWebPostAction($client, $params, $callback, $httpClient, $response, 'Error switching player profile', 1, sub {
        return setPlayerProfile({
            player    => _resolveWebPlayerId($client, $params),
            profileId => defined $params->{profileId} ? $params->{profileId} : '',
        });
    });
}

sub _handleWebLiveMixFromHere {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    return _runWebPostAction($client, $params, $callback, $httpClient, $response, 'Error starting mix from here', 1, sub {
        return startMixFromHere({
            player     => _resolveWebPlayerId($client, $params),
            track_id   => $params->{track_id},
            url        => $params->{url},
            profile_id => $params->{profileId},
        });
    });
}

sub _handleWebLiveReplace {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    return _runWebPostAction($client, $params, $callback, $httpClient, $response, 'Error replacing live DSTM track', 1, sub {
        return replaceLiveDstmTrack({
            player       => _resolveWebPlayerId($client, $params),
            seq          => defined $params->{seq} ? $params->{seq} : '',
            replaceIndex => defined $params->{replaceIndex} ? $params->{replaceIndex} : '0',
            candidateUrl => defined $params->{candidateUrl} ? $params->{candidateUrl} : '',
        });
    });
}

sub _handleWebLiveReplaceAlbum {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    return _runWebPostAction($client, $params, $callback, $httpClient, $response, 'Error replacing live DSTM album', 1, sub {
        return replaceLiveDstmAlbum({
            player            => _resolveWebPlayerId($client, $params),
            seq               => defined $params->{seq} ? $params->{seq} : '',
            albumIndex        => defined $params->{albumIndex} ? $params->{albumIndex} : '0',
            candidateAlbumKey => defined $params->{candidateAlbumKey} ? $params->{candidateAlbumKey} : '',
            candidateUrl      => defined $params->{candidateUrl} ? $params->{candidateUrl} : '',
        });
    });
}

sub _handleWebProfileExclude {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    return _runWebPostAction($client, $params, $callback, $httpClient, $response, 'Error excluding token from profile', 1, sub {
        return excludeFromProfile({
            profileId => defined $params->{profileId} ? $params->{profileId} : '',
            player    => _resolveWebPlayerId($client, $params),
            field     => defined $params->{field} ? $params->{field} : '',
            action    => defined $params->{action} ? $params->{action} : 'add',
            value     => defined $params->{value} ? $params->{value} : '',
        });
    });
}

sub setProfileEzSettings { return Plugins::OmniFlow::EzMode::setProfileEzSettings(@_); }
sub _handleWebProfileEz { return Plugins::OmniFlow::EzMode::handleWebProfileEz(@_); }
sub exportBackupData { return Plugins::OmniFlow::Backup::exportBackupData(@_); }
sub _clampBackupInt { return Plugins::OmniFlow::Backup::_clampBackupInt(@_); }
sub importBackupData { return Plugins::OmniFlow::Backup::importBackupData(@_); }
sub _handleWebBackupExport { return Plugins::OmniFlow::Backup::_handleWebBackupExport(@_); }
sub _handleWebBackupImport { return Plugins::OmniFlow::Backup::_handleWebBackupImport(@_); }
sub _finalizeHitsMixSelection { return Plugins::OmniFlow::HitsMix::finalizeHitsMixSelection(@_); }
sub _handleWebHitsBasket { return Plugins::OmniFlow::HitsMix::handleWebBasket(@_); }
sub _handleWebHitsArtists { return Plugins::OmniFlow::HitsMix::handleWebArtists(@_); }
sub _handleWebHitsBuild { return Plugins::OmniFlow::HitsMix::handleWebBuild(@_); }
sub _trackInfoHitsMixMenu { return Plugins::OmniFlow::HitsMix::buildTrackInfoMenuItem(@_); }

1;
