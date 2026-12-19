package Plugins::OmniFlow::Settings;

use strict;
use warnings;
use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;

my $prefs = preferences('plugin.omniflow');

sub name {
    return Slim::Web::HTTP::CSRF->protectName('PLUGIN_OMNIFLOW');
}

sub page {
    return Slim::Web::HTTP::CSRF->protectURI('plugins/OmniFlow/settings/basic.html');
}

sub prefs {
    return (
        $prefs,
        qw(
            musicipHost
            musicipPort
            httpTimeoutSec
            minRating
            unratedMode
            unratedRatioCount
            unratedRatioInterval
            trackRepeatDays
            excludedGenres
            excludedArtists
            excludedPathPatterns
            excludedTitleKeywords
            excludeCompilations
            minDurationSec
            maxDurationSec
            ratingSource
            mixSize
            tracksToAdd
            style
            variety
            mixGenre
            rejectSize
            rejectType
            artistCooldown
            albumCooldown
            trackCooldown
            maxRetries
            fallbackBehavior
            musicipPathPrefix
            lmsPathPrefix
            debugLogging
            tasteSource
            tasteWeight
            tasteCacheHours
            tasteRange
            listenbrainzUsername
            lastfmUsername
            lastfmApiKey
        )
    );
}

1;
