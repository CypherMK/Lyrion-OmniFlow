package Plugins::OmniFlow::MixSource::MusicIP;

use strict;
use warnings;

use Encode ();
use Time::HiRes qw(tv_interval);
use URI::Escape qw(uri_escape uri_escape_utf8);
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Misc;

sub _fetchMusicIpMix {
    my ($state) = @_;

    if (!$state->{albumMode} && !$state->{artistHighlightsMode} && scalar @{$state->{selected}} >= $state->{wanted}) {
        Plugins::OmniFlow::Plugin::_finalizeSelection($state);
        return;
    }

    if ($state->{attempt} >= $state->{maxRetries}) {
        Plugins::OmniFlow::Plugin::_finalizeSelection($state);
        return;
    }

    my $profile   = $state->{profile} || Plugins::OmniFlow::Plugin::_buildLegacyProfile();
    my $fallback  = $profile->{fallbackBehavior} || 'retry_next_seed';
    my $seedTrack = Plugins::OmniFlow::Plugin::_pickSeedForAttempt($state);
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
    elsif ($state->{artistHighlightsMode} || ($state->{albumMode} && ($state->{albumSeedMode} || 'single') eq 'single' && ($state->{maxRetries} || 1) <= 1)) {
        my $baseSize = $profile->{mixSize} || 50;
        $sizeOverride = $baseSize < 150 ? 150 : $baseSize;
    }

    if (!$state->{albumMode} && $fallback eq 'widen_variety') {
        $variety = $variety + ($state->{attempt} * 2);
        $variety = 9 if $variety > 9;
    }
    elsif ($seedRetry > 0 || (!$state->{albumMode} && $hasSmallView && $state->{attempt} > 0)) {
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
    my $timeout = Plugins::OmniFlow::Plugin::_prefs()->get('httpTimeoutSec') || 10;
    if ($state->{dryRun} && $state->{testJobId} && Plugins::OmniFlow::Plugin::_profileTestJobs()->{$state->{testJobId}}) {
        my $job = Plugins::OmniFlow::Plugin::_profileTestJobs()->{$state->{testJobId}};
        my $rem = ($job->{timeLimitSec} || 30) - tv_interval($job->{startedAt});
        $rem = 1 if $rem < 1;
        $timeout = int($rem) if $rem < $timeout;
        $timeout = 1 if $timeout < 1;
    }

    Plugins::OmniFlow::Plugin::_log()->info(sprintf(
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
                Plugins::OmniFlow::Plugin::_runGuarded($state, 'MusicIP HTTP response', sub {
                    _handleMusicIpResponse($state, $seedTrack, $response->content);
                });
            },
            sub {
                my ($httpObj, $error) = @_;
                Plugins::OmniFlow::Plugin::_runGuarded($state, 'MusicIP HTTP error handler', sub {
                    # Some legacy MusicIP servers expect ISO-8859-1 instead of UTF-8 for accented filenames
                    if (
                        !$isLatin1
                        && ($error || '') =~ /\b500\b/
                        && !$state->{latin1Retried}->{$seedUrl}
                    ) {
                        my $rawPath = Plugins::OmniFlow::Plugin::_translatePath(
                            Plugins::OmniFlow::Plugin::_urlToFilePath($seedUrl),
                            Plugins::OmniFlow::Plugin::_prefs()->get('lmsPathPrefix'),
                            Plugins::OmniFlow::Plugin::_prefs()->get('musicipPathPrefix')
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
                            Plugins::OmniFlow::Plugin::_log()->info("Retrying MusicIP with ISO-8859-1 path encoding: $latin1Url");
                            $self->($self, $latin1Url, 1);
                            return;
                        }
                    }
                    Plugins::OmniFlow::Plugin::_log()->error("MusicIP request failed: $error");
                    $state->{consecutiveMixErrors} = ($state->{consecutiveMixErrors} || 0) + 1;
                    if ($state->{consecutiveMixErrors} >= 3) {
                        Plugins::OmniFlow::Plugin::_log()->warn(sprintf(
                            'Aborting remaining mix attempts after %d consecutive MusicIP error(s).',
                            $state->{consecutiveMixErrors}
                        ));
                        Plugins::OmniFlow::Plugin::_finalizeSelection($state);
                        return;
                    }
                    Plugins::OmniFlow::Plugin::_fetchNextMixBatch($state);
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
    $profile ||= Plugins::OmniFlow::Plugin::_buildLegacyProfile();

    my $host       = Plugins::OmniFlow::Plugin::_prefs()->get('musicipHost') || '127.0.0.1';
    my $port       = Plugins::OmniFlow::Plugin::_prefs()->get('musicipPort') || 10002;
    my $size       = defined $sizeOverride ? $sizeOverride : ($profile->{mixSize} || 50);
    my $style      = defined $profile->{style} ? $profile->{style} : 140;
    my $mixGenre   = $profile->{mixGenre} ? 1 : 0;
    my $rejectSize = defined $rejectSizeOverride
        ? $rejectSizeOverride
        : (defined $profile->{rejectSize} ? $profile->{rejectSize} : 12);
    my $rejectType = Plugins::OmniFlow::Plugin::_normalizeRejectType($profile->{rejectType});

    my $lmsPath = Plugins::OmniFlow::Plugin::_urlToFilePath($seedTrack->url);
    my $mipPath = Plugins::OmniFlow::Plugin::_translatePath(
        $lmsPath,
        Plugins::OmniFlow::Plugin::_prefs()->get('lmsPathPrefix'),
        Plugins::OmniFlow::Plugin::_prefs()->get('musicipPathPrefix')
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
    $state->{consecutiveMixErrors} = 0;
    my $st = $state->{skipStats};
    my @lines = grep { defined $_ && $_ !~ /^\s*$/ } split(/\r?\n/, $body || '');
    $st->{lines} += scalar(@lines);
    Plugins::OmniFlow::Plugin::_log()->info('MusicIP returned ' . scalar(@lines) . ' candidate path(s).');

    my @resolved;
    my %inResponse;
    for my $rawPath (@lines) {
        $rawPath =~ s/^\s+|\s+$//g;
        my $lmsPath = Plugins::OmniFlow::Plugin::_translatePath(
            $rawPath,
            Plugins::OmniFlow::Plugin::_prefs()->get('musicipPathPrefix'),
            Plugins::OmniFlow::Plugin::_prefs()->get('lmsPathPrefix')
        );
        my $url = Slim::Utils::Misc::fileURLFromPath($lmsPath);
        if ($state->{albumMode} || $state->{artistHighlightsMode}) {
            if (($state->{seedUrlSet} && $state->{seedUrlSet}->{$url}) || $inResponse{$url}++) {
                $st->{dups}++;
                next;
            }
        }
        else {
            if ($state->{seenUrls}->{$url}) {
                $st->{dups}++;
                next;
            }
            $state->{seenUrls}->{$url} = 1;
        }
        push @resolved, { lmsPath => $lmsPath, url => $url };
    }

    Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($state, $seedTrack, \@resolved, 'MusicIP');
}

1;
