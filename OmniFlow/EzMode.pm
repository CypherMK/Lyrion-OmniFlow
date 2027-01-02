package Plugins::OmniFlow::EzMode;

use strict;
use warnings;

my %PRESETS = (
    1 => {
        minRating                         => 60,
        unratedMode                       => 'ratio',
        unratedRatioCount                 => 1,
        unratedRatioInterval              => 10,
        popularityMode                    => 'only',
        popularityStrictness              => 'normal',
        popularitySource                  => 'auto',
        artistTrackFocus                  => 'artist_hits',
        artistTopLimit                    => 5,
        ratingBiasTarget                  => 80,
        ratingBiasPct                     => 80,
        lastPlayedBiasMode                => 'off',
        lastPlayedBiasStrength            => 0,
        playCountBiasMode                 => 'higher',
        playCountBiasStrength             => 40,
        addedBiasMode                     => 'off',
        addedBiasStrength                 => 0,
        journeyMode                       => 'off',
        driftStrength                     => 10,
        seedJumpInterval                  => 15,
        mixSize                           => 40,
        style                             => 180,
        variety                           => 1,
        mixGenre                          => 1,
        fallbackBehavior                  => 'retry_next_seed',
        maxRetries                        => 3,
        audiomuseEngine                   => 'musicnn',
        audiomuseMoodSimilarity           => 1,
        audiomuseVocalMode                => 'mixed',
        audiomuseRadiusSimilarity         => 0,
        audiomuseRadialSpread             => 0.35,
        audiomuseTextQuery                => '',
        audiomuseAlchemyTemp              => 1,
        audiomuseAlchemySubtractExcluded  => 0,
        audiomuseAlchemySubtractDist      => 0.2,
    },
    2 => {
        minRating                         => 60,
        unratedMode                       => 'ratio',
        unratedRatioCount                 => 1,
        unratedRatioInterval              => 8,
        popularityMode                    => 'only',
        popularityStrictness              => 'relaxed',
        popularitySource                  => 'auto',
        artistTrackFocus                  => 'artist_hits',
        artistTopLimit                    => 10,
        ratingBiasTarget                  => 80,
        ratingBiasPct                     => 60,
        lastPlayedBiasMode                => 'least_recent',
        lastPlayedBiasStrength            => 10,
        playCountBiasMode                 => 'higher',
        playCountBiasStrength             => 20,
        addedBiasMode                     => 'off',
        addedBiasStrength                 => 0,
        journeyMode                       => 'off',
        driftStrength                     => 15,
        seedJumpInterval                  => 12,
        mixSize                           => 45,
        style                             => 165,
        variety                           => 2,
        mixGenre                          => 0,
        fallbackBehavior                  => 'retry_next_seed',
        maxRetries                        => 3,
        audiomuseEngine                   => 'musicnn',
        audiomuseMoodSimilarity           => 1,
        audiomuseVocalMode                => 'mixed',
        audiomuseRadiusSimilarity         => 0,
        audiomuseRadialSpread             => 0.35,
        audiomuseTextQuery                => '',
        audiomuseAlchemyTemp              => 1,
        audiomuseAlchemySubtractExcluded  => 0,
        audiomuseAlchemySubtractDist      => 0.2,
    },
    3 => {
        minRating                         => 60,
        unratedMode                       => 'ratio',
        unratedRatioCount                 => 1,
        unratedRatioInterval              => 6,
        popularityMode                    => 'prefer',
        popularityStrictness              => 'normal',
        popularitySource                  => 'auto',
        artistTrackFocus                  => 'off',
        artistTopLimit                    => 5,
        ratingBiasTarget                  => 80,
        ratingBiasPct                     => 40,
        lastPlayedBiasMode                => 'least_recent',
        lastPlayedBiasStrength            => 20,
        playCountBiasMode                 => 'off',
        playCountBiasStrength             => 0,
        addedBiasMode                     => 'off',
        addedBiasStrength                 => 0,
        journeyMode                       => 'drift',
        driftStrength                     => 20,
        seedJumpInterval                  => 10,
        mixSize                           => 50,
        style                             => 150,
        variety                           => 2,
        mixGenre                          => 0,
        fallbackBehavior                  => 'retry_next_seed',
        maxRetries                        => 3,
        audiomuseEngine                   => 'musicnn',
        audiomuseMoodSimilarity           => 1,
        audiomuseVocalMode                => 'mixed',
        audiomuseRadiusSimilarity         => 0,
        audiomuseRadialSpread             => 0.35,
        audiomuseTextQuery                => '',
        audiomuseAlchemyTemp              => 1,
        audiomuseAlchemySubtractExcluded  => 0,
        audiomuseAlchemySubtractDist      => 0.2,
    },
    4 => {
        minRating                         => 60,
        unratedMode                       => 'ratio',
        unratedRatioCount                 => 1,
        unratedRatioInterval              => 5,
        popularityMode                    => 'prefer',
        popularityStrictness              => 'relaxed',
        popularitySource                  => 'auto',
        artistTrackFocus                  => 'off',
        artistTopLimit                    => 5,
        ratingBiasTarget                  => 80,
        ratingBiasPct                     => 20,
        lastPlayedBiasMode                => 'least_recent',
        lastPlayedBiasStrength            => 30,
        playCountBiasMode                 => 'off',
        playCountBiasStrength             => 0,
        addedBiasMode                     => 'off',
        addedBiasStrength                 => 0,
        journeyMode                       => 'drift',
        driftStrength                     => 40,
        seedJumpInterval                  => 8,
        mixSize                           => 50,
        style                             => 140,
        variety                           => 3,
        mixGenre                          => 0,
        fallbackBehavior                  => 'retry_next_seed',
        maxRetries                        => 3,
        audiomuseEngine                   => 'musicnn',
        audiomuseMoodSimilarity           => 1,
        audiomuseVocalMode                => 'mixed',
        audiomuseRadiusSimilarity         => 0,
        audiomuseRadialSpread             => 0.35,
        audiomuseTextQuery                => '',
        audiomuseAlchemyTemp              => 1,
        audiomuseAlchemySubtractExcluded  => 0,
        audiomuseAlchemySubtractDist      => 0.2,
    },
    5 => {
        minRating                         => 50,
        unratedMode                       => 'ratio',
        unratedRatioCount                 => 1,
        unratedRatioInterval              => 3,
        popularityMode                    => 'off',
        popularityStrictness              => 'normal',
        popularitySource                  => 'auto',
        artistTrackFocus                  => 'off',
        artistTopLimit                    => 5,
        ratingBiasTarget                  => 80,
        ratingBiasPct                     => 0,
        lastPlayedBiasMode                => 'least_recent',
        lastPlayedBiasStrength            => 40,
        playCountBiasMode                 => 'lower',
        playCountBiasStrength             => 20,
        addedBiasMode                     => 'off',
        addedBiasStrength                 => 0,
        journeyMode                       => 'drift',
        driftStrength                     => 65,
        seedJumpInterval                  => 6,
        mixSize                           => 65,
        style                             => 120,
        variety                           => 5,
        mixGenre                          => 0,
        fallbackBehavior                  => 'widen_variety',
        maxRetries                        => 4,
        audiomuseEngine                   => 'musicnn',
        audiomuseMoodSimilarity           => 1,
        audiomuseVocalMode                => 'mixed',
        audiomuseRadiusSimilarity         => 0,
        audiomuseRadialSpread             => 0.35,
        audiomuseTextQuery                => '',
        audiomuseAlchemyTemp              => 1,
        audiomuseAlchemySubtractExcluded  => 0,
        audiomuseAlchemySubtractDist      => 0.2,
    },
    6 => {
        minRating                         => 40,
        unratedMode                       => 'ratio',
        unratedRatioCount                 => 1,
        unratedRatioInterval              => 2,
        popularityMode                    => 'off',
        popularityStrictness              => 'normal',
        popularitySource                  => 'auto',
        artistTrackFocus                  => 'deep_cuts',
        artistTopLimit                    => 5,
        ratingBiasTarget                  => 80,
        ratingBiasPct                     => 0,
        lastPlayedBiasMode                => 'least_recent',
        lastPlayedBiasStrength            => 60,
        playCountBiasMode                 => 'lower',
        playCountBiasStrength             => 50,
        addedBiasMode                     => 'off',
        addedBiasStrength                 => 0,
        journeyMode                       => 'seed_jump',
        driftStrength                     => 75,
        seedJumpInterval                  => 6,
        mixSize                           => 80,
        style                             => 95,
        variety                           => 7,
        mixGenre                          => 0,
        fallbackBehavior                  => 'widen_variety',
        maxRetries                        => 4,
        audiomuseEngine                   => 'musicnn',
        audiomuseMoodSimilarity           => 0,
        audiomuseVocalMode                => 'mixed',
        audiomuseRadiusSimilarity         => 0,
        audiomuseRadialSpread             => 0.35,
        audiomuseTextQuery                => '',
        audiomuseAlchemyTemp              => 1,
        audiomuseAlchemySubtractExcluded  => 0,
        audiomuseAlchemySubtractDist      => 0.2,
    },
    7 => {
        minRating                         => 0,
        unratedMode                       => 'allow',
        unratedRatioCount                 => 1,
        unratedRatioInterval              => 10,
        popularityMode                    => 'off',
        popularityStrictness              => 'normal',
        popularitySource                  => 'auto',
        artistTrackFocus                  => 'deep_cuts',
        artistTopLimit                    => 3,
        ratingBiasTarget                  => 80,
        ratingBiasPct                     => 0,
        lastPlayedBiasMode                => 'least_recent',
        lastPlayedBiasStrength            => 80,
        playCountBiasMode                 => 'lower',
        playCountBiasStrength             => 70,
        addedBiasMode                     => 'off',
        addedBiasStrength                 => 0,
        journeyMode                       => 'seed_jump',
        driftStrength                     => 90,
        seedJumpInterval                  => 4,
        mixSize                           => 100,
        style                             => 70,
        variety                           => 9,
        mixGenre                          => 0,
        fallbackBehavior                  => 'widen_variety',
        maxRetries                        => 5,
        audiomuseEngine                   => 'musicnn',
        audiomuseMoodSimilarity           => 0,
        audiomuseVocalMode                => 'mixed',
        audiomuseRadiusSimilarity         => 0,
        audiomuseRadialSpread             => 0.35,
        audiomuseTextQuery                => '',
        audiomuseAlchemyTemp              => 1,
        audiomuseAlchemySubtractExcluded  => 0,
        audiomuseAlchemySubtractDist      => 0.2,
    },
);

sub controlledFieldKeys {
    return qw(minRating unratedMode unratedRatioCount unratedRatioInterval popularityMode popularityStrictness popularitySource artistTrackFocus artistTopLimit ratingBiasTarget ratingBiasPct lastPlayedBiasMode lastPlayedBiasStrength playCountBiasMode playCountBiasStrength addedBiasMode addedBiasStrength journeyMode driftStrength seedJumpInterval mixSize style variety mixGenre fallbackBehavior maxRetries audiomuseEngine audiomuseMoodSimilarity audiomuseVocalMode audiomuseRadiusSimilarity audiomuseRadialSpread audiomuseTextQuery audiomuseAlchemyTemp audiomuseAlchemySubtractExcluded audiomuseAlchemySubtractDist);
}

sub clampLevel {
    my ($raw) = @_;
    return 4 unless defined $raw && "$raw" =~ /^\s*(-?\d+(?:\.\d+)?)\s*$/;
    my $n = int($1 + 0.5);
    $n = 1 if $n < 1;
    $n = 7 if $n > 7;
    return $n;
}

sub getPresets {
    return \%PRESETS;
}

sub applyPreset {
    my ($profile, $level) = @_;
    return $profile unless $profile && ref $profile eq 'HASH';
    my $lvl = clampLevel(defined $level ? $level : $profile->{ezLevel});
    my $preset = $PRESETS{$lvl} || $PRESETS{4};
    for my $k (keys %$preset) {
        $profile->{$k} = $preset->{$k};
    }
    $profile->{ezMode}  = 1;
    $profile->{ezLevel} = $lvl;
    return $profile;
}

sub sanitizeBackupHash {
    my ($raw) = @_;
    return undef unless $raw && ref $raw eq 'HASH';
    my %clean;
    my $hasAny = 0;
    for my $k (controlledFieldKeys()) {
        if (exists $raw->{$k} && defined $raw->{$k}) {
            $clean{$k} = $raw->{$k};
            $hasAny = 1;
        }
    }
    return $hasAny ? \%clean : undef;
}

sub setProfileEzSettings {
    my ($opts) = @_;
    $opts ||= {};

    my $profiles = Plugins::OmniFlow::Plugin::_getProfiles();
    return { status => 'error', error => 'profile_not_found' } unless $profiles && @$profiles;

    my $rawPid = defined $opts->{profileId} ? "$opts->{profileId}" : '';
    $rawPid =~ s/^\s+|\s+$//g;
    my $targetId = length($rawPid) ? Plugins::OmniFlow::Plugin::_sanitizeProfileId($rawPid) : '';

    if (!length($targetId) && defined $opts->{player} && length("$opts->{player}")) {
        eval {
            my $client = Slim::Player::Client::getClient("$opts->{player}");
            if ($client) {
                my $pState = Plugins::OmniFlow::Plugin::_getClientProfileState($client);
                if ($pState && length($pState->{activeProfileId} || '')) {
                    $targetId = $pState->{activeProfileId};
                }
            }
        };
    }

    my $prefs = Plugins::OmniFlow::Plugin::_prefs();
    my $defId = Plugins::OmniFlow::Plugin::_sanitizeProfileId($prefs->get('defaultProfileId') || ($profiles->[0]{id} || 'default'));
    $targetId = $defId unless length $targetId;

    my $foundIdx = -1;
    for my $i (0 .. $#$profiles) {
        if (($profiles->[$i]{id} || '') eq $targetId) {
            $foundIdx = $i;
            last;
        }
    }
    $foundIdx = 0 if $foundIdx < 0 && !length($rawPid);
    return { status => 'error', error => 'profile_not_found' } if $foundIdx < 0;

    my $wasMode = $profiles->[$foundIdx]{ezMode} ? 1 : 0;
    my $cur = { %{$profiles->[$foundIdx]} };
    my $nextMode = defined $opts->{ezMode} && length("$opts->{ezMode}")
        ? (("$opts->{ezMode}" =~ /^(?:1|true|yes|on)$/i) ? 1 : 0)
        : $wasMode;
    my $nextLevel = (defined $opts->{ezLevel} && length("$opts->{ezLevel}"))
        ? clampLevel($opts->{ezLevel})
        : clampLevel($cur->{ezLevel});

    my $didRestore = 0;
    if ($nextMode && !$wasMode) {
        my %snap;
        for my $k (controlledFieldKeys()) {
            $snap{$k} = $cur->{$k} if exists $cur->{$k};
        }
        $cur->{ezBackup} = \%snap;
    }
    elsif (!$nextMode && $wasMode && ref($cur->{ezBackup}) eq 'HASH') {
        my $bak = delete $cur->{ezBackup};
        for my $k (controlledFieldKeys()) {
            $cur->{$k} = $bak->{$k} if exists $bak->{$k};
        }
        $didRestore = 1;
    }
    elsif (!$nextMode) {
        delete $cur->{ezBackup};
    }

    $cur->{ezMode}  = $nextMode;
    $cur->{ezLevel} = $nextLevel;
    applyPreset($cur, $nextLevel) if $nextMode;

    my $sanitized = Plugins::OmniFlow::Plugin::_sanitizeProfile($cur, $cur->{id});
    my @updated;
    for my $i (0 .. $#$profiles) {
        push @updated, ($i == $foundIdx ? $sanitized : Plugins::OmniFlow::Plugin::_sanitizeProfile($profiles->[$i], $profiles->[$i]{id}));
    }
    $prefs->set('profilesJson', Plugins::OmniFlow::Plugin::to_json(\@updated));

    if (($sanitized->{id} || '') eq $defId) {
        $prefs->set('ezMode', $sanitized->{ezMode} ? 1 : 0);
        $prefs->set('ezLevel', int($sanitized->{ezLevel} || 4));
        if ($sanitized->{ezMode} || $didRestore) {
            for my $k (controlledFieldKeys()) {
                $prefs->set($k, $sanitized->{$k}) if exists $sanitized->{$k};
            }
        }
    }

    Plugins::OmniFlow::Plugin::_log()->info(sprintf(
        "Updated EZ Mode for profile '%s': ezMode=%d, ezLevel=%d, restored=%d (mixSource=%s)",
        ($sanitized->{id} || ''),
        ($sanitized->{ezMode} ? 1 : 0),
        int($sanitized->{ezLevel} || 4),
        $didRestore,
        ($sanitized->{mixSource} || 'musicip')
    ));

    return {
        status      => 'ok',
        profileId   => $sanitized->{id},
        profileName => $sanitized->{name} || $sanitized->{id},
        ezMode      => $sanitized->{ezMode} ? 1 : 0,
        ezLevel     => int($sanitized->{ezLevel} || 4),
        restored    => $didRestore ? 1 : 0,
        mixSource   => $sanitized->{mixSource} || 'musicip',
        profile     => $sanitized,
    };
}

sub handleWebProfileEz {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (Plugins::OmniFlow::Plugin::_isNonPostHttpRequest($httpClient, $response)) {
        return Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $pid = defined $params->{player} && length($params->{player})
        ? $params->{player}
        : (($client && $client->can('id')) ? $client->id : '');
    my $payload = eval {
        setProfileEzSettings({
            player    => $pid,
            profileId => defined $params->{profileId} ? $params->{profileId} : '',
            ezMode    => defined $params->{ezMode}    ? $params->{ezMode}    : '',
            ezLevel   => defined $params->{ezLevel}   ? $params->{ezLevel}   : '',
        });
    };
    my $httpCode;
    if (!$payload) {
        Plugins::OmniFlow::Plugin::_log()->error('Error updating profile EZ Mode: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
        $httpCode = 500;
    }
    elsif ($payload->{status} && $payload->{status} eq 'error') {
        $httpCode = 400;
    }
    return Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload, $httpCode);
}

1;
