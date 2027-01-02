package Plugins::OmniFlow::HitsMix;

use strict;
use warnings;

use Scalar::Util qw(blessed);

my $MAX_BASKET_ARTISTS = 50;
my $DEFAULT_SIMILAR    = 12;
my $MAX_SIMILAR        = 100;
my $DEFAULT_PL_LEN     = 40;
my $MIN_PL_LEN         = 5;
my $MAX_PL_LEN         = 500;

my $GREATEST_HITS_RE = qr/\b(?:greatest\s+hits?|best\s+of|the\s+very\s+best|very\s+best|essential|anthology|singles\s+collection|the\s+collection|gold\s+collection|platinum\s+collection|ultimate\s+collection|definitive\s+collection|collected|hit\s+collection|number\s+ones?|#1s|all[-\s]time\s+hits?|verzameling|het\s+beste\s+van|klassiekers)\b/i;
my $LIVE_OR_REMIX_RE = qr/(?:\(\s*(?:live|unplugged|remix|rework|demo|acoustic\s+session|radio\s+edit|karaoke|instrumental)\b|\s[-\x{2013}\x{2014}]\s*(?:live|unplugged|remix|demo)\b|\blive\s+(?:at|in|from|on)\b|\bin\s+concert\b|\bmtv\s+unplugged\b)/i;

sub normalizeSongVersionPreference {
    my ($raw) = @_;
    my $s = defined $raw ? lc("$raw") : '';
    $s =~ s/^\s+|\s+$//g;
    return $s if $s =~ /^(?:none|greatest_hits|studio|highest_rated|earliest)$/;
    return 'none';
}

sub clampHitsSimilarCount {
    my ($raw) = @_;
    return $DEFAULT_SIMILAR unless defined $raw && "$raw" =~ /^\s*(-?\d+(?:\.\d+)?)\s*$/;
    my $n = int($1 + 0.5);
    $n = 0 if $n < 0;
    $n = $MAX_SIMILAR if $n > $MAX_SIMILAR;
    return $n;
}

sub clampHitsPlaylistLength {
    my ($raw) = @_;
    return $DEFAULT_PL_LEN unless defined $raw && "$raw" =~ /^\s*(-?\d+(?:\.\d+)?)\s*$/;
    my $n = int($1 + 0.5);
    $n = $MIN_PL_LEN if $n < $MIN_PL_LEN;
    $n = $MAX_PL_LEN if $n > $MAX_PL_LEN;
    return $n;
}

sub _trackAlbumMeta {
    my ($track) = @_;
    my $albumName = '';
    my $isComp    = 0;
    if ($track && $track->can('albumname')) {
        $albumName = eval { $track->albumname } || '';
    }
    my $albumObj = ($track && $track->can('album')) ? eval { $track->album } : undef;
    if ($albumObj && blessed($albumObj)) {
        if (!length($albumName) && $albumObj->can('title')) {
            $albumName = eval { $albumObj->title } || '';
        }
        if ($albumObj->can('compilation')) {
            $isComp = eval { $albumObj->compilation } ? 1 : 0;
        }
    }
    elsif ($track && $track->can('compilation')) {
        $isComp = eval { $track->compilation } ? 1 : 0;
    }
    return ($albumName, $isComp);
}

sub isGreatestHitsAlbum {
    my ($albumName, $isComp) = @_;
    return 1 if defined $albumName && length($albumName) && $albumName =~ $GREATEST_HITS_RE;
    return 0;
}

sub isLiveOrRemixTrack {
    my ($title, $albumName) = @_;
    my $t = defined $title     ? "$title"     : '';
    my $a = defined $albumName ? "$albumName" : '';
    return 1 if length($t) && $t =~ $LIVE_OR_REMIX_RE;
    return 1 if length($a) && $a =~ $LIVE_OR_REMIX_RE;
    return 0;
}

sub scoreSongVersionCopy {
    my ($track, $pref, $rating, $year) = @_;
    $pref = normalizeSongVersionPreference($pref);
    return 0 if $pref eq 'none' || !$track;

    my $title = $track->can('title') ? (eval { $track->title } || '') : '';
    my ($albumName, $isComp) = _trackAlbumMeta($track);
    my $isGH   = isGreatestHitsAlbum($albumName, $isComp);
    my $isLive = isLiveOrRemixTrack($title, $albumName);
    my $rat    = (defined $rating && $rating > 0) ? $rating : 0;
    my $yr     = (defined $year && $year > 0) ? int($year) : 0;
    my $earlyBonus = ($yr >= 1900 && $yr <= 2100) ? (2100 - $yr) : 0;

    if ($pref eq 'greatest_hits') {
        my $s = 0;
        $s += 1000 if $isGH;
        $s += 700  if $isComp;
        $s -= 250  if $isLive;
        $s += $rat * 0.5;
        $s += $earlyBonus * 0.05;
        return $s;
    }
    if ($pref eq 'studio') {
        my $s = 0;
        $s += 1000 if !$isComp && !$isGH && !$isLive;
        $s -= 600  if $isComp || $isGH;
        $s -= 400  if $isLive;
        $s += $earlyBonus * 0.8;
        $s += $rat * 0.4;
        return $s;
    }
    if ($pref eq 'highest_rated') {
        my $s = $rat * 10;
        $s += 200 if !$isLive;
        $s += 100 if !$isComp && !$isGH && !$isLive;
        $s += $earlyBonus * 0.1;
        return $s;
    }
    if ($pref eq 'earliest') {
        my $s = $earlyBonus * 10;
        $s += 150 if !$isLive;
        $s += 80  if !$isComp && !$isGH && !$isLive;
        $s += $rat * 0.3;
        return $s;
    }
    return 0;
}

sub _extractTrackYearFast {
    my ($track) = @_;
    return 0 unless $track;
    my $yr = $track->can('year') ? eval { $track->year } : 0;
    return (defined $yr && "$yr" =~ /^(\d{4})/) ? int($1) : 0;
}

sub selectPreferredVersionTracks {
    my ($tracksRef, $pref, $metaMap, $yearFn) = @_;
    return [] unless $tracksRef && ref $tracksRef eq 'ARRAY' && @$tracksRef;
    $pref = normalizeSongVersionPreference($pref);
    $metaMap ||= {};

    my %bestByKey;
    my @order;
    my %seenOrder;

    for my $tr (@$tracksRef) {
        next unless $tr && $tr->can('url') && defined $tr->url;
        my $artist = $tr->can('artistName') ? (eval { $tr->artistName } || '') : '';
        my $title  = $tr->can('title')      ? (eval { $tr->title }      || '') : '';
        my $sk = Plugins::OmniFlow::Plugin::_buildSongVersionKey($artist, $title);
        $sk = 'url::' . $tr->url unless length($sk);

        my $rat = Plugins::OmniFlow::Filters::_getTrackRating($tr, $metaMap);
        my $yr  = ($yearFn && ref $yearFn eq 'CODE') ? int($yearFn->($tr) || 0) : _extractTrackYearFast($tr);
        my $sc  = ($pref eq 'none') ? 0 : scoreSongVersionCopy($tr, $pref, $rat, $yr);

        if (!exists $bestByKey{$sk}) {
            $bestByKey{$sk} = { track => $tr, score => $sc, rating => ($rat || 0), year => $yr };
            push @order, $sk unless $seenOrder{$sk}++;
        }
        elsif ($pref ne 'none' && $sc > $bestByKey{$sk}{score}) {
            $bestByKey{$sk} = { track => $tr, score => $sc, rating => ($rat || 0), year => $yr };
        }
    }

    return [ map { $bestByKey{$_}{track} } @order ];
}

sub sortResolvedByVersionPref {
    my ($resolvedRef, $profile) = @_;
    return $resolvedRef unless $resolvedRef && ref $resolvedRef eq 'ARRAY' && scalar(@$resolvedRef) > 1;
    my $pref = normalizeSongVersionPreference($profile ? $profile->{songVersionPreference} : 'none');
    return $resolvedRef if $pref eq 'none';
    my @urls = map { $_->{url} } grep { ref $_ eq 'HASH' && defined $_->{url} } @$resolvedRef;
    my $metaMap = Plugins::OmniFlow::Filters::_batchFetchPersistentMeta(\@urls);
    my @decorated;
    my $idx = 0;
    for my $item (@$resolvedRef) {
        my $tr = (ref $item eq 'HASH') ? $item->{track} : undef;
        my $sc = 0;
        my $sk = '';
        if ($tr && $tr->can('url')) {
            my $a = $tr->can('artistName') ? (eval { $tr->artistName } || '') : '';
            my $t = $tr->can('title')      ? (eval { $tr->title }      || '') : '';
            $sk = Plugins::OmniFlow::Plugin::_buildSongVersionKey($a, $t);
            my $rat = Plugins::OmniFlow::Filters::_getTrackRating($tr, $metaMap);
            my $yr  = _extractTrackYearFast($tr);
            $sc = scoreSongVersionCopy($tr, $pref, $rat, $yr);
        }
        push @decorated, { item => $item, key => $sk, score => $sc, idx => $idx++ };
    }
    my %bestIdxByKey;
    for my $d (@decorated) {
        next unless length($d->{key});
        if (!exists $bestIdxByKey{$d->{key}} || $d->{score} > $bestIdxByKey{$d->{key}}{score}) {
            $bestIdxByKey{$d->{key}} = $d;
        }
    }
    # Bubble the preferred copy of each duplicate song group ahead of other copies while preserving acoustic rank otherwise.
    my @out;
    my %emittedKey;
    for my $d (@decorated) {
        my $k = $d->{key};
        if (length($k) && $bestIdxByKey{$k}) {
            next if $emittedKey{$k}++;
            push @out, $bestIdxByKey{$k}{item};
            for my $o (@decorated) {
                next if $o->{key} ne $k || $o->{idx} == $bestIdxByKey{$k}{idx};
                push @out, $o->{item};
            }
        }
        else {
            push @out, $d->{item};
        }
    }
    return \@out;
}

sub _sanitizeArtistList {
    my ($listRef) = @_;
    return [] unless $listRef && ref $listRef eq 'ARRAY';
    my @out;
    my %seen;
    for my $raw (@$listRef) {
        next unless defined $raw;
        my $name = "$raw";
        $name =~ s/^\s+|\s+$//g;
        next unless length $name;
        $name = substr($name, 0, 160) if length($name) > 160;
        my $k = Plugins::OmniFlow::Plugin::_normalizeArtistKey($name);
        next if !length($k) || $seen{$k}++;
        push @out, $name;
        last if scalar(@out) >= $MAX_BASKET_ARTISTS;
    }
    return \@out;
}

sub _readBasketPrefsObj {
    my ($client) = @_;
    my $prefs = Plugins::OmniFlow::Plugin::_prefs();
    return $prefs unless $client && $prefs && $prefs->can('client');
    my $cPrefs = eval { $prefs->client($client) };
    return $cPrefs ? $cPrefs : $prefs;
}

sub getBasket {
    my ($client) = @_;
    my $p = _readBasketPrefsObj($client);
    return [] unless $p;
    my $raw = eval { $p->get('hitsBasketJson') };
    if (!defined $raw || !length "$raw") {
        my $gPrefs = Plugins::OmniFlow::Plugin::_prefs();
        $raw = eval { $gPrefs->get('hitsBasketJson') } if $gPrefs && $gPrefs != $p;
    }
    return [] unless defined $raw && length "$raw";
    my $decoded = eval { Plugins::OmniFlow::Plugin::from_json($raw) };
    return [] unless $decoded && ref $decoded eq 'ARRAY';
    return _sanitizeArtistList($decoded);
}

sub setBasket {
    my ($client, $listRef) = @_;
    my $clean = _sanitizeArtistList($listRef);
    my $json = Plugins::OmniFlow::Plugin::to_json($clean);
    my $p = _readBasketPrefsObj($client);
    eval { $p->set('hitsBasketJson', $json) } if $p;
    return $clean;
}

sub addToBasket {
    my ($client, $artistName) = @_;
    my $cur = getBasket($client);
    my @next = (@$cur, defined $artistName ? "$artistName" : '');
    return setBasket($client, \@next);
}

sub removeFromBasket {
    my ($client, $artistName) = @_;
    my $targetKey = Plugins::OmniFlow::Plugin::_normalizeArtistKey(defined $artistName ? "$artistName" : '');
    my $cur = getBasket($client);
    return $cur unless length $targetKey;
    my @next = grep { Plugins::OmniFlow::Plugin::_normalizeArtistKey($_) ne $targetKey } @$cur;
    return setBasket($client, \@next);
}

sub clearBasket {
    my ($client) = @_;
    return setBasket($client, []);
}

sub searchLibraryArtists {
    my ($query, $limit) = @_;
    $limit = 15 unless defined $limit && "$limit" =~ /^\d+$/ && int($limit) > 0;
    $limit = 50 if $limit > 50;
    my $q = defined $query ? lc("$query") : '';
    $q =~ s/^\s+|\s+$//g;

    my @out;
    my %seen;
    my $usedFast = 0;

    my $dbh = eval { Slim::Schema->dbh };
    if ($dbh && $dbh->can('selectall_arrayref')) {
        my $rows = eval {
            if (length $q) {
                $dbh->selectall_arrayref(
                    'SELECT DISTINCT name FROM contributors WHERE LOWER(name) LIKE ? ORDER BY name LIMIT ?',
                    undef,
                    '%' . $q . '%',
                    $limit
                );
            }
            else {
                $dbh->selectall_arrayref(
                    'SELECT DISTINCT name FROM contributors ORDER BY name LIMIT ?',
                    undef,
                    $limit
                );
            }
        };
        if ($rows && ref $rows eq 'ARRAY') {
            $usedFast = 1;
            for my $row (@$rows) {
                my $nm = ($row && defined $row->[0]) ? "$row->[0]" : '';
                next unless length $nm;
                my $k = Plugins::OmniFlow::Plugin::_normalizeArtistKey($nm);
                next if !$k || $seen{$k}++;
                push @out, $nm;
                last if scalar(@out) >= $limit;
            }
        }
    }

    if (!$usedFast) {
        my $rs = eval { Slim::Schema->can('search') ? Slim::Schema->search('Track') : undef };
        if ($rs && $rs->can('next')) {
            while (my $tr = $rs->next) {
                next unless $tr && $tr->can('artistName');
                my $nm = eval { $tr->artistName } || '';
                next unless length $nm;
                next if length($q) && index(lc($nm), $q) < 0;
                my $k = Plugins::OmniFlow::Plugin::_normalizeArtistKey($nm);
                next if !$k || $seen{$k}++;
                push @out, $nm;
                last if scalar(@out) >= $limit;
            }
        }
        @out = sort { lc($a) cmp lc($b) } @out;
    }

    return \@out;
}

sub buildSimilarArtistPool {
    my ($seedArtistsRef, $maxSimilar, $opts) = @_;
    $opts ||= {};
    my $seeds = _sanitizeArtistList($seedArtistsRef);
    return [] unless @$seeds;

    my $simLimit  = clampHitsSimilarCount(defined $maxSimilar ? $maxSimilar : $DEFAULT_SIMILAR);
    my $cacheOnly = $opts->{dryRun} ? 1 : 0;
    my $simMode   = $opts->{similarMode} || 'auto';

    my %seedSet;
    my @pool;
    my $seedIdx = 0;
    for my $sName (@$seeds) {
        my $sk = Plugins::OmniFlow::Plugin::_normalizeArtistKey($sName);
        next unless length $sk;
        $seedSet{$sk} = 1;
        push @pool, {
            artistKey    => $sk,
            artistName   => $sName,
            isSeed       => 1,
            sharedVotes  => scalar(@$seeds),
            score        => 1000 - $seedIdx,
            source       => 'seed',
        };
        $seedIdx++;
    }

    return \@pool if $simLimit <= 0;

    my %simAgg;
    for my $sName (@$seeds) {
        my $simList = eval {
            Plugins::OmniFlow::ExternalData::_getCachedSimilarArtists($simMode, $sName, $cacheOnly);
        } || [];
        my $rank = 0;
        for my $cand (@$simList) {
            next unless defined $cand && length "$cand";
            my $ck = Plugins::OmniFlow::Plugin::_normalizeArtistKey($cand);
            next if !length($ck) || $seedSet{$ck};
            $rank++;
            my $rankBonus = ($rank <= 100) ? ((101 - $rank) * 0.5) : 0;
            if (!exists $simAgg{$ck}) {
                $simAgg{$ck} = {
                    artistKey   => $ck,
                    artistName  => "$cand",
                    isSeed      => 0,
                    sharedVotes => 1,
                    rankScore   => $rankBonus,
                    firstRank   => $rank,
                    source      => 'similar',
                };
            }
            else {
                $simAgg{$ck}{sharedVotes}++;
                $simAgg{$ck}{rankScore} += $rankBonus;
                $simAgg{$ck}{firstRank} = $rank if $rank < $simAgg{$ck}{firstRank};
            }
        }
    }

    my @rankedSim = sort {
        ($b->{sharedVotes} <=> $a->{sharedVotes})
        || ($b->{rankScore} <=> $a->{rankScore})
        || ($a->{firstRank} <=> $b->{firstRank})
        || (lc($a->{artistName}) cmp lc($b->{artistName}))
    } values %simAgg;

    my $added = 0;
    for my $item (@rankedSim) {
        last if $added >= $simLimit;
        push @pool, {
            artistKey   => $item->{artistKey},
            artistName  => $item->{artistName},
            isSeed      => 0,
            sharedVotes => $item->{sharedVotes},
            score       => ($item->{sharedVotes} * 25) + $item->{rankScore},
            source      => 'similar',
        };
        $added++;
    }

    return \@pool;
}

sub collectLocalTracksForArtists {
    my ($artistsRef, $maxPerArtist, $opts) = @_;
    $maxPerArtist = 250 unless defined $maxPerArtist && $maxPerArtist > 0;
    my %byArtist;
    return \%byArtist unless $artistsRef && ref $artistsRef eq 'ARRAY' && @$artistsRef;
    $opts ||= {};
    my $libraryId = $opts->{libraryId} || '';
    my $profile   = $opts->{profile}   || {};

    for my $entry (@$artistsRef) {
        my $nm = ref $entry eq 'HASH' ? ($entry->{artistName} || '') : "$entry";
        my $k  = ref $entry eq 'HASH' ? ($entry->{artistKey}  || Plugins::OmniFlow::Plugin::_normalizeArtistKey($nm)) : Plugins::OmniFlow::Plugin::_normalizeArtistKey($nm);
        next unless length $k;
        my $list = Plugins::OmniFlow::Albums::_getLocalTracksForArtist($nm, $libraryId, $profile) || [];
        splice(@$list, $maxPerArtist) if scalar(@$list) > $maxPerArtist;
        $byArtist{$k} = $list;
    }

    return \%byArtist;
}

sub rankAndPickArtistHits {
    my ($artistEntry, $tracksRef, $profile, $opts) = @_;
    return [] unless $tracksRef && ref $tracksRef eq 'ARRAY' && @$tracksRef;
    $profile ||= {};
    $opts    ||= {};

    my @urls = map { $_->url } grep { $_ && $_->can('url') && defined $_->url } @$tracksRef;
    my $metaMap = $opts->{metaMap} || Plugins::OmniFlow::Filters::_batchFetchPersistentMeta(\@urls);
    my $libraryId   = $opts->{libraryId} || '';
    my $viewSet     = $opts->{viewSet};
    if (!defined $viewSet && length($libraryId)) {
        my @tIds = map { $_->can('id') ? $_->id : () } @$tracksRef;
        $viewSet = Plugins::OmniFlow::Plugin::_batchFetchLibraryViewTrackIds($libraryId, \@tIds) if @tIds;
    }

    my $minDur      = defined $profile->{minDurationSec} ? int($profile->{minDurationSec}) : 0;
    my $maxDur      = defined $profile->{maxDurationSec} ? int($profile->{maxDurationSec}) : 0;
    my $rawMinY     = defined $profile->{minYear} ? int($profile->{minYear}) : 0;
    my $rawMaxY     = defined $profile->{maxYear} ? int($profile->{maxYear}) : 0;
    my $minY        = ($rawMinY > 0 && $rawMaxY > 0 && $rawMinY > $rawMaxY) ? $rawMaxY : $rawMinY;
    my $maxY        = ($rawMinY > 0 && $rawMaxY > 0 && $rawMinY > $rawMaxY) ? $rawMinY : $rawMaxY;
    my $unkYearMode = $profile->{unknownYearMode} || 'allow';
    my $repeatDays  = defined $profile->{trackRepeatDays} ? int($profile->{trackRepeatDays}) : 0;
    my $minRating   = defined $profile->{minRating} ? int($profile->{minRating}) : 0;
    my $unratedMode = $profile->{unratedMode} || 'exclude';
    my $fallback    = $profile->{fallbackBehavior} || 'retry_next_seed';
    my $verPref     = normalizeSongVersionPreference($opts->{versionPreference} || $profile->{songVersionPreference});
    my $dedupeSongs = ($profile->{dedupeSongVersions} || $verPref ne 'none' || $opts->{alwaysDedupe}) ? 1 : 0;
    my $now         = $opts->{now} || time();
    my $cacheOnly   = $opts->{dryRun} ? 1 : 0;
    my $skipUrls    = $opts->{skipUrls} || {};
    my $skipSongKeys = $opts->{skipSongKeys} || {};
    my $recentSongKeys = $opts->{recentSongKeys};
    my $focusMode   = $profile->{artistTrackFocus} || 'off';

    my (@ratedElig, @unratedElig);
    my %yearByUrl;
    for my $tr (@$tracksRef) {
        next unless $tr && $tr->can('url') && defined $tr->url;
        my $u = $tr->url;
        next if $skipUrls->{$u};
        if (length($libraryId)) {
            my $tid = $tr->can('id') ? $tr->id : undef;
            my $allowed = (defined $tid && $viewSet) ? $viewSet->{$tid} : Plugins::OmniFlow::Plugin::_isTrackInLibraryView($tr, $libraryId);
            next unless $allowed;
        }
        my $lmsPath = Plugins::OmniFlow::Plugin::_urlToFilePath($u);
        next if Plugins::OmniFlow::Plugin::_isExcludedTrack($tr, $lmsPath, $profile);
        my $secs = ($tr->can('secs') && defined $tr->secs) ? int($tr->secs) : 0;
        next if $minDur > 0 && $secs > 0 && $secs < $minDur;
        next if $maxDur > 0 && $secs > 0 && $secs > $maxDur;

        my $ty = _extractTrackYearFast($tr);
        if ($minY > 0 || $maxY > 0) {
            my $yi = Plugins::OmniFlow::Plugin::_resolveEffectiveTrackYear($tr, $profile, $cacheOnly);
            $ty = int(($yi && $yi->{year}) || $ty || 0);
            next if $ty <= 0 && $unkYearMode eq 'exclude' && !($yi && $yi->{pending});
            next if $ty > 0 && $minY > 0 && $ty < $minY;
            next if $ty > 0 && $maxY > 0 && $ty > $maxY;
        }
        $yearByUrl{$u} = $ty;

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
                next if $skipSongKeys->{$sk};
                next if $repeatDays > 0 && $recentSongKeys && defined $recentSongKeys->{$sk} && ($now - $recentSongKeys->{$sk}) < ($repeatDays * 86400);
            }
        }

        my $rat = Plugins::OmniFlow::Filters::_getTrackRating($tr, $metaMap);
        if (defined $rat && $rat > 0) {
            next if $minRating > 0 && $rat < $minRating;
            push @ratedElig, $tr;
        }
        else {
            next if $unratedMode eq 'exclude';
            push @unratedElig, $tr;
        }
    }

    my @poolTracks = @ratedElig;
    if ($unratedMode eq 'allow') {
        push @poolTracks, @unratedElig;
    }
    elsif ($unratedMode eq 'ratio') {
        if (@unratedElig && ($opts->{allowUnratedRatio} || (!@ratedElig && $fallback ne 'stop_strict'))) {
            push @poolTracks, @unratedElig;
        }
    }
    return [] unless @poolTracks;

    # Pick the preferred copy of each song (e.g. Greatest Hits vs original studio album)
    if ($dedupeSongs || $verPref ne 'none') {
        @poolTracks = @{ selectPreferredVersionTracks(
            \@poolTracks,
            $verPref,
            $metaMap,
            sub { my ($t) = @_; return $yearByUrl{$t->url} || _extractTrackYearFast($t); }
        ) };
    }

    my %consCache;
    my @scored;
    my ($needLb, $needDz, $needLfm) = (0, 0, 0);
    for my $tr (@poolTracks) {
        my $rkInfo = eval { Plugins::OmniFlow::ExternalData::_getArtistTrackRank($tr, $profile, $cacheOnly, \%consCache) } || {};
        $needLb  = 1 if $rkInfo->{needLb};
        $needDz  = 1 if $rkInfo->{needDz};
        $needLfm = 1 if $rkInfo->{needLfm};
        my $rank = $rkInfo->{rank};
        my $rat  = Plugins::OmniFlow::Filters::_getTrackRating($tr, $metaMap);
        my $pc   = Plugins::OmniFlow::Filters::_getTrackPlayCount($tr, $metaMap) || 0;
        my $rankBonus = 0;
        if (defined $rank && $rank > 0) {
            if ($focusMode eq 'deep_cuts') {
                $rankBonus = $rkInfo->{inTopN} ? -40 : (20 + ($rank > 100 ? 100 : $rank) * 0.4);
            }
            else {
                my $rC = $rank > 100 ? 100 : $rank;
                $rankBonus = 100 - $rC;
                $rankBonus += 20 if $rkInfo->{inTopN};
            }
        }
        my $score = $rankBonus
            + ((defined $rat && $rat > 0) ? ($rat * 0.6) : 0)
            + ($pc > 0 ? (($pc > 50 ? 50 : $pc) * 0.4) : 0)
            + (($artistEntry && $artistEntry->{score}) ? ($artistEntry->{score} * 0.05) : 0);

        push @scored, {
            track      => $tr,
            artistKey  => ($artistEntry ? $artistEntry->{artistKey} : Plugins::OmniFlow::Plugin::_normalizeArtistKey($tr->artistName || '')),
            artistName => ($artistEntry ? $artistEntry->{artistName} : ($tr->artistName || '')),
            isSeed     => ($artistEntry && $artistEntry->{isSeed}) ? 1 : 0,
            sharedVotes => ($artistEntry && $artistEntry->{sharedVotes}) ? int($artistEntry->{sharedVotes}) : 0,
            rank       => $rank,
            rating     => (defined $rat && $rat > 0) ? $rat : undef,
            score      => $score,
            source     => ($rkInfo->{source} || 'local'),
            year       => $yearByUrl{$tr->url} || _extractTrackYearFast($tr),
        };
    }

    if (!$cacheOnly && @poolTracks) {
        my $budgetRef = $opts->{popQueueBudget};
        my $canQueue = (!defined $budgetRef || ref $budgetRef ne 'SCALAR' || $$budgetRef > 0) ? 1 : 0;
        if ($canQueue) {
            my $rep = $poolTracks[0];
            my $aName = ($artistEntry && $artistEntry->{artistName}) ? $artistEntry->{artistName} : ($rep->artistName || '');
            my $queued = 0;
            if ($needDz) { $queued = 1 if eval { Plugins::OmniFlow::ExternalData::_queueDeezerArtistTopFetch($aName, $rep) }; }
            if ($needLfm) { $queued = 1 if eval { Plugins::OmniFlow::ExternalData::_queueLastFmArtistPopularityFetch($aName) }; }
            # Avoid MusicBrainz 503 storms when Hits Mix evaluates large artist pools: only queue LB artist-top with a configured token
            if ($needLb) {
                my $lbTok = eval { Plugins::OmniFlow::Plugin::_prefs()->get('listenbrainzToken') } || '';
                $lbTok =~ s/^\s+|\s+$//g;
                if (length $lbTok) {
                    $queued = 1 if eval { Plugins::OmniFlow::ExternalData::_queueListenBrainzArtistTopFetch($aName, $rep) };
                }
            }
            if ($queued && ref $budgetRef eq 'SCALAR') {
                $$budgetRef--;
            }
        }
    }

    @scored = sort {
        ($b->{score} <=> $a->{score})
        || (lc(($a->{track}->can('title') ? $a->{track}->title : '') || '') cmp lc(($b->{track}->can('title') ? $b->{track}->title : '') || ''))
    } @scored;

    my $perArtistLimit = defined $opts->{perArtistLimit} ? int($opts->{perArtistLimit}) : 0;
    if ($perArtistLimit > 0 && scalar(@scored) > $perArtistLimit) {
        splice(@scored, $perArtistLimit);
    }

    return \@scored;
}

sub interleaveArtistBuckets {
    my ($bucketsRef, $wanted, $opts) = @_;
    return [] unless $bucketsRef && ref $bucketsRef eq 'ARRAY' && @$bucketsRef && $wanted > 0;
    $opts ||= {};
    my $artistCd = defined $opts->{artistCooldown} ? int($opts->{artistCooldown}) : 0;
    my @recentKeys = ref $opts->{recentArtistKeys} eq 'ARRAY' ? @{$opts->{recentArtistKeys}} : ();

    my @queues = map { [ @$_ ] } grep { ref $_ eq 'ARRAY' && @$_ } @$bucketsRef;
    return [] unless @queues;

    my @picked;
    my %seenSongKeys;
    my %seenUrls;
    my $dedupe = $opts->{dedupe} ? 1 : 0;
    my $guard = 0;

    while (scalar(@picked) < $wanted && $guard++ < ($wanted * 10 + 50)) {
        my $addedInPass = 0;
        for my $q (@queues) {
            last if scalar(@picked) >= $wanted;
            next unless @$q;
            my $head = $q->[0];
            my $ak = $head->{artistKey} || '';
            if ($artistCd > 0 && length($ak) && @queues > 1) {
                my $start = @recentKeys > $artistCd ? @recentKeys - $artistCd : 0;
                my $blocked = 0;
                for my $i ($start .. $#recentKeys) {
                    if ($recentKeys[$i] eq $ak) { $blocked = 1; last; }
                }
                next if $blocked;
            }
            shift @$q;
            my $u = $head->{track}->url;
            next if $seenUrls{$u}++;
            if ($dedupe) {
                my $sk = Plugins::OmniFlow::Plugin::_buildSongVersionKey($head->{track}->artistName || '', $head->{track}->title || '');
                next if length($sk) && $seenSongKeys{$sk}++;
            }
            push @picked, $head;
            push @recentKeys, $ak if length($ak);
            $addedInPass++;
        }
        last if !$addedInPass && $artistCd <= 0;
        if (!$addedInPass && $artistCd > 0) {
            # Relax cooldown smoothly if pool has fewer artists than cooldown window
            $artistCd = int($artistCd / 2);
            @recentKeys = ();
        }
    }

    return \@picked;
}

sub _collectSeedArtistsFromState {
    my ($state) = @_;
    my $client = $state->{client};
    my $basket = getBasket($client);
    return ($basket, 'basket') if $basket && @$basket;

    my @seeds;
    my %seen;
    for my $tr (@{ $state->{seedTracks} || [] }) {
        next unless $tr && $tr->can('artistName');
        my $nm = eval { $tr->artistName } || '';
        my $k = Plugins::OmniFlow::Plugin::_normalizeArtistKey($nm);
        next if !length($k) || $seen{$k}++;
        push @seeds, $nm;
    }
    return (\@seeds, 'seed');
}

sub _buildHitsMixSelectionCore {
    my ($opts) = @_;
    my $profile    = $opts->{profile} || Plugins::OmniFlow::Plugin::_buildLegacyProfile();
    my $seedArtists = _sanitizeArtistList($opts->{seedArtists} || []);
    return { items => [], pool => [], seedArtists => [] } unless @$seedArtists;

    my $wanted     = int($opts->{wanted} || 2);
    my $simCount   = clampHitsSimilarCount(defined $opts->{similarCount} ? $opts->{similarCount} : $profile->{hitsSimilarCount});
    my $verPref    = normalizeSongVersionPreference($opts->{versionPreference} || $profile->{songVersionPreference});
    my $topLimit   = defined $opts->{topLimit} ? int($opts->{topLimit}) : (defined $profile->{artistTopLimit} ? int($profile->{artistTopLimit}) : 10);
    $topLimit = 3 if $topLimit < 3;
    $topLimit = 100 if $topLimit > 100;

    my $pool = buildSimilarArtistPool($seedArtists, $simCount, { dryRun => $opts->{dryRun} });
    my $pendingSimilar = 0;
    if ($simCount > 0 && scalar(@$pool) <= scalar(@$seedArtists)) {
        $pendingSimilar = scalar(@$seedArtists);
    }
    my $maxPerArt = $opts->{isOneShot} ? ($topLimit * 5 < 250 ? 250 : $topLimit * 5) : 150;
    my $tracksByArtist = collectLocalTracksForArtists($pool, $maxPerArt, {
        libraryId => $opts->{libraryId} || '',
        profile   => $profile,
    });
    my $hadLocalTracks = 0;
    for my $k (keys %$tracksByArtist) {
        $hadLocalTracks += scalar(@{$tracksByArtist->{$k} || []});
    }

    my $skipUrls = $opts->{skipUrls} || {};
    my $skipSongKeys = $opts->{skipSongKeys} || {};
    my @buckets;
    my @poolUsed;

    my $allowUnratedSlot = $opts->{allowUnratedRatio} ? 1 : 0;
    my $popQueueBudget = $opts->{isOneShot} ? 8 : 4;
    for my $entry (@$pool) {
        my $trList = $tracksByArtist->{$entry->{artistKey}} || [];
        next unless @$trList;
        my $picked = rankAndPickArtistHits($entry, $trList, $profile, {
            libraryId         => $opts->{libraryId} || '',
            versionPreference => $verPref,
            alwaysDedupe      => 1,
            dryRun            => $opts->{dryRun},
            skipUrls          => $skipUrls,
            skipSongKeys      => $skipSongKeys,
            recentSongKeys    => $opts->{recentSongKeys},
            perArtistLimit    => $opts->{isOneShot} ? $topLimit : ($wanted + 4),
            allowUnratedRatio => $allowUnratedSlot,
            popQueueBudget    => \$popQueueBudget,
        });
        next unless $picked && @$picked;
        push @buckets, $picked;
        push @poolUsed, $entry->{artistName};
    }

    my $recentArt = ref $opts->{recentArtistKeys} eq 'ARRAY' ? $opts->{recentArtistKeys} : [];
    my $effCd = $opts->{artistCooldown};
    if (!defined $effCd) {
        my $baseCd = defined $profile->{artistCooldown} ? int($profile->{artistCooldown}) : 2;
        if (@buckets > 2) {
            my $poolCd = scalar(@buckets) - 1;
            $poolCd = 12 if $poolCd > 12;
            $effCd = $poolCd > $baseCd ? $poolCd : $baseCd;
        }
        else {
            $effCd = $baseCd;
        }
        if (@buckets > 1 && $effCd >= @buckets) {
            $effCd = @buckets - 1;
        }
    }
    my $items = interleaveArtistBuckets(\@buckets, $wanted, {
        artistCooldown   => $effCd,
        recentArtistKeys => $recentArt,
        dedupe           => 1,
    });

    return {
        items             => $items,
        pool              => $pool,
        poolUsed          => \@poolUsed,
        seedArtists       => $seedArtists,
        versionPreference => $verPref,
        similarCount      => $simCount,
        pendingSimilar    => $pendingSimilar,
        hadLocalTracks    => $hadLocalTracks,
    };
}

sub finalizeHitsMixSelection {
    my ($state) = @_;
    my $client  = $state->{client};
    my $profile = $state->{profile} || Plugins::OmniFlow::Plugin::_buildLegacyProfile();
    my $wanted  = int($state->{wanted} || $profile->{tracksToAdd} || 2);
    my ($seedArtists, $origin) = _collectSeedArtistsFromState($state);

    my %skipUrls;
    my %skipSongKeys;
    my @recentArtistKeys;
    my $snap = $state->{cooldownSnap};
    if ($snap && ref $snap->{seen} eq 'HASH') {
        %skipUrls = %{$snap->{seen}};
    }
    if ($snap && ref $snap->{songKeys} eq 'HASH') {
        %skipSongKeys = %{$snap->{songKeys}};
    }
    if ($snap && ref $snap->{combined} eq 'ARRAY') {
        @recentArtistKeys = map { $_->{artist} || '' } @{$snap->{combined}};
    }

    my $res = _buildHitsMixSelectionCore({
        profile           => $profile,
        seedArtists       => $seedArtists,
        wanted            => $wanted,
        similarCount      => $profile->{hitsSimilarCount},
        versionPreference => $profile->{songVersionPreference},
        libraryId         => $state->{libraryId} || '',
        dryRun            => $state->{dryRun},
        skipUrls          => \%skipUrls,
        skipSongKeys      => \%skipSongKeys,
        recentArtistKeys  => \@recentArtistKeys,
        allowUnratedRatio => (($state->{unratedSlots} || 0) > 0 ? 1 : 0),
    });

    my @selectedTracks;
    $state->{scoreByUrl} ||= {};
    for my $it (@{ $res->{items} || [] }) {
        my $tr = $it->{track};
        push @selectedTracks, $tr;
        $state->{scoreByUrl}{$tr->url} = {
            acoustic   => $it->{isSeed} ? 90 : (65 + ($it->{sharedVotes} > 1 ? 15 : 0)),
            taste      => 0,
            tasteBasis => 'off',
            pop        => defined $it->{rank} ? (100 - ($it->{rank} > 100 ? 100 : $it->{rank})) : 0,
            total      => int(($it->{score} || 0) + 0.5),
            route      => 'hits_mix:' . ($it->{isSeed} ? 'seed' : 'similar') . ':' . $origin,
        };
    }

    $state->{selected} = \@selectedTracks;
    if (@selectedTracks && !length($state->{explorationNote} || '')) {
        $state->{explorationNote} = sprintf(
            'Hits Mix (%s, %d seeds, +%d similar, %d artists matched, pref=%s)',
            $origin,
            scalar(@{$res->{seedArtists} || []}),
            int($res->{similarCount} || 0),
            scalar(@{$res->{poolUsed} || []}),
            ($res->{versionPreference} || 'none')
        );
    }

    if ($state->{dryRun}) {
        Plugins::OmniFlow::Plugin::_finalizeDryRunRound($state);
        return;
    }
    my $outUrls = Plugins::OmniFlow::Plugin::_recordFinalizedRound($state);
    $state->{cb}->($client, $outUrls) if $state->{cb};
}

sub buildOneShotHitsPlaylist {
    my ($opts) = @_;
    $opts ||= {};
    my $client = $opts->{client};
    if (!$client && defined $opts->{player} && length("$opts->{player}")) {
        $client = eval { Slim::Player::Client::getClient("$opts->{player}") };
    }
    my $profiles = Plugins::OmniFlow::Plugin::_getProfiles();
    my $profile  = ($profiles && @$profiles) ? $profiles->[0] : Plugins::OmniFlow::Plugin::_buildLegacyProfile();
    if (defined $opts->{profileId} && length("$opts->{profileId}")) {
        for my $p (@$profiles) {
            if (($p->{id} || '') eq "$opts->{profileId}") { $profile = $p; last; }
        }
    }
    elsif ($client) {
        my $ps = eval { Plugins::OmniFlow::Plugin::_getClientProfileState($client) };
        my $aid = ($ps && length($ps->{activeProfileId} || '')) ? $ps->{activeProfileId} : '';
        if (length $aid) {
            for my $p (@$profiles) {
                if (($p->{id} || '') eq $aid) { $profile = $p; last; }
            }
        }
    }

    my $seedArtists;
    my $origin = 'basket';
    if ($opts->{artists} && ref $opts->{artists} eq 'ARRAY' && @{$opts->{artists}}) {
        $seedArtists = _sanitizeArtistList($opts->{artists});
        $origin = 'custom';
    }
    elsif (defined $opts->{artists} && !ref $opts->{artists} && length("$opts->{artists}")) {
        my @split = grep { length $_ } map { my $x = $_; $x =~ s/^\s+|\s+$//g; $x; } split(/[,\r\n]+/, "$opts->{artists}");
        $seedArtists = _sanitizeArtistList(\@split);
        $origin = 'custom';
    }
    else {
        $seedArtists = getBasket($client);
    }

    if (!@$seedArtists && $client) {
        my $curTr = eval { Slim::Player::Playlist::track($client) };
        if ($curTr && $curTr->can('artistName')) {
            my $a = eval { $curTr->artistName } || '';
            if (length $a) {
                $seedArtists = [$a];
                $origin = 'current';
            }
        }
    }

    return { status => 'error', error => 'no_seed_artists' } unless @$seedArtists;

    my $wanted   = clampHitsPlaylistLength(defined $opts->{playlistLength} ? $opts->{playlistLength} : $profile->{hitsPlaylistLength});
    my $simCount = clampHitsSimilarCount(defined $opts->{similarCount} ? $opts->{similarCount} : $profile->{hitsSimilarCount});
    my $verPref  = normalizeSongVersionPreference(defined $opts->{versionPreference} && length("$opts->{versionPreference}") ? $opts->{versionPreference} : $profile->{songVersionPreference});
    my $replace  = (!exists $opts->{replace} || $opts->{replace}) ? 1 : 0;
    my $playNow  = (!exists $opts->{play} || $opts->{play}) ? 1 : 0;

    my $res = _buildHitsMixSelectionCore({
        profile           => $profile,
        seedArtists       => $seedArtists,
        wanted            => $wanted,
        similarCount      => $simCount,
        versionPreference => $verPref,
        libraryId         => Plugins::OmniFlow::Plugin::_getActiveLibraryId($client, $profile),
        dryRun            => $opts->{dryRun} ? 1 : 0,
        isOneShot         => 1,
        artistCooldown    => 2,
        allowUnratedRatio => 1,
    });

    my @items = @{ $res->{items} || [] };
    my @urls  = map { $_->{track}->url } @items;
    my @tracksOut = map {
        {
            url        => $_->{track}->url,
            title      => ($_->{track}->can('title') ? ($_->{track}->title || '') : ''),
            artist     => $_->{artistName},
            album      => ($_->{track}->can('albumname') ? ($_->{track}->albumname || '') : ''),
            year       => $_->{year} || 0,
            isSeed     => $_->{isSeed} ? 1 : 0,
            rank       => $_->{rank},
            rating     => $_->{rating},
        }
    } @items;

    my $queued = 0;
    my $playError = '';
    if (!$opts->{dryRun} && $client && @urls) {
        eval {
            if ($replace && $playNow) {
                $client->execute(['playlist', 'clear']);
                $client->execute(['playlist', 'play', $urls[0]]);
                $queued = 1;
                for my $i (1 .. $#urls) {
                    $client->execute(['playlist', 'add', $urls[$i]]);
                    $queued++;
                }
            }
            else {
                $client->execute(['playlist', 'clear']) if $replace;
                for my $u (@urls) {
                    $client->execute(['playlist', 'add', $u]);
                    $queued++;
                }
                $client->execute(['play']) if $playNow;
            }
        };
        if ($@) {
            $playError = "$@";
            Plugins::OmniFlow::Plugin::_log()->error("HitsMix playlist playback failed: $playError");
        }
    }

    my $emptyReason = '';
    if (!@tracksOut) {
        $emptyReason = ($res->{hadLocalTracks} || 0) > 0 ? 'filtered_out' : 'no_local_tracks';
    }

    return {
        status            => @tracksOut ? ($playError ? 'error' : 'ok') : 'empty',
        error             => $playError ? 'play_failed' : $emptyReason,
        origin            => $origin,
        requested         => $wanted,
        count             => scalar(@tracksOut),
        queued            => $queued,
        similarCount      => $simCount,
        pendingSimilar    => int($res->{pendingSimilar} || 0),
        versionPreference => $verPref,
        seedArtists       => $res->{seedArtists} || [],
        poolArtists       => $res->{poolUsed} || [],
        tracks            => \@tracksOut,
    };
}

sub handleWebBasket {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    my $action = defined $params->{action} ? lc("$params->{action}") : 'get';
    if ($action ne 'get' && Plugins::OmniFlow::Plugin::_isNonPostHttpRequest($httpClient, $response)) {
        return Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }

    my $pid = Plugins::OmniFlow::Plugin::_resolveWebPlayerId($client, $params);
    my $targetClient = (length $pid) ? eval { Slim::Player::Client::getClient($pid) } : $client;

    my $basket;
    if ($action eq 'add') {
        my $artist = defined $params->{artist} ? "$params->{artist}" : '';
        if (!length($artist) && $targetClient) {
            my $tr = eval { Slim::Player::Playlist::track($targetClient) };
            $artist = eval { $tr->artistName } || '' if $tr && $tr->can('artistName');
        }
        $basket = addToBasket($targetClient, $artist);
    }
    elsif ($action eq 'remove') {
        $basket = removeFromBasket($targetClient, defined $params->{artist} ? $params->{artist} : '');
    }
    elsif ($action eq 'clear') {
        $basket = clearBasket($targetClient);
    }
    elsif ($action eq 'set') {
        my @list;
        if (defined $params->{artistsJson} && length $params->{artistsJson}) {
            my $dec = eval { Plugins::OmniFlow::Plugin::from_json($params->{artistsJson}) };
            @list = @$dec if $dec && ref $dec eq 'ARRAY';
        }
        elsif (defined $params->{artists}) {
            @list = split(/[,\r\n]+/, "$params->{artists}");
        }
        $basket = setBasket($targetClient, \@list);
    }
    else {
        $basket = getBasket($targetClient);
    }

    return Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, {
        status   => 'ok',
        playerId => $pid || '',
        basket   => $basket,
        count    => scalar(@$basket),
    });
}

sub handleWebArtists {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    my $q = defined $params->{q} ? "$params->{q}" : '';
    my $limit = defined $params->{limit} ? int($params->{limit} || 15) : 15;
    my $artists = searchLibraryArtists($q, $limit);
    return Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, {
        status  => 'ok',
        artists => $artists,
    });
}

sub handleWebBuild {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (Plugins::OmniFlow::Plugin::_isNonPostHttpRequest($httpClient, $response)) {
        return Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, { status => 'error', error => 'method_not_allowed' }, 405);
    }
    my $pid = Plugins::OmniFlow::Plugin::_resolveWebPlayerId($client, $params);
    my $targetClient = (length $pid) ? eval { Slim::Player::Client::getClient($pid) } : $client;

    my $payload = eval {
        buildOneShotHitsPlaylist({
            client            => $targetClient,
            player            => $pid,
            profileId         => defined $params->{profileId} ? $params->{profileId} : '',
            artists           => defined $params->{artists} && length($params->{artists}) ? $params->{artists} : undef,
            similarCount      => defined $params->{similarCount} ? $params->{similarCount} : undef,
            playlistLength    => defined $params->{playlistLength} ? $params->{playlistLength} : undef,
            versionPreference => defined $params->{versionPreference} ? $params->{versionPreference} : '',
            replace           => (defined $params->{replace} && "$params->{replace}" eq '0') ? 0 : 1,
            play              => (defined $params->{play} && "$params->{play}" eq '0') ? 0 : 1,
        });
    };
    my $code;
    if (!$payload) {
        Plugins::OmniFlow::Plugin::_log()->error('Error building Hits Mix playlist: ' . ($@ || 'unknown'));
        $payload = { status => 'error', error => 'internal_error' };
        $code = 500;
    }
    elsif ($payload->{status} && $payload->{status} eq 'error') {
        $code = 400;
    }
    return Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, $payload, $code);
}

sub _buildBasketOpmlItems {
    my ($client, $basketRef) = @_;
    my $rmLbl    = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_HITSMIX_REMOVE_LABEL') } || 'Remove';
    my $clearLbl = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_HITSMIX_CLEAR_BTN') } || 'Clear basket';
    my $emptyLbl = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_HITSMIX_BASKET_EMPTY') } || 'Basket is empty.';
    my @b = ($basketRef && ref $basketRef eq 'ARRAY') ? @$basketRef : ();
    my @items;
    if (!@b) {
        push @items, { type => 'text', name => $emptyLbl };
        return \@items;
    }
    my $idx = 1;
    for my $bArtist (@b) {
        my $aCopy = $bArtist;
        push @items, {
            type => 'link',
            name => sprintf('%d. %s (%s)', $idx++, $aCopy, $rmLbl),
            url  => sub {
                my ($ic, $icb) = @_;
                my $c = $ic || $client;
                my $next = removeFromBasket($c, $aCopy);
                my $out = {
                    type  => 'opml',
                    title => sprintf('Basket (%d)', scalar(@$next)),
                    items => _buildBasketOpmlItems($c, $next),
                };
                $icb->($out) if $icb && ref $icb eq 'CODE';
                return $out;
            },
        };
    }
    push @items, {
        type => 'link',
        name => $clearLbl,
        url  => sub {
            my ($ic, $icb) = @_;
            my $c = $ic || $client;
            my $next = clearBasket($c);
            my $out = {
                type  => 'opml',
                title => $clearLbl,
                items => _buildBasketOpmlItems($c, $next),
            };
            $icb->($out) if $icb && ref $icb eq 'CODE';
            return $out;
        },
    };
    return \@items;
}

sub buildTrackInfoMenuItem {
    my ($client, $url, $obj) = @_;
    return unless $client && $obj && blessed($obj) && $obj->can('artistName');
    my $artist = eval { $obj->artistName } || '';
    return unless length $artist;

    my $menuLbl = eval { Slim::Utils::Strings::cstring($client, 'PLUGIN_OMNIFLOW_HITSMIX_MENU') } || 'OmniFlow Hits Mix';

    return {
        type      => 'link',
        name      => $menuLbl,
        favorites => 0,
        url       => sub {
            my ($cbClient, $callback) = @_;
            my $c = $cbClient || $client;
            my $addLbl    = eval { Slim::Utils::Strings::cstring($c, 'PLUGIN_OMNIFLOW_HITSMIX_ADD_BASKET') } || 'Add artist to Hits Mix basket';
            my $playLbl   = eval { Slim::Utils::Strings::cstring($c, 'PLUGIN_OMNIFLOW_HITSMIX_BUILD_FROM_ARTIST') } || 'Start Hits Mix from this artist';
            my $queueLbl  = eval { Slim::Utils::Strings::cstring($c, 'PLUGIN_OMNIFLOW_HITSMIX_ADD_QUEUE') } || 'Add Hits Mix to playlist';
            my $basketLbl = eval { Slim::Utils::Strings::cstring($c, 'PLUGIN_OMNIFLOW_HITSMIX_ARTISTS_LABEL') } || 'artists';
            my $buildLbl  = eval { Slim::Utils::Strings::cstring($c, 'PLUGIN_OMNIFLOW_HITSMIX_BUILD_BTN') } || 'Build Hits Playlist';
            my $curBasket = getBasket($c);
            my @items;

            push @items, {
                type => 'link',
                name => "$addLbl: $artist",
                url  => sub {
                    my ($ic, $icb) = @_;
                    my $cc = $ic || $c;
                    my $b = addToBasket($cc, $artist);
                    my $msg = sprintf('%s (%d %s)', $artist, scalar(@$b), $basketLbl);
                    my $out = {
                        type  => 'opml',
                        title => $msg,
                        items => _buildBasketOpmlItems($cc, $b),
                    };
                    $icb->($out) if $icb && ref $icb eq 'CODE';
                    return $out;
                },
            };

            push @items, {
                type => 'link',
                name => "$playLbl: $artist",
                url  => sub {
                    my ($ic, $icb) = @_;
                    my $cc = $ic || $c;
                    my $res = buildOneShotHitsPlaylist({ client => $cc, artists => [$artist], replace => 1, play => 1 });
                    my $msg;
                    if ($res && $res->{status} eq 'ok') {
                        $msg = sprintf('Hits Mix: %d tracks (%d %s)', int($res->{count} || 0), scalar(@{$res->{poolArtists} || []}), $basketLbl);
                        $msg .= ' - loading similar artists...' if ($res->{pendingSimilar} || 0) > 0;
                    }
                    elsif ($res && ($res->{error} || '') eq 'filtered_out') {
                        $msg = 'Hits Mix: tracks excluded by active profile filters';
                    }
                    else {
                        $msg = 'Hits Mix: no tracks found';
                    }
                    my $out = { type => 'opml', title => $msg, items => [{ type => 'text', name => $msg }] };
                    $icb->($out) if $icb && ref $icb eq 'CODE';
                    return $out;
                },
            };

            push @items, {
                type => 'link',
                name => "$queueLbl: $artist",
                url  => sub {
                    my ($ic, $icb) = @_;
                    my $cc = $ic || $c;
                    my $res = buildOneShotHitsPlaylist({ client => $cc, artists => [$artist], replace => 0, play => 0 });
                    my $msg;
                    if ($res && $res->{status} eq 'ok') {
                        $msg = sprintf('Hits Mix: +%d tracks queued', int($res->{count} || 0));
                    }
                    elsif ($res && ($res->{error} || '') eq 'filtered_out') {
                        $msg = 'Hits Mix: tracks excluded by active profile filters';
                    }
                    else {
                        $msg = 'Hits Mix: no tracks found';
                    }
                    my $out = { type => 'opml', title => $msg, items => [{ type => 'text', name => $msg }] };
                    $icb->($out) if $icb && ref $icb eq 'CODE';
                    return $out;
                },
            };

            if ($curBasket && @$curBasket) {
                my $bCount = scalar(@$curBasket);
                push @items, {
                    type => 'link',
                    name => sprintf('%s (%d %s)', $buildLbl, $bCount, $basketLbl),
                    url  => sub {
                        my ($ic, $icb) = @_;
                        my $cc = $ic || $c;
                        my $res = buildOneShotHitsPlaylist({ client => $cc, replace => 1, play => 1 });
                        my $msg;
                        if ($res && $res->{status} eq 'ok') {
                            $msg = sprintf('Hits Mix: %d tracks (%d %s)', int($res->{count} || 0), scalar(@{$res->{poolArtists} || []}), $basketLbl);
                            $msg .= ' - loading similar artists...' if ($res->{pendingSimilar} || 0) > 0;
                        }
                        elsif ($res && ($res->{error} || '') eq 'filtered_out') {
                            $msg = 'Hits Mix: tracks excluded by active profile filters';
                        }
                        else {
                            $msg = 'Hits Mix: no tracks found';
                        }
                        my $out = { type => 'opml', title => $msg, items => [{ type => 'text', name => $msg }] };
                        $icb->($out) if $icb && ref $icb eq 'CODE';
                        return $out;
                    },
                };
                push @items, {
                    type => 'link',
                    name => sprintf('%s (%d %s)', $queueLbl, $bCount, $basketLbl),
                    url  => sub {
                        my ($ic, $icb) = @_;
                        my $cc = $ic || $c;
                        my $res = buildOneShotHitsPlaylist({ client => $cc, replace => 0, play => 0 });
                        my $msg;
                        if ($res && $res->{status} eq 'ok') {
                            $msg = sprintf('Hits Mix: +%d tracks queued', int($res->{count} || 0));
                        }
                        elsif ($res && ($res->{error} || '') eq 'filtered_out') {
                            $msg = 'Hits Mix: tracks excluded by active profile filters';
                        }
                        else {
                            $msg = 'Hits Mix: no tracks found';
                        }
                        my $out = { type => 'opml', title => $msg, items => [{ type => 'text', name => $msg }] };
                        $icb->($out) if $icb && ref $icb eq 'CODE';
                        return $out;
                    },
                };
                push @items, {
                    type => 'link',
                    name => sprintf('Basket (%d %s)', $bCount, $basketLbl),
                    url  => sub {
                        my ($ic, $icb) = @_;
                        my $cc = $ic || $c;
                        my $latest = getBasket($cc);
                        my $out = {
                            type  => 'opml',
                            title => sprintf('Basket (%d %s)', scalar(@$latest), $basketLbl),
                            items => _buildBasketOpmlItems($cc, $latest),
                        };
                        $icb->($out) if $icb && ref $icb eq 'CODE';
                        return $out;
                    },
                };
            }

            my $feed = { type => 'opml', title => $menuLbl, items => \@items };
            if ($callback && ref $callback eq 'CODE') {
                $callback->($feed);
                return;
            }
            return $feed;
        },
    };
}

1;
