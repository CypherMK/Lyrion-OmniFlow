package Plugins::OmniFlow::MixSource::Bliss;

use strict;
use warnings;

use Scalar::Util qw(blessed);
use Time::HiRes qw(tv_interval);
use Slim::Control::Request;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Player::Playlist;
use Slim::Schema;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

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
    my $lmsPrefix = Plugins::OmniFlow::Plugin::_prefs()->get('lmsPathPrefix') || '';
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
    my $fullPath = Plugins::OmniFlow::Plugin::_urlToFilePath($track->url);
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
        my $tr = Plugins::OmniFlow::Plugin::_findTrackByUrl($clean);
        return ($tr, Plugins::OmniFlow::Plugin::_urlToFilePath($clean), $clean) if $tr;
        Plugins::OmniFlow::Plugin::_log()->is_debug && Plugins::OmniFlow::Plugin::_log()->debug("Bliss file:// lookup missed in LMS DB: $clean");
        return (undef, Plugins::OmniFlow::Plugin::_urlToFilePath($clean), $clean);
    }

    if ($clean =~ m{^/} || $clean =~ m{^[A-Za-z]:[\\/]}) {
        my $url = Slim::Utils::Misc::fileURLFromPath($clean);
        my $tr = Plugins::OmniFlow::Plugin::_findTrackByUrl($url);
        Plugins::OmniFlow::Plugin::_log()->is_debug && !$tr && Plugins::OmniFlow::Plugin::_log()->debug("Bliss absolute path lookup missed in LMS DB: $clean -> $url");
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
            my $tr = Plugins::OmniFlow::Plugin::_findTrackByUrl($url);
            return ($tr, $candPath, $url) if $tr;
        }
        Plugins::OmniFlow::Plugin::_log()->is_debug && Plugins::OmniFlow::Plugin::_log()->debug("Bliss mediaDirs lookup missed for '$clean' across " . scalar(@$mediaDirsRef) . ' dir(s)');
    }

    my $fallbackPath = '/' . $clean;
    my $fallbackUrl = Slim::Utils::Misc::fileURLFromPath($fallbackPath);
    my $fallbackTrack = Plugins::OmniFlow::Plugin::_findTrackByUrl($fallbackUrl);
    if (Plugins::OmniFlow::Plugin::_log()->is_debug) {
        Plugins::OmniFlow::Plugin::_log()->debug(sprintf(
            'Bliss path fallback for "%s" -> "%s" (found=%d)',
            $clean,
            $fallbackPath,
            ($fallbackTrack ? 1 : 0)
        ));
    }
    return ($fallbackTrack, $fallbackPath, $fallbackUrl);
}

sub _willUseBlissCli {
    my ($seedTrack) = @_;
    my $host = Plugins::OmniFlow::Plugin::_prefs()->get('blissHost') || '127.0.0.1';
    my $port = Plugins::OmniFlow::Plugin::_prefs()->get('blissPort') || 12000;
    my $blissPluginEnabled = Slim::Utils::PluginManager->isEnabled('Plugins::BlissMixer::Plugin') ? 1 : 0;
    if ($seedTrack) {
        $blissPluginEnabled = ($blissPluginEnabled && $seedTrack->can('id') && defined $seedTrack->id) ? 1 : 0;
    }
    return 0 unless $blissPluginEnabled;
    my $lmsAddr = eval {
        require Slim::Utils::Network;
        return Slim::Utils::Network::serverAddr();
    } || '';
    my $isLocalBlissHost = (
        $host eq '127.0.0.1'
        || lc($host) eq 'localhost'
        || (length($lmsAddr) && lc($host) eq lc($lmsAddr))
    );
    return ($isLocalBlissHost && int($port) == 12000) ? 1 : 0;
}

sub _fetchBlissMix {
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
    my $seedTrack = Plugins::OmniFlow::Plugin::_pickSeedForAttempt($state);
    my $seedUrl   = $seedTrack->url;
    my @mediaDirs = _getAudioMediaDirs();

    $state->{triedSeeds}->{$seedUrl} = ($state->{triedSeeds}->{$seedUrl} || 0) + 1;
    $state->{attempt}++;

    my $rawCount = int($profile->{mixSize} || 50);
    my $count = $rawCount;
    if ($count > 50) {
        if (!$state->{blissCountClampLogged}) {
            $state->{blissCountClampLogged} = 1;
            Plugins::OmniFlow::Plugin::_log()->info("Bliss Mixer count clamped from $rawCount to 50 (Bliss API maximum).");
        }
        $count = 50;
    }
    $count = 1 if $count < 1;

    my $seedRel = _trackToBlissPath($seedTrack, \@mediaDirs);
    if (!length $seedRel) {
        Plugins::OmniFlow::Plugin::_log()->warn('Skipping Bliss Mixer seed with empty relative path: ' . ($seedUrl || 'unknown'));
        Plugins::OmniFlow::Plugin::_fetchNextMixBatch($state);
        return;
    }
    my @previous;
    my $playlist = eval { Slim::Player::Playlist::playList($state->{client}) } || [];
    for my $item (reverse @$playlist) {
        my $t = Plugins::OmniFlow::Plugin::_resolveTrackObject($item);
        next unless $t && $t->can('url') && $t->url ne $seedUrl;
        my $rel = _trackToBlissPath($t, \@mediaDirs);
        push @previous, $rel if length $rel;
        last if scalar @previous >= 5;
    }

    my $host    = Plugins::OmniFlow::Plugin::_prefs()->get('blissHost') || '127.0.0.1';
    my $port    = Plugins::OmniFlow::Plugin::_prefs()->get('blissPort') || 12000;
    my $timeout = Plugins::OmniFlow::Plugin::_prefs()->get('httpTimeoutSec') || 10;
    if ($state->{dryRun} && $state->{testJobId} && Plugins::OmniFlow::Plugin::_profileTestJobs()->{$state->{testJobId}}) {
        my $job = Plugins::OmniFlow::Plugin::_profileTestJobs()->{$state->{testJobId}};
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

    if (_willUseBlissCli($seedTrack) || ($blissPluginEnabled && $state->{blissHttpUnreachable})) {
        Plugins::OmniFlow::Plugin::_log()->info(sprintf(
            'Attempt %d/%d requesting Bliss Mixer mix via LMS BlissMixer plugin for seed "%s" (count=%d)',
            $state->{attempt},
            $state->{maxRetries},
            ($seedTrack->title || $seedUrl),
            $count
        ));
        Plugins::OmniFlow::Plugin::_fetchBlissMixerCli($state, $seedTrack, $count, 'list', \@mediaDirs);
        return;
    }

    my $url = sprintf('http://%s:%d/api/mix', $host, $port);

    my @seedTracksPayload = ( $seedRel );
    if ($state->{albumMode} && ($state->{albumSeedMode} || '') eq 'album' && ref $state->{seeds} eq 'ARRAY' && scalar(@{$state->{seeds}}) > 1) {
        my @multi;
        my %seenRel;
        for my $stObj (@{$state->{seeds}}) {
            my $rel = _trackToBlissPath($stObj, \@mediaDirs);
            next if !length($rel) || $seenRel{$rel};
            $seenRel{$rel} = 1;
            push @multi, $rel;
        }
        @seedTracksPayload = @multi if @multi;
    }

    my $payload = {
        count           => $count + 0,
        tracks          => \@seedTracksPayload,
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
    my $jsonBody = Plugins::OmniFlow::Plugin::to_json($payload);

    Plugins::OmniFlow::Plugin::_log()->info(sprintf(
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
            Plugins::OmniFlow::Plugin::_runGuarded($state, 'Bliss Mixer HTTP response', sub {
                _handleBlissHttpResponse($state, $seedTrack, $response->content, \@mediaDirs);
            });
        },
        sub {
            my ($httpObj, $error, $response) = @_;
            Plugins::OmniFlow::Plugin::_runGuarded($state, 'Bliss Mixer HTTP error handler', sub {
                my $errText = defined $error ? "$error" : '';
                my $errCode = (blessed($response) && $response->can('code')) ? eval { $response->code } : undef;
                if (!defined $errCode && $errText =~ /\b([45]\d\d)\b/) {
                    $errCode = $1 + 0;
                }
                my $isHttpStatusError = defined $errCode ? 1 : 0;
                my $isEndpointMissing = (defined $errCode && ($errCode == 404 || $errCode == 405)) ? 1 : 0;
                if ($blissPluginEnabled && (!$isHttpStatusError || $isEndpointMissing)) {
                    $state->{blissHttpUnreachable} = 1;
                    if ($state->{albumMode} && ($state->{albumSeedMode} || '') eq 'album' && ref $state->{seeds} eq 'ARRAY' && scalar(@{$state->{seeds}}) > ($state->{maxRetries} || 1)) {
                        $state->{maxRetries} = scalar(@{$state->{seeds}});
                    }
                    if ($isEndpointMissing) {
                        Plugins::OmniFlow::Plugin::_log()->info("Bliss Mixer HTTP ($url) returned HTTP $errCode; falling back to LMS BlissMixer plugin.");
                    }
                    else {
                        Plugins::OmniFlow::Plugin::_log()->info("Bliss Mixer HTTP ($url) unreachable ($errText); falling back to LMS BlissMixer plugin.");
                    }
                    Plugins::OmniFlow::Plugin::_fetchBlissMixerCli($state, $seedTrack, $count, 'list', \@mediaDirs);
                    return;
                }
                if ($isHttpStatusError) {
                    Plugins::OmniFlow::Plugin::_log()->error("Bliss Mixer HTTP ($url) returned error status ($errCode: $errText); not switching to LMS CLI fallback.");
                }
                else {
                    Plugins::OmniFlow::Plugin::_log()->error("Bliss Mixer request failed: $errText");
                }
                Plugins::OmniFlow::Plugin::_fetchNextMixBatch($state);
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
    $state->{consecutiveMixErrors} = 0;
    $st->{lines} += scalar(@lines);
    Plugins::OmniFlow::Plugin::_log()->info('Bliss Mixer returned ' . scalar(@lines) . ' candidate path(s).');

    my @resolved;
    my %inResponse;
    for my $rawPath (@lines) {
        $rawPath =~ s/^\s+|\s+$//g;
        my ($track, $lmsPath, $url) = _blissPathToTrack($rawPath, $mediaDirsRef);
        if (!$url) {
            $st->{notInDb}++;
            next;
        }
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
        if (!$track) {
            $st->{notInDb}++;
            Plugins::OmniFlow::Plugin::_log()->debug("Skip (not in LMS DB): $lmsPath");
            next;
        }
        push @resolved, {
            track   => $track,
            lmsPath => $lmsPath,
            url     => $url,
        };
    }

    Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($state, $seedTrack, \@resolved, 'Bliss Mixer');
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

    Plugins::OmniFlow::Plugin::_log()->info(sprintf(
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
    my $profile = $state->{profile} || Plugins::OmniFlow::Plugin::_buildLegacyProfile();

    if ($state->{blissDstmTried} || !Plugins::BlissMixer::Plugin->can('_dstmMix')) {
        return 0;
    }

    $state->{blissDstmTried} = 1;
    Plugins::OmniFlow::Plugin::_log()->info('Trying Plugins::BlissMixer::Plugin::_dstmMix as fallback candidate source.');

    my $called = 0;
    my $watchdogSub;
    my $finishDstm = sub {
        my ($urlsRef, $timedOut) = @_;
        return if $called;
        $called = 1;
        if ($watchdogSub) {
            Plugins::OmniFlow::Plugin::_unregisterStateTimer($state, $state, $watchdogSub);
            undef $watchdogSub;
        }
        Plugins::OmniFlow::Plugin::_runGuarded($state, 'Bliss Mixer (_dstmMix)', sub {
            $urlsRef = [] unless ref $urlsRef eq 'ARRAY';
            $st->{lines} += scalar(@$urlsRef);
            if ($timedOut) {
                Plugins::OmniFlow::Plugin::_log()->warn('Bliss Mixer (_dstmMix) timed out waiting for callback; continuing.');
            }
            else {
                Plugins::OmniFlow::Plugin::_log()->info('Bliss Mixer (_dstmMix) returned ' . scalar(@$urlsRef) . ' candidate URL(s).');
            }

            my @resolved;
            my %inResponse;
            for my $u (@$urlsRef) {
                next unless defined $u && length $u;
                if ($state->{albumMode} || $state->{artistHighlightsMode}) {
                    if (($state->{seedUrlSet} && $state->{seedUrlSet}->{$u}) || $inResponse{$u}++) {
                        $st->{dups}++;
                        next;
                    }
                }
                else {
                    if ($state->{seenUrls}->{$u}) {
                        $st->{dups}++;
                        next;
                    }
                    $state->{seenUrls}->{$u} = 1;
                }
                my $track = Plugins::OmniFlow::Plugin::_findTrackByUrl($u);
                if (!$track) {
                    $st->{notInDb}++;
                    next;
                }
                push @resolved, {
                    track   => $track,
                    lmsPath => Plugins::OmniFlow::Plugin::_urlToFilePath($u),
                    url     => $u,
                };
            }

            Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($state, $seedTrack, \@resolved, 'Bliss Mixer');
        });
    };

    my $deadlineSec = (Plugins::OmniFlow::Plugin::_prefs()->get('httpTimeoutSec') || 10) + 15;
    $watchdogSub = sub {
        $finishDstm->([], 1);
    };
    Plugins::OmniFlow::Plugin::_registerStateTimer($state, $state, $watchdogSub);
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
            Plugins::OmniFlow::Plugin::_unregisterStateTimer($state, $state, $watchdogSub);
            undef $watchdogSub;
        }
        Plugins::OmniFlow::Plugin::_log()->warn("Bliss Mixer (_dstmMix) call failed: $@");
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
                Plugins::OmniFlow::Plugin::_unregisterStateTimer($state, $state, $pollSub);
                undef $pollSub;
            }
            Plugins::OmniFlow::Plugin::_runGuarded($state, "Bliss Mixer (LMS plugin $cliCmd)", sub {
                my $loop = $req->getResult('titles_loop');
                $loop = $req->getResult('tracks_loop') unless ref $loop eq 'ARRAY' && @$loop;
                $loop = [] unless ref $loop eq 'ARRAY';
                my $cliCount = $req->getResult('count');
                $st->{lines} += scalar(@$loop);
                my $isCliErr = (!@$loop && eval { $req->isStatusError }) ? 1 : 0;
                if ($isCliErr) {
                    Plugins::OmniFlow::Plugin::_log()->warn('Bliss Mixer (LMS plugin ' . $cliCmd . ') CLI error: ' . (eval { $req->getStatusText } || 'unknown'));
                }
                Plugins::OmniFlow::Plugin::_log()->info("Bliss Mixer (LMS plugin $cliCmd) returned " . scalar(@$loop) . ' candidate track(s).');

                if (!@$loop && $cliCmd eq 'list') {
                    Plugins::OmniFlow::Plugin::_fetchBlissMixerCli($state, $seedTrack, $count, 'mix', $mediaDirsRef);
                    return;
                }
                if ($isCliErr) {
                    $state->{consecutiveMixErrors} = ($state->{consecutiveMixErrors} || 0) + 1;
                    if ($state->{consecutiveMixErrors} >= 3) {
                        Plugins::OmniFlow::Plugin::_log()->warn(sprintf(
                            'Bliss Mixer CLI failed %d consecutive times; stopping remaining retries early.',
                            $state->{consecutiveMixErrors}
                        ));
                        Plugins::OmniFlow::Plugin::_finalizeSelection($state);
                        return;
                    }
                }

                my @resolved;
                my %inResponse;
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
                    if ($state->{albumMode} || $state->{artistHighlightsMode}) {
                        if (($state->{seedUrlSet} && $state->{seedUrlSet}->{$u}) || $inResponse{$u}++) {
                            $st->{dups}++;
                            next;
                        }
                    }
                    else {
                        if ($state->{seenUrls}->{$u}) {
                            $st->{dups}++;
                            next;
                        }
                        $state->{seenUrls}->{$u} = 1;
                    }
                    my $track = Plugins::OmniFlow::Plugin::_findTrackByUrl($u);
                    if (!$track) {
                        $st->{notInDb}++;
                        next;
                    }
                    push @resolved, {
                        track   => $track,
                        lmsPath => Plugins::OmniFlow::Plugin::_urlToFilePath($u),
                        url     => $u,
                    };
                }

                if (!@resolved) {
                    if ($cliCmd eq 'list') {
                        Plugins::OmniFlow::Plugin::_fetchBlissMixerCli($state, $seedTrack, $count, 'mix', $mediaDirsRef);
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

                $state->{consecutiveMixErrors} = 0 if @resolved;
                Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($state, $seedTrack, \@resolved, 'Bliss Mixer');
            });
        };
        $req->callbackFunction($onDone);
        $req->execute();
        if (!$handled && eval { $req->isStatusDone || $req->isStatusError }) {
            $onDone->();
        }
        elsif (!$handled) {
            my $deadline = Time::HiRes::time() + ((Plugins::OmniFlow::Plugin::_prefs()->get('httpTimeoutSec') || 10) + 15);
            $pollSub = sub {
                return if $handled;
                if (eval { $req->isStatusDone || $req->isStatusError }) {
                    $onDone->();
                    return;
                }
                if (Time::HiRes::time() >= $deadline) {
                    Plugins::OmniFlow::Plugin::_log()->warn('Bliss Mixer (LMS plugin) timed out waiting for tracks.');
                    $onDone->();
                    return;
                }
                Slim::Utils::Timers::setTimer($state, Time::HiRes::time() + 0.25, $pollSub);
            };
            Plugins::OmniFlow::Plugin::_registerStateTimer($state, $state, $pollSub);
            Slim::Utils::Timers::setTimer($state, Time::HiRes::time() + 0.25, $pollSub);
        }
        return 1;
    };

    if (!$ok) {
        Plugins::OmniFlow::Plugin::_log()->error("Bliss Mixer LMS CLI call failed: $@");
        $state->{consecutiveMixErrors} = ($state->{consecutiveMixErrors} || 0) + 1;
        if ($state->{consecutiveMixErrors} >= 3) {
            Plugins::OmniFlow::Plugin::_log()->warn(sprintf(
                'Bliss Mixer CLI failed %d consecutive times; stopping remaining retries early.',
                $state->{consecutiveMixErrors}
            ));
            Plugins::OmniFlow::Plugin::_finalizeSelection($state);
            return;
        }
        Plugins::OmniFlow::Plugin::_fetchNextMixBatch($state);
    }
}

1;
