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
            defaultProfileId
            profilesJson
        )
    );
}

sub handler {
    my ($class, $client, $params) = @_;

    my @views;
    my $libs = eval {
        require Slim::Music::VirtualLibraries;
        return Slim::Music::VirtualLibraries->getLibraries();
    };
    if ($libs && ref $libs eq 'HASH') {
        for my $id (sort { lc($libs->{$a}->{name} || $a) cmp lc($libs->{$b}->{name} || $b) } keys %$libs) {
            push @views, {
                id   => $id,
                name => $libs->{$id}->{name} || $id,
            };
        }
    }
    $params->{libraryViews} = \@views;

    # Ensure profilesJson always holds a valid JSON array before rendering basic.html
    my $existing = $prefs->get('profilesJson');
    if (!defined $existing || $existing !~ /^\s*\[/) {
        my $fallback = eval {
            require Plugins::OmniFlow::Plugin;
            return Plugins::OmniFlow::Plugin::getProfilesJsonForSettings();
        };
        if (defined $fallback && length $fallback) {
            $prefs->set('profilesJson', $fallback);
        }
    }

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
