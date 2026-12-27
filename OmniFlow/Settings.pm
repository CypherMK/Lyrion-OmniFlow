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

    my $libGenres = eval { Plugins::OmniFlow::Plugin::_getLibraryGenresWithCounts(60) };
    $params->{libraryGenres} = ($libGenres && ref $libGenres eq 'ARRAY') ? $libGenres : [];

    my @players;
    eval {
        require Slim::Player::Client;
        for my $c (sort { lc(($a->can('name') ? $a->name : '') || $a->id) cmp lc(($b->can('name') ? $b->name : '') || $b->id) } Slim::Player::Client::clients()) {
            next unless $c && $c->can('id');
            push @players, {
                id   => $c->id,
                name => ($c->can('name') && $c->name) ? $c->name : $c->id,
            };
        }
    };
    $params->{players} = \@players;
    $params->{activePlayerId} = ($client && $client->can('id')) ? $client->id : '';

    my $lbUser  = $prefs->get('listenbrainzUsername') || '';
    my $lfmUser = $prefs->get('lastfmUsername') || '';
    my $lfmKey  = $prefs->get('lastfmApiKey') || '';
    $lbUser  =~ s/^\s+|\s+$//g;
    $lfmUser =~ s/^\s+|\s+$//g;
    $lfmKey  =~ s/^\s+|\s+$//g;
    $params->{hasLbUser}         = length($lbUser) ? 1 : 0;
    $params->{hasLfmCreds}       = (length($lfmUser) && length($lfmKey)) ? 1 : 0;
    $params->{hasLfmKey}         = length($lfmKey) ? 1 : 0;
    $params->{globalTasteSource} = $prefs->get('tasteSource') || 'off';
    $params->{globalTasteRange}  = $prefs->get('tasteRange') || 'year';
    $params->{globalTasteLevel}  = $prefs->get('tasteLevel') || 'artist';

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
