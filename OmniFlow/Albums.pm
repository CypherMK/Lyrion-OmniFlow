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
        my $rawNa = eval { $a->can('tracknum') ? $a->tracknum : 0 };
        my $rawNb = eval { $b->can('tracknum') ? $b->tracknum : 0 };
        my $na = (defined $rawNa && "$rawNa" =~ /^\d+$/ && int($rawNa) > 0) ? int($rawNa) : 999999;
        my $nb = (defined $rawNb && "$rawNb" =~ /^\d+$/ && int($rawNb) > 0) ? int($rawNb) : 999999;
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

    my $runLen = 1;
    for my $i (1 .. $#valid) {
        last unless _albumIdentity($valid[$i]) eq $anchorKey;
        $runLen++;
    }
    if ($runLen >= 2) {
        # If the full album is accessible in LMS schema, prefer the complete album tracklist.
        my @sameAlbum = @valid[0 .. ($runLen - 1)];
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

    # Bounded Track RS lookup by album id before mock fallback
    if ($alb && blessed($alb) && $alb->can('id') && defined $alb->id && Slim::Schema->can('rs')) {
        my $rs = eval { Slim::Schema->rs('Track')->search({ album => $alb->id }) };
        if ($rs) {
            my @objs = eval { (blessed($rs) && $rs->can('all')) ? $rs->all : () };
            my @sorted = _sortAlbumTracks(\@objs);
            return \@sorted if @sorted;
        }
    }

    # Mock-only fallback when neither $alb->tracks nor rs('Track') exists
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
        seenUrls  => {},
        seedHits  => {},
        voteByUrl => {},
    });

    my @seedTags = (ref $attemptIdx eq 'ARRAY')
        ? @$attemptIdx
        : (defined $attemptIdx ? ("$attemptIdx") : ('0'));
    for my $seedTag (@seedTags) {
        next unless defined $seedTag && length "$seedTag";
        $entry->{seedHits}{"$seedTag"} = 1;
    }

    my $u = $track->url;
    my $sc = defined $score ? $score : 50;
    if (!defined $entry->{voteByUrl}{$u} || $sc > $entry->{voteByUrl}{$u}) {
        $entry->{voteByUrl}{$u} = $sc;
    }
    return if $entry->{seenUrls}{$u};
    $entry->{seenUrls}{$u} = 1;
    $entry->{votes}++;
    $entry->{scoreSum} += $sc;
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

# Summarize cached global popularity over an album's tracks without triggering network calls.
sub _getAlbumPopularitySummary {
    my ($tracksRef, $profile) = @_;
    return {
        maxPop     => 0,
        avgPop     => 0,
        albumPop   => 0,
        popCount   => 0,
        hasAnyData => 0,
        anyPending => 0,
        allCached  => 0,
        byUrl      => {},
        needLastFm => 0,
        needDeezer => 0,
    } unless $tracksRef && ref $tracksRef eq 'ARRAY' && @$tracksRef;
    my $popProfile = { %{ $profile || {} }, popularitySource => (($profile && $profile->{popularitySource}) ? $profile->{popularitySource} : 'auto') };
    my ($maxPop, $sumPop, $popCount, $hasAnyData, $anyPending, $allCached, $needLfm, $needDz) = (0, 0, 0, 0, 0, 1, 0, 0);
    my %byUrl;
    for my $tr (@$tracksRef) {
        next unless $tr;
        my $u = eval { $tr->url } || '';
        my $info = eval { Plugins::OmniFlow::ExternalData::_getTrackPopularityScore($tr, $popProfile) };
        if (!$info || ref $info ne 'HASH') {
            $allCached = 0;
            next;
        }
        my $sc = defined $info->{score} ? int($info->{score}) : 0;
        $maxPop = $sc if $sc > $maxPop;
        if ($sc > 0) {
            $sumPop += $sc;
            $popCount++;
        }
        $hasAnyData = 1 if $info->{hasAnyData};
        $anyPending = 1 if $info->{pending};
        $allCached  = 0 if !$info->{hasAnyData} || $info->{pending};
        $needLfm    = 1 if $info->{needLastFm};
        $needDz     = 1 if $info->{needDeezer};
        $byUrl{$u}  = $info if length $u;
    }
    my $avgPop   = $popCount > 0 ? int(($sumPop / $popCount) + 0.5) : 0;
    my $albumPop = $popCount > 0 ? int((0.60 * $maxPop) + (0.40 * $avgPop) + 0.5) : 0;
    return {
        maxPop     => $maxPop,
        avgPop     => $avgPop,
        albumPop   => $albumPop,
        popCount   => $popCount,
        hasAnyData => $hasAnyData,
        anyPending => $anyPending,
        allCached  => $allCached,
        byUrl      => \%byUrl,
        needLastFm => $needLfm,
        needDeezer => $needDz,
    };
}

# Summarize cached personal taste affinity (ListenBrainz / Last.fm) over an album's tracks.
sub _getAlbumTasteSummary {
    my ($tracksRef, $profile) = @_;
    my $tasteSrc = ($profile && $profile->{tasteSource}) ? $profile->{tasteSource} : 'off';
    my $tasteWt  = ($profile && defined $profile->{tasteWeight}) ? int($profile->{tasteWeight}) : 0;
    return { score => 0, basis => 'off', active => 0, hits => 0 }
        unless $tasteSrc ne 'off' && $tasteWt > 0 && $tracksRef && ref $tracksRef eq 'ARRAY' && @$tracksRef;
    my ($maxT, $sumT, $hits) = (0, 0, 0);
    my $basis = 'artist';
    for my $tr (@$tracksRef) {
        next unless $tr;
        my $td = eval { Plugins::OmniFlow::ExternalData::_getTasteScoreDetails($tr, $profile) };
        next unless $td && ref $td eq 'HASH';
        my $sc = defined $td->{score} ? int($td->{score}) : 0;
        if ($sc > 0) {
            $sumT += $sc;
            $hits++;
            if ($sc > $maxT) {
                $maxT = $sc;
                $basis = $td->{basis} || 'artist';
            }
        }
    }
    my $avgT  = $hits > 0 ? ($sumT / $hits) : 0;
    my $score = $maxT > 0 ? int((0.60 * $maxT) + (0.40 * $avgT) + 0.5) : 0;
    return {
        score  => $score,
        basis  => $hits > 0 ? $basis : 'artist',
        active => 1,
        hits   => $hits,
    };
}

# Select top N highlight tracks from an album using local rating, cached global popularity, taste profile, and mix votes.
# Returns (\@selectedTracks, \%scoreByUrl).
sub _selectAlbumHighlights {
    my ($tracksRef, $metaMap, $profile, $voteByUrlRef, $popByUrlRef) = @_;
    return ([], {}) unless $tracksRef && ref $tracksRef eq 'ARRAY' && @$tracksRef;
    $profile ||= {};
    $metaMap ||= {};
    $voteByUrlRef ||= {};
    $popByUrlRef  ||= {};

    my @ordered = _sortAlbumTracks($tracksRef);
    return ([], {}) unless @ordered;

    my $limit = defined $profile->{albumHighlightsCount} ? int($profile->{albumHighlightsCount}) : 4;
    $limit = 1 if $limit < 1;
    $limit = 12 if $limit > 12;
    my $orderMode   = (($profile->{albumHighlightsOrder} || 'album_order') eq 'score') ? 'score' : 'album_order';
    my $minRating   = defined $profile->{minRating} ? int($profile->{minRating}) : 0;
    my $unratedMode = $profile->{unratedMode} || 'allow';
    my $popProfile  = { %$profile, popularitySource => ($profile->{popularitySource} || 'auto') };
    my $tasteSrc    = $profile->{tasteSource} || 'off';
    my $tasteWt     = defined $profile->{tasteWeight} ? int($profile->{tasteWeight}) : 0;
    $tasteWt = 0 if $tasteWt < 0;
    $tasteWt = 100 if $tasteWt > 100;
    my $tasteActive = ($tasteSrc ne 'off' && $tasteWt > 0) ? 1 : 0;
    my $tasteNormW  = $tasteActive ? (0.25 * ($tasteWt / 100)) : 0;

    my (@tier1, @unratedFill, @belowMin);
    my $idx = 0;
    for my $tr (@ordered) {
        my $u = eval { $tr->url } || '';
        my $rating = Plugins::OmniFlow::Filters::_getTrackRating($tr, $metaMap);
        my $hasRating = (defined $rating && $rating > 0) ? 1 : 0;
        my $popInfo = (length($u) && ref $popByUrlRef->{$u} eq 'HASH')
            ? $popByUrlRef->{$u}
            : eval { Plugins::OmniFlow::ExternalData::_getTrackPopularityScore($tr, $popProfile) };
        my $popScore = ($popInfo && ref $popInfo eq 'HASH' && defined $popInfo->{score}) ? int($popInfo->{score}) : 0;
        my $hasPop = ($popScore > 0) ? 1 : 0;
        my $voteScore = (length($u) && defined $voteByUrlRef->{$u}) ? int($voteByUrlRef->{$u}) : 0;
        my $hasVote = ($voteScore > 0) ? 1 : 0;
        my $tasteScore = 0;
        my $tasteBasis = 'off';
        my $hasTaste   = 0;
        if ($tasteActive) {
            my $td = eval { Plugins::OmniFlow::ExternalData::_getTasteScoreDetails($tr, $profile) };
            if ($td && ref $td eq 'HASH') {
                $tasteScore = defined $td->{score} ? int($td->{score}) : 0;
                $tasteBasis = $td->{basis} || 'artist';
                $hasTaste   = ($tasteScore > 0) ? 1 : 0;
            }
        }

        my $sSum = 0;
        my $wSum = 0;
        if ($hasRating) { $sSum += $rating * 0.50;          $wSum += 0.50; }
        if ($hasPop)    { $sSum += $popScore * 0.35;        $wSum += 0.35; }
        if ($hasVote)   { $sSum += $voteScore * 0.15;       $wSum += 0.15; }
        if ($hasTaste)  { $sSum += $tasteScore * $tasteNormW; $wSum += $tasteNormW; }
        my $score = ($wSum > 0) ? ($sSum / $wSum) : 0;
        $score += 2 if $hasRating && $hasPop;

        my $secs = eval { $tr->can('secs') ? $tr->secs : 0 } || 0;
        $score -= 25 if $secs > 0 && $secs < 60;

        my $entry = {
            track      => $tr,
            url        => $u,
            origIdx    => $idx,
            score      => $score,
            popScore   => $popScore,
            voteScore  => $voteScore,
            tasteScore => $tasteScore,
            tasteBasis => $tasteBasis,
            rating     => $hasRating ? int($rating) : undef,
        };
        if ($hasRating && $minRating > 0 && $rating < $minRating) {
            push @belowMin, $entry;
        }
        elsif (!$hasRating && $unratedMode ne 'allow') {
            push @unratedFill, $entry;
        }
        else {
            push @tier1, $entry;
        }
        $idx++;
    }

    my @sortedTier1 = sort { ($b->{score} <=> $a->{score}) || ($a->{origIdx} <=> $b->{origIdx}) } @tier1;
    my @sortedFill  = sort { ($b->{score} <=> $a->{score}) || ($a->{origIdx} <=> $b->{origIdx}) } @unratedFill;
    my @ranked      = (@sortedTier1, @sortedFill);
    if (!@ranked && @belowMin) {
        @ranked = sort { ($b->{score} <=> $a->{score}) || ($a->{origIdx} <=> $b->{origIdx}) } @belowMin;
    }

    my $take = scalar(@ranked) < $limit ? scalar(@ranked) : $limit;
    my @picked = $take > 0 ? @ranked[0 .. ($take - 1)] : ();
    if ($orderMode eq 'album_order') {
        @picked = sort { $a->{origIdx} <=> $b->{origIdx} } @picked;
    }

    my @outTracks;
    my %infoByUrl;
    for my $item (@picked) {
        push @outTracks, $item->{track};
        $infoByUrl{$item->{url}} = {
            score      => int($item->{score} + 0.5),
            pop        => $item->{popScore},
            vote       => $item->{voteScore},
            taste      => $item->{tasteScore},
            tasteBasis => $item->{tasteBasis},
        } if length($item->{url});
    }
    return (\@outTracks, \%infoByUrl);
}

# Album-level metadata aggregation for soft mix biases (lastPlayed=max, playCount=avg, added=median).
sub _computeAlbumBiasMeta {
    my ($tracksRef, $metaMap) = @_;
    $metaMap ||= {};
    my $maxLastPlayed = 0;
    my $playCountSum  = 0;
    my $trackCount    = 0;
    my @addedVals;
    for my $tr (@{ $tracksRef || [] }) {
        next unless $tr;
        $trackCount++;
        my $u = eval { $tr->can('url') ? $tr->url : undef };
        my $m = (defined $u && length $u && ref $metaMap->{$u} eq 'HASH') ? $metaMap->{$u} : {};
        my $lp = defined $m->{lastPlayed} ? ($m->{lastPlayed} + 0) : 0;
        $maxLastPlayed = $lp if $lp > $maxLastPlayed;
        my $pc = defined $m->{playCount} ? ($m->{playCount} + 0) : 0;
        $playCountSum += $pc if $pc > 0;
        my $ad = defined $m->{added} ? ($m->{added} + 0) : 0;
        push @addedVals, $ad if $ad > 0;
    }
    my $avgPlayCount = $trackCount > 0 ? ($playCountSum / $trackCount) : 0;
    my $medianAdded  = 0;
    if (@addedVals) {
        @addedVals = sort { $a <=> $b } @addedVals;
        my $mid = int(scalar(@addedVals) / 2);
        $medianAdded = (scalar(@addedVals) % 2 == 1)
            ? $addedVals[$mid]
            : int((($addedVals[$mid - 1] + $addedVals[$mid]) / 2) + 0.5);
    }
    return {
        lastPlayed => ($maxLastPlayed > 0 ? $maxLastPlayed : undef),
        playCount  => $avgPlayCount,
        added      => ($medianAdded > 0 ? $medianAdded : undef),
    };
}

sub _reorderAlbumsByRatingBias {
    my ($poolRef, $targetRating, $counters, $pct) = @_;
    return unless $poolRef && ref $poolRef eq 'ARRAY' && @$poolRef > 1;
    return unless defined $targetRating && $targetRating > 0;
    $pct = 100 unless defined $pct;
    my $total = ($counters && ref $counters eq 'HASH' && defined $counters->{ratedTotal}) ? int($counters->{ratedTotal}) : 0;
    my $high  = ($counters && ref $counters eq 'HASH' && defined $counters->{ratedHigh})  ? int($counters->{ratedHigh})  : 0;
    my (@ratedHigh, @ratedLow, @unrated);
    for my $entry (@$poolRef) {
        my $avg = (ref $entry eq 'HASH' && ref $entry->{res} eq 'HASH') ? $entry->{res}{avgRating} : undef;
        if (!defined $avg || $avg <= 0) {
            push @unrated, $entry;
        }
        elsif ($avg >= $targetRating) {
            push @ratedHigh, $entry;
        }
        else {
            push @ratedLow, $entry;
        }
    }
    return unless @ratedHigh && @ratedLow;
    my %pos = map { ($poolRef->[$_] => $_) } 0 .. $#$poolRef;
    my @ordered;
    while (@ratedHigh || @ratedLow) {
        my $needHigh = ($pct >= 100 || $total <= 0) ? 1 : ((($high * 100) / $total) < $pct ? 1 : 0);
        my $pick;
        if ($needHigh) {
            $pick = @ratedHigh ? shift(@ratedHigh) : shift(@ratedLow);
        }
        else {
            my $takeHigh = @ratedHigh && (!@ratedLow || $pos{$ratedHigh[0]} < $pos{$ratedLow[0]});
            $pick = $takeHigh ? shift(@ratedHigh) : shift(@ratedLow);
        }
        push @ordered, $pick;
        $total++;
        $high++ if (($pick->{res}{avgRating} || 0) >= $targetRating);
    }
    my @final;
    my ($ri, $ui) = (0, 0);
    for my $entry (@$poolRef) {
        my $avg = (ref $entry eq 'HASH' && ref $entry->{res} eq 'HASH') ? $entry->{res}{avgRating} : undef;
        if (!defined $avg || $avg <= 0) {
            push @final, $unrated[$ui++];
        }
        else {
            push @final, $ordered[$ri++];
        }
    }
    @$poolRef = @final;
}

# Size-neutral album match score (0-100): normalizes hit coverage by album size so
# bloated 24-track Deluxe editions never beat tighter 10-track studio albums on raw vote count.
# Optionally blends cached taste profile, global popularity preference, and soft mix biases.
sub _computeAlbumMatchScore {
    my ($cand, $trackCount, $tracksRef, $consensusDenom, $seedGenresRef, $useFamilies, $profile, $extraOpts) = @_;
    $profile   ||= {};
    $extraOpts ||= {};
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

    my $genreScore = 50;
    my $genreMatch = 0;
    if ($seedGenresRef && ref $seedGenresRef eq 'ARRAY' && @$seedGenresRef && $tracksRef && @$tracksRef) {
        my $gChecked = 0;
        my $gHits    = 0;
        for my $tr (@$tracksRef) {
            last if $gChecked >= 8;
            $gChecked++;
            for my $g (@$seedGenresRef) {
                if (Plugins::OmniFlow::Plugin::_trackMatchesGenreToken($tr, $g, $useFamilies ? 1 : 0)) {
                    $gHits++;
                    last;
                }
            }
        }
        $genreMatch = $gHits > 0 ? 1 : 0;
        $genreScore = $gChecked > 0 ? int((($gHits * 100) / $gChecked) + 0.5) : 0;
    }

    my $matchScore;
    if ($denom > 1) {
        $matchScore = (0.40 * $covScore) + (0.25 * $seedScore) + (0.25 * $avgAcoustic) + (0.10 * $genreScore);
    }
    else {
        # Single-seed mode: avoid double-counting avgAcoustic across 1 lucky hit so genre-matched multi-vote studio albums win.
        $matchScore = (0.50 * $covScore) + (0.30 * $avgAcoustic) + (0.20 * $genreScore);
        $matchScore *= 0.80 if $votes <= 1 && $total >= 6;
    }

    my $tasteScore = 0;
    my $tasteBasis = 'off';
    my $tasteSrc   = $profile->{tasteSource} || 'off';
    my $tasteWt    = defined $profile->{tasteWeight} ? int($profile->{tasteWeight}) : 0;
    $tasteWt = 0 if $tasteWt < 0;
    $tasteWt = 100 if $tasteWt > 100;
    if ($tasteSrc ne 'off' && $tasteWt > 0) {
        my $tSum = $extraOpts->{tasteSummary} || _getAlbumTasteSummary($tracksRef, $profile);
        $tasteScore = int($tSum->{score} || 0);
        $tasteBasis = $tSum->{basis} || 'artist';
        my $w = $tasteWt / 100;
        $matchScore = ((1 - $w) * $matchScore) + ($w * $tasteScore);
    }

    my $albumPop = 0;
    my $popMode  = $profile->{popularityMode} || 'off';
    if ($popMode eq 'prefer' || $popMode eq 'only') {
        my $pSum = $extraOpts->{popSummary} || _getAlbumPopularitySummary($tracksRef, $profile);
        $albumPop = int($pSum->{albumPop} || 0);
        if ($popMode eq 'prefer' && $albumPop > 0) {
            $matchScore = (0.85 * $matchScore) + (0.15 * $albumPop);
        }
    }

    my $biasScore;
    if (Plugins::OmniFlow::Bias::_isMetadataBiasActive($profile)) {
        my $bMeta = $extraOpts->{biasMeta} || _computeAlbumBiasMeta($tracksRef, $extraOpts->{metaMap});
        my $bRes  = Plugins::OmniFlow::Bias::_computeTrackBiasScore($bMeta, $profile, $extraOpts->{now});
        if ($bRes && $bRes->{active}) {
            $biasScore = int($bRes->{score} || 0);
            my $bw = $bRes->{blendWeight} || 0;
            $matchScore = ((1 - $bw) * $matchScore) + ($bw * $biasScore);
        }
    }

    return {
        matchScore  => $matchScore,
        covPct      => int((($votes * 100) / $total) + 0.5),
        seedHits    => $seedHits,
        avgAcoustic => $avgAcoustic,
        genreMatch  => $genreMatch,
        tasteScore  => $tasteScore,
        tasteBasis  => $tasteBasis,
        albumPop    => $albumPop,
        biasScore   => $biasScore,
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
        my $viewSet     = (ref $opts->{libraryViewSet} eq 'HASH') ? $opts->{libraryViewSet} : undef;
        my $inViewCount = 0;
        for my $tr (@tracks) {
            my $tid = eval { $tr->can('id') ? $tr->id : undef };
            my $inView = (defined $tid && $viewSet)
                ? ($viewSet->{$tid} ? 1 : 0)
                : Plugins::OmniFlow::Plugin::_isTrackInLibraryView($tr, $libraryId);
            $inViewCount++ if $inView;
        }
        if ($lvMode eq 'all' && $inViewCount < $total) {
            return { ok => 0, reason => "outside_library_view ($inViewCount/$total)", tracks => \@tracks };
        }
        if ($lvMode eq 'any' && $inViewCount == 0) {
            return { ok => 0, reason => 'outside_library_view (0/' . $total . ')', tracks => \@tracks };
        }
    }

    # Compilation check: honors LMS compilation flag and also detects untagged multi-artist compilations
    # (>=4 distinct primary artists with <50% top-artist share), skipping the heuristic ONLY when an explicit
    # ALBUMARTIST tag (contributor_album role = 5, not LMS's $alb->contributor fallback) names a solo artist.
    if ($profile->{excludeCompilations}) {
        my %artistCounts;
        my $artistTracks = 0;
        my $hasSoloAlbumArtist = 0;
        my $checkedRole5 = 0;
        for my $tr (@tracks) {
            my $alb = eval { $tr->can('album') ? $tr->album : undef };
            if ($alb && eval { $alb->compilation }) {
                return { ok => 0, reason => 'compilation', tracks => \@tracks };
            }
            if (!$checkedRole5 && $alb && eval { $alb->can('id') } && defined $alb->id) {
                $checkedRole5 = 1;
                my $dbh = eval { Slim::Schema->dbh };
                if ($dbh && eval { $dbh->can('selectrow_array') }) {
                    my ($explicitAlbArtist) = eval {
                        $dbh->selectrow_array(
                            'SELECT c.name FROM contributor_album ca JOIN contributors c ON c.id = ca.contributor WHERE ca.album = ? AND ca.role = 5 LIMIT 1',
                            undef,
                            $alb->id
                        );
                    };
                    my $albArtNorm = Plugins::OmniFlow::Plugin::_normalizeArtistKey($explicitAlbArtist || '');
                    if (length($albArtNorm) && $albArtNorm !~ /^(?:various(?:\s+artists)?|va|verzamel|diverse\s+artiesten|soundtrack)$/) {
                        $hasSoloAlbumArtist = 1;
                    }
                }
            }
            my $rawArt = eval { $tr->can('artistName') ? ($tr->artistName || '') : '' };
            $rawArt =~ s/\s*(?:[\(\[]\s*)?\b(?:feat\.?|ft\.?|featuring)\b.*$//i;
            $rawArt =~ s/[\(\[\s]+$//;
            my $normArt = Plugins::OmniFlow::Plugin::_normalizeArtistKey($rawArt);
            if (length $normArt) {
                $artistCounts{$normArt}++;
                $artistTracks++;
            }
        }
        my $distinctArtists = scalar(keys %artistCounts);
        if (!$hasSoloAlbumArtist && $distinctArtists >= 4 && $artistTracks >= 4) {
            my $maxShare = 0;
            for my $c (values %artistCounts) {
                $maxShare = $c if $c > $maxShare;
            }
            if (($maxShare / $artistTracks) < 0.50) {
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

    # Effective year range filter (honors yearSource, MusicBrainz cache, and fail-open pending state)
    my $rawMinYear = defined $profile->{minYear} ? int($profile->{minYear}) : 0;
    my $rawMaxYear = defined $profile->{maxYear} ? int($profile->{maxYear}) : 0;
    if ($rawMinYear > 0 || $rawMaxYear > 0) {
        my $minYear = ($rawMinYear > 0 && $rawMaxYear > 0 && $rawMinYear > $rawMaxYear) ? $rawMaxYear : $rawMinYear;
        my $maxYear = ($rawMinYear > 0 && $rawMaxYear > 0 && $rawMinYear > $rawMaxYear) ? $rawMinYear : $rawMaxYear;
        my $yr = 0;
        my $yrPending = 0;
        my $yrInfo = Plugins::OmniFlow::Plugin::_resolveEffectiveTrackYear($tracks[0], $profile, $opts->{dryRun} ? 1 : 0);
        if (ref $yrInfo eq 'HASH') {
            $yr = int($yrInfo->{year} || 0);
            $yrPending = $yrInfo->{pending} ? 1 : 0;
        }
        if ($yr <= 0) {
            for my $tr (@tracks[1 .. $#tracks]) {
                my $y = eval { $tr->can('year') ? $tr->year : undef };
                if (defined $y && $y =~ /^(\d{4})/ && $1 > 0) {
                    $yr = int($1);
                    last;
                }
            }
        }
        if ($yr <= 0) {
            if (($profile->{unknownYearMode} || 'allow') eq 'exclude' && !$yrPending) {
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
        if ($unratedMode eq 'ratio' && exists $opts->{allowUnratedAlbum} && !$opts->{allowUnratedAlbum}) {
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
    my %albumPrimaryArtists;
    for my $tr (@tracks) {
        my $rawArt = eval { $tr->can('artistName') ? ($tr->artistName || '') : '' };
        $rawArt =~ s/\s*(?:[\(\[]\s*)?\b(?:feat\.?|ft\.?|featuring)\b.*$//i;
        $rawArt =~ s/[\(\[\s]+$//;
        my $normArt = Plugins::OmniFlow::Plugin::_normalizeArtistKey($rawArt);
        $albumPrimaryArtists{$normArt} = 1 if length $normArt;
    }
    if ($opts->{cooldownArtists} && ref $opts->{cooldownArtists} eq 'HASH' && keys %{$opts->{cooldownArtists}}) {
        for my $ak (keys %albumPrimaryArtists) {
            if ($opts->{cooldownArtists}{$ak}) {
                return { ok => 0, reason => 'artist_cooldown', tracks => \@tracks };
            }
        }
    }
    if ($opts->{cooldownAlbums} && ref $opts->{cooldownAlbums} eq 'HASH' && keys %{$opts->{cooldownAlbums}}) {
        my $repAlb = _normalizeKey(_albumTitle($tracks[0]));
        if (length $repAlb) {
            return { ok => 0, reason => 'album_cooldown', tracks => \@tracks }
                if $opts->{cooldownAlbums}{$repAlb};
            for my $ak (keys %albumPrimaryArtists) {
                return { ok => 0, reason => 'album_cooldown', tracks => \@tracks }
                    if $opts->{cooldownAlbums}{"$ak|$repAlb"};
            }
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
# In live mode ($historyRef undef), pulls the chronological playlist + %clientHistory snapshot.
sub _buildAlbumCooldownSets {
    my ($seedTracksRef, $historyRef, $profile, $client) = @_;
    my (%cdArtists, %cdAlbums);
    my $artLimit = defined $profile->{artistCooldown} ? int($profile->{artistCooldown}) : 0;
    my $albLimit = defined $profile->{albumCooldown} ? int($profile->{albumCooldown}) : 0;

    if (!defined $historyRef && $client) {
        my $snap = eval { Plugins::OmniFlow::Filters::_buildCooldownSnapshot($client, undef, $seedTracksRef, undef) };
        $historyRef = ($snap && ref $snap->{combined} eq 'ARRAY') ? $snap->{combined} : [];
    }

    my @src;
    push @src, @$historyRef if $historyRef && ref $historyRef eq 'ARRAY';
    push @src, @$seedTracksRef if $seedTracksRef && ref $seedTracksRef eq 'ARRAY';
    my (@seenArtists, @seenAlbums);
    for my $item (reverse @src) {
        next unless $item;
        my ($rawArtist, $rawAlbum);
        if (ref($item) eq 'HASH' && !blessed($item)) {
            $rawArtist = $item->{artist} || '';
            $rawAlbum  = $item->{album}  || '';
        }
        else {
            $rawArtist = eval { $item->artistName } || '';
            $rawAlbum  = _albumTitle($item);
        }
        my $ak = Plugins::OmniFlow::Plugin::_normalizeArtistKey($rawArtist);
        $ak =~ s/\s*(?:feat\.?|ft\.?|featuring)\b.*$//i if length $ak;
        $ak =~ s/\s+$//;
        if (length($ak) && !grep { $_ eq $ak } @seenArtists) {
            push @seenArtists, $ak;
            $cdArtists{$ak} = 1 if scalar(@seenArtists) <= $artLimit;
        }
        my $bk = _normalizeKey($rawAlbum);
        if (length $bk) {
            my $albCdKey = length($ak) ? "$ak|$bk" : $bk;
            if (!grep { $_ eq $albCdKey } @seenAlbums) {
                push @seenAlbums, $albCdKey;
                $cdAlbums{$albCdKey} = 1 if scalar(@seenAlbums) <= $albLimit;
            }
        }
    }
    return (\%cdArtists, \%cdAlbums);
}

sub _artistSearchTokens {
    my ($raw) = @_;
    return () unless defined $raw && length $raw;
    my $txt = "$raw";
    if (!utf8::is_utf8($txt) && $txt =~ /[^\x00-\x7F]/) {
        my $copy = $txt;
        if (utf8::decode($copy)) {
            $txt = $copy;
        }
        else {
            utf8::upgrade($txt);
        }
    }
    my @tokens;
    my %seen;
    my $pushTok = sub {
        my ($v) = @_;
        return unless defined $v && length $v;
        return if $seen{$v}++;
        push @tokens, $v;
    };
    if (eval { require Slim::Utils::Text; Slim::Utils::Text->can('ignoreCase') }) {
        my $ic = eval { Slim::Utils::Text::ignoreCase($txt, 1) };
        $pushTok->($ic) if defined $ic && length $ic;
    }
    my $ascii = "$txt";
    if (eval { require Unicode::Normalize; 1 }) {
        $ascii = Unicode::Normalize::NFD($ascii);
        $ascii =~ s/\pM//g;
    }
    else {
        my %fold = (
            "\x{00C0}"=>'A',"\x{00C1}"=>'A',"\x{00C2}"=>'A',"\x{00C3}"=>'A',"\x{00C4}"=>'A',"\x{00C5}"=>'A',"\x{00C6}"=>'AE',
            "\x{00C7}"=>'C',"\x{00C8}"=>'E',"\x{00C9}"=>'E',"\x{00CA}"=>'E',"\x{00CB}"=>'E',
            "\x{00CC}"=>'I',"\x{00CD}"=>'I',"\x{00CE}"=>'I',"\x{00CF}"=>'I',"\x{00D0}"=>'D',"\x{00D1}"=>'N',
            "\x{00D2}"=>'O',"\x{00D3}"=>'O',"\x{00D4}"=>'O',"\x{00D5}"=>'O',"\x{00D6}"=>'O',"\x{00D8}"=>'O',
            "\x{00D9}"=>'U',"\x{00DA}"=>'U',"\x{00DB}"=>'U',"\x{00DC}"=>'U',"\x{00DD}"=>'Y',"\x{00DF}"=>'ss',
            "\x{00E0}"=>'a',"\x{00E1}"=>'a',"\x{00E2}"=>'a',"\x{00E3}"=>'a',"\x{00E4}"=>'a',"\x{00E5}"=>'a',"\x{00E6}"=>'ae',
            "\x{00E7}"=>'c',"\x{00E8}"=>'e',"\x{00E9}"=>'e',"\x{00EA}"=>'e',"\x{00EB}"=>'e',
            "\x{00EC}"=>'i',"\x{00ED}"=>'i',"\x{00EE}"=>'i',"\x{00EF}"=>'i',"\x{00F0}"=>'d',"\x{00F1}"=>'n',
            "\x{00F2}"=>'o',"\x{00F3}"=>'o',"\x{00F4}"=>'o',"\x{00F5}"=>'o',"\x{00F6}"=>'o',"\x{00F8}"=>'o',
            "\x{00F9}"=>'u',"\x{00FA}"=>'u',"\x{00FB}"=>'u',"\x{00FC}"=>'u',"\x{00FD}"=>'y',"\x{00FF}"=>'y',
        );
        $ascii =~ s/([\x{00C0}-\x{00FF}])/exists $fold{$1} ? $fold{$1} : $1/ge;
    }
    $ascii =~ s/^\s+|\s+$//g;
    $ascii =~ s/\s+/ /g;
    my $upper = uc($ascii);
    (my $compact = $upper) =~ s/[^A-Z0-9]+//g;
    $pushTok->($upper);
    $pushTok->($compact) if length $compact;
    if ($upper =~ /^THE\s+(.+)$/) {
        $pushTok->($1);
        (my $c2 = $1) =~ s/[^A-Z0-9]+//g;
        $pushTok->($c2) if length $c2;
    }
    else {
        $pushTok->("THE $upper");
    }
    return @tokens;
}

# Load one bounded SQL chunk of fallback album tracks (caller passes up to 25 album IDs at a time).
sub _loadFallbackAlbumChunk {
    my ($dbh, $idSliceRef, $seedAlbumKey, $srcTag) = @_;
    return [] unless $dbh && $idSliceRef && ref $idSliceRef eq 'ARRAY' && @$idSliceRef;
    my @slice = @$idSliceRef;
    my $albPh = join(',', ('?') x @slice);
    my $trRows = eval {
        $dbh->selectall_arrayref(
            "SELECT t.album, t.url FROM tracks t WHERE t.album IN ($albPh) AND t.audio = 1 ORDER BY t.album, t.disc, t.tracknum",
            undef,
            @slice
        )
    } || [];
    my %urlsByAlb;
    my @chunkUrls;
    for my $r (@$trRows) {
        next unless $r && defined $r->[0] && defined $r->[1];
        push @{$urlsByAlb{int($r->[0])}}, "$r->[1]";
        push @chunkUrls, "$r->[1]";
    }
    return [] unless @chunkUrls;
    my $trackMap = Plugins::OmniFlow::Plugin::_batchFetchTracksByUrl(\@chunkUrls);
    my @out;
    for my $aid (@slice) {
        my @trs = map { $trackMap->{$_} || () } @{$urlsByAlb{$aid} || []};
        next unless @trs;
        my $ak = _albumIdentity($trs[0]) || "id:$aid";
        next if defined $seedAlbumKey && length $seedAlbumKey && $ak eq $seedAlbumKey;
        push @out, { albumKey => $ak, tracks => \@trs, source => $srcTag };
    }
    return \@out;
}

# Find bounded fallback local albums via targeted SQLite queries (with mock fallback if no dbh).
sub _collectLocalFallbackAlbums {
    my ($seedTrack, $seedAlbumKey, $profile, $libraryId, $similarArtistsRef, $seedGenresRef) = @_;
    $profile ||= {};
    my @similar = $similarArtistsRef && ref $similarArtistsRef eq 'ARRAY' ? @$similarArtistsRef : ();
    my %simMap;
    my $simOrder = 0;
    for my $rawSim (@similar) {
        my $k = Plugins::OmniFlow::Plugin::_normalizeArtistKey($rawSim);
        next unless length $k;
        $simMap{$k} ||= ++$simOrder;
    }
    my @genres = $seedGenresRef && ref $seedGenresRef eq 'ARRAY' ? @$seedGenresRef : ();
    my $useFamilies = exists $profile->{genreFamilies} ? ($profile->{genreFamilies} ? 1 : 0) : 1;
    my $minTracks = defined $profile->{albumMinTracks} ? int($profile->{albumMinTracks}) : 3;
    $minTracks = 1 if $minTracks < 1;
    my $maxTracks = defined $profile->{albumMaxTracks} ? int($profile->{albumMaxTracks}) : 25;
    my $exclComp  = $profile->{excludeCompilations} ? 1 : 0;
    my $seedIdNum = (defined $seedAlbumKey && $seedAlbumKey =~ /^id:(\d+)$/) ? int($1) : 0;
    my $maxPerGroup = 100;

    my $dbh = eval { Slim::Schema->dbh };
    if ($dbh) {
        my (@simAlbIds, @genreAlbIds, %seenAlbIds);
        $seenAlbIds{$seedIdNum} = 1 if $seedIdNum > 0;
        my $libJoin  = length($libraryId || '') ? ' JOIN library_track lt ON lt.track = t.id' : '';
        my $libWhere = length($libraryId || '') ? ' AND lt.library = ?' : '';
        my $compCond = $exclComp ? ' AND (a.compilation IS NULL OR a.compilation = 0)' : '';
        my $seedCond = ($seedIdNum > 0) ? ' AND t.album != CAST(? AS INTEGER)' : '';
        my $unratedMode = $profile->{unratedMode} || 'exclude';
        my $minRating   = defined $profile->{minRating} ? int($profile->{minRating}) : 0;
        my $ratingSrc   = Plugins::OmniFlow::Plugin::_prefs()->get('ratingSource') || 'lms_persistent';
        my $ratedCond   = '';
        my $ratedBind;
        if ($unratedMode eq 'exclude' && $ratingSrc eq 'lms_persistent') {
            $ratedBind = ($minRating > 0) ? $minRating : 1;
            $ratedCond = ' AND EXISTS (SELECT 1 FROM tracks xr JOIN tracks_persistent tp ON tp.urlmd5 = xr.urlmd5 WHERE xr.album = t.album AND xr.audio = 1 AND tp.rating >= CAST(? AS INTEGER))';
        }
        # DBD::SQLite binds parameters as text and genre/artist JOINs shrink COUNT(); compute full album audio track count explicitly.
        my $size     = '(SELECT COUNT(*) FROM tracks x WHERE x.album = t.album AND x.audio = 1)';
        my $having   = ($maxTracks > 0)
            ? " HAVING $size BETWEEN CAST(? AS INTEGER) AND CAST(? AS INTEGER)"
            : " HAVING $size >= CAST(? AS INTEGER)";

        if (@similar) {
            my (@artistNames, @searchNames);
            my (%seenN, %seenS);
            for my $rawArt (@similar) {
                next unless defined $rawArt && length $rawArt;
                for my $st (_artistSearchTokens($rawArt)) {
                    next if $seenS{$st}++;
                    push @searchNames, $st;
                }
                my $lcRaw = lc("$rawArt");
                $lcRaw =~ s/^\s+|\s+$//g;
                push @artistNames, $lcRaw if length($lcRaw) && !$seenN{$lcRaw}++;
            }
            for my $ak (sort keys %simMap) {
                for my $v ($ak, "the $ak") {
                    next if $seenN{$v}++;
                    push @artistNames, $v;
                }
            }
            if (@artistNames || @searchNames) {
                splice @artistNames, 50 if @artistNames > 50;
                splice @searchNames, 50 if @searchNames > 50;
                my @artConds;
                my @artBinds;
                if (@searchNames) {
                    my $nsPh = join(',', ('?') x @searchNames);
                    push @artConds, "c.namesearch IN ($nsPh)";
                    push @artBinds, @searchNames;
                }
                if (@artistNames) {
                    my $inPh = join(',', ('?') x @artistNames);
                    push @artConds, "LOWER(c.name) IN ($inPh)";
                    push @artBinds, @artistNames;
                }
                my $artClause = '(' . join(' OR ', @artConds) . ')';
                my $sql = "SELECT t.album FROM tracks t JOIN albums a ON a.id = t.album JOIN contributors c ON c.id = t.primary_artist${libJoin} "
                    . "WHERE t.audio = 1 AND t.album IS NOT NULL${seedCond}${libWhere}${compCond}${ratedCond} AND ${artClause} "
                    . "GROUP BY t.album${having} ORDER BY RANDOM() LIMIT $maxPerGroup";
                my @binds;
                push @binds, $seedIdNum if $seedIdNum > 0;
                push @binds, $libraryId if length($libraryId || '');
                push @binds, $ratedBind if defined $ratedBind;
                push @binds, @artBinds;
                push @binds, $minTracks;
                push @binds, $maxTracks if $maxTracks > 0;
                my $rows = eval { $dbh->selectall_arrayref($sql, undef, @binds) } || [];
                for my $r (@$rows) {
                    my $aid = ($r && defined $r->[0]) ? int($r->[0]) : 0;
                    next if $aid <= 0 || $seenAlbIds{$aid}++;
                    push @simAlbIds, $aid;
                }
            }
        }

        if (@genres) {
            my $gRows = eval { $dbh->selectall_arrayref('SELECT id, name FROM genres') } || [];
            my @matchedGenreIds;
            for my $gr (@$gRows) {
                next unless $gr && defined $gr->[0] && defined $gr->[1];
                for my $sg (@genres) {
                    if (Plugins::OmniFlow::Plugin::_matchesGenreToken("$gr->[1]", $sg, $useFamilies)) {
                        push @matchedGenreIds, int($gr->[0]);
                        last;
                    }
                }
            }
            if (@matchedGenreIds) {
                splice @matchedGenreIds, 40 if @matchedGenreIds > 40;
                my $gPh = join(',', ('?') x @matchedGenreIds);
                my $sql = "SELECT t.album FROM tracks t JOIN albums a ON a.id = t.album JOIN genre_track gt ON gt.track = t.id${libJoin} "
                    . "WHERE t.audio = 1 AND t.album IS NOT NULL${seedCond}${libWhere}${compCond}${ratedCond} AND gt.genre IN ($gPh) "
                    . "GROUP BY t.album${having} ORDER BY RANDOM() LIMIT $maxPerGroup";
                my @binds;
                push @binds, $seedIdNum if $seedIdNum > 0;
                push @binds, $libraryId if length($libraryId || '');
                push @binds, $ratedBind if defined $ratedBind;
                push @binds, @matchedGenreIds;
                push @binds, $minTracks;
                push @binds, $maxTracks if $maxTracks > 0;
                my $rows = eval { $dbh->selectall_arrayref($sql, undef, @binds) } || [];
                for my $r (@$rows) {
                    my $aid = ($r && defined $r->[0]) ? int($r->[0]) : 0;
                    next if $aid <= 0 || $seenAlbIds{$aid}++;
                    push @genreAlbIds, $aid;
                }
            }
        }

        # Return raw album IDs + similarity rank map so _finalizeAlbumSelection loads chunks lazily and ranks eligible matches.
        return (\@simAlbIds, \@genreAlbIds, \%simMap);
    }

    # Mock-only fallback when no SQLite $dbh exists in test harness
    my %byAlbum;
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
            push @simCandidates, { albumKey => $ak, tracks => $list, source => 'similar_artist', simRank => $simMap{$artKey} } if scalar(@simCandidates) < $maxPerGroup;
            next;
        }
        if (@genres && scalar(@genreCandidates) < $maxPerGroup) {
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
    @simCandidates = sort { ($a->{simRank} || 999999) <=> ($b->{simRank} || 999999) || ($a->{albumKey} cmp $b->{albumKey}) } @simCandidates;

    return (\@simCandidates, \@genreCandidates, \%simMap);
}

sub _buildEligibleAlbumEntry {
    my ($res, $cand, $srcTag, $simRk, $metaMap, $denom, $seedGenresRef, $useFamilies, $profile, $ctx) = @_;
    $ctx ||= {};
    my $wantPop      = $ctx->{wantPop} ? 1 : 0;
    my $wantTaste    = $ctx->{wantTaste} ? 1 : 0;
    my $wantBiasMeta = $ctx->{wantBiasMeta} ? 1 : 0;
    my $popMode      = $ctx->{popMode} || ($profile->{popularityMode} || 'off');
    my $popThreshold = defined $ctx->{popThreshold} ? $ctx->{popThreshold} : 0;
    my $nowTs        = defined $ctx->{nowTs} ? $ctx->{nowTs} : time();

    my $popSum = $wantPop ? _getAlbumPopularitySummary($res->{tracks}, $profile) : undef;
    if ($popMode eq 'only' && $popSum && $popSum->{allCached} && !$popSum->{anyPending} && ($popSum->{maxPop} || 0) < $popThreshold) {
        return (undef, 'not_popular', sprintf('not_popular_album (max=%d < %d)', int($popSum->{maxPop} || 0), $popThreshold));
    }
    my $tasteSum = $wantTaste ? _getAlbumTasteSummary($res->{tracks}, $profile) : undef;
    my $bMeta    = $wantBiasMeta ? _computeAlbumBiasMeta($res->{tracks}, $metaMap) : undef;
    $res->{_metaMap}    = $metaMap;
    $res->{_popSummary} = $popSum if $popSum;

    my $synCand = $cand;
    my $denomUse = $denom;
    if (($srcTag || 'mix_engine') ne 'mix_engine') {
        $denomUse = 1;
        my $rk = defined $simRk ? $simRk : 999;
        my $simBase = ($srcTag eq 'similar_artist')
            ? ($rk <= 1 ? 92 : ($rk <= 5 ? 84 : ($rk <= 15 ? 74 : 62)))
            : 55;
        $synCand = {
            votes     => scalar(@{$res->{tracks}}),
            scoreSum  => scalar(@{$res->{tracks}}) * $simBase,
            seedHits  => { 0 => 1 },
            voteByUrl => {},
        };
    }
    my $ms = _computeAlbumMatchScore(
        $synCand, scalar(@{$res->{tracks}}), $res->{tracks}, $denomUse, $seedGenresRef, $useFamilies,
        $profile, { popSummary => $popSum, tasteSummary => $tasteSum, biasMeta => $bMeta, now => $nowTs }
    );
    my $entry = {
        cand        => $synCand,
        res         => $res,
        source      => ($srcTag || 'mix_engine'),
        matchScore  => $ms->{matchScore},
        avgAcoustic => $ms->{avgAcoustic},
        seedHits    => (($srcTag || 'mix_engine') eq 'mix_engine' ? ($ms->{seedHits} || 0) : 1),
        tasteScore  => $ms->{tasteScore} || 0,
        tasteBasis  => $ms->{tasteBasis} || 'off',
        albumPop    => $ms->{albumPop} || 0,
        biasScore   => $ms->{biasScore},
        popSummary  => $popSum,
    };
    $entry->{simRank} = defined $simRk ? $simRk : 999 if ($srcTag || 'mix_engine') ne 'mix_engine';
    return ($entry, '', '');
}

sub _pickAlbumEntriesFromPool {
    my ($poolRef, $selectedRef, $pickedAlbRef, $pickedArtRef, $albumsToAdd, $opts) = @_;
    return unless $poolRef && @$poolRef && scalar(@$selectedRef) < $albumsToAdd;
    $opts ||= {};
    my $enforceRatioCap = $opts->{enforceRatioCap} ? 1 : 0;
    my $maxUnr          = defined $opts->{maxUnratedAlbums} ? $opts->{maxUnratedAlbums} : $albumsToAdd;
    my $unrPickedRef    = $opts->{unratedPickedRef};

    for my $distinctArtist (1, 0) {
        last if scalar(@$selectedRef) >= $albumsToAdd;
        for my $entry (@$poolRef) {
            last if scalar(@$selectedRef) >= $albumsToAdd;
            my $ak = $entry->{res}{albumKey} || '';
            next if length($ak) && $pickedAlbRef->{$ak};
            my $isUnr = ($enforceRatioCap && !($entry->{res}{ratedCount} || 0)) ? 1 : 0;
            next if $isUnr && $unrPickedRef && $$unrPickedRef >= $maxUnr;
            my $artKey = Plugins::OmniFlow::Plugin::_normalizeArtistKey($entry->{res}{artist} || '');
            next if $distinctArtist && length($artKey) && $pickedArtRef->{$artKey};
            push @$selectedRef, $entry;
            $pickedAlbRef->{$ak} = 1 if length $ak;
            $pickedArtRef->{$artKey} = 1 if length $artKey;
            $$unrPickedRef++ if $isUnr && $unrPickedRef;
        }
    }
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
        $profile,
        $client
    );

    my $albumsToAdd = defined $profile->{albumsToAdd} ? int($profile->{albumsToAdd}) : 1;
    $albumsToAdd = 1 if $albumsToAdd < 1;
    $albumsToAdd = 5 if $albumsToAdd > 5;

    my $unratedModeCur = $profile->{unratedMode} || 'exclude';
    my $allowUnratedAlbum = 1;
    my $maxUnratedAlbums = $albumsToAdd;
    my $uCountRatio = 0;
    if ($unratedModeCur eq 'ratio') {
        my $uCount = defined $profile->{unratedRatioCount} ? int($profile->{unratedRatioCount}) : 0;
        my $uInterval = defined $profile->{unratedRatioInterval} ? int($profile->{unratedRatioInterval}) : 10;
        $uInterval = 1 if $uInterval < 1;
        $uCount = $uInterval if $uCount > $uInterval;
        $uCountRatio = $uCount;
        if ($uCount <= 0) {
            $allowUnratedAlbum = 0;
            $maxUnratedAlbums = 0;
        }
        else {
            my $roundIdx = defined $state->{albumRoundIndex} ? int($state->{albumRoundIndex}) : 0;
            $roundIdx = 0 if $roundIdx < 0;
            my $pos = $roundIdx % $uInterval;
            $allowUnratedAlbum = ($pos >= ($uInterval - $uCount)) ? 1 : 0;
            $maxUnratedAlbums = $allowUnratedAlbum ? ($uCount < $albumsToAdd ? $uCount : $albumsToAdd) : 0;
        }
    }

    my $evalOpts = {
        libraryId         => $libraryId,
        cooldownArtists   => $cdArtists,
        cooldownAlbums    => $cdAlbums,
        allowUnratedAlbum => $allowUnratedAlbum,
        now               => time(),
        dryRun            => $state->{dryRun} ? 1 : 0,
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
    my $mixSrc         = Plugins::OmniFlow::Plugin::_normalizeMixSource($profile->{mixSource});
    my $triedSeedCount = ($state->{albumTriedSeedKeys} && ref $state->{albumTriedSeedKeys} eq 'HASH')
        ? scalar(keys %{$state->{albumTriedSeedKeys}})
        : 0;
    my $consensusDenom;
    if (($state->{albumSeedMode} || '') eq 'album' && ($state->{maxRetries} || 1) > 1) {
        if ($triedSeedCount > 0) {
            $consensusDenom = $triedSeedCount;
        }
        else {
            my $sLen = scalar(@seeds) || 1;
            my $mRet = int($state->{maxRetries} || 1);
            $consensusDenom = ($mRet < $sLen) ? $mRet : $sLen;
        }
    }
    else {
        $consensusDenom = 1;
    }

    my $nowTs            = $evalOpts->{now} || time();
    my $wantBiasMeta     = Plugins::OmniFlow::Bias::_isMetadataBiasActive($profile) ? 1 : 0;
    my $ratingBiasOn     = Plugins::OmniFlow::Bias::_isRatingBiasActive($profile) ? 1 : 0;
    my $biasCounters     = $state->{ratingBiasCounters};
    if (!$biasCounters && !$state->{dryRun} && $client && $client->can('id')) {
        $biasCounters = Plugins::OmniFlow::Bias::_getClientCounters($client->id, $profile->{id});
    }

    my $isHighlightsMode = (($profile->{playbackMode} || 'tracks') eq 'album_highlights') ? 1 : 0;
    my $popMode          = $profile->{popularityMode} || 'off';
    my $popThreshold     = Plugins::OmniFlow::ExternalData::_getPopularityThreshold($profile->{popularityStrictness} || 'normal');
    my $wantPop          = ($popMode ne 'off' || $isHighlightsMode) ? 1 : 0;
    my $tasteSrc         = $profile->{tasteSource} || 'off';
    my $tasteWt          = defined $profile->{tasteWeight} ? int($profile->{tasteWeight}) : 0;
    my $wantTaste        = ($tasteSrc ne 'off' && $tasteWt > 0) ? 1 : 0;

    if ($wantPop && !$state->{dryRun}) {
        Plugins::OmniFlow::ExternalData::_refreshPopularityCacheIfNeeded($profile);
    }

    my $winner;
    my $winnerSource = 'mix_engine';
    my $winnerVotes  = 0;
    my $winnerAvg    = 0;
    my $winnerMatch  = 0;
    my $winnerSeeds  = 0;
    my $winnerTaste  = 0;
    my $winnerTasteBasis = 'off';
    my $winnerPop    = 0;
    my $winnerPopSummary;

    my $minTracksCfg = defined $profile->{albumMinTracks} ? int($profile->{albumMinTracks}) : 3;
    $minTracksCfg = 1 if $minTracksCfg < 1;
    my $maxTracksCfg = defined $profile->{albumMaxTracks} ? int($profile->{albumMaxTracks}) : 25;

    my @ranked = _rankVotedAlbums($state->{albumVotes} || {});
    # Batch pre-fetch audio track counts in one SQL query so giant compilations (e.g. 1500-track boxes)
    # are rejected in <1 ms without loading every track object.
    my %preTrackCount;
    if (@ranked && ($minTracksCfg > 1 || $maxTracksCfg > 0)) {
        my $dbhCnt = eval { Slim::Schema->dbh };
        if ($dbhCnt) {
            my (@cntIds, %seenCntId);
            my $cntLimit = $#ranked < 59 ? $#ranked : 59;
            for my $c (@ranked[0 .. $cntLimit]) {
                next unless ($c->{albumKey} || '') =~ /^id:(\d+)$/;
                my $aid = int($1);
                next if $aid <= 0 || $seenCntId{$aid}++;
                push @cntIds, $aid;
            }
            if (@cntIds) {
                my $cntPh = join(',', ('?') x @cntIds);
                my $cntRows = eval {
                    $dbhCnt->selectall_arrayref(
                        "SELECT t.album, COUNT(*) FROM tracks t WHERE t.album IN ($cntPh) AND t.audio = 1 GROUP BY t.album",
                        undef,
                        @cntIds
                    )
                } || [];
                for my $r (@$cntRows) {
                    next unless $r && defined $r->[0] && defined $r->[1];
                    $preTrackCount{int($r->[0])} = int($r->[1]);
                }
            }
        }
    }

    my @preFiltered;
    my (@allBatchUrls, %seenBatchUrl);
    my (@allBatchIds, %seenBatchId);
    my $inspected = 0;
    for my $cand (@ranked) {
        last if $inspected >= 60;
        $inspected++;
        if (($cand->{albumKey} || '') =~ /^id:(\d+)$/) {
            my $aid = int($1);
            if (exists $preTrackCount{$aid}) {
                my $preCnt = $preTrackCount{$aid};
                if ($preCnt < $minTracksCfg) {
                    my $rReason = "too_short ($preCnt < $minTracksCfg)";
                    $log->debug(sprintf('Album rejected "%s": %s', ($cand->{title} || $cand->{albumKey}), $rReason));
                    $state->{skipStats}{duration} = ($state->{skipStats}{duration} || 0) + 1;
                    Plugins::OmniFlow::Plugin::_pushRejectedSample($state, { title => ($cand->{title} || ''), artist => ($cand->{artist} || '') }, 'duration', $rReason);
                    next;
                }
                if ($maxTracksCfg > 0 && $preCnt > $maxTracksCfg) {
                    my $rReason = "too_long ($preCnt > $maxTracksCfg)";
                    $log->debug(sprintf('Album rejected "%s": %s', ($cand->{title} || $cand->{albumKey}), $rReason));
                    $state->{skipStats}{duration} = ($state->{skipStats}{duration} || 0) + 1;
                    Plugins::OmniFlow::Plugin::_pushRejectedSample($state, { title => ($cand->{title} || ''), artist => ($cand->{artist} || '') }, 'duration', $rReason);
                    next;
                }
            }
        }
        my $fullTracks = _getAlbumTracks($cand->{repTrack});
        next unless $fullTracks && @$fullTracks;
        my $tCnt = scalar(@$fullTracks);
        if ($tCnt < $minTracksCfg) {
            my $rReason = "too_short ($tCnt < $minTracksCfg)";
            $log->debug(sprintf('Album rejected "%s": %s', ($cand->{title} || $cand->{albumKey}), $rReason));
            $state->{skipStats}{duration} = ($state->{skipStats}{duration} || 0) + 1;
            Plugins::OmniFlow::Plugin::_pushRejectedSample($state, { title => ($cand->{title} || ''), artist => ($cand->{artist} || '') }, 'duration', $rReason);
            next;
        }
        if ($maxTracksCfg > 0 && $tCnt > $maxTracksCfg) {
            my $rReason = "too_long ($tCnt > $maxTracksCfg)";
            $log->debug(sprintf('Album rejected "%s": %s', ($cand->{title} || $cand->{albumKey}), $rReason));
            $state->{skipStats}{duration} = ($state->{skipStats}{duration} || 0) + 1;
            Plugins::OmniFlow::Plugin::_pushRejectedSample($state, { title => ($cand->{title} || ''), artist => ($cand->{artist} || '') }, 'duration', $rReason);
            next;
        }
        for my $tr (@$fullTracks) {
            next unless $tr;
            my $u = eval { $tr->can('url') ? $tr->url : undef };
            if (defined $u && length $u && !$seenBatchUrl{$u}++) {
                push @allBatchUrls, $u;
            }
            if (length $libraryId) {
                my $tid = eval { $tr->can('id') ? $tr->id : undef };
                if (defined $tid && !$seenBatchId{$tid}++) {
                    push @allBatchIds, $tid;
                }
            }
        }
        push @preFiltered, { cand => $cand, tracks => $fullTracks };
    }

    my $sharedMetaMap = @allBatchUrls ? Plugins::OmniFlow::Filters::_batchFetchPersistentMeta(\@allBatchUrls) : {};
    if (length($libraryId) && @allBatchIds) {
        $evalOpts->{libraryViewSet} = Plugins::OmniFlow::Plugin::_batchFetchLibraryViewTrackIds($libraryId, \@allBatchIds);
    }

    my $scoreCtx = {
        wantPop      => $wantPop,
        wantTaste    => $wantTaste,
        wantBiasMeta => $wantBiasMeta,
        popMode      => $popMode,
        popThreshold => $popThreshold,
        nowTs        => $nowTs,
    };

    my @eligiblePool;
    my @deferredUnratedAlbums;
    my @deferredFbUnratedAlbums;
    for my $item (@preFiltered) {
        last if scalar(@eligiblePool) >= 25;
        my $cand       = $item->{cand};
        my $fullTracks = $item->{tracks};
        my $res = _evaluateAlbumEligibility($cand->{albumKey}, $fullTracks, $sharedMetaMap, $profile, $evalOpts);
        if ($res->{ok}) {
            my ($entry, $rejCode, $rReason) = _buildEligibleAlbumEntry(
                $res, $cand, 'mix_engine', undef, $sharedMetaMap, $consensusDenom, \@seedGenres, $useFamilies, $profile, $scoreCtx
            );
            if (!$entry) {
                $log->debug(sprintf('Album rejected "%s": %s', ($cand->{title} || $cand->{albumKey}), $rReason));
                $state->{skipStats}{notPopular} = ($state->{skipStats}{notPopular} || 0) + 1;
                Plugins::OmniFlow::Plugin::_pushRejectedSample($state, { title => ($cand->{title} || ''), artist => ($cand->{artist} || '') }, 'notPopular', $rReason);
                next;
            }
            push @eligiblePool, $entry;
            next;
        }
        my $rejReason = $res->{reason} || 'ineligible';
        if (
            $rejReason eq 'unrated_album'
            && $unratedModeCur eq 'ratio'
            && $uCountRatio > 0
            && !$allowUnratedAlbum
        ) {
            push @deferredUnratedAlbums, { cand => $cand, tracks => $fullTracks };
        }
        $log->debug(sprintf('Album rejected "%s": %s', ($cand->{title} || $cand->{albumKey}), $rejReason));
        my $skKey = $rejReason =~ /^outside_library_view/ ? 'libraryView'
            : ($rejReason =~ /^(?:excluded|compilation)/ ? 'excluded'
            : ($rejReason =~ /^(?:unknown_year|year_too_)/ ? 'year'
            : ($rejReason =~ /^recent_played/ ? 'repeatDays'
            : ($rejReason =~ /^unrated_album/ ? 'unrated'
            : ($rejReason =~ /^avg_rating/ ? 'ratingLow'
            : ($rejReason =~ /^(?:artist|album)_cooldown/ ? 'cooldown' : 'duration'))))));
        $state->{skipStats}{$skKey} = ($state->{skipStats}{$skKey} || 0) + 1;
        Plugins::OmniFlow::Plugin::_pushRejectedSample($state, { title => ($cand->{title} || ''), artist => ($cand->{artist} || '') }, $skKey, $rejReason);
    }

    my @selectedEntries;
    my (%pickedAlbumKeys, %pickedArtistKeys);
    my $unratedPicked = 0;
    my $winnerVoteByUrl = {};
    if (@eligiblePool) {
        @eligiblePool = sort {
            ($b->{matchScore} <=> $a->{matchScore})
            || ($b->{avgAcoustic} <=> $a->{avgAcoustic})
            || (($b->{cand}{votes} || 0) <=> ($a->{cand}{votes} || 0))
            || (lc($a->{res}{title} || '') cmp lc($b->{res}{title} || ''))
        } @eligiblePool;
        if ($ratingBiasOn) {
            _reorderAlbumsByRatingBias(\@eligiblePool, $profile->{ratingBiasTarget}, $biasCounters, $profile->{ratingBiasPct});
        }

        _pickAlbumEntriesFromPool(
            \@eligiblePool, \@selectedEntries, \%pickedAlbumKeys, \%pickedArtistKeys, $albumsToAdd,
            { enforceRatioCap => ($unratedModeCur eq 'ratio'), maxUnratedAlbums => $maxUnratedAlbums, unratedPickedRef => \$unratedPicked }
        );

        if (@selectedEntries) {
            my $top = $selectedEntries[0];
            $winner           = $top->{res};
            $winnerSource     = 'mix_engine';
            $winnerVotes      = $top->{cand}{votes} || 0;
            $winnerAvg        = $top->{avgAcoustic} || 0;
            $winnerMatch      = $top->{matchScore} || 0;
            $winnerSeeds      = $top->{seedHits} || 0;
            $winnerTaste      = $top->{tasteScore} || 0;
            $winnerTasteBasis = $top->{tasteBasis} || 'off';
            $winnerPop        = $top->{albumPop} || 0;
            $winnerPopSummary = $top->{popSummary};
            $winnerVoteByUrl  = $top->{cand}{voteByUrl} || {};
        }
    }

    my $fbMode = $profile->{albumFallbackMode} || 'auto_then_genre';
    if (scalar(@selectedEntries) < $albumsToAdd && $fbMode ne 'off') {
        my $repArtist = ($primarySeed && $primarySeed->can('artistName')) ? ($primarySeed->artistName || '') : '';
        my $simArtists = [];
        if ($fbMode ne 'genre' && length $repArtist) {
            if ($mixSrc eq 'audiomuse' && !$state->{_amSimTried}) {
                $state->{_amSimTried} = 1;
                my $repArtId = '';
                eval {
                    if ($primarySeed->can('artist') && $primarySeed->artist && $primarySeed->artist->can('id')) {
                        $repArtId = $primarySeed->artist->id || '';
                    }
                };
                my $cachedSim = Plugins::OmniFlow::MixSource::AudioMuse::_getCachedAudioMuseSimilarArtists($repArtist, 25, $repArtId);
                if (defined $cachedSim && ref $cachedSim eq 'ARRAY') {
                    $state->{audiomuseSimilarArtists} = [ map { $_->{name} } grep { ref $_ eq 'HASH' && $_->{name} } @$cachedSim ];
                }
                elsif (!$state->{dryRun}) {
                    $state->{pendingAsyncFinalize} = 1;
                    Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseSimilarArtists($repArtist, 25, sub {
                        my ($rows) = @_;
                        return if !$state || $state->{finalized};
                        Plugins::OmniFlow::Plugin::_runGuarded($state, 'AudioMuse similar_artists fallback', sub {
                            $state->{audiomuseSimilarArtists} = [ map { $_->{name} } grep { ref $_ eq 'HASH' && $_->{name} } @{$rows || []} ];
                            if ($state->{finalizing}) {
                                $state->{_asyncResumeReady} = 1;
                                return;
                            }
                            Plugins::OmniFlow::Plugin::_finalizeSelection($state, { resume => 1 });
                        });
                    }, $repArtId);
                    return;
                }
            }
            if ($state->{audiomuseSimilarArtists} && @{$state->{audiomuseSimilarArtists}}) {
                $simArtists = $state->{audiomuseSimilarArtists};
            }
            else {
                $simArtists = Plugins::OmniFlow::ExternalData::_getCachedSimilarArtists($fbMode, $repArtist, $state->{dryRun} ? 1 : 0);
            }
        }
        my ($simList, $genreList, $simRankMap) = _collectLocalFallbackAlbums(
            $primarySeed, $seedAlb, $profile, $libraryId, $simArtists, \@seedGenres
        );
        $simRankMap ||= {};
        my $dbh = eval { Slim::Schema->dbh };
        my $chunkSize = 25;
        my %poolAlbumKeys = map { ($_->{res}{albumKey} || '') => 1 } grep { length($_->{res}{albumKey} || '') } @eligiblePool;
        for my $group (['similar_artist', $simList], ['genre', $genreList]) {
            last if scalar(@selectedEntries) >= $albumsToAdd;
            my ($srcTag, $list) = @$group;
            next unless $list && @$list;
            my $needMore = $albumsToAdd - scalar(@selectedEntries);
            my $wantFbPool = $needMore + 5;
            my @fbEligible;
            my $offset = 0;
            while ($offset < scalar(@$list)) {
                my $end = $offset + $chunkSize - 1;
                $end = $#{$list} if $end > $#{$list};
                my @slice = @{$list}[$offset .. $end];
                $offset += $chunkSize;
                my $chunkRef = (ref($slice[0]) eq 'HASH')
                    ? \@slice
                    : _loadFallbackAlbumChunk($dbh, \@slice, $seedAlb, $srcTag);
                next unless $chunkRef && @$chunkRef;
                my (@chunkUrls, %seenFbUrl, @chunkIds, %seenFbId);
                for my $fbCand (@$chunkRef) {
                    my $fbAk = $fbCand->{albumKey} || '';
                    next if length($fbAk) && ($pickedAlbumKeys{$fbAk} || $poolAlbumKeys{$fbAk});
                    for my $tr (@{$fbCand->{tracks} || []}) {
                        my $u = ($tr && $tr->can('url')) ? $tr->url : '';
                        push @chunkUrls, $u if defined $u && length($u) && !$seenFbUrl{$u}++;
                        if (length $libraryId) {
                            my $tid = ($tr && $tr->can('id')) ? $tr->id : undef;
                            push @chunkIds, $tid if defined $tid && !$seenFbId{$tid}++;
                        }
                    }
                }
                next unless @chunkUrls;
                my $sharedFbMeta = Plugins::OmniFlow::Filters::_batchFetchPersistentMeta(\@chunkUrls);
                my $fbEvalOpts = { %$evalOpts };
                if ($unratedModeCur eq 'ratio') {
                    $fbEvalOpts->{allowUnratedAlbum} = ($unratedPicked < $maxUnratedAlbums) ? 1 : 0;
                }
                if (length($libraryId) && @chunkIds) {
                    $fbEvalOpts->{libraryViewSet} = Plugins::OmniFlow::Plugin::_batchFetchLibraryViewTrackIds($libraryId, \@chunkIds);
                }
                for my $fbCand (@$chunkRef) {
                    my $fbAk = $fbCand->{albumKey} || '';
                    next if length($fbAk) && ($pickedAlbumKeys{$fbAk} || $poolAlbumKeys{$fbAk});
                    my $res = _evaluateAlbumEligibility($fbAk, $fbCand->{tracks}, $sharedFbMeta, $profile, $fbEvalOpts);
                    if ($res->{ok}) {
                        my $artKey = Plugins::OmniFlow::Plugin::_normalizeArtistKey($res->{artist} || '');
                        my $simRk  = ($srcTag eq 'similar_artist' && length $artKey) ? ($simRankMap->{$artKey} || $fbCand->{simRank} || 999) : 999;
                        my ($entry, $rejCode) = _buildEligibleAlbumEntry(
                            $res, $fbCand, $srcTag, $simRk, $sharedFbMeta, 1, \@seedGenres, $useFamilies, $profile, $scoreCtx
                        );
                        if (!$entry) {
                            $state->{skipStats}{notPopular} = ($state->{skipStats}{notPopular} || 0) + 1 if ($rejCode || '') eq 'not_popular';
                            next;
                        }
                        push @fbEligible, $entry;
                    }
                    elsif (
                        ($res->{reason} || '') eq 'unrated_album'
                        && $unratedModeCur eq 'ratio'
                        && $uCountRatio > 0
                        && !$allowUnratedAlbum
                    ) {
                        my $fbArtKey = Plugins::OmniFlow::Plugin::_normalizeArtistKey($res->{artist} || '');
                        my $fbSimRk  = ($srcTag eq 'similar_artist' && length $fbArtKey) ? ($simRankMap->{$fbArtKey} || $fbCand->{simRank} || 999) : 999;
                        push @deferredFbUnratedAlbums, {
                            cand           => $fbCand,
                            tracks         => $fbCand->{tracks},
                            source         => $srcTag,
                            simRank        => $fbSimRk,
                            metaMap        => $sharedFbMeta,
                            libraryViewSet => $fbEvalOpts->{libraryViewSet},
                        };
                    }
                }
                last if scalar(@fbEligible) >= $wantFbPool;
            }
            if (@fbEligible) {
                @fbEligible = sort {
                    ($b->{matchScore} <=> $a->{matchScore})
                    || (($a->{simRank} || 999) <=> ($b->{simRank} || 999))
                    || ($b->{tasteScore} <=> $a->{tasteScore})
                    || (lc($a->{res}{title} || '') cmp lc($b->{res}{title} || ''))
                } @fbEligible;
                if ($ratingBiasOn) {
                    _reorderAlbumsByRatingBias(\@fbEligible, $profile->{ratingBiasTarget}, $biasCounters, $profile->{ratingBiasPct});
                }
                for my $fe (@fbEligible) {
                    my $fk = $fe->{res}{albumKey} || '';
                    next if length($fk) && $poolAlbumKeys{$fk};
                    push @eligiblePool, $fe;
                    $poolAlbumKeys{$fk} = 1 if length $fk;
                }
                my $hadWinner = $winner ? 1 : 0;
                _pickAlbumEntriesFromPool(
                    \@fbEligible, \@selectedEntries, \%pickedAlbumKeys, \%pickedArtistKeys, $albumsToAdd,
                    { enforceRatioCap => ($unratedModeCur eq 'ratio'), maxUnratedAlbums => $maxUnratedAlbums, unratedPickedRef => \$unratedPicked }
                );
                if (!$hadWinner && @selectedEntries) {
                    my $topFb = $selectedEntries[0];
                    $winnerSource     = $srcTag;
                    $winner           = $topFb->{res};
                    $winnerVotes      = 0;
                    $winnerAvg        = $topFb->{avgAcoustic} || 0;
                    $winnerMatch      = $topFb->{matchScore} || 0;
                    $winnerSeeds      = 0;
                    $winnerTaste      = $topFb->{tasteScore} || 0;
                    $winnerTasteBasis = $topFb->{tasteBasis} || 'off';
                    $winnerPop        = $topFb->{albumPop} || 0;
                    $winnerPopSummary = $topFb->{popSummary};
                    $winnerVoteByUrl  = {};
                }
            }
        }
    }

    # Ratio fallback for Album Mode: if the round would return 0 albums solely because
    # unratedMode=ratio disallowed unrated albums on this round index (and fallbackBehavior != stop_strict),
    # allow unrated albums through all other active hard filters so playback does not stop.
    if (
        !@selectedEntries
        && $unratedModeCur eq 'ratio'
        && $uCountRatio > 0
        && !$allowUnratedAlbum
        && (($profile->{fallbackBehavior} || 'retry_next_seed') ne 'stop_strict')
        && (@deferredUnratedAlbums || @deferredFbUnratedAlbums)
    ) {
        my $unrEvalOpts = { %$evalOpts, allowUnratedAlbum => 1 };
        my @fbUnrGroups = (
            ['mix_engine',     \@deferredUnratedAlbums],
            ['fb_unrated',     \@deferredFbUnratedAlbums],
        );
        for my $ug (@fbUnrGroups) {
            last if @selectedEntries;
            my ($ugType, $ugList) = @$ug;
            next unless $ugList && @$ugList;
            my @unrPool;
            for my $item (@$ugList) {
                last if scalar(@unrPool) >= 25;
                my $c = $item->{cand};
                my $trList = $item->{tracks} || [];
                next unless @$trList;
                my $ak = $c->{albumKey} || '';
                my $metaUse = ($ugType eq 'mix_engine') ? $sharedMetaMap : ($item->{metaMap} || {});
                my $optsUse = { %$unrEvalOpts };
                if ($ugType ne 'mix_engine' && $item->{libraryViewSet}) {
                    $optsUse->{libraryViewSet} = $item->{libraryViewSet};
                }
                my $res = _evaluateAlbumEligibility($ak, $trList, $metaUse, $profile, $optsUse);
                next unless $res->{ok};
                my $srcTag   = ($ugType eq 'mix_engine') ? 'mix_engine' : ($item->{source} || 'genre');
                my $simRk    = ($ugType eq 'mix_engine') ? undef : ($item->{simRank} || 999);
                my $denomUse = ($ugType eq 'mix_engine') ? $consensusDenom : 1;
                my ($entry, $rejCode) = _buildEligibleAlbumEntry(
                    $res, $c, $srcTag, $simRk, $metaUse, $denomUse, \@seedGenres, $useFamilies, $profile, $scoreCtx
                );
                if (!$entry) {
                    $state->{skipStats}{notPopular} = ($state->{skipStats}{notPopular} || 0) + 1 if ($rejCode || '') eq 'not_popular';
                    next;
                }
                push @unrPool, $entry;
            }
            next unless @unrPool;
            @unrPool = sort {
                ($b->{matchScore} <=> $a->{matchScore})
                || ($b->{avgAcoustic} <=> $a->{avgAcoustic})
                || (($a->{simRank} || 999) <=> ($b->{simRank} || 999))
                || (lc($a->{res}{title} || '') cmp lc($b->{res}{title} || ''))
            } @unrPool;
            _pickAlbumEntriesFromPool(\@unrPool, \@selectedEntries, \%pickedAlbumKeys, \%pickedArtistKeys, $albumsToAdd);
            if (@selectedEntries) {
                push @eligiblePool, @unrPool;
                my $top = $selectedEntries[0];
                $winner           = $top->{res};
                $winnerSource     = $top->{source} || 'mix_engine';
                $winnerVotes      = ($winnerSource eq 'mix_engine') ? ($top->{cand}{votes} || 0) : 0;
                $winnerAvg        = $top->{avgAcoustic} || 0;
                $winnerMatch      = $top->{matchScore} || 0;
                $winnerSeeds      = ($winnerSource eq 'mix_engine') ? ($top->{seedHits} || 0) : 0;
                $winnerTaste      = $top->{tasteScore} || 0;
                $winnerTasteBasis = $top->{tasteBasis} || 'off';
                $winnerPop        = $top->{albumPop} || 0;
                $winnerPopSummary = $top->{popSummary};
                $winnerVoteByUrl  = ($winnerSource eq 'mix_engine') ? ($top->{cand}{voteByUrl} || {}) : {};
                $log->info(sprintf(
                    'Album ratio fallback: accepted unrated album "%s" by %s (source=%s) because round would otherwise be empty',
                    ($winner->{title} || $winner->{albumKey} || 'Unknown'),
                    ($winner->{artist} || 'Unknown'),
                    $winnerSource
                ));
                if (($state->{skipStats}{unrated} || 0) > 0) {
                    my $dec = scalar(@selectedEntries);
                    $state->{skipStats}{unrated} -= $dec;
                    $state->{skipStats}{unrated} = 0 if $state->{skipStats}{unrated} < 0;
                }
            }
        }
    }

    if ($winner && @eligiblePool) {
        $state->{roundRunnerUps} ||= [];
        $state->{albumRunnerUps} ||= [];
        my $ruRoutePrefix = $isHighlightsMode ? 'album_highlights' : 'album';
        for my $ru (@eligiblePool) {
            last if scalar(@{$state->{albumRunnerUps}}) >= 5 && scalar(@{$state->{roundRunnerUps}}) >= 5;
            my $ruKey = $ru->{res}{albumKey} || '';
            next if length($ruKey) && $pickedAlbumKeys{$ruKey};
            my $ruFullTracks = $ru->{res}{tracks} || [];
            next unless @$ruFullTracks;
            my $ruTr = $ruFullTracks->[0];
            next unless $ruTr && $ruTr->can('url');
            my $si = {
                acoustic   => int(($ru->{avgAcoustic} || 0) + 0.5),
                taste      => int(($ru->{tasteScore} || 0) + 0.5),
                tasteBasis => $ru->{tasteBasis} || 'off',
                pop        => int(($ru->{albumPop} || 0) + 0.5),
                total      => int(($ru->{matchScore} || 0) + 0.5),
                route      => "${ruRoutePrefix}:runner_up",
            };
            if (scalar(@{$state->{roundRunnerUps}}) < 5) {
                push @{$state->{roundRunnerUps}}, Plugins::OmniFlow::Plugin::_buildCandidateEntry($ruTr, $si, undef);
            }
            if (scalar(@{$state->{albumRunnerUps}}) < 5) {
                my $ruSelTracks = $ruFullTracks;
                my $ruHlInfo = {};
                if ($isHighlightsMode) {
                    my $ruPByU = ($ru->{popSummary} && ref $ru->{popSummary}{byUrl} eq 'HASH') ? $ru->{popSummary}{byUrl} : {};
                    ($ruSelTracks, $ruHlInfo) = _selectAlbumHighlights(
                        $ruFullTracks, $ru->{res}{_metaMap} || {}, $profile, ($ru->{cand}{voteByUrl} || {}), $ruPByU
                    );
                }
                my @ruTrackEntries;
                for my $rTr (@$ruSelTracks) {
                    next unless $rTr && $rTr->can('url') && defined $rTr->url;
                    my $hl = $ruHlInfo->{$rTr->url};
                    my $tSi = $hl ? {
                        acoustic   => int(($ru->{avgAcoustic} || 0) + 0.5),
                        taste      => ($hl->{taste} || 0),
                        tasteBasis => ($hl->{tasteBasis} || 'off'),
                        pop        => ($hl->{pop} || 0),
                        total      => ($hl->{score} || 0),
                        route      => 'album_highlights:runner_up',
                    } : { %$si };
                    push @ruTrackEntries, Plugins::OmniFlow::Plugin::_buildCandidateEntry($rTr, $tSi, undef);
                }
                if (@ruTrackEntries) {
                    push @{$state->{albumRunnerUps}}, {
                        albumKey   => $ruKey,
                        title      => ($ru->{res}{title} || 'Unknown'),
                        artist     => ($ru->{res}{artist} || ''),
                        url        => $ruTrackEntries[0]{url},
                        trackCount => scalar(@ruTrackEntries),
                        fullCount  => scalar(@$ruFullTracks),
                        tracks     => \@ruTrackEntries,
                        scoreInfo  => { %$si },
                    };
                }
            }
        }
    }

    my $popQueued = 0;
    if ($winner && $winner->{tracks} && @{$winner->{tracks}}) {
        if ($wantPop && !$state->{dryRun}) {
            my $hasRu    = (!$isHighlightsMode && @eligiblePool > 1) ? 1 : 0;
            my $maxLfm   = $isHighlightsMode ? 1 : 3;
            my $maxDz    = ($isHighlightsMode || $popMode eq 'only') ? 12 : 6;
            my $winPerDz = $isHighlightsMode ? 12 : ($popMode eq 'only' ? ($hasRu ? 8 : 12) : ($hasRu ? 4 : 6));
            my $ruPerDz  = ($popMode eq 'only') ? 4 : 2;
            my $lfmQueued = 0;
            my $dzQueued  = 0;
            my %seenLfmArt;
            my @queueTargets = ({ tracks => $winner->{tracks}, popSummary => $winnerPopSummary, perAlbumDz => $winPerDz });
            if (!$isHighlightsMode && @eligiblePool > 1) {
                my $ruMax = $#eligiblePool < 2 ? $#eligiblePool : 2;
                for my $ruIdx (1 .. $ruMax) {
                    push @queueTargets, {
                        tracks     => $eligiblePool[$ruIdx]{res}{tracks},
                        popSummary => $eligiblePool[$ruIdx]{popSummary},
                        perAlbumDz => $ruPerDz,
                    };
                }
            }
            for my $qt (@queueTargets) {
                my $tList = $qt->{tracks} || [];
                my $pByU  = ($qt->{popSummary} && ref $qt->{popSummary}{byUrl} eq 'HASH') ? $qt->{popSummary}{byUrl} : {};
                my $albumDz = 0;
                for my $qTr (@$tList) {
                    next unless $qTr;
                    my $qu = eval { $qTr->url } || '';
                    my $pInfo = length($qu) ? $pByU->{$qu} : undef;
                    next unless $pInfo && ref $pInfo eq 'HASH';
                    if ($pInfo->{needLastFm} && $lfmQueued < $maxLfm) {
                        my $art = eval { $qTr->artistName } || '';
                        my $ak = lc($art);
                        if (length($ak) && !$seenLfmArt{$ak}++) {
                            $lfmQueued += Plugins::OmniFlow::ExternalData::_queueLastFmArtistPopularityFetch($art);
                        }
                    }
                    if ($pInfo->{needDeezer} && $dzQueued < $maxDz && $albumDz < $qt->{perAlbumDz}) {
                        my $added = Plugins::OmniFlow::ExternalData::_queueDeezerTrackPopularityFetch($qTr);
                        $dzQueued += $added;
                        $albumDz  += $added;
                    }
                }
            }
            $popQueued = $lfmQueued + $dzQueued;
        }

        if (!@selectedEntries) {
            @selectedEntries = ({
                res         => $winner,
                cand        => { votes => $winnerVotes, voteByUrl => $winnerVoteByUrl },
                source      => $winnerSource,
                avgAcoustic => $winnerAvg,
                matchScore  => $winnerMatch,
                seedHits    => $winnerSeeds,
                tasteScore  => $winnerTaste,
                tasteBasis  => $winnerTasteBasis,
                albumPop    => $winnerPop,
                popSummary  => $winnerPopSummary,
            });
        }

        my @allSelectedTracks;
        my @summaryParts;
        my @selectedAlbumBlocks;
        my %usedSources;
        $state->{scoreByUrl} ||= {};
        my $routePrefix = $isHighlightsMode ? 'album_highlights' : 'album';
        for my $entry (@selectedEntries) {
            my $eRes = $entry->{res};
            my $eSrc = $entry->{source} || $winnerSource;
            $usedSources{$eSrc} = 1;
            Plugins::OmniFlow::Bias::_recordRatingBiasPick($biasCounters, $eRes->{avgRating}, $profile) if $ratingBiasOn;
            my $eFullCount = scalar(@{$eRes->{tracks}});
            my $eTracks = $eRes->{tracks};
            my $hlInfoByUrl = {};
            if ($isHighlightsMode) {
                my $pByU = ($entry->{popSummary} && ref $entry->{popSummary}{byUrl} eq 'HASH') ? $entry->{popSummary}{byUrl} : {};
                ($eTracks, $hlInfoByUrl) = _selectAlbumHighlights(
                    $eRes->{tracks}, $eRes->{_metaMap} || {}, $profile, ($entry->{cand}{voteByUrl} || {}), $pByU
                );
            }
            push @allSelectedTracks, @$eTracks;
            my $eWinCount = scalar(@$eTracks);
            my @blockUrls;
            for my $wTr (@$eTracks) {
                next unless $wTr && $wTr->can('url') && defined $wTr->url;
                push @blockUrls, $wTr->url;
                my $hlInfo = $hlInfoByUrl->{$wTr->url};
                $state->{scoreByUrl}{$wTr->url} = {
                    acoustic   => int(($entry->{avgAcoustic} || 0) + 0.5),
                    taste      => $hlInfo ? ($hlInfo->{taste} || 0) : int(($entry->{tasteScore} || 0) + 0.5),
                    tasteBasis => $hlInfo ? ($hlInfo->{tasteBasis} || 'off') : ($entry->{tasteBasis} || 'off'),
                    pop        => $hlInfo ? ($hlInfo->{pop} || 0) : int(($entry->{albumPop} || 0) + 0.5),
                    total      => $hlInfo ? ($hlInfo->{score} || 0) : int(($entry->{matchScore} || 0) + 0.5),
                    route      => "${routePrefix}:$eSrc",
                };
            }
            push @selectedAlbumBlocks, {
                albumKey   => ($eRes->{albumKey} || ''),
                title      => ($eRes->{title} || 'Unknown'),
                artist     => ($eRes->{artist} || ''),
                urls       => \@blockUrls,
                trackCount => $eWinCount,
                fullCount  => $eFullCount,
                scoreInfo  => {
                    acoustic   => int(($entry->{avgAcoustic} || 0) + 0.5),
                    taste      => int(($entry->{tasteScore} || 0) + 0.5),
                    tasteBasis => ($entry->{tasteBasis} || 'off'),
                    pop        => int(($entry->{albumPop} || 0) + 0.5),
                    total      => int(($entry->{matchScore} || 0) + 0.5),
                    route      => "${routePrefix}:$eSrc",
                },
            };
            push @summaryParts, sprintf(
                '"%s" by %s (%d%s tracks)',
                ($eRes->{title} || 'Unknown'),
                ($eRes->{artist} || 'Unknown'),
                $eWinCount,
                ($isHighlightsMode ? "/$eFullCount" : '')
            );
            my $biasLog = defined $entry->{biasScore} ? sprintf(', bias=%d', int($entry->{biasScore})) : '';
            $log->info(sprintf(
                '%s selected: "%s" by %s (%d%s tracks, match=%.1f, votes=%d/%d, seeds=%d/%d, avgAcoustic=%.1f, avgRating=%s, taste=%d, pop=%d%s, popQueued=%d, source=%s)',
                ($isHighlightsMode ? 'Album highlights' : 'Album'),
                ($eRes->{title} || 'Unknown'),
                ($eRes->{artist} || 'Unknown'),
                $eWinCount,
                ($isHighlightsMode ? "/$eFullCount" : ''),
                ($entry->{matchScore} || 0),
                ($entry->{cand}{votes} || 0),
                $eFullCount,
                ($entry->{seedHits} || 0),
                $consensusDenom,
                ($entry->{avgAcoustic} || 0),
                (defined $eRes->{avgRating} ? $eRes->{avgRating} : 'unrated'),
                int(($entry->{tasteScore} || 0) + 0.5),
                int(($entry->{albumPop} || 0) + 0.5),
                $biasLog,
                $popQueued,
                $eSrc
            ));
        }

        my $noteSource = (scalar(keys %usedSources) > 1) ? join('+', sort keys %usedSources) : $winnerSource;
        $state->{selected} = \@allSelectedTracks;
        $state->{selectedAlbumBlocks} = \@selectedAlbumBlocks;
        my $winCount = scalar(@allSelectedTracks);
        my $fullWinCount = scalar(@{$winner->{tracks}});
        if (!length($state->{explorationNote} || '')) {
            if (scalar(@selectedEntries) > 1) {
                $state->{explorationNote} = sprintf(
                    '%s (%d albums, %d tracks, source=%s): %s',
                    ($isHighlightsMode ? 'Album Highlights' : 'Albums'),
                    scalar(@selectedEntries),
                    $winCount,
                    $noteSource,
                    join(' | ', @summaryParts)
                );
            }
            else {
                $state->{explorationNote} = $isHighlightsMode
                    ? sprintf(
                        'Album Highlights "%s" (%d/%d tracks, match=%.1f, votes=%d/%d, source=%s)',
                        ($winner->{title} || 'Unknown'),
                        $winCount,
                        $fullWinCount,
                        $winnerMatch,
                        $winnerVotes,
                        $fullWinCount,
                        $winnerSource
                    )
                    : sprintf(
                        'Album "%s" (%d tracks, match=%.1f, votes=%d/%d, source=%s)',
                        ($winner->{title} || 'Unknown'),
                        $winCount,
                        $winnerMatch,
                        $winnerVotes,
                        $fullWinCount,
                        $winnerSource
                    );
            }
        }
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

    my $outUrls = Plugins::OmniFlow::Plugin::_recordFinalizedRound($state);
    $state->{cb}->($client, $outUrls) if $state->{cb};
}

sub _prepareAlbumContext {
    my ($seedTracks, $profile) = @_;
    my $pm = $profile->{playbackMode} || 'tracks';
    my $isAlbumMode = ($pm eq 'albums' || $pm eq 'album_highlights') ? 1 : 0;
    my $mixSrcMode = Plugins::OmniFlow::Plugin::_normalizeMixSource($profile->{mixSource});
    my $fallbackBehav = $profile->{fallbackBehavior} || 'retry_next_seed';
    if (!$isAlbumMode) {
        my $maxR = ($fallbackBehav eq 'stop_strict') ? 1 : ($profile->{maxRetries} || 3);
        return (0, 'single', '', $seedTracks, ($maxR < 1 ? 1 : $maxR));
    }
    my ($albumSeedMode, $seedAlbumKey, $detectedSeeds) = _detectPlayedSeeds(
        $seedTracks,
        defined $profile->{albumMaxSeedTracks} ? int($profile->{albumMaxSeedTracks}) : 20
    );
    my $effSeeds = ($detectedSeeds && @$detectedSeeds) ? $detectedSeeds : $seedTracks;
    my $usesBlissCli = ($mixSrcMode eq 'bliss' && Plugins::OmniFlow::MixSource::Bliss::_willUseBlissCli($effSeeds->[0])) ? 1 : 0;
    my $isAmAlchemy = ($mixSrcMode eq 'audiomuse' && ($profile->{audiomuseEngine} || 'musicnn') eq 'alchemy') ? 1 : 0;
    my $maxR = 1;
    if ($isAmAlchemy) {
        $maxR = 1;
    }
    elsif ($albumSeedMode eq 'album' && ($mixSrcMode eq 'musicip' || $mixSrcMode eq 'audiomuse' || $usesBlissCli)) {
        $maxR = scalar(@$effSeeds);
        $maxR = 8 if $maxR > 8;
    }
    elsif ($fallbackBehav ne 'stop_strict') {
        $maxR = defined $profile->{maxRetries} ? int($profile->{maxRetries}) : 1;
        $maxR = 3 if $maxR > 3;
    }
    $maxR = 1 if $maxR < 1;
    return (1, $albumSeedMode, $seedAlbumKey, $effSeeds, $maxR);
}

sub _collectAlbumVotes {
    my ($state, $resolvedTracksRef, $seedTrack) = @_;
    $state->{albumVotes} ||= {};
    my $seedAlbKey = $state->{seedAlbumKey} || '';
    my $usedSeeds = delete $state->{lastMixSeedTracks};
    my @voteSeeds = (ref $usedSeeds eq 'ARRAY' && @$usedSeeds) ? @$usedSeeds : ($seedTrack);
    my @seedTags;
    my %seenTags;
    my $attemptIdx = defined $state->{attempt} ? $state->{attempt} : 0;
    for my $st (@voteSeeds) {
        my $tag;
        if ($st && $st->can('url') && defined $st->url && length $st->url) {
            $tag = 'url:' . $st->url;
        }
        elsif ($st && $st->can('id') && defined $st->id && length $st->id) {
            $tag = 'id:' . $st->id;
        }
        else {
            $tag = "$attemptIdx";
        }
        next if $seenTags{$tag}++;
        push @seedTags, $tag;
        $state->{albumTriedSeedKeys}{$tag} = 1;
    }
    @seedTags = ("$attemptIdx") unless @seedTags;
    $state->{albumTriedSeedKeys}{"$attemptIdx"} = 1 if !@voteSeeds;
    my $totalCand  = ($resolvedTracksRef && @$resolvedTracksRef) ? scalar(@$resolvedTracksRef) : 1;
    my $idx        = 0;
    for my $cand (@{ $resolvedTracksRef || [] }) {
        my $tr = $cand->{track};
        my $ak = _albumIdentity($tr);
        my $rankScore = 100 - int(($idx * 60) / $totalCand);
        $rankScore = 20 if $rankScore < 20;
        _recordAlbumVote($state->{albumVotes}, $ak, $tr, $rankScore, $seedAlbKey, \@seedTags);
        $idx++;
    }
}

sub _collectArtistHighlightVotes {
    my ($state, $resolvedTracksRef) = @_;
    $state->{artistVotes} ||= {};
    my $votes = $state->{artistVotes};
    my %seedArtists;
    for my $st (@{ $state->{seeds} || [] }) {
        next unless $st && $st->can('artistName');
        my $sk = Plugins::OmniFlow::Plugin::_normalizeArtistKey($st->artistName || '');
        $seedArtists{$sk} = 1 if length $sk;
    }
    my $attemptIdx = defined $state->{attempt} ? int($state->{attempt}) : 0;
    my $totalCand  = ($resolvedTracksRef && @$resolvedTracksRef) ? scalar(@$resolvedTracksRef) : 1;
    my $idx        = 0;
    for my $cand (@{ $resolvedTracksRef || [] }) {
        my $tr = $cand && $cand->{track};
        if (!$tr) { $idx++; next; }
        my $rawArtist = eval { $tr->can('artistName') ? ($tr->artistName || '') : '' };
        my $ak = Plugins::OmniFlow::Plugin::_normalizeArtistKey($rawArtist);
        if (!length($ak) || $ak =~ /^(?:various(?:\s+artists)?|va|verzamel|diverse\s+artiesten|soundtrack|unknown)$/ || $seedArtists{$ak}) {
            $idx++;
            next;
        }
        my $rankScore = 100 - int(($idx * 60) / $totalCand);
        $rankScore = 20 if $rankScore < 20;
        my $entry = $votes->{$ak} ||= {
            artistKey   => $ak,
            artistName  => "$rawArtist",
            repTrack    => $tr,
            votes       => 0,
            bestScore   => 0,
            voteSum     => 0,
            voteByUrl   => {},
            attempts    => {},
        };
        $entry->{votes}++;
        $entry->{voteSum} += $rankScore;
        $entry->{attempts}{$attemptIdx} = 1;
        if ($rankScore > ($entry->{bestScore} || 0)) {
            $entry->{bestScore} = $rankScore;
            $entry->{repTrack}  = $tr;
            $entry->{artistName} = "$rawArtist" if length $rawArtist;
        }
        my $u = eval { $tr->can('url') ? ($tr->url || '') : '' };
        if (length $u && $rankScore > ($entry->{voteByUrl}{$u} || 0)) {
            $entry->{voteByUrl}{$u} = $rankScore;
        }
        $idx++;
    }
    return scalar(keys %$votes);
}

sub _getLocalTracksForArtist {
    my ($artistName, $libraryId, $profile) = @_;
    $profile ||= {};
    my $normArtist = Plugins::OmniFlow::Plugin::_normalizeArtistKey($artistName || '');
    return [] unless length $normArtist;
    my $dbh = eval { Slim::Schema->dbh };
    if ($dbh) {
        my (@artistNames, @searchNames, %seenN, %seenS);
        for my $st (_artistSearchTokens($artistName)) {
            next if $seenS{$st}++;
            push @searchNames, $st;
        }
        for my $v ($normArtist, "the $normArtist") {
            next if $seenN{$v}++;
            push @artistNames, $v;
        }
        my $rawLc = lc($artistName || '');
        $rawLc =~ s/^\s+|\s+$//g;
        push @artistNames, $rawLc if length($rawLc) && !$seenN{$rawLc}++;

        my (@artConds, @artBinds);
        if (@searchNames) {
            splice @searchNames, 30 if @searchNames > 30;
            push @artConds, 'c.namesearch IN (' . join(',', ('?') x @searchNames) . ')';
            push @artBinds, @searchNames;
        }
        if (@artistNames) {
            splice @artistNames, 30 if @artistNames > 30;
            push @artConds, 'LOWER(c.name) IN (' . join(',', ('?') x @artistNames) . ')';
            push @artBinds, @artistNames;
        }
        return [] unless @artConds;

        my $libJoin   = length($libraryId || '') ? ' JOIN library_track lt ON lt.track = t.id' : '';
        my $libWhere  = length($libraryId || '') ? ' AND lt.library = ?' : '';
        my $compJoin  = $profile->{excludeCompilations} ? ' LEFT JOIN albums a ON a.id = t.album' : '';
        my $compWhere = $profile->{excludeCompilations} ? ' AND (a.compilation IS NULL OR a.compilation = 0)' : '';
        my $sql = "SELECT t.url FROM tracks t JOIN contributors c ON c.id = t.primary_artist${compJoin}${libJoin} "
            . "WHERE t.audio = 1${libWhere}${compWhere} AND (" . join(' OR ', @artConds) . ') '
            . 'LIMIT 2500';
        my @binds;
        push @binds, $libraryId if length($libraryId || '');
        push @binds, @artBinds;
        my $rows = eval { $dbh->selectall_arrayref($sql, undef, @binds) } || [];
        my (@candUrls, %seenU);
        for my $r (@$rows) {
            my $u = ($r && defined $r->[0]) ? "$r->[0]" : '';
            next if !length($u) || $seenU{$u}++ || !Plugins::OmniFlow::Plugin::_isLocalFileUrl($u);
            push @candUrls, $u;
        }
        return [] unless @candUrls;
        my $byUrl = Plugins::OmniFlow::Plugin::_batchFetchTracksByUrl(\@candUrls);
        my @tracks;
        for my $u (@candUrls) {
            my $tr = $byUrl->{$u};
            next unless $tr;
            my $trArt = Plugins::OmniFlow::Plugin::_normalizeArtistKey(eval { $tr->artistName } || '');
            next unless $trArt eq $normArtist;
            push @tracks, $tr;
        }
        return \@tracks;
    }

    # Mock fallback when no SQLite $dbh exists
    my @tracks;
    my $rs = eval { Slim::Schema->can('search') ? Slim::Schema->search('Track') : undef };
    if ($rs && $rs->can('next')) {
        while (my $tr = $rs->next) {
            next unless $tr && $tr->can('url') && defined $tr->url;
            next unless Plugins::OmniFlow::Plugin::_isLocalFileUrl($tr->url);
            my $trArt = Plugins::OmniFlow::Plugin::_normalizeArtistKey(eval { $tr->artistName } || '');
            next unless $trArt eq $normArtist;
            push @tracks, $tr;
            last if scalar(@tracks) >= 2500;
        }
    }
    return \@tracks;
}

sub _filterArtistHighlightTracks {
    my ($tracksRef, $metaMap, $profile, $opts) = @_;
    return ([], {}) unless $tracksRef && ref $tracksRef eq 'ARRAY' && @$tracksRef;
    $profile ||= {};
    $metaMap ||= {};
    $opts    ||= {};

    my $libraryId   = $opts->{libraryId} || '';
    my $viewSet     = $opts->{viewSet};
    if (!defined $viewSet && length($libraryId)) {
        my @tIds = map { $_->can('id') ? $_->id : () } @$tracksRef;
        $viewSet = Plugins::OmniFlow::Plugin::_batchFetchLibraryViewTrackIds($libraryId, \@tIds) if @tIds;
    }
    my $mixGenre    = $profile->{mixGenre};
    my $seedGenre   = $opts->{seedGenre} || '';
    my $minDur      = defined $profile->{minDurationSec} ? int($profile->{minDurationSec}) : 0;
    my $maxDur      = defined $profile->{maxDurationSec} ? int($profile->{maxDurationSec}) : 0;
    my $rawMinY     = defined $profile->{minYear} ? int($profile->{minYear}) : 0;
    my $rawMaxY     = defined $profile->{maxYear} ? int($profile->{maxYear}) : 0;
    my $minY        = ($rawMinY > 0 && $rawMaxY > 0 && $rawMinY > $rawMaxY) ? $rawMaxY : $rawMinY;
    my $maxY        = ($rawMinY > 0 && $rawMaxY > 0 && $rawMinY > $rawMaxY) ? $rawMinY : $rawMaxY;
    my $unkYearMode = $profile->{unknownYearMode} || 'allow';
    my $repeatDays  = defined $profile->{trackRepeatDays} ? int($profile->{trackRepeatDays}) : 0;
    my $dedupeSongs = $profile->{dedupeSongVersions} ? 1 : 0;
    my $recentSongKeys = $opts->{recentSongKeys};
    my $playlistSongKeys = $opts->{playlistSongKeys} || {};
    my $minRating   = defined $profile->{minRating} ? int($profile->{minRating}) : 0;
    my $unratedMode = $profile->{unratedMode} || 'exclude';
    my $cacheOnly   = $opts->{dryRun} ? 1 : 0;
    my $now         = $opts->{now} || time();
    my $seedUrlSet  = $opts->{seedUrlSet} || {};

    my @eligible;
    my %isUnratedByUrl;
    for my $tr (@$tracksRef) {
        next unless $tr && $tr->can('url') && defined $tr->url;
        my $u = $tr->url;
        next if $seedUrlSet->{$u};
        if (length($libraryId)) {
            my $tid = $tr->can('id') ? $tr->id : undef;
            my $allowed = (defined $tid && $viewSet) ? $viewSet->{$tid} : Plugins::OmniFlow::Plugin::_isTrackInLibraryView($tr, $libraryId);
            next unless $allowed;
        }
        if ($mixGenre && length $seedGenre) {
            my $cg = ($tr->can('genre') && $tr->genre) ? ($tr->genre->name || '') : '';
            next if lc($cg) ne lc($seedGenre);
        }
        my $lmsPath = Plugins::OmniFlow::Plugin::_urlToFilePath($u);
        next if Plugins::OmniFlow::Plugin::_isExcludedTrack($tr, $lmsPath, $profile);
        my $secs = ($tr->can('secs') && defined $tr->secs) ? int($tr->secs) : 0;
        next if $minDur > 0 && $secs > 0 && $secs < $minDur;
        next if $maxDur > 0 && $secs > 0 && $secs > $maxDur;
        if ($minY > 0 || $maxY > 0) {
            my $yi = Plugins::OmniFlow::Plugin::_resolveEffectiveTrackYear($tr, $profile, $cacheOnly);
            my $ty = int(($yi && $yi->{year}) || 0);
            next if $ty <= 0 && $unkYearMode eq 'exclude' && !($yi && $yi->{pending});
            next if $ty > 0 && $minY > 0 && $ty < $minY;
            next if $ty > 0 && $maxY > 0 && $ty > $maxY;
        }
        if ($repeatDays > 0) {
            my $lp = Plugins::OmniFlow::Filters::_getTrackLastPlayed($tr, $metaMap);
            next if defined $lp && $lp > 0 && ($now - $lp) < ($repeatDays * 86400);
        }
        if ($dedupeSongs) {
            my $sk = Plugins::OmniFlow::Plugin::_buildSongVersionKey(
                ($tr->can('artistName') ? ($tr->artistName || '') : ''),
                ($tr->can('title') ? ($tr->title || '') : '')
            );
            if ($sk) {
                next if $playlistSongKeys->{$sk};
                next if $repeatDays > 0 && $recentSongKeys && defined $recentSongKeys->{$sk} && ($now - $recentSongKeys->{$sk}) < ($repeatDays * 86400);
            }
        }
        my $rating = Plugins::OmniFlow::Filters::_getTrackRating($tr, $metaMap);
        my $isUnr = (!defined $rating || $rating <= 0) ? 1 : 0;
        next if !$isUnr && $minRating > 0 && $rating < $minRating;
        next if $isUnr && $unratedMode eq 'exclude';
        $isUnratedByUrl{$u} = $isUnr;
        push @eligible, $tr;
    }
    return (\@eligible, \%isUnratedByUrl);
}

sub _selectArtistHighlights {
    my ($tracksRef, $metaMap, $profile, $voteByUrlRef, $dryRun) = @_;
    return ([], {}, { artistKnown => 0, artistPending => 0, verifiedCount => 0, topLimit => 5, focusMode => 'artist_hits', cachedRanks => 0, needLb => 0, needDz => 0, needLfm => 0 })
        unless $tracksRef && ref $tracksRef eq 'ARRAY' && @$tracksRef;
    $metaMap      ||= {};
    $profile      ||= {};
    $voteByUrlRef ||= {};

    my $topN = defined $profile->{artistTopLimit} ? int($profile->{artistTopLimit}) : 5;
    $topN = 1   if $topN < 1;
    $topN = 100 if $topN > 100;
    my $blockLimit = ($topN > 15) ? 15 : $topN;
    my $focusMode  = (($profile->{artistTrackFocus} || 'off') eq 'deep_cuts') ? 'deep_cuts' : 'artist_hits';
    my $tasteSrc   = $profile->{tasteSource} || 'off';
    my $tasteWt    = defined $profile->{tasteWeight} ? int($profile->{tasteWeight}) : 0;
    $tasteWt = 0 if $tasteWt < 0;
    $tasteWt = 100 if $tasteWt > 100;
    my $tasteActive = ($tasteSrc ne 'off' && $tasteWt > 0) ? 1 : 0;
    my $tasteNormW  = $tasteActive ? (0.25 * ($tasteWt / 100)) : 0;

    my %bestBySong;
    my @songKeysOrder;
    my ($artistKnown, $artistPending, $verifiedCount, $cachedRanks) = (0, 0, 0, 0);
    my ($needLb, $needDz, $needLfm) = (0, 0, 0);
    my %rankConsCache;

    for my $idx (0 .. $#$tracksRef) {
        my $tr = $tracksRef->[$idx];
        my $u  = eval { $tr->url } || '';
        my $rating = Plugins::OmniFlow::Filters::_getTrackRating($tr, $metaMap);
        my $hasRating = (defined $rating && $rating > 0) ? 1 : 0;
        my $ratingVal = $hasRating ? int($rating) : 0;
        my $af = Plugins::OmniFlow::ExternalData::_getArtistTrackRank($tr, $profile, $dryRun ? 1 : 0, \%rankConsCache) || {};
        $artistKnown   = 1 if $af->{artistKnown};
        $artistPending = 1 if $af->{pending};
        $needLb        = 1 if $af->{needLb};
        $needDz        = 1 if $af->{needDz};
        $needLfm       = 1 if $af->{needLfm};
        $cachedRanks++ if defined $af->{rank} && $af->{rank} > 0;

        my $rank = (defined $af->{rank} && $af->{rank} > 0) ? int($af->{rank}) : undef;
        my $inTopN = ($af->{inTopN} ? 1 : 0);
        my $popInfo = eval { Plugins::OmniFlow::ExternalData::_getTrackPopularityScore($tr, { %$profile, popularitySource => ($profile->{popularitySource} || 'auto') }) };
        my $popScore = ($popInfo && ref $popInfo eq 'HASH' && defined $popInfo->{score}) ? int($popInfo->{score}) : 0;
        my $voteScore = (length($u) && defined $voteByUrlRef->{$u}) ? int($voteByUrlRef->{$u}) : 0;
        my $tasteScore = 0;
        my $tasteBasis = 'off';
        if ($tasteActive) {
            my $td = eval { Plugins::OmniFlow::ExternalData::_getTasteScoreDetails($tr, $profile) };
            if ($td && ref $td eq 'HASH') {
                $tasteScore = defined $td->{score} ? int($td->{score}) : 0;
                $tasteBasis = $td->{basis} || 'artist';
            }
        }

        my ($sSum, $wSum) = (0, 0);
        if ($hasRating)      { $sSum += $ratingVal * 0.45;          $wSum += 0.45; }
        if ($popScore > 0)   { $sSum += $popScore * 0.30;           $wSum += 0.30; }
        if ($voteScore > 0)  { $sSum += $voteScore * 0.15;          $wSum += 0.15; }
        if ($tasteScore > 0) { $sSum += $tasteScore * $tasteNormW;  $wSum += $tasteNormW; }
        my $score = ($wSum > 0) ? ($sSum / $wSum) : 0;
        $score += 3 if $hasRating && $popScore > 0;
        my $secs = eval { $tr->can('secs') ? $tr->secs : 0 } || 0;
        $score -= 25 if $secs > 0 && $secs < 60;

        my $title = eval { $tr->can('title') ? ($tr->title || '') : '' };
        my $isLiveOrAlt = ($title =~ /\b(?:live|acoustic|demo|karaoke|instrumental|remix)\b/i) ? 1 : 0;

        my $tier;
        if ($focusMode eq 'deep_cuts') {
            if (!$inTopN) {
                $tier = $artistKnown ? 0 : 1;
            }
            else {
                $tier = 2;
            }
        }
        else {
            if ($inTopN) {
                $tier = 0;
            }
            elsif ($artistKnown && defined $rank) {
                $tier = 1;
            }
            else {
                $tier = 2;
            }
        }

        my $entry = {
            track       => $tr,
            url         => $u,
            origIdx     => $idx,
            tier        => $tier,
            rank        => $rank,
            inTopN      => $inTopN,
            source      => ($af->{source} || 'none'),
            ratingVal   => $ratingVal,
            hasRating   => $hasRating,
            isLiveOrAlt => $isLiveOrAlt,
            popScore    => $popScore,
            voteScore   => $voteScore,
            tasteScore  => $tasteScore,
            tasteBasis  => $tasteBasis,
            score       => $score,
        };

        my $sk = Plugins::OmniFlow::Plugin::_buildSongVersionKey(
            eval { $tr->can('artistName') ? ($tr->artistName || '') : '' },
            $title
        ) || $u || "idx:$idx";
        if (!exists $bestBySong{$sk}) {
            $bestBySong{$sk} = $entry;
            push @songKeysOrder, $sk;
        }
        else {
            my $cur = $bestBySong{$sk};
            my $better = ($entry->{hasRating} <=> $cur->{hasRating})
                || ($cur->{isLiveOrAlt} <=> $entry->{isLiveOrAlt})
                || ($entry->{score} <=> $cur->{score});
            $bestBySong{$sk} = $entry if $better > 0;
        }
    }

    my @entries = map { $bestBySong{$_} } @songKeysOrder;
    for my $e (@entries) {
        if ($focusMode eq 'deep_cuts') {
            $verifiedCount++ if !$e->{inTopN} && $artistKnown;
        }
        else {
            $verifiedCount++ if $e->{inTopN};
        }
    }

    @entries = sort {
        ($a->{tier} <=> $b->{tier})
        || (($focusMode eq 'artist_hits' && $a->{tier} <= 1 && defined($a->{rank}) && defined($b->{rank}))
            ? ($a->{rank} <=> $b->{rank})
            : 0)
        || (($focusMode eq 'deep_cuts' && $a->{tier} == 2 && defined($a->{rank}) && defined($b->{rank}))
            ? ($b->{rank} <=> $a->{rank})
            : 0)
        || ($b->{hasRating} <=> $a->{hasRating})
        || ($b->{score} <=> $a->{score})
        || ($a->{isLiveOrAlt} <=> $b->{isLiveOrAlt})
        || ($a->{origIdx} <=> $b->{origIdx})
    } @entries;

    my $take = scalar(@entries) < $blockLimit ? scalar(@entries) : $blockLimit;
    my @picked = $take > 0 ? @entries[0 .. ($take - 1)] : ();
    my (@outTracks, %infoByUrl);
    for my $e (@picked) {
        push @outTracks, $e->{track};
        $infoByUrl{$e->{url}} = {
            acoustic   => $e->{voteScore},
            score      => int($e->{score} + 0.5),
            pop        => $e->{popScore},
            vote       => $e->{voteScore},
            taste      => $e->{tasteScore},
            tasteBasis => $e->{tasteBasis},
            rank       => $e->{rank},
            inTopN     => $e->{inTopN},
            tier       => $e->{tier},
            focusSrc   => $e->{source},
        } if length $e->{url};
    }

    return (
        \@outTracks,
        \%infoByUrl,
        {
            artistKnown   => $artistKnown,
            artistPending => $artistPending,
            verifiedCount => $verifiedCount,
            cachedRanks   => $cachedRanks,
            needLb        => $needLb,
            needDz        => $needDz,
            needLfm       => $needLfm,
            topLimit      => $topN,
            blockLimit    => $blockLimit,
            focusMode     => $focusMode,
            eligibleTotal => scalar(@entries),
        }
    );
}

sub _finalizeArtistHighlightsSelection {
    my ($state) = @_;
    my $log       = Plugins::OmniFlow::Plugin::_log();
    my $client    = $state->{client};
    my $profile   = $state->{profile} || Plugins::OmniFlow::Plugin::_buildLegacyProfile();
    my $libraryId = $state->{libraryId} || '';
    my @seeds     = $state->{seeds} ? @{$state->{seeds}} : ();
    my $primarySeed = $seeds[0];

    Plugins::OmniFlow::ExternalData::_refreshPopularityCacheIfNeeded($profile) if !$state->{dryRun};

    my ($cdArtists) = _buildAlbumCooldownSets(
        \@seeds,
        $state->{dryRun} ? ($state->{dryRunHistory} || []) : undef,
        $profile,
        $client
    );
    my %seedArtists;
    my %seedUrlSet = %{ $state->{seedUrlSet} || {} };
    for my $st (@seeds) {
        next unless $st;
        $seedUrlSet{$st->url} = 1 if $st->can('url') && defined $st->url;
        if ($st->can('artistName')) {
            my $sk = Plugins::OmniFlow::Plugin::_normalizeArtistKey($st->artistName || '');
            $seedArtists{$sk} = 1 if length $sk;
        }
    }

    my @seedGenres;
    my %seenG;
    for my $stTr (@seeds) {
        for my $gn (Plugins::OmniFlow::Plugin::_getTrackGenreNames($stTr)) {
            next unless defined $gn && length $gn;
            my $gk = lc($gn);
            next if $seenG{$gk}++;
            push @seedGenres, $gn;
        }
    }
    my $seedGenre = ($profile->{mixGenre} && @seedGenres) ? $seedGenres[0] : '';

    my $repeatDays  = defined $profile->{trackRepeatDays} ? int($profile->{trackRepeatDays}) : 0;
    my $dedupeSongs = $profile->{dedupeSongVersions} ? 1 : 0;
    my $recentSongKeys = ($dedupeSongs && $repeatDays > 0)
        ? ($state->{recentSongKeys}{$repeatDays} ||= Plugins::OmniFlow::Plugin::_batchFetchRecentSongKeys($repeatDays))
        : undef;
    my %playlistSongKeys;
    if ($dedupeSongs) {
        for my $stTr (@seeds) {
            next unless $stTr && $stTr->can('artistName');
            my $sk = Plugins::OmniFlow::Plugin::_buildSongVersionKey($stTr->artistName || '', $stTr->can('title') ? ($stTr->title || '') : '');
            $playlistSongKeys{$sk} = 1 if length $sk;
        }
    }

    my $filterOpts = {
        libraryId        => $libraryId,
        seedGenre        => $seedGenre,
        recentSongKeys   => $recentSongKeys,
        playlistSongKeys => \%playlistSongKeys,
        seedUrlSet       => \%seedUrlSet,
        now              => time(),
        dryRun           => $state->{dryRun} ? 1 : 0,
    };

    my $artistVotes = $state->{artistVotes} || {};
    my @rankedArtists = sort {
        (($b->{bestScore} + ($b->{votes} * 4)) <=> ($a->{bestScore} + ($a->{votes} * 4)))
        || ($b->{votes} <=> $a->{votes})
        || (lc($a->{artistName} || '') cmp lc($b->{artistName} || ''))
    } values %$artistVotes;

    my %exclArtistMap = map {
        my $k = Plugins::OmniFlow::Plugin::_normalizeArtistKey($_);
        length($k) ? ($k => 1) : ()
    } split(/[\r\n,;]+/, ($profile->{excludedArtists} || ''));

    my $topN = defined $profile->{artistTopLimit} ? int($profile->{artistTopLimit}) : 5;
    $topN = 1 if $topN < 1;
    $topN = 100 if $topN > 100;
    my $blockLimit = ($topN > 15) ? 15 : $topN;
    my $focusMode  = (($profile->{artistTrackFocus} || 'off') eq 'deep_cuts') ? 'deep_cuts' : 'artist_hits';

    my ($lbQ, $dzQ, $lfmQ) = (0, 0, 0);
    my @eligiblePool;
    my $inspected = 0;

    my $evaluateArtistCandidate = sub {
        my ($cand, $srcLabel) = @_;
        my $ak = $cand->{artistKey} || '';
        return 0 unless length $ak;
        return 0 if $seedArtists{$ak} || ($cdArtists && $cdArtists->{$ak}) || $exclArtistMap{$ak};
        my $rawTracks = _getLocalTracksForArtist($cand->{artistName}, $libraryId, $profile);
        return 0 unless $rawTracks && @$rawTracks;
        my @urls = map { $_->url } grep { $_ && $_->can('url') && defined $_->url } @$rawTracks;
        my $metaMap = @urls ? Plugins::OmniFlow::Filters::_batchFetchPersistentMeta(\@urls) : {};
        my ($eligTracks) = _filterArtistHighlightTracks($rawTracks, $metaMap, $profile, $filterOpts);
        return 0 unless $eligTracks && @$eligTracks;

        my ($picked, $hlInfoByUrl, $sum) = _selectArtistHighlights($eligTracks, $metaMap, $profile, $cand->{voteByUrl} || {}, $state->{dryRun} ? 1 : 0);
        return 0 unless $picked && @$picked;

        if ($sum->{artistPending} && !$state->{dryRun}) {
            my $repTr = $eligTracks->[0];
            if ($sum->{needLb} && $lbQ < 12) {
                $lbQ += Plugins::OmniFlow::ExternalData::_queueListenBrainzArtistTopFetch($cand->{artistName}, $repTr);
            }
            if ($sum->{needDz} && $dzQ < 12) {
                $dzQ += Plugins::OmniFlow::ExternalData::_queueDeezerArtistTopFetch($cand->{artistName}, $repTr);
            }
            if ($sum->{needLfm} && $lfmQ < 8) {
                $lfmQ += Plugins::OmniFlow::ExternalData::_queueLastFmArtistPopularityFetch($cand->{artistName});
            }
        }

        my $eligCount   = int($sum->{eligibleTotal} || scalar(@$eligTracks));
        my $fillRatio   = $blockLimit > 0 ? (($eligCount < $blockLimit ? $eligCount : $blockLimit) / $blockLimit) : 1;
        my $covBonus    = 25 * $fillRatio;
        my $readyBonus  = ($sum->{verifiedCount} > 0) ? 15 : ($sum->{artistKnown} ? 6 : 0);
        my $rSum = 0;
        my $rCnt = 0;
        my ($tSum, $tCnt) = (0, 0);
        for my $pTr (@$picked) {
            my $u = $pTr->url;
            my $r = Plugins::OmniFlow::Filters::_getTrackRating($pTr, $metaMap);
            if (defined $r && $r > 0) { $rSum += $r; $rCnt++; }
            my $inf = $hlInfoByUrl->{$u};
            if ($inf && ($inf->{taste} || 0) > 0) { $tSum += $inf->{taste}; $tCnt++; }
        }
        my $avgRat   = $rCnt > 0 ? ($rSum / $rCnt) : 0;
        my $avgTaste = $tCnt > 0 ? ($tSum / $tCnt) : 0;
        my $tasteWt  = defined $profile->{tasteWeight} ? int($profile->{tasteWeight}) : 0;
        my $voteB    = ($cand->{votes} || 1);
        $voteB = 5 if $voteB > 5;
        my $matchScore = (($cand->{bestScore} || 50) * 0.55)
            + ($voteB * 4)
            + $covBonus
            + $readyBonus
            + ($avgRat * 0.20)
            + ($avgTaste * 0.20 * ($tasteWt / 100));

        push @eligiblePool, {
            cand        => $cand,
            picked      => $picked,
            hlInfoByUrl => $hlInfoByUrl,
            summary     => $sum,
            avgRating   => $rCnt > 0 ? int($avgRat + 0.5) : undef,
            avgTaste    => int($avgTaste + 0.5),
            matchScore  => $matchScore,
            source      => $srcLabel,
        };
        return 1;
    };

    for my $cand (@rankedArtists) {
        last if $inspected >= 25 || scalar(@eligiblePool) >= 12;
        $inspected++;
        $evaluateArtistCandidate->($cand, 'mix_engine');
    }

    # Local fallback via cached similar artists if MusicIP/Bliss yielded no eligible artist
    if (!@eligiblePool && ($profile->{fallbackBehavior} || 'retry_next_seed') ne 'stop_strict') {
        my $repName = ($primarySeed && $primarySeed->can('artistName')) ? ($primarySeed->artistName || '') : '';
        if (length $repName) {
            my $simList = Plugins::OmniFlow::ExternalData::_getCachedSimilarArtists('auto', $repName, $state->{dryRun} ? 1 : 0);
            for my $simArt (@{ $simList || [] }) {
                last if scalar(@eligiblePool) >= 5;
                my $sk = Plugins::OmniFlow::Plugin::_normalizeArtistKey($simArt || '');
                next unless length($sk);
                $evaluateArtistCandidate->({
                    artistKey  => $sk,
                    artistName => $simArt,
                    votes      => 1,
                    bestScore  => 55,
                    voteByUrl  => {},
                }, 'similar_artist');
            }
        }
    }

    my $popQueued = $lbQ + $dzQ + $lfmQ;
    if (@eligiblePool) {
        @eligiblePool = sort {
            ($b->{matchScore} <=> $a->{matchScore})
            || (scalar(@{$b->{picked}}) <=> scalar(@{$a->{picked}}))
            || (lc($a->{cand}{artistName} || '') cmp lc($b->{cand}{artistName} || ''))
        } @eligiblePool;

        my $blocksToAdd = defined $profile->{albumsToAdd} ? int($profile->{albumsToAdd}) : 1;
        $blocksToAdd = 1 if $blocksToAdd < 1;
        $blocksToAdd = 5 if $blocksToAdd > 5;
        my $maxIdx = $#eligiblePool < ($blocksToAdd - 1) ? $#eligiblePool : ($blocksToAdd - 1);
        my @winners = @eligiblePool[0 .. $maxIdx];
        my @allPicked;
        my @artSummaries;
        $state->{scoreByUrl} ||= {};

        for my $win (@winners) {
            my $pickedTracks = $win->{picked};
            my $hlInfoByUrl  = $win->{hlInfoByUrl};
            my $sum          = $win->{summary};
            push @allPicked, @$pickedTracks;

            for my $pTr (@$pickedTracks) {
                my $u = $pTr->url;
                my $inf = $hlInfoByUrl->{$u} || {};
                $state->{scoreByUrl}{$u} = {
                    acoustic   => int(($win->{cand}{bestScore} || 0) + 0.5),
                    taste      => int(($inf->{taste} || 0) + 0.5),
                    tasteBasis => $inf->{tasteBasis} || 'off',
                    pop        => int(($inf->{pop} || 0) + 0.5),
                    total      => int(($inf->{score} || $win->{matchScore} || 0) + 0.5),
                    route      => "artist_highlights:$focusMode:$win->{source}",
                };
                my $rkTxt = defined($inf->{rank}) ? "#$inf->{rank}" : ($sum->{artistPending} ? 'warming' : 'unranked');
                $log->info(sprintf(
                    'Accepted Artist Highlight track "%s" by %s (focus=%s, rank=%s/%s, score=%d)',
                    ($pTr->can('title') ? ($pTr->title || $u) : $u),
                    $win->{cand}{artistName},
                    $focusMode,
                    $rkTxt,
                    ($inf->{focusSrc} || 'local'),
                    int(($inf->{score} || 0) + 0.5)
                ));
            }
            push @artSummaries, sprintf(
                '"%s" (%d/%d tracks)',
                $win->{cand}{artistName},
                scalar(@$pickedTracks),
                ($sum->{eligibleTotal} || scalar(@$pickedTracks))
            );
            $log->info(sprintf(
                'Artist highlights selected: "%s" (%d/%d tracks, focus=%s, topN=%d, match=%.1f, votes=%d, cachedRanks=%d, popQueued=%d, source=%s)',
                $win->{cand}{artistName},
                scalar(@$pickedTracks),
                ($sum->{eligibleTotal} || scalar(@$pickedTracks)),
                $focusMode,
                $topN,
                $win->{matchScore},
                ($win->{cand}{votes} || 0),
                ($sum->{cachedRanks} || 0),
                $popQueued,
                $win->{source}
            ));
        }

        $state->{selected} = \@allPicked;
        $state->{roundRunnerUps} ||= [];
        for my $ruIdx (($maxIdx + 1) .. $#eligiblePool) {
            last if scalar(@{$state->{roundRunnerUps}}) >= 5;
            my $ru   = $eligiblePool[$ruIdx];
            my $ruTr = $ru->{picked} && $ru->{picked}[0];
            next unless $ruTr && $ruTr->can('url');
            my $si = {
                acoustic   => int(($ru->{cand}{bestScore} || 0) + 0.5),
                taste      => int(($ru->{avgTaste} || 0) + 0.5),
                tasteBasis => 'artist',
                pop        => 0,
                total      => int(($ru->{matchScore} || 0) + 0.5),
                route      => 'artist_highlights:runner_up',
            };
            push @{$state->{roundRunnerUps}}, Plugins::OmniFlow::Plugin::_buildCandidateEntry($ruTr, $si, $ru->{avgRating});
        }

        if (!length($state->{explorationNote} || '')) {
            my $win0 = $winners[0];
            $state->{explorationNote} = (scalar(@winners) > 1)
                ? sprintf(
                    'Artist Highlights (%d artists, %d tracks, %s topN=%d): %s',
                    scalar(@winners),
                    scalar(@allPicked),
                    $focusMode,
                    $topN,
                    join(' | ', @artSummaries)
                )
                : sprintf(
                    'Artist Highlights "%s" (%d/%d tracks, %s topN=%d, cachedRanks=%d, source=%s)',
                    $win0->{cand}{artistName},
                    scalar(@allPicked),
                    ($win0->{summary}{eligibleTotal} || scalar(@allPicked)),
                    $focusMode,
                    $topN,
                    ($win0->{summary}{cachedRanks} || 0),
                    $win0->{source}
                );
        }
    }
    else {
        $state->{selected} = [];
        $log->info(sprintf(
            'No eligible artist found for Artist Highlights (voted=%d, popQueued=%d); returning empty selection safely',
            scalar(@rankedArtists),
            $popQueued
        ));
    }

    if ($state->{dryRun}) {
        Plugins::OmniFlow::Plugin::_finalizeDryRunRound($state);
        return;
    }
    my $outUrls = Plugins::OmniFlow::Plugin::_recordFinalizedRound($state);
    $state->{cb}->($client, $outUrls) if $state->{cb};
}

sub _findAlbumBlockIndexForTrack {
    my ($round, $trackUrl) = @_;
    return 0 unless ref $round eq 'HASH' && length($trackUrl || '') && ref $round->{selectedAlbums} eq 'ARRAY';
    my $albs = $round->{selectedAlbums};
    for my $ai (0 .. $#$albs) {
        my $alb = $albs->[$ai];
        next unless ref $alb eq 'HASH' && ref $alb->{tracks} eq 'ARRAY';
        for my $tr (@{$alb->{tracks}}) {
            next unless ref $tr eq 'HASH' && $tr->{url};
            return $ai if Plugins::OmniFlow::Plugin::_urlsMatch($tr->{url}, $trackUrl);
        }
    }
    return 0;
}

sub _buildLiveAlbumRoundData {
    my ($state, $profile, $liveSelectedRef) = @_;
    my $roundPm = ($profile && $profile->{playbackMode}) ? $profile->{playbackMode} : 'tracks';
    my $roundIsAlbumMode = ($roundPm eq 'albums' || $roundPm eq 'album_highlights') ? 1 : 0;
    return ($roundPm, $roundIsAlbumMode, [], []) unless $roundIsAlbumMode;

    my %liveSelByUrl = map { ($_ && $_->{url}) ? ($_->{url} => $_) : () } @{$liveSelectedRef || []};
    my (@liveSelectedAlbums, %pickedAlbKeys);
    if (ref $state->{selectedAlbumBlocks} eq 'ARRAY') {
        for my $blk (@{$state->{selectedAlbumBlocks}}) {
            next unless ref $blk eq 'HASH';
            my @blkTracks;
            for my $bu (@{$blk->{urls} || []}) {
                push @blkTracks, $liveSelByUrl{$bu} if defined $bu && $liveSelByUrl{$bu};
            }
            next unless @blkTracks;
            my $ak = $blk->{albumKey} || '';
            $pickedAlbKeys{$ak} = 1 if length $ak;
            push @liveSelectedAlbums, {
                albumKey   => $ak,
                title      => ($blk->{title} || 'Unknown'),
                artist     => ($blk->{artist} || ''),
                trackCount => scalar(@blkTracks),
                fullCount  => ($blk->{fullCount} || scalar(@blkTracks)),
                tracks     => \@blkTracks,
                scoreInfo  => ($blk->{scoreInfo} ? { %{$blk->{scoreInfo}} } : { acoustic => 0, taste => 0, tasteBasis => 'off', pop => 0, total => 0, route => 'album' }),
            };
        }
    }

    my @topAlbumCandidates;
    if (ref $state->{albumRunnerUps} eq 'ARRAY') {
        my %seenTopAlb;
        my @sortedAlbRunners = sort {
            (($b && $b->{scoreInfo} && $b->{scoreInfo}{total}) || 0) <=> (($a && $a->{scoreInfo} && $a->{scoreInfo}{total}) || 0)
        } @{$state->{albumRunnerUps}};
        for my $ac (@sortedAlbRunners) {
            last if scalar(@topAlbumCandidates) >= 5;
            next unless ref $ac eq 'HASH' && ref $ac->{tracks} eq 'ARRAY' && @{$ac->{tracks}};
            my $ak = $ac->{albumKey} || '';
            next if length($ak) && ($pickedAlbKeys{$ak} || $seenTopAlb{$ak});
            $seenTopAlb{$ak} = 1 if length $ak;
            my @clonedTracks = map {
                {
                    %$_,
                    scoreInfo => ($_->{scoreInfo} ? { %{$_->{scoreInfo}} } : { acoustic => 0, taste => 0, tasteBasis => 'off', pop => 0, total => 0, route => 'album:runner_up' }),
                }
            } @{$ac->{tracks}};
            push @topAlbumCandidates, {
                albumKey   => $ak,
                title      => ($ac->{title} || 'Unknown'),
                artist     => ($ac->{artist} || ''),
                url        => ($ac->{url} || $clonedTracks[0]{url} || ''),
                trackCount => scalar(@clonedTracks),
                fullCount  => ($ac->{fullCount} || scalar(@clonedTracks)),
                tracks     => \@clonedTracks,
                scoreInfo  => ($ac->{scoreInfo} ? { %{$ac->{scoreInfo}} } : { acoustic => 0, taste => 0, tasteBasis => 'off', pop => 0, total => 0, route => 'album:runner_up' }),
            };
        }
    }
    return ($roundPm, $roundIsAlbumMode, \@liveSelectedAlbums, \@topAlbumCandidates);
}

sub _buildAlbumTop5Items {
    my ($client, $round, $rawIdx) = @_;
    my $albCands = $round->{topAlbumCandidates} || [];
    my $selAlbums = $round->{selectedAlbums} || [];
    my $trWord = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_ALBUM_TRACKS_LABEL') } || 'tracks';
    my @items;
    if (!defined $rawIdx && scalar(@$selAlbums) > 1) {
        my $replaceAlbLbl = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_LIVE_REPLACE_ALBUM_TARGET') } || 'Replace album in playlist';
        for my $aIdx (0 .. $#$selAlbums) {
            my $alb = $selAlbums->[$aIdx];
            my $aCnt = $alb->{trackCount} || scalar(@{$alb->{tracks} || []});
            my $aName = '#' . ($aIdx + 1) . ' ' . ($alb->{artist} ? $alb->{artist} . ' - ' : '') . ($alb->{title} || 'Album') . " ($aCnt $trWord)";
            push @items, {
                text    => "$replaceAlbLbl: $aName",
                actions => { go => { player => 0, cmd => ['omniflow', 'top5', "$round->{seq}_$aIdx"] } },
            };
        }
        return \@items;
    }
    my $albIdx = (defined $rawIdx && "$rawIdx" =~ /^\d+$/) ? int($rawIdx) : 0;
    $albIdx = 0 if $albIdx < 0 || $albIdx > $#$selAlbums;
    for my $cIdx (0 .. $#$albCands) {
        my $cand = $albCands->[$cIdx];
        my $cTok = Plugins::OmniFlow::Plugin::_shortUrlToken($cand->{url} || $cand->{albumKey} || '');
        next unless length $cTok;
        my $cCnt = $cand->{trackCount} || scalar(@{$cand->{tracks} || []});
        my $cName = ($cand->{artist} ? $cand->{artist} . ' - ' : '') . ($cand->{title} || 'Album') . " ($cCnt $trWord)";
        my $cLabel = ($cIdx + 1) . '. ' . $cName . Plugins::OmniFlow::Plugin::_formatNativeScoreSuffix($cand->{scoreInfo}, $client);
        push @items, {
            text    => $cLabel,
            actions => { go => { player => 0, cmd => ['omniflow', 'replacealbum', "$round->{seq}_" . $albIdx . "_$cTok"] } },
        };
    }
    return \@items;
}

sub _replaceLiveDstmAlbumImpl {
    my ($opts, $feedMapRef, $historyMapRef) = @_;
    my $log = Plugins::OmniFlow::Plugin::_log();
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
    my $feedList = ($feedMapRef && $feedMapRef->{$cid}) ? $feedMapRef->{$cid} : [];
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

    my $selAlbums = $round->{selectedAlbums} || [];
    my $rawIdx = defined $opts->{albumIndex} ? "$opts->{albumIndex}" : '0';
    return { status => 'error', error => 'invalid_index' } unless $rawIdx =~ /^\d+$/;
    my $albIdx = int($rawIdx);
    return { status => 'error', error => 'invalid_index' } if $albIdx < 0 || $albIdx > $#$selAlbums;

    my $candKey = defined $opts->{candidateAlbumKey} ? "$opts->{candidateAlbumKey}" : '';
    $candKey =~ s/^\s+|\s+$//g;
    my $candUrl = defined $opts->{candidateUrl} ? "$opts->{candidateUrl}" : '';
    $candUrl =~ s/^\s+|\s+$//g;
    return { status => 'error', error => 'candidate_not_found' } unless length($candKey) || length($candUrl);

    my $topAlbs = $round->{topAlbumCandidates} || [];
    my $cand;
    for my $c (@$topAlbs) {
        next unless ref $c eq 'HASH';
        if (length($candKey) && ($c->{albumKey} || '') eq $candKey) {
            $cand = $c;
            last;
        }
        if (length($candUrl) && Plugins::OmniFlow::Plugin::_urlsMatch($c->{url} || '', $candUrl)) {
            $cand = $c;
            last;
        }
    }
    return { status => 'error', error => 'candidate_not_found' } unless $cand && ref $cand->{tracks} eq 'ARRAY' && @{$cand->{tracks}};

    my $oldAlbum = $selAlbums->[$albIdx];
    my $oldTracks = (ref $oldAlbum eq 'HASH' && ref $oldAlbum->{tracks} eq 'ARRAY') ? $oldAlbum->{tracks} : [];
    return { status => 'error', error => 'not_in_playlist' } unless @$oldTracks;

    my $shuffleMode = 0;
    my $shuffleOk = eval { $shuffleMode = Slim::Player::Playlist::shuffle($targetClient) || 0; 1 };
    if (!$shuffleOk) {
        $log->warn("Could not read shuffle mode for player $cid (failing closed): $@");
        return { status => 'error', error => 'shuffle_check_failed' };
    }
    return { status => 'error', error => 'shuffle_enabled' } if $shuffleMode;

    my @oldUrls = grep { length $_ } map { (ref $_ eq 'HASH' && $_->{url}) ? $_->{url} : '' } @$oldTracks;
    return { status => 'error', error => 'not_in_playlist' } unless @oldUrls;

    my $pl = eval { Slim::Player::Playlist::playList($targetClient) } || [];
    my @bestRun;
    for (my $start = 0; $start <= $#$pl; $start++) {
        my @left = @oldUrls;
        my @run;
        for (my $i = $start; $i <= $#$pl && @left; $i++) {
            my $item = $pl->[$i];
            my $u = (blessed($item) && $item->can('url')) ? ($item->url || '') : (defined $item ? "$item" : '');
            last unless length $u;
            my $hit = -1;
            for my $k (0 .. $#left) {
                if (Plugins::OmniFlow::Plugin::_urlsMatch($u, $left[$k])) {
                    $hit = $k;
                    last;
                }
            }
            last if $hit < 0;
            push @run, $i;
            splice @left, $hit, 1;
        }
        if (@run && scalar(@run) >= scalar(@bestRun)) {
            @bestRun = @run;
        }
    }
    my @matchedIndices = @bestRun;
    return { status => 'error', error => 'not_in_playlist' } unless @matchedIndices;

    my $playingIdx = eval { Slim::Player::Source::playingSongIndex($targetClient) };
    my $curIdx = (defined($playingIdx) && $playingIdx =~ /^\d+$/) ? int($playingIdx) : -1;
    if ($curIdx < 0) {
        my $curSong = eval { Slim::Player::Playlist::song($targetClient) };
        my $curUrl = (blessed($curSong) && $curSong->can('url')) ? ($curSong->url || '') : '';
        if (length $curUrl) {
            for my $mi (@matchedIndices) {
                my $item = $pl->[$mi];
                my $u = (blessed($item) && $item->can('url')) ? ($item->url || '') : (defined $item ? "$item" : '');
                if (Plugins::OmniFlow::Plugin::_urlsMatch($u, $curUrl)) {
                    $curIdx = $mi;
                    last;
                }
            }
        }
    }
    my $isCurrent = ($curIdx >= 0 && scalar(grep { $_ == $curIdx } @matchedIndices) > 0) ? 1 : 0;

    my @newUrls = grep { length $_ } map { (ref $_ eq 'HASH' && $_->{url}) ? $_->{url} : '' } @{$cand->{tracks}};
    return { status => 'error', error => 'candidate_not_found' } unless @newUrls;
    my $newCount = scalar(@newUrls);
    my $origEnd = scalar(@$pl);

    for my $nu (@newUrls) {
        $targetClient->execute(['playlist', 'add', $nu]);
    }
    if ($isCurrent) {
        my $targetBase = $curIdx + 1;
        for my $j (0 .. ($newCount - 1)) {
            my ($src, $dst) = ($origEnd + $j, $targetBase + $j);
            $targetClient->execute(['playlist', 'move', $src, $dst]) if $src > $dst;
        }
        $targetClient->execute(['playlist', 'index', $targetBase]);
        my @delIndices = sort { $b <=> $a } map { $_ > $curIdx ? ($_ + $newCount) : $_ } @matchedIndices;
        $targetClient->execute(['playlist', 'delete', $_]) for @delIndices;
    }
    else {
        my $targetBase = $matchedIndices[0];
        for my $j (0 .. ($newCount - 1)) {
            my ($src, $dst) = ($origEnd + $j, $targetBase + $j);
            $targetClient->execute(['playlist', 'move', $src, $dst]) if $src > $dst;
        }
        my @delIndices = sort { $b <=> $a } map { $_ + $newCount } @matchedIndices;
        $targetClient->execute(['playlist', 'delete', $_]) for @delIndices;
    }

    my @clonedNewTracks = map {
        {
            %$_,
            scoreInfo => ($_->{scoreInfo} ? { %{$_->{scoreInfo}} } : { acoustic => 0, taste => 0, tasteBasis => 'off', pop => 0, total => 0, route => 'album' }),
        }
    } @{$cand->{tracks}};
    my $clonedCand = {
        albumKey   => ($cand->{albumKey} || ''),
        title      => ($cand->{title} || 'Unknown'),
        artist     => ($cand->{artist} || ''),
        url        => ($cand->{url} || $clonedNewTracks[0]{url} || ''),
        trackCount => scalar(@clonedNewTracks),
        fullCount  => ($cand->{fullCount} || scalar(@clonedNewTracks)),
        tracks     => \@clonedNewTracks,
        scoreInfo  => ($cand->{scoreInfo} ? { %{$cand->{scoreInfo}} } : { acoustic => 0, taste => 0, tasteBasis => 'off', pop => 0, total => 0, route => 'album' }),
    };
    $selAlbums->[$albIdx] = $clonedCand;
    my @rebuiltSel;
    for my $sa (@$selAlbums) {
        push @rebuiltSel, @{$sa->{tracks}} if ref $sa eq 'HASH' && ref $sa->{tracks} eq 'ARRAY';
    }
    $round->{selected} = \@rebuiltSel;

    my $newAlbKey = $cand->{albumKey} || '';
    my $oldAlbKey = (ref $oldAlbum eq 'HASH') ? ($oldAlbum->{albumKey} || '') : '';
    my @nextTop = grep {
        ref $_ eq 'HASH' && (!length($newAlbKey) || ($_->{albumKey} || '') ne $newAlbKey) && !(!length($newAlbKey) && Plugins::OmniFlow::Plugin::_urlsMatch($_->{url} || '', $cand->{url} || ''))
    } @$topAlbs;
    if (ref $oldAlbum eq 'HASH' && @$oldTracks) {
        my $already = scalar(grep {
            (length($oldAlbKey) && ($_->{albumKey} || '') eq $oldAlbKey)
            || Plugins::OmniFlow::Plugin::_urlsMatch($_->{url} || '', $oldUrls[0] || '')
        } @nextTop);
        if (!$already) {
            my @clonedOldTracks = map {
                {
                    %$_,
                    scoreInfo => ($_->{scoreInfo} ? { %{$_->{scoreInfo}} } : { acoustic => 0, taste => 0, tasteBasis => 'off', pop => 0, total => 0, route => 'album:runner_up' }),
                }
            } @$oldTracks;
            push @nextTop, {
                albumKey   => $oldAlbKey,
                title      => ($oldAlbum->{title} || 'Unknown'),
                artist     => ($oldAlbum->{artist} || ''),
                url        => $oldUrls[0],
                trackCount => scalar(@clonedOldTracks),
                fullCount  => ($oldAlbum->{fullCount} || scalar(@clonedOldTracks)),
                tracks     => \@clonedOldTracks,
                scoreInfo  => ($oldAlbum->{scoreInfo} ? { %{$oldAlbum->{scoreInfo}} } : { acoustic => 0, taste => 0, tasteBasis => 'off', pop => 0, total => 0, route => 'album:runner_up' }),
            };
        }
    }
    splice @nextTop, 5 if @nextTop > 5;
    $round->{topAlbumCandidates} = \@nextTop;

    if ($historyMapRef) {
        $historyMapRef->{$cid} ||= [];
        for my $nt (@clonedNewTracks) {
            my @candGenres = (ref($nt->{genres}) eq 'ARRAY' && @{$nt->{genres}})
                ? @{$nt->{genres}}
                : (length($nt->{genre} || '') ? ($nt->{genre}) : ());
            my @candNorms = grep { length $_ } map { Plugins::OmniFlow::Plugin::_normalizeGenreKey($_) } @candGenres;
            push @{$historyMapRef->{$cid}}, {
                url     => ($nt->{url} || ''),
                artist  => Plugins::OmniFlow::Plugin::_normalizeArtistKey($nt->{artist} || ''),
                album   => Plugins::OmniFlow::Plugin::_normalizeAlbumKey($nt->{album} || $cand->{title} || ''),
                genre   => Plugins::OmniFlow::Plugin::_normalizeGenreKey($nt->{genre} || ($candGenres[0] || '')),
                genres  => \@candNorms,
                songKey => Plugins::OmniFlow::Plugin::_buildSongVersionKey($nt->{artist} || '', $nt->{title} || ''),
            };
        }
        if (@{$historyMapRef->{$cid}} > 100) {
            splice @{$historyMapRef->{$cid}}, 0, @{$historyMapRef->{$cid}} - 100;
        }
    }

    $log->info(sprintf(
        'Replaced live DSTM album #%d ("%s" -> "%s", %d -> %d tracks) on player %s',
        $albIdx + 1,
        ($oldAlbum->{title} || $oldAlbKey || 'Album'),
        ($cand->{title} || $newAlbKey || 'Album'),
        scalar(@oldUrls),
        $newCount,
        ($targetClient->name || $cid)
    ));

    my $feed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($cid);
    $feed->{replaced} = 1;
    $feed->{replacedAlbum} = 1;
    return $feed;
}

sub _resolvePostExplorationAlbumContext {
    my ($seedTracks, $profile, $explorationSwitchedSeed, $isAlbumMode, $albumSeedMode, $seedAlbumKey, $effSeeds, $computedMaxRetries) = @_;
    if ($isAlbumMode && $explorationSwitchedSeed) {
        ($isAlbumMode, $albumSeedMode, $seedAlbumKey, $effSeeds, $computedMaxRetries) =
            _prepareAlbumContext($seedTracks, $profile);
        $albumSeedMode = 'single';
    }
    return ($isAlbumMode, $albumSeedMode, $seedAlbumKey, $effSeeds, $computedMaxRetries);
}

sub _recordDryRunAlbumSeeds {
    my ($job, $state, $selected) = @_;
    return unless $job && $state && $state->{albumMode} && $selected && @$selected;
    my @nextAlbSeeds;
    my $lastBlk = ($state->{selectedAlbumBlocks} && @{$state->{selectedAlbumBlocks}})
        ? $state->{selectedAlbumBlocks}[-1]
        : undef;
    if ($lastBlk && ref $lastBlk->{urls} eq 'ARRAY' && @{$lastBlk->{urls}}) {
        my %blkUrl = map { $_ => 1 } @{$lastBlk->{urls}};
        @nextAlbSeeds = grep { $_ && $_->can('url') && $blkUrl{$_->url} } @$selected;
    }
    $job->{lastAlbumSeeds} = @nextAlbSeeds ? \@nextAlbSeeds : [ @$selected ];
}

1;
