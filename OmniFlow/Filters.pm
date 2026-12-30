package Plugins::OmniFlow::Filters;

use strict;
use warnings;

use Slim::Player::Playlist;
use Slim::Schema;

my $HAVE_NFD = eval { require Unicode::Normalize; 1 } ? 1 : 0;
my $SONG_PART_MARKER_RE = qr/^(?:part|pt\.?)\s+(?:\d+|[ivx]+)$/i;

my $SONG_VERSION_QUALIFIER = qr/(?:the|a|an|(?:19|20)\d{2}|\d+(?:st|nd|rd|th)|super|special|limited|collector'?s|extended|expanded|deluxe|anniversary|original|album|single|radio|club|dub|vip|official|full|short|long|clean|explicit|uncensored|instrumental|acoustic|unplugged|live|studio|demo|alternate|alt\.?|early|rough|re-?recorded|new|classic|mono|stereo|remaster(?:ed)?|re-?master(?:ed)?|remix(?:ed)?|rework(?:ed)?|remake|redo|redux|stripped|orchestral|symphonic|vocal|a\s+cappella|acappella|bonus|hidden|uk|us|eu|jp|international|japanese|american|british|european|digital|vinyl|cd|lp|ep|7"?|12"?|bbc|peel|mtv|npr|tiny\s+desk|kexp)/i;

my $SONG_VERSION_CORE = qr/(?:remaster(?:ed)?|re-?master(?:ed)?|remix(?:ed)?|mix|edit|version|ver\.?|cut|demo|take|alt\.?|alternate|live|acoustic|unplugged|instrumental|karaoke|mono|stereo|re-?recorded|rework(?:ed)?|remake|redo|redux|stripped|vocal|a\s+cappella|acappella|bonus\s+track|bonus|hidden\s+track|sessions?|edition|reissue|explicit|clean|ost|soundtrack)/i;

my $SONG_VERSION_TAIL_RE = qr/(?:^(?:$SONG_VERSION_QUALIFIER\s+)*$SONG_VERSION_CORE(?:\s+(?:(?:19|20)\d{2}|\d+|edition|reissue|version|ver\.?|mix|edit|remaster(?:ed)?|re-?master(?:ed)?|mono|stereo|deluxe|expanded|anniversary|bonus|track))*$|^(?:(?:recorded|performed)\s+)?(?:live|acoustic|unplugged|demo|session|sessions|re-?recorded)\s+(?:at|in|from|on|@)\s+.+$|^(?:19|20)\d{2}(?:\s+(?:edition|reissue|version|mix|master|remaster(?:ed)?|re-?master(?:ed)?))?$|^(?:feat\.?|ft\.?|featuring)\s+.+$|^(?:.+\s+)?(?:remix(?:ed)?|rework(?:ed)?|remaster(?:ed)?|re-?master(?:ed)?)(?:\s+(?:19|20)\d{2})?$)/i;

sub _normalizeSongTitle {
    my ($title) = @_;
    return '' unless defined $title && length $title;

    my $s = lc($title);
    if ($HAVE_NFD) {
        $s = Unicode::Normalize::NFD($s);
        $s =~ s/\pM//g;
    }
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    return '' unless length $s;

    my $fallback = $s;
    $fallback =~ s/[^\p{Alnum}\s]+/ /g;
    $fallback =~ s/\s+/ /g;
    $fallback =~ s/^\s+|\s+$//g;

    for (1 .. 6) {
        my $prev = $s;

        if ($s =~ /^(.*?)\s*[\(\[]\s*([^()\[\]]+?)\s*[\)\]]\s*$/) {
            my ($base, $inner) = ($1, $2);
            $base  =~ s/\s+$//;
            $inner =~ s/^\s+|\s+$//g;
            if (
                length($base)
                && $inner !~ $SONG_PART_MARKER_RE
                && $inner =~ $SONG_VERSION_TAIL_RE
            ) {
                $s = $base;
                next;
            }
        }

        if ($s =~ /^(.*?)\s+(?:-|\x{2013}|\x{2014})\s+([^-\x{2013}\x{2014}]+)$/) {
            my ($base, $tail) = ($1, $2);
            $base =~ s/\s+$//;
            $tail =~ s/^\s+|\s+$//g;
            if (
                length($base)
                && $tail !~ $SONG_PART_MARKER_RE
                && $tail =~ $SONG_VERSION_TAIL_RE
            ) {
                $s = $base;
                next;
            }
        }

        if ($s =~ /^(.*?)\s+(?:feat\.?|ft\.?|featuring)\s+.+$/i) {
            my $base = $1;
            $base =~ s/\s+$//;
            if (length($base)) {
                $s = $base;
                next;
            }
        }

        last if $s eq $prev;
    }

    my $norm = $s;
    $norm =~ s/[^\p{Alnum}\s]+/ /g;
    $norm =~ s/\s+/ /g;
    $norm =~ s/^\s+|\s+$//g;

    return length($norm) ? $norm : $fallback;
}

sub _buildSongVersionKey {
    my ($artist, $title) = @_;
    my $normTitle = _normalizeSongTitle($title);
    return '' unless length $normTitle;
    my $normArtist = Plugins::OmniFlow::Plugin::_normalizeArtistKey($artist);
    return $normArtist . '::' . $normTitle;
}

sub _batchFetchRecentSongKeys {
    my ($repeatDays) = @_;
    my %recent;
    return \%recent unless $repeatDays && $repeatDays > 0;

    my $dbh = eval { Slim::Schema->dbh };
    return \%recent unless $dbh;

    my $cutoff = time() - ($repeatDays * 86400);

    # Fast single-query join avoiding N+1 objectForUrl calls on large histories
    my $joinedOk = eval {
        my $rows = $dbh->selectall_arrayref(
            'SELECT t.title, c.name, tp.lastPlayed FROM tracks_persistent tp JOIN tracks t ON t.url = tp.url LEFT JOIN contributors c ON c.id = t.primary_artist WHERE tp.lastPlayed >= ?',
            undef,
            $cutoff
        );
        return 0 unless $rows && ref $rows eq 'ARRAY';
        for my $row (@$rows) {
            next unless $row && defined $row->[0] && defined $row->[2] && $row->[2] > 0;
            my ($title, $artist, $lp) = ($row->[0], defined $row->[1] ? $row->[1] : '', $row->[2]);
            my $sk = _buildSongVersionKey($artist, $title);
            next unless $sk;
            if (!defined $recent{$sk} || $lp > $recent{$sk}) {
                $recent{$sk} = $lp;
            }
        }
        return 1;
    };
    my $joinErr = $@ || 'unavailable';
    return \%recent if $joinedOk;

    Plugins::OmniFlow::Plugin::_log()->debug("Recent song-key SQL join unavailable ($joinErr); falling back to per-URL lookup.");
    # Fallback for older/custom schemas where the join fails
    eval {
        my $rows = $dbh->selectall_arrayref(
            'SELECT url, lastPlayed FROM tracks_persistent WHERE lastPlayed >= ?',
            undef,
            $cutoff
        );
        if ($rows && ref $rows eq 'ARRAY') {
            for my $row (@$rows) {
                next unless $row && defined $row->[0] && defined $row->[1] && $row->[1] > 0;
                my ($url, $lp) = ($row->[0], $row->[1]);
                my $track = Plugins::OmniFlow::Plugin::_findTrackByUrl($url);
                next unless $track && $track->can('title');
                my $artist = $track->can('artistName') ? ($track->artistName || '') : '';
                my $title  = $track->title || '';
                my $sk = _buildSongVersionKey($artist, $title);
                next unless $sk;
                if (!defined $recent{$sk} || $lp > $recent{$sk}) {
                    $recent{$sk} = $lp;
                }
            }
        }
    };

    return \%recent;
}

sub _parseList {
    my ($raw) = @_;
    return () unless defined $raw && $raw ne '';
    return grep { length $_ > 0 } map {
        my $s = lc($_);
        $s =~ s/^\s+|\s+$//g;
        $s;
    } split(/[,\n]+/, $raw);
}

sub _parseLineList {
    my ($raw) = @_;
    return () unless defined $raw && $raw ne '';
    return grep { length $_ > 0 } map {
        my $s = $_;
        $s =~ s/^\s+|\s+$//g;
        $s;
    } split(/[\r\n]+/, $raw);
}

sub _normalizeExactText {
    my ($val) = @_;
    return '' unless defined $val && length $val;
    my $s = lc($val);
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    return $s;
}

sub _isExcludedTrack {
    my ($track, $lmsPath, $profile) = @_;
    $profile ||= Plugins::OmniFlow::Plugin::_buildLegacyProfile();

    my @genres = _parseList($profile->{excludedGenres});
    if (@genres) {
        my @gList = map { lc($_) } Plugins::OmniFlow::Plugin::_getTrackGenreNames($track);
        for my $g (@gList) {
            for my $entry (@genres) {
                if ($g eq $entry || index($g, $entry) >= 0) {
                    Plugins::OmniFlow::Plugin::_log()->debug("Skip (excluded genre '$entry'): " . $track->title);
                    return 1;
                }
            }
        }
    }

    my @artists = _parseList($profile->{excludedArtists});
    if (@artists) {
        my $a = lc($track->artistName || '');
        for my $entry (@artists) {
            if ($a eq $entry || index($a, $entry) >= 0) {
                Plugins::OmniFlow::Plugin::_log()->debug("Skip (excluded artist '$entry'): " . $track->title);
                return 1;
            }
        }
    }

    my @paths = _parseList($profile->{excludedPathPatterns});
    if (@paths) {
        my $p = lc($lmsPath || '');
        for my $entry (@paths) {
            if (index($p, $entry) >= 0) {
                Plugins::OmniFlow::Plugin::_log()->debug("Skip (excluded path '$entry'): " . $track->title);
                return 1;
            }
        }
    }

    my @exclTracks = _parseLineList($profile->{excludedTracks});
    if (@exclTracks) {
        my $candArtist = Plugins::OmniFlow::Plugin::_normalizeArtistKey($track->artistName || '');
        my $candTitle  = _normalizeExactText($track->title || '');
        for my $rawEntry (@exclTracks) {
            if ($rawEntry =~ /^(.+?)\s+-\s+(.+)$/) {
                my $entryArtist = Plugins::OmniFlow::Plugin::_normalizeArtistKey($1);
                my $entryTitle  = _normalizeExactText($2);
                if ($candArtist eq $entryArtist && $candTitle eq $entryTitle) {
                    Plugins::OmniFlow::Plugin::_log()->debug("Skip (excluded exact track '$rawEntry'): " . $track->title);
                    return 1;
                }
            }
            my $entryTitle = _normalizeExactText($rawEntry);
            if ($candTitle eq $entryTitle) {
                Plugins::OmniFlow::Plugin::_log()->debug("Skip (excluded exact track title '$rawEntry'): " . $track->title);
                return 1;
            }
        }
    }

    my @keywords = _parseList($profile->{excludedTitleKeywords});
    if (@keywords) {
        my $haystack = lc(($track->title || '') . ' ' . ($track->albumname || ''));
        for my $entry (@keywords) {
            my $q     = quotemeta($entry);
            my $left  = ($entry =~ /^[a-z0-9]/) ? '(?<![a-z0-9])' : '';
            my $right = ($entry =~ /[a-z0-9]$/) ? '(?![a-z0-9])' : '';
            if ($haystack =~ /${left}${q}${right}/) {
                Plugins::OmniFlow::Plugin::_log()->debug("Skip (excluded keyword '$entry'): " . $track->title);
                return 1;
            }
        }
    }

    if ($profile->{excludeCompilations}) {
        my $album = eval { $track->album };
        if ($album && eval { $album->compilation }) {
            Plugins::OmniFlow::Plugin::_log()->debug('Skip (compilation album): ' . $track->title);
            return 1;
        }
    }

    return 0;
}

sub _batchFetchPersistentMeta {
    my ($urlsRef) = @_;
    my %meta;
    return \%meta unless $urlsRef && @$urlsRef;

    my $dbh = eval { Slim::Schema->dbh };
    return \%meta unless $dbh;

    my $chunkSize = 250;
    for (my $i = 0; $i < @$urlsRef; $i += $chunkSize) {
        my $end = $i + $chunkSize - 1;
        $end = $#$urlsRef if $end > $#$urlsRef;
        my @slice = @{$urlsRef}[$i .. $end];
        next unless @slice;
        my $placeholders = join(',', ('?') x @slice);
        my $fetchedExtended = eval {
            my $rows = $dbh->selectall_arrayref(
                "SELECT url, rating, lastPlayed, playCount, added FROM tracks_persistent WHERE url IN ($placeholders)",
                undef,
                @slice
            );
            if ($rows && ref $rows eq 'ARRAY') {
                for my $row (@$rows) {
                    next unless $row && defined $row->[0];
                    $meta{$row->[0]} = {
                        rating     => $row->[1],
                        lastPlayed => $row->[2],
                        playCount  => (scalar(@$row) > 3 ? $row->[3] : undef),
                        added      => (scalar(@$row) > 4 ? $row->[4] : undef),
                    };
                }
                return 1;
            }
            return 0;
        };
        if (!$fetchedExtended) {
            eval {
                my $rows = $dbh->selectall_arrayref(
                    "SELECT url, rating, lastPlayed FROM tracks_persistent WHERE url IN ($placeholders)",
                    undef,
                    @slice
                );
                if ($rows && ref $rows eq 'ARRAY') {
                    for my $row (@$rows) {
                        next unless $row && defined $row->[0];
                        $meta{$row->[0]} = {
                            rating     => $row->[1],
                            lastPlayed => $row->[2],
                            playCount  => undef,
                            added      => undef,
                        };
                    }
                }
            };
        }
    }

    return \%meta;
}

sub _getTrackLastPlayed {
    my ($track, $metaMap) = @_;
    my $url = $track->url;

    if ($metaMap && exists $metaMap->{$url}) {
        my $lp = $metaMap->{$url}->{lastPlayed};
        return (defined $lp && $lp > 0) ? $lp : undef;
    }

    # Primary: LMS tracks_persistent (persist.db)
    if (my $persistent = eval { $track->persistent }) {
        my $lp = eval { $persistent->lastplayed };
        return $lp if defined $lp && $lp > 0;
    }

    # Direct SQL fallback on tracks_persistent
    my $sqlLp = eval {
        my $dbh = Slim::Schema->dbh;
        my ($lp) = $dbh->selectrow_array(
            'SELECT lastPlayed FROM tracks_persistent WHERE url = ?',
            undef,
            $url
        );
        return $lp;
    };
    return $sqlLp if defined $sqlLp && $sqlLp > 0;

    return undef;
}

sub _getTrackPlayCount {
    my ($track, $metaMap) = @_;
    my $url = $track->url;

    if ($metaMap && exists $metaMap->{$url}) {
        my $pc = $metaMap->{$url}->{playCount};
        return (defined $pc && $pc > 0) ? int($pc) : 0;
    }

    if (my $persistent = eval { $track->persistent }) {
        my $pc = eval { $persistent->playcount };
        return int($pc) if defined $pc && $pc > 0;
    }

    return 0;
}

sub _getTrackAdded {
    my ($track, $metaMap) = @_;
    my $url = $track->url;

    if ($metaMap && exists $metaMap->{$url}) {
        my $ad = $metaMap->{$url}->{added};
        return (defined $ad && $ad > 0) ? $ad : undef;
    }

    if (my $persistent = eval { $track->persistent }) {
        my $ad = eval { $persistent->added };
        return $ad if defined $ad && $ad > 0;
    }

    return undef;
}

sub _getTrackRating {
    my ($track, $metaMap) = @_;
    my $source = Plugins::OmniFlow::Plugin::_prefs()->get('ratingSource') || 'lms_persistent';
    my $url    = $track->url;

    if ($metaMap && exists $metaMap->{$url}) {
        my $r = $metaMap->{$url}->{rating};
        return $r if defined $r && $r > 0;
    }
    elsif (!$metaMap) {
        # Primary: LMS tracks_persistent (persist.db)
        if (my $persistent = eval { $track->persistent }) {
            my $r = eval { $persistent->rating };
            return $r if defined $r && $r > 0;
        }

        # Direct SQL fallback on tracks_persistent
        my $sqlRating = eval {
            my $dbh = Slim::Schema->dbh;
            my ($r) = $dbh->selectrow_array(
                'SELECT rating FROM tracks_persistent WHERE url = ?',
                undef,
                $url
            );
            return $r;
        };
        return $sqlRating if defined $sqlRating && $sqlRating > 0;
    }

    # Optional RatingsLight fallback
    if ($source eq 'ratings_light' && Slim::Utils::PluginManager->isEnabled('Plugins::RatingsLight::Plugin')) {
        my $rl = eval {
            require Plugins::RatingsLight::Plugin;
            return Plugins::RatingsLight::Plugin::getRating($track);
        };
        return $rl if defined $rl && $rl > 0;
    }

    # Optional TrackStat fallback
    if ($source eq 'trackstat' && Slim::Utils::PluginManager->isEnabled('Plugins::TrackStat::Plugin')) {
        my $ts = eval {
            require Plugins::TrackStat::Plugin;
            return Plugins::TrackStat::Plugin::getRating($track);
        };
        return $ts if defined $ts && $ts > 0;
    }

    return undef;
}

sub _buildCooldownSnapshot {
    my ($client, $pendingTracks, $seedTracks, $dryRunHistory) = @_;

    my @combined;
    my %seen;
    my %songKeys;

    if (defined $dryRunHistory && ref $dryRunHistory eq 'ARRAY') {
        for my $h (@$dryRunHistory) {
            next unless $h && $h->{url};
            $seen{$h->{url}} = 1;
            $songKeys{$h->{songKey}} = 1 if $h->{songKey};
            push @combined, $h;
        }
    }
    elsif ($client && $client->can('id')) {
        my $cid = $client->id;
        my $history = Plugins::OmniFlow::Plugin::_clientHistory()->{$cid} || [];
        my $playlist = Slim::Player::Playlist::playList($client) || [];

        # Keep true chronological order (oldest -> newest):
        # 1) History entries that already left the live queue
        # 2) The live LMS playlist in playback order
        # This prevents pre-existing tracks at the top of a long queue from pushing
        # newly queued OmniFlow tracks out of the artist/album/track cooldown window.
        my @plEntries;
        my %plUrls;
        my %plSeen;
        # Walk backwards so duplicate queue URLs keep only their latest position and
        # never consume multiple slots inside the cooldown window.
        for my $rawItem (reverse @$playlist) {
            my $item = Plugins::OmniFlow::Plugin::_resolveTrackObject($rawItem);
            next unless $item && $item->can('url');
            my $u = $item->url;
            my $artist = $item->artistName || '';
            my $title  = $item->can('title') ? ($item->title || '') : '';
            my $sk = _buildSongVersionKey($artist, $title);
            $songKeys{$sk} = 1 if $sk;
            next unless $u;
            next if $plSeen{$u}++;
            $plUrls{$u} = 1;
            my @gNorms = map { Plugins::OmniFlow::Plugin::_normalizeGenreKey($_) } Plugins::OmniFlow::Plugin::_getTrackGenreNames($item);
            my $gName  = @gNorms ? $gNorms[0] : '';
            unshift @plEntries, {
                url     => $u,
                artist  => Plugins::OmniFlow::Plugin::_normalizeArtistKey($artist),
                album   => Plugins::OmniFlow::Plugin::_normalizeAlbumKey($item->albumname || ''),
                genre   => $gName,
                genres  => \@gNorms,
                songKey => $sk,
            };
        }

        for my $h (@$history) {
            next unless $h && $h->{url};
            $seen{$h->{url}} = 1;
            $songKeys{$h->{songKey}} = 1 if $h->{songKey};
            next if $plUrls{$h->{url}};
            push @combined, $h;
        }

        for my $e (@plEntries) {
            $seen{$e->{url}} = 1;
            push @combined, $e;
        }
    }
    if ($seedTracks) {
        for my $s (@$seedTracks) {
            next unless $s && $s->can('url');
            my $artist = $s->can('artistName') ? ($s->artistName || '') : '';
            my $title  = $s->can('title') ? ($s->title || '') : '';
            my $sk = _buildSongVersionKey($artist, $title);
            $songKeys{$sk} = 1 if $sk;
        }
    }
    if ($pendingTracks) {
        for my $p (@$pendingTracks) {
            my $u = $p->url;
            my $artist = $p->artistName || '';
            my $title  = $p->can('title') ? ($p->title || '') : '';
            my $sk = _buildSongVersionKey($artist, $title);
            $songKeys{$sk} = 1 if $sk;
            next if !$u || $seen{$u};
            $seen{$u} = 1;
            my @gNorms = map { Plugins::OmniFlow::Plugin::_normalizeGenreKey($_) } Plugins::OmniFlow::Plugin::_getTrackGenreNames($p);
            my $gName  = @gNorms ? $gNorms[0] : '';
            push @combined, {
                url     => $u,
                artist  => Plugins::OmniFlow::Plugin::_normalizeArtistKey($artist),
                album   => Plugins::OmniFlow::Plugin::_normalizeAlbumKey($p->albumname || ''),
                genre   => $gName,
                genres  => \@gNorms,
                songKey => $sk,
            };
        }
    }

    return {
        combined => \@combined,
        seen     => \%seen,
        songKeys => \%songKeys,
    };
}

sub _appendCooldownSnapshot {
    my ($snap, $track) = @_;
    return unless $snap && $track && $track->can('url');
    my $u = $track->url;
    my $artist = $track->artistName || '';
    my $title  = $track->can('title') ? ($track->title || '') : '';
    my $sk = _buildSongVersionKey($artist, $title);
    $snap->{songKeys}->{$sk} = 1 if $sk;
    return if !$u || $snap->{seen}->{$u};
    $snap->{seen}->{$u} = 1;
    my @gNorms = map { Plugins::OmniFlow::Plugin::_normalizeGenreKey($_) } Plugins::OmniFlow::Plugin::_getTrackGenreNames($track);
    my $gName  = @gNorms ? $gNorms[0] : '';
    push @{$snap->{combined}}, {
        url     => $u,
        artist  => Plugins::OmniFlow::Plugin::_normalizeArtistKey($artist),
        album   => Plugins::OmniFlow::Plugin::_normalizeAlbumKey($track->albumname || ''),
        genre   => $gName,
        genres  => \@gNorms,
        songKey => $sk,
    };
}

sub _violatesCooldown {
    my ($client, $track, $pendingTracks, $profile, $snap, $ignoreGenreCooldown) = @_;
    $profile ||= Plugins::OmniFlow::Plugin::_buildLegacyProfile();
    $snap    ||= _buildCooldownSnapshot($client, $pendingTracks);
    my $combined = $snap->{combined};

    my $trackCd     = $profile->{trackCooldown}  || 0;
    my $artistCd    = $profile->{artistCooldown} || 0;
    my $albumCd     = $profile->{albumCooldown}  || 0;
    my $genreCd     = (!$ignoreGenreCooldown && Plugins::OmniFlow::Plugin::_isGenreCooldownActive($profile)) ? ($profile->{genreCooldown} || 0) : 0;
    my $dedupeSongs = $profile->{dedupeSongVersions} ? 1 : 0;

    my $candUrl     = $track->url;
    my $candArtist  = Plugins::OmniFlow::Plugin::_normalizeArtistKey($track->artistName || '');
    my $candAlbum   = Plugins::OmniFlow::Plugin::_normalizeAlbumKey($track->albumname  || '');
    my @candGenres  = grep { length $_ } map { Plugins::OmniFlow::Plugin::_normalizeGenreKey($_) } Plugins::OmniFlow::Plugin::_getTrackGenreNames($track);

    if ($dedupeSongs) {
        my $title = $track->can('title') ? ($track->title || '') : '';
        my $candSongKey = _buildSongVersionKey($track->artistName || '', $title);
        if ($candSongKey && $snap->{songKeys} && $snap->{songKeys}->{$candSongKey}) {
            Plugins::OmniFlow::Plugin::_log()->debug("Skip (duplicate song version in playlist): $title");
            return 2;
        }
    }

    if ($trackCd > 0) {
        my $start = @$combined > $trackCd ? @$combined - $trackCd : 0;
        for my $i ($start .. $#$combined) {
            return 1 if $combined->[$i]->{url} eq $candUrl;
        }
    }

    if ($artistCd > 0 && $candArtist) {
        my $start = @$combined > $artistCd ? @$combined - $artistCd : 0;
        for my $i ($start .. $#$combined) {
            my $histArtist = Plugins::OmniFlow::Plugin::_normalizeArtistKey($combined->[$i]->{artist} || '');
            return 1 if $histArtist && $histArtist eq $candArtist;
        }
    }

    if ($albumCd > 0 && $candAlbum) {
        my $start = @$combined > $albumCd ? @$combined - $albumCd : 0;
        for my $i ($start .. $#$combined) {
            my $histAlbum = Plugins::OmniFlow::Plugin::_normalizeAlbumKey($combined->[$i]->{album} || '');
            return 1 if $histAlbum && $histAlbum eq $candAlbum;
        }
    }

    if ($genreCd > 0 && @candGenres) {
        my %candGSet = map { $_ => 1 } @candGenres;
        my $start = @$combined > $genreCd ? @$combined - $genreCd : 0;
        for my $i ($start .. $#$combined) {
            my $entry = $combined->[$i];
            my @histGenres = ($entry->{genres} && ref $entry->{genres} eq 'ARRAY' && @{$entry->{genres}})
                ? @{$entry->{genres}}
                : (defined $entry->{genre} && length $entry->{genre} ? ($entry->{genre}) : ());
            for my $hg (@histGenres) {
                my $hgNorm = Plugins::OmniFlow::Plugin::_normalizeGenreKey($hg || '');
                return 3 if $hgNorm && $candGSet{$hgNorm};
            }
        }
    }

    return 0;
}

1;
