package Plugins::OmniFlow::Albums;

use strict;
use warnings;

use Scalar::Util qw(blessed);

sub _normalizeKey {
    my ($v) = @_;
    return '' unless defined $v;
    my $s = lc("$v");
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    return $s;
}

sub _albumIdentity {
    my ($track) = @_;
    return '' unless $track;
    my $alb = eval { $track->can('album') ? $track->album : undef };
    if ($alb && blessed($alb) && $alb->can('id')) {
        my $aid = eval { $alb->id };
        return "id:$aid" if defined $aid && length("$aid") && "$aid" =~ /^\d+$/;
    }
    my $albName = eval { $track->can('albumname') ? $track->albumname : '' } || '';
    if (!length($albName) && $alb && blessed($alb) && $alb->can('title')) {
        $albName = eval { $alb->title } || '';
    }
    $albName = _normalizeKey($albName);
    return '' unless length $albName;
    my $artist = eval { $track->can('artistName') ? $track->artistName : '' } || '';
    $artist = Plugins::OmniFlow::Plugin::_normalizeArtistKey($artist);
    return length($artist) ? "name:${albName}|${artist}" : "name:${albName}";
}

sub _albumTitle {
    my ($track) = @_;
    return '' unless $track;
    my $name = eval { $track->can('albumname') ? $track->albumname : '' } || '';
    if (!length $name) {
        my $alb = eval { $track->can('album') ? $track->album : undef };
        $name = eval { $alb->title } || '' if $alb && blessed($alb) && $alb->can('title');
    }
    return $name;
}

sub _sortAlbumTracks {
    my ($tracksRef) = @_;
    return () unless $tracksRef && ref $tracksRef eq 'ARRAY';
    return sort {
        my $da = (eval { $a->can('disc') ? $a->disc : 1 } || 1);
        my $db = (eval { $b->can('disc') ? $b->disc : 1 } || 1);
        my $na = (eval { $a->can('tracknum') ? $a->tracknum : 0 } || 0);
        my $nb = (eval { $b->can('tracknum') ? $b->tracknum : 0 } || 0);
        my $ta = _normalizeKey(eval { $a->can('title') ? $a->title : '' } || '');
        my $tb = _normalizeKey(eval { $b->can('title') ? $b->title : '' } || '');
        $da <=> $db || $na <=> $nb || $ta cmp $tb
    } grep { $_ && $_->can('url') && defined $_->url } @$tracksRef;
}

# Spread indices evenly across a list when capping a full album to maxSeeds.
sub _capSeedTracks {
    my ($tracksRef, $maxSeeds) = @_;
    return [] unless $tracksRef && ref $tracksRef eq 'ARRAY' && @$tracksRef;
    $maxSeeds = defined $maxSeeds ? int($maxSeeds) : 20;
    $maxSeeds = 1 if $maxSeeds < 1;
    $maxSeeds = 30 if $maxSeeds > 30;

    my @ordered = _sortAlbumTracks($tracksRef);
    return [] unless @ordered;

    # Skip very short skits/intros (< 60s) when enough normal-length tracks remain.
    my @normal = grep { (eval { $_->can('secs') ? $_->secs : 180 } || 0) >= 60 } @ordered;
    my @pool = (scalar(@normal) >= 2) ? @normal : @ordered;

    return \@pool if scalar(@pool) <= $maxSeeds;
    return [ $pool[0] ] if $maxSeeds == 1;

    my @picked;
    my $n = scalar(@pool);
    my %used;
    for my $i (0 .. ($maxSeeds - 1)) {
        my $idx = int(($i * ($n - 1)) / ($maxSeeds - 1) + 0.5);
        $idx = 0 if $idx < 0;
        $idx = $n - 1 if $idx >= $n;
        next if $used{$idx};
        $used{$idx} = 1;
        push @picked, $pool[$idx];
    }
    return \@picked;
}

# Detect whether the player just played a single track or a full album.
# Returns ($mode, $albumKey, \@seedTracks).
sub _detectPlayedSeeds {
    my ($tracksRef, $maxSeeds) = @_;
    return ('single', '', []) unless $tracksRef && ref $tracksRef eq 'ARRAY' && @$tracksRef;
    my @valid = grep { $_ && $_->can('url') && defined $_->url } @$tracksRef;
    return ('single', '', []) unless @valid;

    my $anchor = $valid[0];
    my $anchorKey = _albumIdentity($anchor);
    if (!length $anchorKey) {
        return ('single', '', [ $anchor ]);
    }

    my @sameAlbum = grep { _albumIdentity($_) eq $anchorKey } @valid;
    if (scalar(@sameAlbum) >= 2) {
        # If the full album is accessible in LMS schema, prefer the complete album tracklist.
        my $full = _getAlbumTracks($anchor);
        my @src = ($full && scalar(@$full) >= scalar(@sameAlbum)) ? @$full : @sameAlbum;
        my $capped = _capSeedTracks(\@src, $maxSeeds);
        return ('album', $anchorKey, $capped);
    }

    return ('single', $anchorKey, [ $anchor ]);
}

sub _getAlbumTracks {
    my ($track) = @_;
    return [] unless $track;

    my $alb = eval { $track->can('album') ? $track->album : undef };
    if ($alb && blessed($alb) && $alb->can('tracks')) {
        my $rs = eval { $alb->tracks };
        if ($rs) {
            my @objs = eval { (blessed($rs) && $rs->can('all')) ? $rs->all : (ref $rs eq 'ARRAY' ? @$rs : ()) };
            my @sorted = _sortAlbumTracks(\@objs);
            return \@sorted if @sorted;
        }
    }

    # Fallback: scan loaded tracks by album identity via Slim::Schema (test mocks & simple schemas).
    my $targetKey = _albumIdentity($track);
    return [] unless length $targetKey;

    my @found;
    if (Slim::Schema->can('search')) {
        my $rs = eval { Slim::Schema->search('Track') };
        if ($rs && $rs->can('next')) {
            while (my $tr = $rs->next) {
                next unless $tr && $tr->can('url');
                next unless _albumIdentity($tr) eq $targetKey;
                push @found, $tr;
            }
        }
    }
    my @sorted = _sortAlbumTracks(\@found);
    return \@sorted if @sorted;

    return [ $track ];
}

sub _recordAlbumVote {
    my ($votesRef, $albumKey, $track, $score, $seedAlbumKey, $attemptIdx) = @_;
    return unless $votesRef && ref $votesRef eq 'HASH';
    return unless defined $albumKey && length $albumKey;
    return if defined $seedAlbumKey && length $seedAlbumKey && $albumKey eq $seedAlbumKey;
    return unless $track && $track->can('url') && defined $track->url;

    my $entry = ($votesRef->{$albumKey} ||= {
        albumKey => $albumKey,
        title    => _albumTitle($track),
        artist   => eval { $track->artistName } || '',
        repTrack => $track,
        votes    => 0,
        scoreSum => 0,
        seenUrls => {},
        seedHits => {},
    });

    my $seedTag = defined $attemptIdx ? "$attemptIdx" : '0';
    $entry->{seedHits}{$seedTag} = 1;

    my $u = $track->url;
    return if $entry->{seenUrls}{$u};
    $entry->{seenUrls}{$u} = 1;
    $entry->{votes}++;
    $entry->{scoreSum} += (defined $score ? $score : 50);
}

sub _rankVotedAlbums {
    my ($votesRef) = @_;
    return () unless $votesRef && ref $votesRef eq 'HASH';
    return sort {
        my $sa = scalar(keys %{$a->{seedHits} || {}});
        my $sb = scalar(keys %{$b->{seedHits} || {}});
        my $pa = ($sa * 2) + ($a->{votes} || 0);
        my $pb = ($sb * 2) + ($b->{votes} || 0);
        ($pb <=> $pa)
        || ((($b->{scoreSum} || 0) / ($b->{votes} || 1)) <=> (($a->{scoreSum} || 0) / ($a->{votes} || 1)))
        || (lc($a->{title} || '') cmp lc($b->{title} || ''))
    } values %$votesRef;
}

# Size-neutral album match score (0-100): normalizes hit coverage by album size so
# bloated 24-track Deluxe editions never beat tighter 10-track studio albums on raw vote count.
sub _computeAlbumMatchScore {
    my ($cand, $trackCount, $tracksRef, $consensusDenom, $seedGenresRef, $useFamilies) = @_;
    my $votes       = ($cand && $cand->{votes}) ? int($cand->{votes}) : 0;
    my $avgAcoustic = $votes > 0 ? (($cand->{scoreSum} || 0) / $votes) : 50;
    my $total       = ($trackCount && $trackCount > 0) ? int($trackCount) : 1;
    my $covDenom    = $total + 3;
    my $covScore    = ($votes / $covDenom) * 160;
    $covScore = 100 if $covScore > 100;

    my $seedHits = scalar(keys %{$cand->{seedHits} || {}});
    $seedHits = 1 if $votes > 0 && $seedHits < 1;
    my $denom = ($consensusDenom && $consensusDenom > 1) ? int($consensusDenom) : 1;
    my $seedScore;
    if ($denom > 1) {
        $seedScore = ($seedHits / $denom) * 150;
        $seedScore = 100 if $seedScore > 100;
    }
    else {
        $seedScore = $avgAcoustic;
    }

    my $genreScore = 50;
    my $genreMatch = 0;
    if ($seedGenresRef && ref $seedGenresRef eq 'ARRAY' && @$seedGenresRef && $tracksRef && @$tracksRef) {
        my $rep = $tracksRef->[0];
        for my $g (@$seedGenresRef) {
            if (Plugins::OmniFlow::Plugin::_trackMatchesGenreToken($rep, $g, $useFamilies ? 1 : 0)) {
                $genreMatch = 1;
                last;
            }
        }
        $genreScore = $genreMatch ? 100 : 0;
    }

    my $matchScore = (0.40 * $covScore) + (0.25 * $seedScore) + (0.25 * $avgAcoustic) + (0.10 * $genreScore);
    return {
        matchScore  => $matchScore,
        covPct      => int((($votes * 100) / $total) + 0.5),
        seedHits    => $seedHits,
        avgAcoustic => $avgAcoustic,
        genreMatch  => $genreMatch,
    };
}

# Validate a complete album against all profile rules.
# Returns { ok => 1/0, reason => ..., tracks => \@sorted, avgRating => ..., ratedCount => ..., recentPct => ..., recentCount => ... }.
sub _evaluateAlbumEligibility {
    my ($albumKey, $tracksRef, $metaMap, $profile, $opts) = @_;
    $profile ||= {};
    $opts    ||= {};
    $metaMap ||= {};

    my @tracks = _sortAlbumTracks($tracksRef);
    my $total  = scalar(@tracks);
    return { ok => 0, reason => 'empty', tracks => [] } if $total == 0;

    my $minTracks = defined $profile->{albumMinTracks} ? int($profile->{albumMinTracks}) : 3;
    $minTracks = 1 if $minTracks < 1;
    if ($total < $minTracks) {
        return { ok => 0, reason => "too_short ($total < $minTracks)", tracks => \@tracks };
    }

    my $maxTracks = defined $profile->{albumMaxTracks} ? int($profile->{albumMaxTracks}) : 25;
    if ($maxTracks > 0 && $total > $maxTracks) {
        return { ok => 0, reason => "too_long ($total > $maxTracks)", tracks => \@tracks };
    }

    my $libraryId = $opts->{libraryId} || '';
    my $lvMode    = ($profile->{albumLibraryViewMode} || 'all') eq 'any' ? 'any' : 'all';
    if (length $libraryId) {
        my $inViewCount = 0;
        for my $tr (@tracks) {
            $inViewCount++ if Plugins::OmniFlow::Plugin::_isTrackInLibraryView($tr, $libraryId);
        }
        if ($lvMode eq 'all' && $inViewCount < $total) {
            return { ok => 0, reason => "outside_library_view ($inViewCount/$total)", tracks => \@tracks };
        }
        if ($lvMode eq 'any' && $inViewCount == 0) {
            return { ok => 0, reason => 'outside_library_view (0/' . $total . ')', tracks => \@tracks };
        }
    }

    # Compilation check
    if ($profile->{excludeCompilations}) {
        for my $tr (@tracks) {
            my $alb = eval { $tr->can('album') ? $tr->album : undef };
            if ($alb && eval { $alb->compilation }) {
                return { ok => 0, reason => 'compilation', tracks => \@tracks };
            }
        }
    }

    # Hard exclusions (artist, genre, path, title keyword, exact track)
    for my $tr (@tracks) {
        my $trUrl = eval { $tr->url } || '';
        my $excl = Plugins::OmniFlow::Plugin::_isExcludedTrack($tr, $trUrl, $profile);
        if ($excl) {
            return { ok => 0, reason => "excluded ($excl)", tracks => \@tracks };
        }
    }

    # Year range filter (based on album tracks; uses effective year resolution)
    my $minYear = defined $profile->{minYear} ? int($profile->{minYear}) : 0;
    my $maxYear = defined $profile->{maxYear} ? int($profile->{maxYear}) : 0;
    if ($minYear > 0 || $maxYear > 0) {
        my $yr;
        for my $tr (@tracks) {
            my $y = eval { $tr->can('year') ? $tr->year : undef };
            if (defined $y && $y =~ /^(\d{4})/ && $1 > 0) {
                $yr = int($1);
                last;
            }
        }
        if (!$yr) {
            if (($profile->{unknownYearMode} || 'allow') eq 'exclude') {
                return { ok => 0, reason => 'unknown_year', tracks => \@tracks };
            }
        }
        else {
            if ($minYear > 0 && $yr < $minYear) {
                return { ok => 0, reason => "year_too_old ($yr < $minYear)", tracks => \@tracks };
            }
            if ($maxYear > 0 && $yr > $maxYear) {
                return { ok => 0, reason => "year_too_new ($yr > $maxYear)", tracks => \@tracks };
            }
        }
    }

    # Repeat-days guard with albumRepeatMaxPct margin (0% = strict: even 1 track blocks album).
    my $repeatDays = defined $profile->{trackRepeatDays} ? int($profile->{trackRepeatDays}) : 0;
    my $maxRecentPct = defined $profile->{albumRepeatMaxPct} ? int($profile->{albumRepeatMaxPct}) : 0;
    $maxRecentPct = 0 if $maxRecentPct < 0;
    $maxRecentPct = 100 if $maxRecentPct > 100;
    my $now = $opts->{now} || time();
    my $recentCount = 0;
    my $newestDays;
    for my $tr (@tracks) {
        my $lp = Plugins::OmniFlow::Filters::_getTrackLastPlayed($tr, $metaMap);
        if (defined $lp && $lp > 0) {
            my $ageDays = ($now - $lp) / 86400;
            $newestDays = $ageDays if !defined $newestDays || $ageDays < $newestDays;
            if ($repeatDays > 0 && $ageDays < $repeatDays) {
                $recentCount++;
            }
        }
    }
    my $recentPct = $total > 0 ? (($recentCount * 100) / $total) : 0;
    if ($repeatDays > 0 && $recentCount > 0) {
        if ($maxRecentPct <= 0 || $recentPct > $maxRecentPct) {
            return {
                ok          => 0,
                reason      => sprintf('recent_played (%d/%d=%.0f%% > %d%% within %dd)', $recentCount, $total, $recentPct, $maxRecentPct, $repeatDays),
                tracks      => \@tracks,
                recentCount => $recentCount,
                recentPct   => $recentPct,
            };
        }
    }

    # Average rating over RATED tracks only (unrated tracks never count as 0).
    my $minRating   = defined $profile->{minRating} ? int($profile->{minRating}) : 0;
    my $unratedMode = $profile->{unratedMode} || 'exclude';
    my $ratingSum   = 0;
    my $ratedCount  = 0;
    for my $tr (@tracks) {
        my $r = Plugins::OmniFlow::Filters::_getTrackRating($tr, $metaMap);
        if (defined $r && $r > 0) {
            $ratingSum += $r;
            $ratedCount++;
        }
    }
    my $avgRating = $ratedCount > 0 ? ($ratingSum / $ratedCount) : undef;
    if ($ratedCount == 0) {
        if ($unratedMode eq 'exclude') {
            return { ok => 0, reason => 'unrated_album', tracks => \@tracks, ratedCount => 0 };
        }
    }
    elsif ($minRating > 0 && $avgRating < $minRating) {
        return {
            ok         => 0,
            reason     => sprintf('avg_rating (%.1f < %d across %d rated)', $avgRating, $minRating, $ratedCount),
            tracks     => \@tracks,
            avgRating  => $avgRating,
            ratedCount => $ratedCount,
        };
    }

    # Cooldown check (artistCooldown & albumCooldown only; never trackCooldown within a chosen album).
    if ($opts->{cooldownArtists} && ref $opts->{cooldownArtists} eq 'HASH') {
        my $repArtist = Plugins::OmniFlow::Plugin::_normalizeArtistKey(eval { $tracks[0]->artistName } || '');
        if (length($repArtist) && $opts->{cooldownArtists}{$repArtist}) {
            return { ok => 0, reason => 'artist_cooldown', tracks => \@tracks };
        }
    }
    if ($opts->{cooldownAlbums} && ref $opts->{cooldownAlbums} eq 'HASH') {
        my $repAlb = _normalizeKey(_albumTitle($tracks[0]));
        if (length($repAlb) && $opts->{cooldownAlbums}{$repAlb}) {
            return { ok => 0, reason => 'album_cooldown', tracks => \@tracks };
        }
    }

    return {
        ok          => 1,
        reason      => 'ok',
        albumKey    => $albumKey,
        title       => _albumTitle($tracks[0]),
        artist      => eval { $tracks[0]->artistName } || '',
        tracks      => \@tracks,
        trackCount  => $total,
        ratedCount  => $ratedCount,
        avgRating   => defined $avgRating ? int($avgRating + 0.5) : undef,
        recentCount => $recentCount,
        recentPct   => int($recentPct + 0.5),
        lastDaysAgo => defined $newestDays ? int($newestDays + 0.5) : undef,
    };
}

# Build album cooldown sets matching profile artistCooldown and albumCooldown.
sub _buildAlbumCooldownSets {
    my ($seedTracksRef, $historyRef, $profile) = @_;
    my (%cdArtists, %cdAlbums);
    my $artLimit = defined $profile->{artistCooldown} ? int($profile->{artistCooldown}) : 0;
    my $albLimit = defined $profile->{albumCooldown} ? int($profile->{albumCooldown}) : 0;
    my @src;
    push @src, @$historyRef if $historyRef && ref $historyRef eq 'ARRAY';
    push @src, @$seedTracksRef if $seedTracksRef && ref $seedTracksRef eq 'ARRAY';
    my (@seenArtists, @seenAlbums);
    for my $tr (reverse @src) {
        next unless $tr;
        my $ak = Plugins::OmniFlow::Plugin::_normalizeArtistKey(eval { $tr->artistName } || '');
        if (length($ak) && !grep { $_ eq $ak } @seenArtists) {
            push @seenArtists, $ak;
            $cdArtists{$ak} = 1 if scalar(@seenArtists) <= $artLimit;
        }
        my $bk = _normalizeKey(_albumTitle($tr));
        if (length($bk) && !grep { $_ eq $bk } @seenAlbums) {
            push @seenAlbums, $bk;
            $cdAlbums{$bk} = 1 if scalar(@seenAlbums) <= $albLimit;
        }
    }
    return (\%cdArtists, \%cdAlbums);
}

# Find fallback local albums matching similar artists (from cache) or seed genres.
sub _collectLocalFallbackAlbums {
    my ($seedTrack, $seedAlbumKey, $profile, $libraryId, $similarArtistsRef, $seedGenresRef) = @_;
    my @similar = $similarArtistsRef && ref $similarArtistsRef eq 'ARRAY' ? @$similarArtistsRef : ();
    my %simMap = map {
        my $k = Plugins::OmniFlow::Plugin::_normalizeArtistKey($_);
        length($k) ? ($k => 1) : ()
    } @similar;
    my @genres = $seedGenresRef && ref $seedGenresRef eq 'ARRAY' ? @$seedGenresRef : ();
    my %byAlbum;
    my $useFamilies = exists $profile->{genreFamilies} ? ($profile->{genreFamilies} ? 1 : 0) : 1;

    my $rs = eval { Slim::Schema->can('search') ? Slim::Schema->search('Track') : undef };
    if ($rs && $rs->can('next')) {
        while (my $tr = $rs->next) {
            next unless $tr && $tr->can('url') && defined $tr->url;
            next unless Plugins::OmniFlow::Plugin::_isLocalFileUrl($tr->url);
            my $ak = _albumIdentity($tr);
            next unless length $ak;
            next if defined $seedAlbumKey && length $seedAlbumKey && $ak eq $seedAlbumKey;
            push @{$byAlbum{$ak}}, $tr;
        }
    }

    my (@simCandidates, @genreCandidates);
    for my $ak (sort keys %byAlbum) {
        my $list = $byAlbum{$ak};
        next unless $list && @$list;
        my $rep = $list->[0];
        my $artKey = Plugins::OmniFlow::Plugin::_normalizeArtistKey(eval { $rep->artistName } || '');
        if (length($artKey) && $simMap{$artKey}) {
            push @simCandidates, { albumKey => $ak, tracks => $list, source => 'similar_artist' };
            next;
        }
        if (@genres) {
            my $matched = 0;
            for my $g (@genres) {
                if (Plugins::OmniFlow::Plugin::_trackMatchesGenreToken($rep, $g, $useFamilies)) {
                    $matched = 1;
                    last;
                }
            }
            push @genreCandidates, { albumKey => $ak, tracks => $list, source => 'genre' } if $matched;
        }
    }

    return (\@simCandidates, \@genreCandidates);
}

sub _finalizeAlbumSelection {
    my ($state) = @_;
    my $log       = Plugins::OmniFlow::Plugin::_log();
    my $client    = $state->{client};
    my $profile   = $state->{profile} || Plugins::OmniFlow::Plugin::_buildLegacyProfile();
    my $libraryId = $state->{libraryId} || '';
    my $seedAlb   = $state->{seedAlbumKey} || '';
    my @seeds     = $state->{seeds} ? @{$state->{seeds}} : ();
    my $primarySeed = $seeds[0];

    my ($cdArtists, $cdAlbums) = _buildAlbumCooldownSets(
        \@seeds,
        $state->{dryRun} ? ($state->{dryRunHistory} || []) : undef,
        $profile
    );

    my $evalOpts = {
        libraryId       => $libraryId,
        cooldownArtists => $cdArtists,
        cooldownAlbums  => $cdAlbums,
        now             => time(),
    };

    my @seedGenres;
    my %seenG;
    for my $stTr (@seeds) {
        for my $gn (Plugins::OmniFlow::Plugin::_getTrackGenreNames($stTr)) {
            next unless defined $gn && length $gn;
            my $gk = lc($gn);
            next if $seenG{$gk};
            $seenG{$gk} = 1;
            push @seedGenres, $gn;
        }
    }
    my $useFamilies    = exists $profile->{genreFamilies} ? ($profile->{genreFamilies} ? 1 : 0) : 1;
    my $mixSrc         = ($profile->{mixSource} && $profile->{mixSource} eq 'bliss') ? 'bliss' : 'musicip';
    my $consensusDenom = ($mixSrc eq 'musicip' && ($state->{albumSeedMode} || '') eq 'album') ? (scalar(@seeds) || 1) : 1;

    my $winner;
    my $winnerSource = 'mix_engine';
    my $winnerVotes  = 0;
    my $winnerAvg    = 0;
    my $winnerMatch  = 0;
    my $winnerSeeds  = 0;

    my $minTracksCfg = defined $profile->{albumMinTracks} ? int($profile->{albumMinTracks}) : 3;
    $minTracksCfg = 1 if $minTracksCfg < 1;
    my $maxTracksCfg = defined $profile->{albumMaxTracks} ? int($profile->{albumMaxTracks}) : 25;

    my @ranked = _rankVotedAlbums($state->{albumVotes} || {});
    my @eligiblePool;
    my $inspected = 0;
    for my $cand (@ranked) {
        last if $inspected >= 60 || scalar(@eligiblePool) >= 25;
        $inspected++;
        my $fullTracks = _getAlbumTracks($cand->{repTrack});
        next unless $fullTracks && @$fullTracks;
        my $tCnt = scalar(@$fullTracks);
        if ($tCnt < $minTracksCfg) {
            $log->debug(sprintf('Album rejected "%s": too_short (%d < %d)', ($cand->{title} || $cand->{albumKey}), $tCnt, $minTracksCfg));
            next;
        }
        if ($maxTracksCfg > 0 && $tCnt > $maxTracksCfg) {
            $log->debug(sprintf('Album rejected "%s": too_long (%d > %d)', ($cand->{title} || $cand->{albumKey}), $tCnt, $maxTracksCfg));
            next;
        }
        my @urls = map { $_->url } grep { $_ && $_->can('url') && defined $_->url } @$fullTracks;
        my $metaMap = Plugins::OmniFlow::Filters::_batchFetchPersistentMeta(\@urls);
        my $res = _evaluateAlbumEligibility($cand->{albumKey}, $fullTracks, $metaMap, $profile, $evalOpts);
        if ($res->{ok}) {
            my $ms = _computeAlbumMatchScore($cand, scalar(@{$res->{tracks}}), $res->{tracks}, $consensusDenom, \@seedGenres, $useFamilies);
            push @eligiblePool, {
                cand       => $cand,
                res        => $res,
                matchScore => $ms->{matchScore},
                avgAcoustic => $ms->{avgAcoustic},
                seedHits   => $ms->{seedHits},
            };
            next;
        }
        $log->debug(sprintf('Album rejected "%s": %s', ($cand->{title} || $cand->{albumKey}), ($res->{reason} || 'ineligible')));
    }

    if (@eligiblePool) {
        @eligiblePool = sort {
            ($b->{matchScore} <=> $a->{matchScore})
            || ($b->{avgAcoustic} <=> $a->{avgAcoustic})
            || (($b->{cand}{votes} || 0) <=> ($a->{cand}{votes} || 0))
            || (lc($a->{res}{title} || '') cmp lc($b->{res}{title} || ''))
        } @eligiblePool;
        my $top = $eligiblePool[0];
        $winner       = $top->{res};
        $winnerSource = 'mix_engine';
        $winnerVotes  = $top->{cand}{votes} || 0;
        $winnerAvg    = $top->{avgAcoustic} || 0;
        $winnerMatch  = $top->{matchScore} || 0;
        $winnerSeeds  = $top->{seedHits} || 0;
    }

    my $fbMode = $profile->{albumFallbackMode} || 'auto_then_genre';
    if (!$winner && $fbMode ne 'off') {
        my $repArtist = ($primarySeed && $primarySeed->can('artistName')) ? ($primarySeed->artistName || '') : '';
        my $simArtists = [];
        if ($fbMode ne 'genre' && length $repArtist && !$state->{dryRun}) {
            $simArtists = Plugins::OmniFlow::ExternalData::_getCachedSimilarArtists($fbMode, $repArtist);
        }
        my ($simCands, $genreCands) = _collectLocalFallbackAlbums(
            $primarySeed, $seedAlb, $profile, $libraryId, $simArtists, \@seedGenres
        );
        for my $group (['similar_artist', $simCands], ['genre', $genreCands]) {
            my ($srcTag, $list) = @$group;
            next unless $list && @$list;
            for my $fbCand (@$list) {
                my @urls = map { $_->url } grep { $_ && $_->can('url') && defined $_->url } @{$fbCand->{tracks}};
                my $metaMap = Plugins::OmniFlow::Filters::_batchFetchPersistentMeta(\@urls);
                my $res = _evaluateAlbumEligibility($fbCand->{albumKey}, $fbCand->{tracks}, $metaMap, $profile, $evalOpts);
                if ($res->{ok}) {
                    $winner = $res;
                    $winnerSource = $srcTag;
                    last;
                }
            }
            last if $winner;
        }
    }

    if ($winner && $winner->{tracks} && @{$winner->{tracks}}) {
        $state->{selected} = $winner->{tracks};
        my $winCount = scalar(@{$winner->{tracks}});
        $log->info(sprintf(
            'Album selected: "%s" by %s (%d tracks, match=%.1f, votes=%d/%d, seeds=%d/%d, avgAcoustic=%.1f, avgRating=%s, source=%s)',
            ($winner->{title} || 'Unknown'),
            ($winner->{artist} || 'Unknown'),
            $winCount,
            $winnerMatch,
            $winnerVotes,
            $winCount,
            $winnerSeeds,
            $consensusDenom,
            $winnerAvg,
            (defined $winner->{avgRating} ? $winner->{avgRating} : 'unrated'),
            $winnerSource
        ));
    }
    else {
        $state->{selected} = [];
        $log->info(sprintf(
            'No eligible album found (voted=%d, fallback=%s); returning empty selection safely',
            scalar(@ranked),
            $fbMode
        ));
    }

    if ($state->{dryRun}) {
        Plugins::OmniFlow::Plugin::_finalizeDryRunRound($state);
        return;
    }

    my @outUrls = map { $_->url } grep { $_ && $_->can('url') && defined $_->url } @{$state->{selected}};
    $state->{cb}->($client, \@outUrls) if $state->{cb};
}

sub _prepareAlbumContext {
    my ($seedTracks, $profile) = @_;
    my $isAlbumMode = (($profile->{playbackMode} || 'tracks') eq 'albums') ? 1 : 0;
    my $mixSrcMode = ($profile->{mixSource} && $profile->{mixSource} eq 'bliss') ? 'bliss' : 'musicip';
    if (!$isAlbumMode) {
        my $maxR = (($profile->{fallbackBehavior} || 'retry_next_seed') eq 'stop_strict') ? 1 : ($profile->{maxRetries} || 3);
        return (0, 'single', '', $seedTracks, ($maxR < 1 ? 1 : $maxR));
    }
    my ($albumSeedMode, $seedAlbumKey, $detectedSeeds) = _detectPlayedSeeds(
        $seedTracks,
        defined $profile->{albumMaxSeedTracks} ? int($profile->{albumMaxSeedTracks}) : 20
    );
    my $effSeeds = ($detectedSeeds && @$detectedSeeds) ? $detectedSeeds : $seedTracks;
    my $maxR = ($albumSeedMode eq 'album' && $mixSrcMode eq 'musicip') ? scalar(@$effSeeds) : 1;
    $maxR = 1 if $maxR < 1;
    return (1, $albumSeedMode, $seedAlbumKey, $effSeeds, $maxR);
}

sub _collectAlbumVotes {
    my ($state, $resolvedTracksRef) = @_;
    $state->{albumVotes} ||= {};
    my $seedAlbKey = $state->{seedAlbumKey} || '';
    my $attemptIdx = defined $state->{attempt} ? $state->{attempt} : 0;
    my $totalCand  = ($resolvedTracksRef && @$resolvedTracksRef) ? scalar(@$resolvedTracksRef) : 1;
    my $idx        = 0;
    for my $cand (@{ $resolvedTracksRef || [] }) {
        my $tr = $cand->{track};
        my $ak = _albumIdentity($tr);
        my $rankScore = 100 - int(($idx * 60) / $totalCand);
        $rankScore = 20 if $rankScore < 20;
        _recordAlbumVote($state->{albumVotes}, $ak, $tr, $rankScore, $seedAlbKey, $attemptIdx);
        $idx++;
    }
}

1;
