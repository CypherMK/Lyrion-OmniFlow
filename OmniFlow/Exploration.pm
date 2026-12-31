package Plugins::OmniFlow::Exploration;

use strict;
use warnings;

use Scalar::Util qw(blessed refaddr weaken);
use URI::Escape qw(uri_unescape);
use Slim::Schema;
use Slim::Utils::Strings;

# Cache of LMS genres table keyed by dbh refaddr with weakref guard
my %EXPL_GENRE_CACHE;

sub resetState {
    %EXPL_GENRE_CACHE = ();
}

sub _normalizeAlbumKey {
    my ($name) = @_;
    return '' unless defined $name && length $name;
    my $s = lc($name);
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    return $s;
}

sub _normalizeGenreKey {
    my ($name) = @_;
    return '' unless defined $name && length $name;
    my $s = lc($name);
    $s =~ s/[-_]+/ /g;
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    return $s;
}

my %GENRE_FAMILIES = (
    'hip hop'    => [ 'hip hop', 'rap', 'trap', 'urban', 'boom bap', 'gangsta rap', 'old school hip hop', 'hiphop' ],
    'dance'      => [ 'dance', 'electronic', 'electronica', 'house', 'techno', 'edm', 'club', 'trance', 'eurodance', 'disco', 'electro', 'drum and bass', 'dnb', 'dubstep', 'garage' ],
    'electronic' => [ 'electronic', 'electronica', 'electro', 'house', 'techno', 'idm', 'ambient', 'downtempo', 'synthpop', 'synth pop', 'electropop', 'electro pop', 'drum and bass', 'dnb', 'trance', 'trip hop' ],
    'rock'       => [ 'rock', 'alternative', 'alternative rock', 'alt rock', 'indie', 'indie rock', 'classic rock', 'hard rock', 'punk', 'pop rock', 'grunge', 'garage rock', 'post punk', 'soft rock', 'progressive rock', 'prog rock', 'blues rock' ],
    'pop'        => [ 'pop', 'synthpop', 'synth pop', 'indie pop', 'electropop', 'electro pop', 'pop rock', 'teen pop', 'europop', 'dance pop', 'dream pop' ],
    'soul'       => [ 'soul', 'r&b', 'rnb', 'rhythm and blues', 'funk', 'motown', 'neo soul', 'urban' ],
    'r&b'        => [ 'r&b', 'rnb', 'rhythm and blues', 'soul', 'neo soul', 'motown', 'urban', 'contemporary r&b' ],
    'jazz'       => [ 'jazz', 'smooth jazz', 'fusion', 'bebop', 'swing', 'acid jazz', 'nu jazz', 'jazz fusion' ],
    'metal'      => [ 'metal', 'heavy metal', 'hard rock', 'thrash', 'death metal', 'black metal', 'nu metal', 'power metal' ],
    'country'    => [ 'country', 'americana', 'alt country', 'bluegrass', 'folk rock' ],
    'folk'       => [ 'folk', 'singer songwriter', 'acoustic', 'indie folk', 'americana' ],
    'reggae'     => [ 'reggae', 'dub', 'ska', 'dancehall', 'roots reggae' ],
    'classical'  => [ 'classical', 'orchestral', 'chamber', 'symphonic', 'opera', 'baroque' ],
    'ambient'    => [ 'ambient', 'chillout', 'downtempo', 'new age', 'lo fi', 'lofi' ],
    'blues'      => [ 'blues', 'blues rock', 'electric blues', 'rhythm and blues' ],
);

my @GENRE_SYNONYMS = (
    [ 'hip hop', 'hiphop', 'rap', 'trap', 'boom bap', 'gangsta rap', 'old school hip hop' ],
    [ 'r&b', 'rnb', 'rhythm and blues', 'neo soul', 'contemporary r&b', 'soul' ],
    [ 'synthpop', 'synth pop', 'electropop', 'electro pop', 'synthwave', 'synth wave' ],
    [ 'alternative', 'alternative rock', 'alt rock', 'indie', 'indie rock' ],
    [ 'disco', 'nu disco', 'italo disco', 'euro disco' ],
    [ 'hard rock', 'heavy rock' ],
    [ 'electronic', 'electronica', 'electro' ],
    [ 'dnb', 'drum and bass' ],
    [ 'lofi', 'lo fi' ],
);

my %EXPL_STRING_KEYS = (
    JOURNEY   => 'PLUGIN_OMNIFLOW_EXPL_JOURNEY',
    SEED_JUMP => 'PLUGIN_OMNIFLOW_EXPL_SEED_JUMP',
    DRIFT     => 'PLUGIN_OMNIFLOW_EXPL_DRIFT',
    SKIPPED   => 'PLUGIN_OMNIFLOW_EXPL_SKIPPED',
    FALLBACK  => 'PLUGIN_OMNIFLOW_EXPL_FALLBACK',
);

sub _explText {
    my ($client, $suffix, $defaultEn) = @_;
    my $strKey = $EXPL_STRING_KEYS{$suffix} || ('PLUGIN_OMNIFLOW_EXPL_' . ($suffix || ''));
    my $txt = eval { Slim::Utils::Strings::cstring($client, $strKey) };
    return (defined $txt && length $txt && $txt ne $strKey) ? $txt : $defaultEn;
}

sub _parseGenreJourney {
    my ($raw) = @_;
    return [] unless defined $raw && length $raw;
    my %seen;
    my @out;
    for my $part (split /(?:[,;\n]+|->)/, "$raw") {
        $part =~ s/^\s+|\s+$//g;
        next unless length $part;
        my $k = _normalizeGenreKey($part);
        next unless length $k;
        next if $seen{$k}++;
        push @out, $part;
        last if scalar(@out) >= 20;
    }
    return \@out;
}

sub _splitGenreStepAlternatives {
    my ($step) = @_;
    return [] unless defined $step && length $step;
    my %seen;
    my @out;
    for my $part (split /[|\/]/, "$step") {
        $part =~ s/^\s+|\s+$//g;
        next unless length $part;
        my $k = _normalizeGenreKey($part);
        next unless length $k;
        next if $seen{$k}++;
        push @out, $part;
    }
    return \@out;
}

sub _wordBoundaryIncludes {
    my ($haystack, $needle) = @_;
    return 0 unless defined $haystack && defined $needle && length $haystack && length $needle;
    return 1 if $haystack eq $needle;
    my $q = quotemeta($needle);
    return ($haystack =~ /(?:^|[^a-z0-9])$q(?:$|[^a-z0-9])/) ? 1 : 0;
}

sub _expandGenreToken {
    my ($token, $useFamilies) = @_;
    my $norm = _normalizeGenreKey($token);
    return [] unless length $norm;
    my %set = ($norm => 1);
    $set{'hip hop'}  = 1 if $norm eq 'hiphop';
    $set{'hiphop'}   = 1 if $norm eq 'hip hop';
    $set{'r&b'}      = 1 if $norm eq 'rnb';
    $set{'rnb'}      = 1 if $norm eq 'r&b';
    $set{'synthpop'} = 1 if $norm eq 'synth pop';
    $set{'synth pop'} = 1 if $norm eq 'synthpop';
    return [ keys %set ] unless $useFamilies;

    # Broad parent genres expand downward to their subgenres
    my @lookupKeys = keys %set;
    for my $lk (@lookupKeys) {
        if (my $members = $GENRE_FAMILIES{$lk}) {
            $set{$_} = 1 for @$members;
        }
    }

    # Equal peer synonym clusters expand mutually without pulling in broad parent genres
    for my $group (@GENRE_SYNONYMS) {
        my $hit = 0;
        OUTER_SYN: for my $lk (@lookupKeys) {
            for my $peer (@$group) {
                if ($lk eq $peer) {
                    $hit = 1;
                    last OUTER_SYN;
                }
            }
        }
        if ($hit) {
            $set{$_} = 1 for @$group;
        }
    }
    return [ keys %set ];
}

sub _matchesGenreToken {
    my ($trackGenre, $token, $useFamilies) = @_;
    my $g = _normalizeGenreKey($trackGenre);
    return 0 unless length $g;
    $useFamilies = 1 unless defined $useFamilies;
    my $alts = _splitGenreStepAlternatives($token);
    return 0 unless @$alts;

    for my $alt (@$alts) {
        my $terms = _expandGenreToken($alt, $useFamilies);
        for my $term (@$terms) {
            return 1 if _wordBoundaryIncludes($g, $term);
        }
    }
    return 0;
}

sub _getTrackGenreNames {
    my ($track) = @_;
    return () unless $track;
    my @names;
    my %seen;
    if ($track->can('genres')) {
        my @raw = eval { $track->genres };
        my @gObjs;
        for my $item (@raw) {
            next unless defined $item;
            if (ref($item) eq 'ARRAY') {
                push @gObjs, @$item;
            }
            elsif (blessed($item) && $item->can('all')) {
                my @allObjs = eval { $item->all };
                push @gObjs, @allObjs if @allObjs;
            }
            else {
                push @gObjs, $item;
            }
        }
        for my $g (@gObjs) {
            next unless $g;
            my $n = ref($g) && $g->can('name') ? ($g->name || '') : (!ref($g) ? "$g" : '');
            next unless length $n;
            my $k = lc($n);
            next if $seen{$k}++;
            push @names, $n;
        }
    }
    if (!@names && $track->can('genre') && $track->genre) {
        my $g = $track->genre;
        my $n = ref($g) && $g->can('name') ? ($g->name || '') : (!ref($g) ? "$g" : '');
        if (length $n && !$seen{lc($n)}++) {
            push @names, $n;
        }
    }
    return @names;
}

sub _trackMatchesGenreToken {
    my ($track, $token, $useFamilies) = @_;
    my @names = _getTrackGenreNames($track);
    for my $n (@names) {
        return 1 if _matchesGenreToken($n, $token, $useFamilies);
    }
    return 0;
}

sub _getLibraryGenresWithCounts {
    my ($limit) = @_;
    $limit = defined $limit ? int($limit) : 60;
    $limit = 1 if $limit < 1;
    $limit = 200 if $limit > 200;
    my $dbh = eval { Slim::Schema->dbh };
    return [] unless $dbh;
    my @genres;
    eval {
        my $sql = 'SELECT g.name, COUNT(DISTINCT gt.track) FROM genres g JOIN genre_track gt ON gt.genre = g.id GROUP BY g.id, g.name ORDER BY 2 DESC, g.name ASC LIMIT ?';
        my $rows = $dbh->selectall_arrayref($sql, undef, $limit);
        if ($rows && ref $rows eq 'ARRAY') {
            for my $r (@$rows) {
                next unless ref $r eq 'ARRAY' && defined $r->[0] && length $r->[0];
                push @genres, {
                    name  => "$r->[0]",
                    count => int($r->[1] || 0),
                };
            }
        }
    };
    return \@genres;
}

sub _isGenreCooldownActive {
    my ($profile) = @_;
    return 0 unless $profile && ref $profile eq 'HASH';
    my $cd = $profile->{genreCooldown} || 0;
    return 0 if $cd <= 0;
    return 0 if $profile->{mixGenre};
    return 0 if ($profile->{journeyMode} || 'off') eq 'genre_journey';
    return 1;
}

sub _getJourneyTargetGenre {
    my ($profile, $baseCount) = @_;
    return () unless $profile && ref $profile eq 'HASH';
    return () unless ($profile->{journeyMode} || 'off') eq 'genre_journey';
    my $genres = _parseGenreJourney($profile->{genreJourney} || '');
    return () unless @$genres;
    my $steps = defined $profile->{genreJourneySteps} ? int($profile->{genreJourneySteps}) : 3;
    $steps = 1 if $steps < 1;
    $steps = 20 if $steps > 20;
    my $count = defined $baseCount && $baseCount > 0 ? int($baseCount) : 0;
    my $idx = int($count / $steps) % scalar(@$genres);
    my $stepIn = ($count % $steps) + 1;
    return ($genres->[$idx], $stepIn, $steps);
}

sub _isSeedJumpDue {
    my ($profile, $baseCount) = @_;
    return 0 unless $profile && ref $profile eq 'HASH';
    return 0 unless ($profile->{journeyMode} || 'off') eq 'seed_jump';
    my $interval = defined $profile->{seedJumpInterval} ? int($profile->{seedJumpInterval}) : 5;
    $interval = 2 if $interval < 2;
    $interval = 50 if $interval > 50;
    my $count = defined $baseCount && $baseCount > 0 ? int($baseCount) : 0;
    return ($count > 0 && ($count % $interval) == 0) ? 1 : 0;
}

sub _getExplorationStepWanted {
    my ($profile, $baseCount, $wanted) = @_;
    $wanted = defined $wanted ? int($wanted) : 2;
    $wanted = 1 if $wanted < 1;
    return $wanted unless $profile && ref $profile eq 'HASH';
    my $count = defined $baseCount && $baseCount > 0 ? int($baseCount) : 0;
    my $jMode = $profile->{journeyMode} || 'off';
    if ($jMode eq 'genre_journey') {
        my $genres = _parseGenreJourney($profile->{genreJourney} || '');
        return $wanted unless @$genres;
        my $steps = defined $profile->{genreJourneySteps} ? int($profile->{genreJourneySteps}) : 3;
        $steps = 1 if $steps < 1;
        $steps = 20 if $steps > 20;
        my $stepRem = $steps - ($count % $steps);
        return ($stepRem > 0 && $stepRem < $wanted) ? $stepRem : $wanted;
    }
    elsif ($jMode eq 'seed_jump') {
        my $interval = defined $profile->{seedJumpInterval} ? int($profile->{seedJumpInterval}) : 5;
        $interval = 2 if $interval < 2;
        $interval = 50 if $interval > 50;
        my $toJump = $interval - ($count % $interval);
        return ($toJump > 0 && $toJump < $wanted) ? $toJump : $wanted;
    }
    return $wanted;
}

sub _findExplorationSeedTracks {
    my ($profile, $libraryId, $targetGenre, $avoidGenre, $excludeUrlRef, $limit, $opts) = @_;
    return [] unless $profile && ref $profile eq 'HASH';
    $excludeUrlRef ||= {};
    $opts = {} unless ref $opts eq 'HASH';
    $limit = defined $limit ? int($limit) : 1;
    $limit = 1 if $limit < 1;
    $limit = 10 if $limit > 10;
    my $wantTarget  = defined $targetGenre && length $targetGenre;
    my $wantAvoid   = defined $avoidGenre && length $avoidGenre;
    my $useFamilies = exists $profile->{genreFamilies} ? ($profile->{genreFamilies} ? 1 : 0) : 1;
    my $isDryRun    = $opts->{dryRun} ? 1 : 0;
    my $seedClient  = $opts->{client};
    my $dryRunHist  = (ref($opts->{dryRunHistory}) eq 'ARRAY') ? $opts->{dryRunHistory} : undef;

    my $dbh = eval { Slim::Schema->dbh };
    return [] unless $dbh;

    my @matchIds;
    my $hasGenreTable = 0;
    if ($wantTarget && $dbh->can('selectall_arrayref')) {
        my $dbhKey = (Scalar::Util::refaddr($dbh) || '0');
        my $nowT   = time();
        my $cached = $EXPL_GENRE_CACHE{$dbhKey};
        my $gRows;
        if ($cached && $cached->{dbh} && Scalar::Util::refaddr($cached->{dbh}) == Scalar::Util::refaddr($dbh) && ($nowT - $cached->{ts}) < 300) {
            $gRows = $cached->{rows};
        }
        else {
            my $rawRows = eval { $dbh->selectall_arrayref('SELECT id, name FROM genres') };
            if ($rawRows && ref $rawRows eq 'ARRAY') {
                my @validRows = grep { ref $_ eq 'ARRAY' && defined $_->[0] && $_->[0] =~ /^\d+$/ && defined $_->[1] } @$rawRows;
                $gRows = \@validRows;
                if (@validRows) {
                    $EXPL_GENRE_CACHE{$dbhKey} = { ts => $nowT, rows => $gRows, dbh => $dbh };
                    Scalar::Util::weaken($EXPL_GENRE_CACHE{$dbhKey}{dbh}) if ref $dbh;
                }
            }
        }
        if ($gRows && ref $gRows eq 'ARRAY' && @$gRows) {
            $hasGenreTable = 1;
            for my $gr (@$gRows) {
                next unless ref $gr eq 'ARRAY' && defined $gr->[0] && defined $gr->[1];
                push @matchIds, int($gr->[0]) if _matchesGenreToken($gr->[1], $targetGenre, $useFamilies);
            }
        }
    }
    return [] if $wantTarget && $hasGenreTable && !@matchIds;

    my $minRating      = defined $profile->{minRating} ? $profile->{minRating} : 0;
    my $unratedMode    = $profile->{unratedMode} || 'exclude';
    my $minDur         = $profile->{minDurationSec} || 0;
    my $maxDur         = $profile->{maxDurationSec} || 0;
    my $rawMinYear     = int($profile->{minYear} || 0);
    my $rawMaxYear     = int($profile->{maxYear} || 0);
    my $repeatDays     = int($profile->{trackRepeatDays} || 0);
    my $dedupeSongs    = $profile->{dedupeSongVersions} ? 1 : 0;
    my $popMode        = $profile->{popularityMode} || 'off';
    my $popActive      = ($popMode eq 'only') ? 1 : 0;
    my $popThreshold   = $popActive ? Plugins::OmniFlow::Plugin::_getPopularityThreshold($profile->{popularityStrictness} || 'normal') : 0;
    my $recentSongKeys;
    if ($repeatDays > 0 && $dedupeSongs) {
        if (ref($opts->{recentSongKeysCache}) eq 'HASH') {
            $recentSongKeys = $opts->{recentSongKeysCache}{$repeatDays} ||= Plugins::OmniFlow::Plugin::_batchFetchRecentSongKeys($repeatDays);
        }
        elsif (ref($opts->{recentSongKeys}) eq 'HASH') {
            $recentSongKeys = $opts->{recentSongKeys};
        }
        else {
            $recentSongKeys = Plugins::OmniFlow::Plugin::_batchFetchRecentSongKeys($repeatDays);
        }
    }

    my $cdSnap;
    if ($seedClient && (($profile->{trackCooldown} || 0) > 0 || ($profile->{artistCooldown} || 0) > 0 || ($profile->{albumCooldown} || 0) > 0 || ($profile->{genreCooldown} || 0) > 0 || $dedupeSongs)) {
        if (ref($opts->{cdSnap}) eq 'HASH') {
            $cdSnap = $opts->{cdSnap};
        }
        else {
            $cdSnap = Plugins::OmniFlow::Plugin::_buildCooldownSnapshot($seedClient, [], [], $dryRunHist);
            $opts->{cdSnap} = $cdSnap if ref($opts) eq 'HASH';
        }
    }

    my @found;
    my @focusFallback;
    my %seenFound;
    my %seenCandUrl;
    my $artistFocus = $profile->{artistTrackFocus} || 'off';
    my $focusActive = ($artistFocus eq 'artist_hits' || $artistFocus eq 'deep_cuts') ? 1 : 0;
    my %rankConsCache;

    for my $batchLimit (25, 75, 150) {
        my @rawUrls;
        eval {
            if (@matchIds) {
                my $ph = join(',', ('?') x scalar(@matchIds));
                my $hasLib = (defined $libraryId && length $libraryId) ? 1 : 0;
                my $ratingSource = Plugins::OmniFlow::Plugin::_prefs()->get('ratingSource') || 'lms_persistent';
                my $joinTp = ($ratingSource eq 'lms_persistent' && ($minRating > 0 || $unratedMode eq 'exclude')) ? 1 : 0;
                my @where = ('t.audio = 1', "gt.genre IN ($ph)");
                my @baseArgs = (@matchIds);
                if ($hasLib) {
                    push @where, 'lt.library = ?';
                    push @baseArgs, $libraryId;
                }
                if ($minDur > 0) {
                    push @where, '(t.secs IS NULL OR t.secs = 0 OR t.secs >= ?)';
                    push @baseArgs, $minDur;
                }
                if ($maxDur > 0) {
                    push @where, '(t.secs IS NULL OR t.secs = 0 OR t.secs <= ?)';
                    push @baseArgs, $maxDur;
                }
                my $fromClause = 'tracks t JOIN genre_track gt ON gt.track = t.id'
                    . ($hasLib ? ' JOIN library_track lt ON lt.track = t.id' : '');
                my @prefWhere = @where;
                my @prefArgs  = @baseArgs;
                my $prefFrom  = $fromClause;
                if ($joinTp) {
                    $prefFrom .= ' LEFT JOIN tracks_persistent tp ON tp.url = t.url';
                    if ($minRating > 0 && $unratedMode eq 'exclude') {
                        push @prefWhere, 'tp.rating >= ?';
                        push @prefArgs, $minRating;
                    }
                    elsif ($minRating == 0 && $unratedMode eq 'exclude') {
                        push @prefWhere, 'tp.rating IS NOT NULL AND tp.rating > 0';
                    }
                    elsif ($minRating > 0) {
                        push @prefWhere, '(tp.rating IS NULL OR tp.rating <= 0 OR tp.rating >= ?)';
                        push @prefArgs, $minRating;
                    }
                }
                my $prefSql = "SELECT DISTINCT t.url FROM $prefFrom WHERE " . join(' AND ', @prefWhere) . ' ORDER BY RANDOM() LIMIT ?';
                my $tRows = eval { $dbh->selectall_arrayref($prefSql, undef, @prefArgs, $batchLimit) };
                if ($@ || !defined $tRows) {
                    my $fbSql = "SELECT DISTINCT t.url FROM $fromClause WHERE " . join(' AND ', @where) . ' ORDER BY RANDOM() LIMIT ?';
                    $tRows = eval { $dbh->selectall_arrayref($fbSql, undef, @baseArgs, $batchLimit) };
                }
                if ($tRows && ref $tRows eq 'ARRAY') {
                    for my $tr (@$tRows) {
                        push @rawUrls, $tr->[0] if ref $tr eq 'ARRAY' && defined $tr->[0] && length $tr->[0];
                    }
                }
            }
            else {
                my ($sql, @args);
                if (defined $libraryId && length $libraryId) {
                    $sql = 'SELECT t.url FROM library_track lt JOIN tracks t ON t.id = lt.track WHERE lt.library = ? AND t.audio = 1 ORDER BY RANDOM() LIMIT ?';
                    @args = ($libraryId, $batchLimit);
                }
                else {
                    $sql = 'SELECT t.url FROM tracks t WHERE t.audio = 1 ORDER BY RANDOM() LIMIT ?';
                    @args = ($batchLimit);
                }
                my $sth = $dbh->prepare_cached($sql);
                $sth->execute(@args);
                while (my ($u) = $sth->fetchrow_array) {
                    push @rawUrls, $u if defined $u && length $u;
                }
                $sth->finish;
            }
        };

        my @batchUrls;
        for my $u (@rawUrls) {
            next if $seenCandUrl{$u}++;
            next if $excludeUrlRef->{$u} || $seenFound{$u};
            push @batchUrls, $u;
        }
        last unless @batchUrls;

        my @localBatch = grep { Plugins::OmniFlow::Plugin::_isLocalFileUrl($_) } @batchUrls;
        next unless @localBatch;

        my $metaMap     = eval { Plugins::OmniFlow::Plugin::_batchFetchPersistentMeta(\@localBatch) } || {};
        my $tracksByUrl = Plugins::OmniFlow::Plugin::_batchFetchTracksByUrl(\@localBatch);
        for my $u (@localBatch) {
            next if $excludeUrlRef->{$u} || $seenFound{$u};
            my $tr = $tracksByUrl->{$u} || Plugins::OmniFlow::Plugin::_findTrackByUrl($u);
            next unless $tr && $tr->can('url');
            next if $wantTarget && !_trackMatchesGenreToken($tr, $targetGenre, $useFamilies);
            next if $wantAvoid && _trackMatchesGenreToken($tr, $avoidGenre, $useFamilies);
            my $lmsPath = $u;
            $lmsPath =~ s{^file://}{};
            $lmsPath = eval { uri_unescape($lmsPath) } || $lmsPath;
            next if Plugins::OmniFlow::Plugin::_isExcludedTrack($tr, $lmsPath, $profile);
            my $secs = ($tr->can('secs') && defined $tr->secs) ? $tr->secs : 0;
            next if $minDur > 0 && $secs > 0 && $secs < $minDur;
            next if $maxDur > 0 && $secs > 0 && $secs > $maxDur;
            if ($rawMinYear > 0 || $rawMaxYear > 0) {
                my $minYear = ($rawMinYear > 0 && $rawMaxYear > 0 && $rawMinYear > $rawMaxYear) ? $rawMaxYear : $rawMinYear;
                my $maxYear = ($rawMinYear > 0 && $rawMaxYear > 0 && $rawMinYear > $rawMaxYear) ? $rawMinYear : $rawMaxYear;
                my $yrInfo = Plugins::OmniFlow::Plugin::_resolveEffectiveTrackYear($tr, $profile, $isDryRun);
                my $trYear = int(($yrInfo && $yrInfo->{year}) || 0);
                if ($trYear <= 0) {
                    next if ($profile->{unknownYearMode} || 'allow') eq 'exclude' && !($yrInfo && $yrInfo->{pending});
                }
                else {
                    next if $minYear > 0 && $trYear < $minYear;
                    next if $maxYear > 0 && $trYear > $maxYear;
                }
            }
            if ($repeatDays > 0) {
                my $lastPlayed = Plugins::OmniFlow::Plugin::_getTrackLastPlayed($tr, $metaMap);
                next if defined $lastPlayed && $lastPlayed > 0 && (time() - $lastPlayed) < ($repeatDays * 86400);
                if ($dedupeSongs && $recentSongKeys) {
                    my $sk = Plugins::OmniFlow::Plugin::_buildSongVersionKey(($tr->can('artistName') ? ($tr->artistName || '') : ''), ($tr->can('title') ? ($tr->title || '') : ''));
                    next if $sk && defined $recentSongKeys->{$sk} && (time() - $recentSongKeys->{$sk}) < ($repeatDays * 86400);
                }
            }
            if ($minRating > 0 || $unratedMode eq 'exclude') {
                my $rt = Plugins::OmniFlow::Plugin::_getTrackRating($tr, $metaMap);
                if (!defined $rt || $rt <= 0) {
                    next if $unratedMode eq 'exclude';
                }
                elsif ($minRating > 0 && $rt < $minRating) {
                    next;
                }
            }
            if ($popActive) {
                my $popInfo = Plugins::OmniFlow::Plugin::_getTrackPopularityScore($tr, $profile);
                next if $popInfo->{hasAnyData} && !$popInfo->{pending} && ($popInfo->{score} || 0) < $popThreshold;
            }
            if ($cdSnap) {
                next if Plugins::OmniFlow::Plugin::_violatesCooldown($seedClient, $tr, [], $profile, $cdSnap, 0) > 0;
            }
            if ($focusActive) {
                my $afInfo = eval { Plugins::OmniFlow::Plugin::_getArtistTrackRank($tr, $profile, 1, \%rankConsCache) };
                if ($afInfo && ref $afInfo eq 'HASH' && $afInfo->{artistKnown}) {
                    my $matchesFocus = ($artistFocus eq 'artist_hits') ? ($afInfo->{inTopN} ? 1 : 0) : (!$afInfo->{inTopN} ? 1 : 0);
                    if (!$matchesFocus) {
                        $seenFound{$u} = 1;
                        push @focusFallback, $tr if scalar(@focusFallback) < $limit;
                        next;
                    }
                }
            }
            $seenFound{$u} = 1;
            push @found, $tr;
            last if scalar(@found) >= $limit;
        }
        last if scalar(@found) >= $limit;
    }
    if (scalar(@found) < $limit && @focusFallback) {
        for my $fbTr (@focusFallback) {
            last if scalar(@found) >= $limit;
            push @found, $fbTr;
        }
    }
    return \@found;
}

sub _findExplorationSeedTrack {
    my ($profile, $libraryId, $targetGenre, $avoidGenre, $excludeUrlRef, $opts) = @_;
    my $list = _findExplorationSeedTracks($profile, $libraryId, $targetGenre, $avoidGenre, $excludeUrlRef, 1, $opts);
    return ($list && @$list) ? $list->[0] : undef;
}

1;
