package Plugins::OmniFlow::Backup;

use strict;
use warnings;

sub exportBackupData {
    my ($opts) = @_;
    $opts ||= {};
    my $includeSecrets = (defined $opts->{includeSecrets} && "$opts->{includeSecrets}" =~ /^1$/) ? 1 : 0;
    my $profiles = Plugins::OmniFlow::Plugin::_getProfiles();
    my $defaultId = Plugins::OmniFlow::Plugin::_sanitizeProfileId(Plugins::OmniFlow::Plugin::_prefs()->get('defaultProfileId') || ($profiles->[0]{id} || 'default'));
    my @gmt = gmtime(time);
    my $exportedAt = sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ', $gmt[5] + 1900, $gmt[4] + 1, $gmt[3], $gmt[2], $gmt[1], $gmt[0]);

    my $lbUser  = defined Plugins::OmniFlow::Plugin::_prefs()->get('listenbrainzUsername') ? (Plugins::OmniFlow::Plugin::_prefs()->get('listenbrainzUsername') . '') : '';
    my $lbToken = defined Plugins::OmniFlow::Plugin::_prefs()->get('listenbrainzToken')    ? (Plugins::OmniFlow::Plugin::_prefs()->get('listenbrainzToken') . '')    : '';
    my $lfmUser = defined Plugins::OmniFlow::Plugin::_prefs()->get('lastfmUsername')       ? (Plugins::OmniFlow::Plugin::_prefs()->get('lastfmUsername') . '')       : '';
    my $lfmKey  = defined Plugins::OmniFlow::Plugin::_prefs()->get('lastfmApiKey')         ? (Plugins::OmniFlow::Plugin::_prefs()->get('lastfmApiKey') . '')         : '';
    my $mipHost = defined Plugins::OmniFlow::Plugin::_prefs()->get('musicipHost')          ? (Plugins::OmniFlow::Plugin::_prefs()->get('musicipHost') . '')          : '127.0.0.1';
    my $blsHost = defined Plugins::OmniFlow::Plugin::_prefs()->get('blissHost')            ? (Plugins::OmniFlow::Plugin::_prefs()->get('blissHost') . '')            : '127.0.0.1';
    my $amHost  = defined Plugins::OmniFlow::Plugin::_prefs()->get('audiomuseHost')        ? (Plugins::OmniFlow::Plugin::_prefs()->get('audiomuseHost') . '')        : '127.0.0.1';
    my $amSrv   = defined Plugins::OmniFlow::Plugin::_prefs()->get('audiomuseServer')      ? (Plugins::OmniFlow::Plugin::_prefs()->get('audiomuseServer') . '')      : '';
    my $mipPre  = defined Plugins::OmniFlow::Plugin::_prefs()->get('musicipPathPrefix')    ? (Plugins::OmniFlow::Plugin::_prefs()->get('musicipPathPrefix') . '')    : '';
    my $lmsPre  = defined Plugins::OmniFlow::Plugin::_prefs()->get('lmsPathPrefix')        ? (Plugins::OmniFlow::Plugin::_prefs()->get('lmsPathPrefix') . '')        : '';

    my %general = (
        musicipHost          => $mipHost,
        musicipPort          => int(Plugins::OmniFlow::Plugin::_prefs()->get('musicipPort') || 10002),
        blissHost            => $blsHost,
        blissPort            => int(Plugins::OmniFlow::Plugin::_prefs()->get('blissPort') || 12000),
        audiomuseHost        => $amHost,
        audiomusePort        => int(Plugins::OmniFlow::Plugin::_prefs()->get('audiomusePort') || 8000),
        audiomuseUseHttps    => Plugins::OmniFlow::Plugin::_prefs()->get('audiomuseUseHttps') ? 1 : 0,
        audiomuseServer      => $amSrv,
        httpTimeoutSec       => int(Plugins::OmniFlow::Plugin::_prefs()->get('httpTimeoutSec') || 10),
        ratingSource         => (Plugins::OmniFlow::Plugin::_prefs()->get('ratingSource') || 'lms_persistent') . '',
        musicipPathPrefix    => $mipPre,
        lmsPathPrefix        => $lmsPre,
        tasteCacheHours      => int(Plugins::OmniFlow::Plugin::_prefs()->get('tasteCacheHours') || 24),
        popularityCacheDays  => int(Plugins::OmniFlow::Plugin::_prefs()->get('popularityCacheDays') || 30),
        yearCacheDays        => int(Plugins::OmniFlow::Plugin::_prefs()->get('yearCacheDays') || 90),
        listenbrainzUsername => $lbUser,
        lastfmUsername       => $lfmUser,
        debugLogging         => Plugins::OmniFlow::Plugin::_prefs()->get('debugLogging') ? 1 : 0,
    );
    if ($includeSecrets && length($lbToken)) {
        $general{listenbrainzToken} = $lbToken;
    }
    if ($includeSecrets && length($lfmKey)) {
        $general{lastfmApiKey} = $lfmKey;
    }

    return {
        schema           => 'omniflow-backup-v1',
        pluginVersion    => $Plugins::OmniFlow::Plugin::VERSION,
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

    my $decoded = eval { Plugins::OmniFlow::Plugin::from_json($raw) };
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
        my $baseId = Plugins::OmniFlow::Plugin::_sanitizeProfileId($item->{id} || $item->{name} || 'profile');
        my $uniqueId = $baseId;
        my $suffix = 2;
        while ($seen{$uniqueId}) {
            $uniqueId = $baseId . '_' . $suffix++;
        }
        $seen{$uniqueId} = 1;
        push @imported, Plugins::OmniFlow::Plugin::_sanitizeProfile($item, $uniqueId);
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

        my $mipHost = $trim->($rawGeneral->{musicipHost}, Plugins::OmniFlow::Plugin::_prefs()->get('musicipHost') // '127.0.0.1');
        $mipHost = '127.0.0.1' unless length $mipHost;
        my $blsHost = $trim->($rawGeneral->{blissHost}, Plugins::OmniFlow::Plugin::_prefs()->get('blissHost') // '127.0.0.1');
        $blsHost = '127.0.0.1' unless length $blsHost;
        my $amHost = $trim->($rawGeneral->{audiomuseHost}, Plugins::OmniFlow::Plugin::_prefs()->get('audiomuseHost') // '127.0.0.1');
        $amHost = '127.0.0.1' unless length $amHost;

        Plugins::OmniFlow::Plugin::_prefs()->set('musicipHost', $mipHost);
        Plugins::OmniFlow::Plugin::_prefs()->set('musicipPort', _clampBackupInt($rawGeneral->{musicipPort}, int(Plugins::OmniFlow::Plugin::_prefs()->get('musicipPort') || 10002), 1, 65535));
        Plugins::OmniFlow::Plugin::_prefs()->set('blissHost', $blsHost);
        Plugins::OmniFlow::Plugin::_prefs()->set('blissPort', _clampBackupInt($rawGeneral->{blissPort}, int(Plugins::OmniFlow::Plugin::_prefs()->get('blissPort') || 12000), 1, 65535));
        Plugins::OmniFlow::Plugin::_prefs()->set('audiomuseHost', $amHost);
        Plugins::OmniFlow::Plugin::_prefs()->set('audiomusePort', _clampBackupInt($rawGeneral->{audiomusePort}, int(Plugins::OmniFlow::Plugin::_prefs()->get('audiomusePort') || 8000), 1, 65535));
        if (exists $rawGeneral->{audiomuseUseHttps}) {
            Plugins::OmniFlow::Plugin::_prefs()->set('audiomuseUseHttps', $rawGeneral->{audiomuseUseHttps} ? 1 : 0);
        }
        if (exists $rawGeneral->{audiomuseServer}) {
            Plugins::OmniFlow::Plugin::_prefs()->set('audiomuseServer', $trim->($rawGeneral->{audiomuseServer}, ''));
        }
        Plugins::OmniFlow::Plugin::_prefs()->set('httpTimeoutSec', _clampBackupInt($rawGeneral->{httpTimeoutSec}, int(Plugins::OmniFlow::Plugin::_prefs()->get('httpTimeoutSec') || 10), 1, 120));

        my $rs = defined $rawGeneral->{ratingSource} ? "$rawGeneral->{ratingSource}" : (Plugins::OmniFlow::Plugin::_prefs()->get('ratingSource') || 'lms_persistent');
        $rs = (Plugins::OmniFlow::Plugin::_prefs()->get('ratingSource') || 'lms_persistent') unless $rs =~ /^(?:lms_persistent|ratings_light|trackstat)$/;
        Plugins::OmniFlow::Plugin::_prefs()->set('ratingSource', $rs);

        Plugins::OmniFlow::Plugin::_prefs()->set('musicipPathPrefix', $trim->($rawGeneral->{musicipPathPrefix}, Plugins::OmniFlow::Plugin::_prefs()->get('musicipPathPrefix') // ''));
        Plugins::OmniFlow::Plugin::_prefs()->set('lmsPathPrefix', $trim->($rawGeneral->{lmsPathPrefix}, Plugins::OmniFlow::Plugin::_prefs()->get('lmsPathPrefix') // ''));
        Plugins::OmniFlow::Plugin::_prefs()->set('tasteCacheHours', _clampBackupInt($rawGeneral->{tasteCacheHours}, int(Plugins::OmniFlow::Plugin::_prefs()->get('tasteCacheHours') || 24), 1, 168));
        Plugins::OmniFlow::Plugin::_prefs()->set('popularityCacheDays', _clampBackupInt($rawGeneral->{popularityCacheDays}, int(Plugins::OmniFlow::Plugin::_prefs()->get('popularityCacheDays') || 30), 1, 180));
        Plugins::OmniFlow::Plugin::_prefs()->set('yearCacheDays', _clampBackupInt($rawGeneral->{yearCacheDays}, int(Plugins::OmniFlow::Plugin::_prefs()->get('yearCacheDays') || 90), 1, 365));
        Plugins::OmniFlow::Plugin::_prefs()->set('listenbrainzUsername', $trim->($rawGeneral->{listenbrainzUsername}, Plugins::OmniFlow::Plugin::_prefs()->get('listenbrainzUsername') // ''));
        Plugins::OmniFlow::Plugin::_prefs()->set('lastfmUsername', $trim->($rawGeneral->{lastfmUsername}, Plugins::OmniFlow::Plugin::_prefs()->get('lastfmUsername') // ''));
        if (exists $rawGeneral->{debugLogging}) {
            Plugins::OmniFlow::Plugin::_prefs()->set('debugLogging', $rawGeneral->{debugLogging} ? 1 : 0);
        }
        my $incomingLbToken = $trim->($rawGeneral->{listenbrainzToken}, '');
        if (length $incomingLbToken) {
            Plugins::OmniFlow::Plugin::_prefs()->set('listenbrainzToken', $incomingLbToken);
        }
        my $incomingKey = $trim->($rawGeneral->{lastfmApiKey}, '');
        if (length $incomingKey) {
            Plugins::OmniFlow::Plugin::_prefs()->set('lastfmApiKey', $incomingKey);
        }
        $generalRestored = 1;
    }

    my @final;
    my $addedCount = 0;
    my $replacedCount = 0;
    if ($mode eq 'merge_profiles') {
        my $existing = Plugins::OmniFlow::Plugin::_getProfiles();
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
        ? Plugins::OmniFlow::Plugin::_sanitizeProfileId(Plugins::OmniFlow::Plugin::_prefs()->get('defaultProfileId') || $final[0]{id})
        : (defined $incomingDefaultId ? Plugins::OmniFlow::Plugin::_sanitizeProfileId($incomingDefaultId) : $final[0]{id});
    unless (grep { $_->{id} eq $defaultId } @final) {
        $defaultId = $final[0]{id};
    }

    Plugins::OmniFlow::Plugin::_prefs()->set('profilesJson', Plugins::OmniFlow::Plugin::to_json(\@final));
    Plugins::OmniFlow::Plugin::_prefs()->set('defaultProfileId', $defaultId);
    Plugins::OmniFlow::Plugin::onSettingsSaved();

    Plugins::OmniFlow::Plugin::_log()->info(sprintf(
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
        general          => Plugins::OmniFlow::Plugin::exportBackupData({ includeSecrets => 0 })->{general},
        profiles         => \@final,
    };
}

sub _handleWebBackupExport {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (Plugins::OmniFlow::Plugin::_isNonPostHttpRequest($httpClient, $response)) {
        return Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $payload = eval {
        my @gmt = gmtime(time);
        my $stamp = sprintf('%04d-%02d-%02d', $gmt[5] + 1900, $gmt[4] + 1, $gmt[3]);
        my $incFlag = (defined $params->{includeSecrets} && "$params->{includeSecrets}" =~ /^1$/) ? 1 : 0;
        my $data = Plugins::OmniFlow::Plugin::exportBackupData({ includeSecrets => $incFlag });
        return {
            status   => 'ok',
            filename => 'omniflow-backup-' . $stamp . '.json',
            backup   => $data,
        };
    };
    if (!$payload) {
        Plugins::OmniFlow::Plugin::_log()->error('Error exporting backup: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
    }
    my $httpCode = ($payload->{status} && $payload->{status} eq 'ok') ? 200 : 500;
    return Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload, $httpCode);
}

sub _handleWebBackupImport {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (Plugins::OmniFlow::Plugin::_isNonPostHttpRequest($httpClient, $response)) {
        return Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $payload = eval {
        importBackupData({
            json => defined $params->{backupJson} ? $params->{backupJson} : '',
            mode => defined $params->{mode} ? $params->{mode} : 'full',
        });
    };
    if (!$payload) {
        Plugins::OmniFlow::Plugin::_log()->error('Error importing backup: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
    }
    my $httpCode = ($payload->{status} && $payload->{status} eq 'ok') ? 200 : ($payload->{error} && $payload->{error} eq 'internal_error' ? 500 : 400);
    return Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload, $httpCode);
}

1;
