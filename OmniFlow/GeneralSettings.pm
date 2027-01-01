package Plugins::OmniFlow::GeneralSettings;

use strict;
use warnings;
use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;

my $prefs = preferences('plugin.omniflow');

sub name {
    return Slim::Web::HTTP::CSRF->protectName('PLUGIN_OMNIFLOW_GENERAL_SETTINGS');
}

sub page {
    return Slim::Web::HTTP::CSRF->protectURI('plugins/OmniFlow/settings/general.html');
}

sub prefs {
    return (
        $prefs,
        qw(
            musicipHost
            musicipPort
            blissHost
            blissPort
            audiomuseHost
            audiomusePort
            audiomuseUseHttps
            audiomuseApiToken
            audiomuseServer
            httpTimeoutSec
            ratingSource
            musicipPathPrefix
            lmsPathPrefix
            debugLogging
            tasteCacheHours
            popularityCacheDays
            yearCacheDays
            listenbrainzUsername
            listenbrainzToken
            lastfmUsername
            lastfmApiKey
        )
    );
}

sub handler {
    my ($class, $client, $params) = @_;

    my $result = $class->SUPER::handler($client, $params);

    if ($params->{saveSettings}) {
        eval {
            require Plugins::OmniFlow::Plugin;
            Plugins::OmniFlow::Plugin::onSettingsSaved();
        };
    }

    return $result;
}

1;
