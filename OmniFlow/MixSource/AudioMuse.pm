package Plugins::OmniFlow::MixSource::AudioMuse;

use strict;
use warnings;

use Scalar::Util qw(blessed weaken);
use Time::HiRes qw(tv_interval);
use URI::Escape qw(uri_escape_utf8);
use Slim::Networking::SimpleAsyncHTTP;

my %VALID_ENGINES = (
    musicnn            => 1,
    clap               => 1,
    sem_grove          => 1,
    hyperbolic_similar => 1,
    hyperbolic_roots   => 1,
    hyperbolic_niche   => 1,
    alchemy            => 1,
);

my %VALID_VOCAL_MODES = (
    mixed             => 1,
    instrumental_only => 1,
    vocals_only       => 1,
);

sub _normalizeEngine {
    my ($raw) = @_;
    my $e = defined $raw ? lc("$raw") : 'musicnn';
    $e =~ s/^\s+|\s+$//g;
    return $VALID_ENGINES{$e} ? $e : 'musicnn';
}

sub _normalizeVocalMode {
    my ($raw) = @_;
    my $v = defined $raw ? lc("$raw") : 'mixed';
    $v =~ s/^\s+|\s+$//g;
    return $VALID_VOCAL_MODES{$v} ? $v : 'mixed';
}

sub _normalizeRadialSpread {
    my ($raw) = @_;
    return 0.35 unless defined $raw;
    my $s = "$raw";
    $s =~ s/,/./g;
    $s =~ s/^\s+|\s+$//g;
    return 0.35 unless $s =~ /^-?\d+(?:\.\d+)?$/;
    my $n = $s + 0;
    $n = 0.05 if $n < 0.05;
    $n = 0.95 if $n > 0.95;
    return $n;
}

sub _normalizeAlchemyTemp {
    my ($raw) = @_;
    return 1.0 unless defined $raw;
    my $s = "$raw";
    $s =~ s/,/./g;
    $s =~ s/^\s+|\s+$//g;
    return 1.0 unless $s =~ /^-?\d+(?:\.\d+)?$/;
    my $n = $s + 0;
    $n = 0.1 if $n < 0.1;
    $n = 2.0 if $n > 2.0;
    return sprintf('%.2f', $n) + 0;
}

sub _normalizeAlchemySubtractDist {
    my ($raw) = @_;
    return 0.2 unless defined $raw;
    my $s = "$raw";
    $s =~ s/,/./g;
    $s =~ s/^\s+|\s+$//g;
    return 0.2 unless $s =~ /^-?\d+(?:\.\d+)?$/;
    my $n = $s + 0;
    $n = 0.05 if $n < 0.05;
    $n = 1.0  if $n > 1.0;
    return sprintf('%.2f', $n) + 0;
}

sub _jsonBool {
    my ($val) = @_;
    if (defined &JSON::XS::true) {
        return $val ? JSON::XS::true() : JSON::XS::false();
    }
    if (defined &JSON::PP::true) {
        return $val ? JSON::PP::true() : JSON::PP::false();
    }
    return $val ? \1 : \0;
}

sub _decodeJson {
    my ($raw) = @_;
    return undef unless defined $raw && length $raw;
    my $decoded = eval { Plugins::OmniFlow::Plugin::from_json($raw) };
    return $decoded if defined $decoded;
    $decoded = eval { Slim::Utils::JSON::decode($raw) };
    return $decoded if defined $decoded;
    return undef;
}

sub _encodeJson {
    my ($data) = @_;
    my $encoded = eval { Plugins::OmniFlow::Plugin::to_json($data) };
    return $encoded if defined $encoded;
    $encoded = eval { Slim::Utils::JSON::encode($data) };
    return $encoded if defined $encoded;
    return undef;
}

sub _buildBaseUrl {
    my $prefs  = Plugins::OmniFlow::Plugin::_prefs();
    my $scheme = $prefs->get('audiomuseUseHttps') ? 'https' : 'http';
    my $host   = defined $prefs->get('audiomuseHost') ? ($prefs->get('audiomuseHost') . '') : '127.0.0.1';
    $host =~ s/^\s+|\s+$//g;
    if ($host =~ s{^(https?)://}{}i) {
        $scheme = lc($1);
    }
    $host =~ s{/+$}{};
    $host = '127.0.0.1' unless length $host;
    return sprintf('%s://%s', $scheme, $host) if $host =~ /:\d+$/;
    my $port = int($prefs->get('audiomusePort') || 8000);
    $port = 8000 if $port < 1 || $port > 65535;
    return sprintf('%s://%s:%d', $scheme, $host, $port);
}

sub _configuredServerId {
    my $server = Plugins::OmniFlow::Plugin::_prefs()->get('audiomuseServer');
    return '' unless defined $server;
    $server = "$server";
    $server =~ s/^\s+|\s+$//g;
    return $server;
}

sub _buildHeaders {
    my ($hasJsonBody) = @_;
    my @headers = ('Accept', 'application/json');
    if ($hasJsonBody) {
        push @headers, ('Content-Type', 'application/json');
    }
    my $token = Plugins::OmniFlow::Plugin::_prefs()->get('audiomuseApiToken');
    if (defined $token) {
        $token = "$token";
        $token =~ s/^\s+|\s+$//g;
        push @headers, ('Authorization', "Bearer $token") if length $token;
    }
    return @headers;
}

sub _getTimeout {
    my ($state) = @_;
    my $timeout = int(Plugins::OmniFlow::Plugin::_prefs()->get('httpTimeoutSec') || 10);
    $timeout = 1 if $timeout < 1;
    if ($state && $state->{dryRun} && $state->{testJobId} && Plugins::OmniFlow::Plugin::_profileTestJobs()->{$state->{testJobId}}) {
        my $job = Plugins::OmniFlow::Plugin::_profileTestJobs()->{$state->{testJobId}};
        my $rem = ($job->{timeLimitSec} || 30) - tv_interval($job->{startedAt});
        $rem = 1 if $rem < 1;
        $timeout = int($rem) if $rem < $timeout;
        $timeout = 1 if $timeout < 1;
    }
    return $timeout;
}

sub _trackId {
    my ($tr) = @_;
    return '' unless $tr && blessed($tr) && $tr->can('id');
    my $id = eval { $tr->id };
    return (defined $id && length "$id") ? "$id" : '';
}

sub _computeDesiredLimit {
    my ($state, $profile, $seedRetry, $hasSmallView) = @_;
    my $baseSize = int($profile->{mixSize} || 50);
    $baseSize = 10 if $baseSize < 10;
    my $limit = $baseSize;
    if ($hasSmallView) {
        $limit = 200 if $limit < 200;
    }
    elsif ($state->{artistHighlightsMode} || ($state->{albumMode} && ($state->{albumSeedMode} || 'single') eq 'single' && ($state->{attempt} || 0) == 0)) {
        $limit = 150 if $limit < 150;
    }
    if ($seedRetry > 0 || (!$state->{albumMode} && $hasSmallView && ($state->{attempt} || 0) > 0)) {
        $limit = $baseSize * 2;
        my $minSz = $hasSmallView ? 200 : 100;
        $limit = $minSz if $limit < $minSz;
    }
    $limit = 250 if $limit > 250;
    return $limit;
}

sub _buildSimilarTracksUrl {
    my ($seedTrack, $limit, $profile) = @_;
    my $base      = _buildBaseUrl();
    my $moodSim   = (!exists $profile->{audiomuseMoodSimilarity} || $profile->{audiomuseMoodSimilarity}) ? 'true' : 'false';
    my $vocalMode = _normalizeVocalMode($profile->{audiomuseVocalMode});
    my $itemId    = _trackId($seedTrack);
    my @params;
    if (length $itemId) {
        push @params, 'item_id=' . uri_escape_utf8($itemId);
    }
    else {
        my $title  = ($seedTrack && $seedTrack->can('title'))      ? ($seedTrack->title || '')      : '';
        my $artist = ($seedTrack && $seedTrack->can('artistName')) ? ($seedTrack->artistName || '') : '';
        push @params, 'title='  . uri_escape_utf8($title);
        push @params, 'artist=' . uri_escape_utf8($artist);
    }
    push @params, 'n=' . int($limit || 50);
    # Keep eliminate_duplicates=false so OmniFlow cooldowns, version dedupe, and Album Mode voting have the full pool.
    push @params, 'eliminate_duplicates=false';
    push @params, 'mood_similarity=' . $moodSim;
    push @params, 'vocal_mode=' . uri_escape_utf8($vocalMode);
    my $server = _configuredServerId();
    push @params, 'server=' . uri_escape_utf8($server) if length $server;
    return $base . '/api/similar_tracks?' . join('&', @params);
}

sub _resolveAlchemySubtractArtists {
    my ($profile, $maxArtists) = @_;
    return () unless $profile && $profile->{audiomuseAlchemySubtractExcluded};
    my $raw = defined $profile->{excludedArtists} ? "$profile->{excludedArtists}" : '';
    $raw =~ s/^\s+|\s+$//g;
    return () unless length $raw;
    $maxArtists ||= 10;
    my @out;
    my %seen;
    for my $name (split(/[\r\n,;]+/, $raw)) {
        $name =~ s/^\s+|\s+$//g;
        next unless length $name;
        my $norm = lc($name);
        next if $seen{$norm}++;
        my $artistVal = $name;
        my $key = _titleSearchKey($name);
        if (length $key) {
            my $contrib = eval {
                my $rs = Slim::Schema->rs('Contributor')->search({ namesearch => $key }, { rows => 1 });
                $rs ? $rs->first : undef;
            };
            if ($contrib && blessed($contrib) && $contrib->can('name')) {
                my $cname = eval { $contrib->name };
                $artistVal = "$cname" if defined $cname && length "$cname";
            }
        }
        my $normVal = lc($artistVal);
        next if $normVal ne $norm && $seen{$normVal}++;
        push @out, { id => $artistVal, op => 'SUBTRACT', type => 'artist' };
        last if scalar(@out) >= $maxArtists;
    }
    return @out;
}

sub _buildRequestSpec {
    my ($state, $seedTrack, $limit, $profile) = @_;
    my $base   = _buildBaseUrl();
    my $server = _configuredServerId();
    my $engine = _normalizeEngine($profile->{audiomuseEngine});
    my $textQ  = defined $profile->{audiomuseTextQuery} ? ($profile->{audiomuseTextQuery} . '') : '';
    $textQ =~ s/^\s+|\s+$//g;
    my $spec;

    # Optional CLAP text-to-audio prompt mode (CLAP engine only; ignored for sem_grove/others).
    if (length($textQ) && $engine eq 'clap') {
        $spec = {
            method        => 'POST',
            engine        => 'clap_text',
            singleAttempt => 1,
            url           => $base . '/api/clap/search',
            body          => { query => $textQ, limit => int($limit) },
        };
    }

    my $itemId = _trackId($seedTrack);

    if (!$spec && $engine eq 'alchemy') {
        my @items;
        my @usedSeeds;
        my %seenIds;
        my $maxSeeds = $state->{albumMode} ? 8 : 3;
        my @pool = @{ $state->{seeds} || [] };
        @pool = ($seedTrack) unless @pool;
        for my $st (@pool) {
            last if scalar(@items) >= $maxSeeds;
            my $sid = _trackId($st);
            next unless length($sid) && !$seenIds{$sid}++;
            push @items, { id => $sid, op => 'ADD', type => 'song' };
            push @usedSeeds, $st;
        }
        if (@items) {
            my @subItems = _resolveAlchemySubtractArtists($profile, 10);
            push @items, @subItems if @subItems;
            my $temp = _normalizeAlchemyTemp($profile->{audiomuseAlchemyTemp});
            my $body = {
                items       => \@items,
                n           => int($limit),
                temperature => $temp,
                vocal_mode  => _normalizeVocalMode($profile->{audiomuseVocalMode}),
            };
            if (@subItems) {
                $body->{subtract_distance} = _normalizeAlchemySubtractDist($profile->{audiomuseAlchemySubtractDist});
            }
            $spec = {
                method        => 'POST',
                engine        => 'alchemy',
                singleAttempt => 1,
                usedSeeds     => \@usedSeeds,
                url           => $base . '/api/alchemy',
                body          => $body,
            };
        }
        else {
            # Fallback to /api/similar_tracks when seeds lack numeric IDs.
            $engine = 'musicnn';
        }
    }

    if (!$spec && $engine eq 'clap' && length $itemId) {
        $spec = {
            method => 'POST',
            engine => 'clap',
            url    => $base . '/api/clap/search_by_song',
            body   => {
                item_id              => $itemId,
                limit                => int($limit),
                eliminate_duplicates => _jsonBool(0),
                radius_similarity    => _jsonBool($profile->{audiomuseRadiusSimilarity} ? 1 : 0),
            },
        };
    }

    if (!$spec && $engine eq 'sem_grove' && length $itemId) {
        $spec = {
            method => 'POST',
            engine => 'sem_grove',
            url    => $base . '/api/sem_grove/search',
            body   => {
                item_id => $itemId,
                limit   => int($limit),
            },
        };
    }

    if (!$spec && $engine =~ /^hyperbolic_(similar|roots|niche)$/ && length $itemId) {
        my $hMode = $1;
        my $body = {
            item_id => $itemId,
            limit   => int($limit),
            mode    => $hMode,
        };
        if ($hMode ne 'similar') {
            $body->{radial_spread} = _normalizeRadialSpread($profile->{audiomuseRadialSpread});
        }
        $spec = {
            method => 'POST',
            engine => $engine,
            url    => $base . '/api/hyperbolic/similar',
            body   => $body,
        };
    }

    if (!$spec) {
        $spec = {
            method => 'GET',
            engine => 'musicnn',
            url    => _buildSimilarTracksUrl($seedTrack, $limit, $profile),
            body   => undef,
        };
    }

    if ($spec->{method} eq 'POST' && ref $spec->{body} eq 'HASH' && length $server) {
        $spec->{body}{server} = $server;
    }

    return $spec;
}

sub _extractResultRows {
    my ($decoded) = @_;
    return () unless defined $decoded;
    if (ref $decoded eq 'ARRAY') {
        return @$decoded;
    }
    if (ref $decoded eq 'HASH') {
        for my $key (qw(results playlist tracks items path)) {
            return @{ $decoded->{$key} } if ref $decoded->{$key} eq 'ARRAY';
        }
    }
    return ();
}

sub _candidateScoreFromRow {
    my ($row, $idx, $total) = @_;
    if (ref $row eq 'HASH') {
        if (defined $row->{similarity} && "$row->{similarity}" =~ /^-?\d+(?:\.\d+)?$/) {
            my $sim = $row->{similarity} + 0;
            my $sc = ($sim <= 1.5 && $sim >= -1.0) ? ($sim * 100) : $sim;
            $sc = 0   if $sc < 0;
            $sc = 100 if $sc > 100;
            return sprintf('%.1f', $sc) + 0;
        }
        if (defined $row->{distance} && "$row->{distance}" =~ /^-?\d+(?:\.\d+)?$/) {
            my $dist = $row->{distance} + 0;
            $dist = 0 if $dist < 0;
            my $sc = 100 / (1 + $dist);
            $sc = 0   if $sc < 0;
            $sc = 100 if $sc > 100;
            return sprintf('%.1f', $sc) + 0;
        }
    }
    $total = 1 unless $total && $total > 0;
    my $rank = 100 - int(($idx * 60) / $total);
    $rank = 20 if $rank < 20;
    return $rank;
}

my $AM_HAVE_NFD = eval { require Unicode::Normalize; 1 } ? 1 : 0;

sub _foldVerifyText {
    my ($s) = @_;
    return '' unless defined $s && length $s;
    my $out = "$s";
    $out =~ s/[\x{2018}\x{2019}\x{201B}\x{02BC}\x{2032}]/'/g;
    $out =~ s/[\x{2010}\x{2011}\x{2012}\x{2013}\x{2014}\x{2212}]/-/g;
    $out =~ s/[\x{201C}\x{201D}\x{2033}"]//g;
    if ($AM_HAVE_NFD) {
        $out = Unicode::Normalize::NFD($out);
        $out =~ s/\pM//g;
    }
    else {
        $out =~ s/[\x{00C0}-\x{00C5}]/A/g;
        $out =~ s/[\x{00E0}-\x{00E5}]/a/g;
        $out =~ s/\x{00C6}/AE/g;
        $out =~ s/\x{00E6}/ae/g;
        $out =~ s/\x{00C7}/C/g;
        $out =~ s/\x{00E7}/c/g;
        $out =~ s/[\x{00C8}-\x{00CB}]/E/g;
        $out =~ s/[\x{00E8}-\x{00EB}]/e/g;
        $out =~ s/[\x{00CC}-\x{00CF}]/I/g;
        $out =~ s/[\x{00EC}-\x{00EF}]/i/g;
        $out =~ s/[\x{00D0}\x{0110}]/D/g;
        $out =~ s/[\x{00F0}\x{0111}]/d/g;
        $out =~ s/\x{00D1}/N/g;
        $out =~ s/\x{00F1}/n/g;
        $out =~ s/[\x{00D2}-\x{00D6}\x{00D8}]/O/g;
        $out =~ s/[\x{00F2}-\x{00F6}\x{00F8}]/o/g;
        $out =~ s/\x{0152}/OE/g;
        $out =~ s/\x{0153}/oe/g;
        $out =~ s/[\x{00D9}-\x{00DC}]/U/g;
        $out =~ s/[\x{00F9}-\x{00FC}]/u/g;
        $out =~ s/\x{00DD}/Y/g;
        $out =~ s/[\x{00FD}\x{00FF}]/y/g;
        $out =~ s/\x{00DF}/ss/g;
        $out =~ s/\x{0141}/L/g;
        $out =~ s/\x{0142}/l/g;
    }
    $out =~ s/^\s+|\s+$//g;
    $out =~ s/\s+/ /g;
    return $out;
}

sub _normalizeVerifyTitle {
    my ($t) = @_;
    my $s = _foldVerifyText($t);
    return '' unless length $s;
    $s = lc($s);
    $s =~ s/'//g;
    $s =~ s/[^\p{Alnum}\s]+/ /g;
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    return $s;
}

sub _normalizeVerifyArtist {
    my ($a) = @_;
    my $s = _foldVerifyText($a);
    return '' unless length $s;
    $s = lc($s);
    $s =~ s/'//g;
    $s =~ s/[^\p{Alnum}\s]+/ /g;
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    1 while $s =~ s/^the\s+(.+)$/$1/;
    return $s;
}

sub _titlesMatchForVerify {
    my ($a, $b) = @_;
    my ($rawA, $rawB) = (defined $a ? "$a" : '', defined $b ? "$b" : '');
    $rawA =~ s/^\s+|\s+$//g;
    $rawB =~ s/^\s+|\s+$//g;
    return 1 unless length($rawA) && length($rawB);
    my $na = _normalizeVerifyTitle($rawA);
    my $nb = _normalizeVerifyTitle($rawB);
    return (lc($rawA) eq lc($rawB) ? 1 : 0) unless length($na) && length($nb);
    return 1 if $na eq $nb;
    if (Plugins::OmniFlow::Plugin->can('_normalizeSongTitle')) {
        my $sa = eval { Plugins::OmniFlow::Plugin::_normalizeSongTitle(_foldVerifyText($rawA)) } || '';
        my $sb = eval { Plugins::OmniFlow::Plugin::_normalizeSongTitle(_foldVerifyText($rawB)) } || '';
        if (length($sa) && length($sb)) {
            $sa =~ s/\s+/ /g;
            $sb =~ s/\s+/ /g;
            return 1 if $sa eq $sb;
            (my $ca = $sa) =~ s/\s+//g;
            (my $cb = $sb) =~ s/\s+//g;
            return 1 if length($ca) && $ca eq $cb;
        }
    }
    return 0;
}

sub _artistsMatchForVerify {
    my ($a, $b) = @_;
    my ($rawA, $rawB) = (defined $a ? "$a" : '', defined $b ? "$b" : '');
    $rawA =~ s/^\s+|\s+$//g;
    $rawB =~ s/^\s+|\s+$//g;
    return 1 unless length($rawA) && length($rawB);
    my $na = _normalizeVerifyArtist($rawA);
    my $nb = _normalizeVerifyArtist($rawB);
    return (lc($rawA) eq lc($rawB) ? 1 : 0) unless length($na) && length($nb);
    return 1 if $na eq $nb;
    (my $ca = $na) =~ s/\s+//g;
    (my $cb = $nb) =~ s/\s+//g;
    return 1 if length($ca) && $ca eq $cb;
    if (length($na) >= 3 && length($nb) >= 3) {
        return 1 if $na =~ /^\Q$nb\E(?:\s|$)/ || $nb =~ /^\Q$na\E(?:\s|$)/;
    }
    return 0;
}

sub _titleSearchKey {
    my ($title) = @_;
    return '' unless defined $title && length $title;
    my $clean = _foldVerifyText($title);
    return '' unless length $clean;
    if (eval { require Slim::Utils::Text; Slim::Utils::Text->can('ignoreCase') }) {
        my $ic = eval { Slim::Utils::Text::ignoreCase($clean, 1) };
        if (defined $ic && length $ic) {
            $ic =~ s/^\s+|\s+$//g;
            $ic =~ s/\s+/ /g;
            return $ic if length $ic;
        }
    }
    my $s = $clean;
    $s =~ s/'//g;
    $s =~ s/[^A-Za-z0-9]+/ /g;
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    return uc($s);
}

sub _isValidMixPayload {
    my ($decoded) = @_;
    return 0 unless defined $decoded;
    return 1 if ref $decoded eq 'ARRAY';
    if (ref $decoded eq 'HASH') {
        return 0 if defined $decoded->{error} || defined $decoded->{detail};
        for my $key (qw(results playlist tracks items path)) {
            return 1 if ref $decoded->{$key} eq 'ARRAY';
        }
    }
    return 0;
}

sub _batchFetchTracksByIds {
    my ($rowsRef) = @_;
    my %byId;
    return (\%byId, 0) unless $rowsRef && ref $rowsRef eq 'ARRAY' && @$rowsRef;
    my @ids;
    my %seen;
    for my $row (@$rowsRef) {
        next unless ref $row eq 'HASH';
        my $rawId = defined $row->{item_id} ? $row->{item_id} : $row->{id};
        next unless defined $rawId && length "$rawId";
        push @ids, "$rawId" unless $seen{"$rawId"}++;
    }
    return (\%byId, 1) unless @ids;

    my $rs = eval { Slim::Schema->rs('Track')->search({ id => { -in => \@ids } }) };
    if ($rs) {
        while (my $tr = eval { $rs->next }) {
            last unless $tr;
            next unless blessed($tr) && $tr->can('id');
            my $tid = eval { $tr->id };
            $byId{"$tid"} = $tr if defined $tid && length "$tid";
        }
        return (\%byId, 1);
    }
    return (\%byId, 0);
}

sub _resolveTrackFromRow {
    my ($row, $opts) = @_;
    $opts ||= {};
    return undef unless ref $row eq 'HASH';
    my $rawId  = defined $row->{item_id} ? $row->{item_id} : $row->{id};
    my $title  = defined $row->{title}  ? "$row->{title}"  : '';
    my $artist = defined $row->{author} ? "$row->{author}" : (defined $row->{artist} ? "$row->{artist}" : '');
    $title  =~ s/^\s+|\s+$//g;
    $artist =~ s/^\s+|\s+$//g;

    if (defined $rawId && length "$rawId") {
        my $batchMap = $opts->{batchById};
        my $tr = ($batchMap && ref $batchMap eq 'HASH' && exists $batchMap->{"$rawId"})
            ? $batchMap->{"$rawId"}
            : (($batchMap && $opts->{batchLoaded}) ? undef : eval { Slim::Schema->find('Track', "$rawId") });
        if ($tr && blessed($tr)) {
            my $candTitle  = $tr->can('title')      ? ($tr->title || '')      : '';
            my $candArtist = $tr->can('artistName') ? ($tr->artistName || '') : '';
            my $titleOk    = (!length($title)  || !length($candTitle))  ? 1 : _titlesMatchForVerify($candTitle, $title);
            my $artistOk   = (!length($artist) || !length($candArtist)) ? 1 : _artistsMatchForVerify($candArtist, $artist);
            return $tr if $titleOk && $artistOk;

            if ($opts->{driftInfo} && ref $opts->{driftInfo} eq 'HASH') {
                $opts->{driftInfo}{count}++;
                if (!$opts->{driftInfo}{sample}) {
                    $opts->{driftInfo}{sample} = sprintf('id=%s got "%s" (%s) vs expected "%s" (%s)', "$rawId", $candTitle, $candArtist, $title, $artist);
                }
            }
            else {
                Plugins::OmniFlow::Plugin::_log()->warn(sprintf(
                    'AudioMuse-AI item_id=%s resolved to "%s" (%s), expected "%s" (%s); falling back to title/artist lookup (re-sync AudioMuse-AI after a full LMS rescan).',
                    "$rawId",
                    $candTitle,
                    $candArtist,
                    $title,
                    $artist
                ));
            }
        }
    }

    # Fallback by normalized titlesearch + artist (useful after LMS rescan ID drift or Navidrome/Jellyfin sync).
    return undef unless length $title && length $artist;
    my $titleCache = $opts->{titleCache};
    my $cacheKey   = lc($title) . '||' . lc($artist);
    if ($titleCache && ref $titleCache eq 'HASH' && exists $titleCache->{$cacheKey}) {
        return $titleCache->{$cacheKey};
    }

    my @keys;
    my %seenKeys;
    my $kPrimary = _titleSearchKey($title);
    if (length $kPrimary && !$seenKeys{$kPrimary}++) {
        push @keys, $kPrimary;
    }
    if (Plugins::OmniFlow::Plugin->can('_normalizeSongTitle')) {
        my $baseTitle = eval { Plugins::OmniFlow::Plugin::_normalizeSongTitle(_foldVerifyText($title)) } || '';
        my $kBase = _titleSearchKey($baseTitle);
        if (length $kBase && !$seenKeys{$kBase}++) {
            push @keys, $kBase;
        }
    }

    for my $key (@keys) {
        my $matches = eval { Slim::Schema->rs('Track')->search({ titlesearch => $key }, { rows => 25 }) };
        next unless $matches;
        while (my $cand = eval { $matches->next }) {
            last unless $cand;
            my $ct = $cand->can('title')      ? ($cand->title || '')      : '';
            my $ca = $cand->can('artistName') ? ($cand->artistName || '') : '';
            if (_titlesMatchForVerify($ct, $title) && _artistsMatchForVerify($ca, $artist)) {
                $titleCache->{$cacheKey} = $cand if $titleCache && ref $titleCache eq 'HASH';
                return $cand;
            }
        }
    }
    $titleCache->{$cacheKey} = undef if $titleCache && ref $titleCache eq 'HASH';
    return undef;
}

sub _recordAudioMuseMixFailure {
    my ($state, $engineLabel, $singleAttempt, $errMsg, $retryDelaySec) = @_;
    Plugins::OmniFlow::Plugin::_log()->error($errMsg);
    $state->{consecutiveMixErrors} = ($state->{consecutiveMixErrors} || 0) + 1;
    if ($state->{consecutiveMixErrors} >= 3) {
        Plugins::OmniFlow::Plugin::_log()->warn(sprintf(
            'Aborting remaining mix attempts after %d consecutive AudioMuse-AI error(s).',
            $state->{consecutiveMixErrors}
        ));
        Plugins::OmniFlow::Plugin::_finalizeSelection($state);
        return;
    }
    if ($singleAttempt) {
        $state->{amSingleTransientRetries} = ($state->{amSingleTransientRetries} || 0) + 1;
        if ($state->{amSingleTransientRetries} <= 2) {
            $state->{attempt}-- if ($state->{attempt} || 0) > 0 && ($state->{attempt} || 0) >= ($state->{maxRetries} || 1);
        }
        else {
            $state->{attempt} = $state->{maxRetries};
        }
    }
    if (
        $retryDelaySec && $retryDelaySec > 0
        && !$state->{dryRun}
        && Plugins::OmniFlow::Plugin->can('_registerStateTimer')
        && Slim::Utils::Timers->can('setTimer')
    ) {
        my $delay = $retryDelaySec;
        $delay = 5 if $delay > 5;
        my $retrySub;
        my $weakSub;
        $retrySub = sub {
            Plugins::OmniFlow::Plugin::_unregisterStateTimer($state, $state, $weakSub)
                if $weakSub && Plugins::OmniFlow::Plugin->can('_unregisterStateTimer');
            Plugins::OmniFlow::Plugin::_runGuarded($state, 'AudioMuse-AI 429 retry', sub {
                return if !$state || $state->{finalized};
                Plugins::OmniFlow::Plugin::_fetchNextMixBatch($state);
            });
        };
        $weakSub = $retrySub;
        weaken($weakSub);
        Plugins::OmniFlow::Plugin::_registerStateTimer($state, $state, $retrySub);
        Slim::Utils::Timers::setTimer($state, time() + $delay, $retrySub);
        return;
    }
    Plugins::OmniFlow::Plugin::_fetchNextMixBatch($state);
}

sub _handleAudioMuseResponse {
    my ($state, $seedTrack, $body, $engineLabel, $singleAttempt) = @_;
    my $decoded = _decodeJson($body);
    if (!_isValidMixPayload($decoded)) {
        _recordAudioMuseMixFailure(
            $state,
            $engineLabel,
            $singleAttempt,
            sprintf('AudioMuse-AI (%s) returned invalid or unexpected response payload.', ($engineLabel || 'musicnn'))
        );
        return;
    }

    $state->{consecutiveMixErrors} = 0;
    $state->{am404Count} = 0;
    $state->{amEverSucceeded} = 1;
    if ($singleAttempt) {
        $state->{attempt} = $state->{maxRetries};
    }

    my $st = $state->{skipStats};
    my @rows = _extractResultRows($decoded);
    $st->{lines} += scalar(@rows);
    Plugins::OmniFlow::Plugin::_log()->info(sprintf(
        'AudioMuse-AI (%s) returned %d candidate track(s).',
        ($engineLabel || 'musicnn'),
        scalar(@rows)
    ));

    my ($batchById, $batchLoaded) = _batchFetchTracksByIds(\@rows);
    my %titleCache;
    my %driftInfo = (count => 0, sample => '');
    my $resolveOpts = {
        batchById   => $batchById,
        batchLoaded => $batchLoaded,
        titleCache  => \%titleCache,
        driftInfo   => \%driftInfo,
    };

    my @resolved;
    my %inResponse;
    my $total = scalar(@rows) || 1;
    my $idx   = 0;
    for my $row (@rows) {
        if (ref $row ne 'HASH' || $row->{is_seed}) {
            $idx++;
            next;
        }
        my $track = _resolveTrackFromRow($row, $resolveOpts);
        if (!$track) {
            $st->{notInDb}++;
            $idx++;
            next;
        }
        my $url = ($track->can('url') && defined $track->url) ? $track->url : '';
        if (!length $url) {
            $st->{notInDb}++;
            $idx++;
            next;
        }
        if ($state->{albumMode} || $state->{artistHighlightsMode}) {
            if (($state->{seedUrlSet} && $state->{seedUrlSet}->{$url}) || $inResponse{$url}++) {
                $st->{dups}++;
                $idx++;
                next;
            }
        }
        else {
            if ($state->{seenUrls}->{$url}) {
                $st->{dups}++;
                $idx++;
                next;
            }
            $state->{seenUrls}->{$url} = 1;
        }
        my $lmsPath = Plugins::OmniFlow::Plugin::_urlToFilePath($url);
        my $score   = _candidateScoreFromRow($row, $idx, $total);
        push @resolved, {
            track   => $track,
            url     => $url,
            lmsPath => $lmsPath,
            score   => $score,
        };
        $idx++;
    }

    if ($driftInfo{count} > 0) {
        Plugins::OmniFlow::Plugin::_log()->warn(sprintf(
            'AudioMuse-AI item_id mismatch on %d track(s) (%s); fell back to title/artist lookup. Re-sync AudioMuse-AI after a full LMS rescan.',
            $driftInfo{count},
            $driftInfo{sample}
        ));
    }

    Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($state, $seedTrack, \@resolved, 'AudioMuse-AI');
}

sub _fetchAudioMuseMix {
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
    my $seedUrl   = ($seedTrack && $seedTrack->can('url')) ? ($seedTrack->url || '') : '';
    my $seedRetry = $state->{triedSeeds}->{$seedUrl} || 0;
    $state->{triedSeeds}->{$seedUrl} = $seedRetry + 1;

    my $viewSize     = $state->{libraryViewSize} || 0;
    my $hasSmallView = length($state->{libraryId} || '') && $viewSize > 0 && $viewSize <= 500;
    my $limit        = _computeDesiredLimit($state, $profile, $seedRetry, $hasSmallView);
    my $spec         = _buildRequestSpec($state, $seedTrack, $limit, $profile);
    my $timeout      = _getTimeout($state);
    my $singleAttempt = $spec->{singleAttempt} ? 1 : 0;

    $state->{attempt}++;

    Plugins::OmniFlow::Plugin::_log()->info(sprintf(
        'Attempt %d/%d requesting AudioMuse-AI (%s) for seed "%s" (limit=%d): %s',
        $state->{attempt},
        $state->{maxRetries},
        $spec->{engine},
        (($seedTrack && $seedTrack->can('title')) ? ($seedTrack->title || $seedUrl) : $seedUrl),
        $limit,
        $spec->{url}
    ));

    my $http = Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $response = shift;
            Plugins::OmniFlow::Plugin::_runGuarded($state, 'AudioMuse-AI HTTP response', sub {
                if ($spec->{usedSeeds} && ref $spec->{usedSeeds} eq 'ARRAY' && @{$spec->{usedSeeds}}) {
                    $state->{lastMixSeedTracks} = $spec->{usedSeeds};
                }
                else {
                    delete $state->{lastMixSeedTracks};
                }
                _handleAudioMuseResponse($state, $seedTrack, ($response ? $response->content : ''), $spec->{engine}, $singleAttempt);
            });
        },
        sub {
            my ($httpObj, $error, $response) = @_;
            Plugins::OmniFlow::Plugin::_runGuarded($state, 'AudioMuse-AI HTTP error handler', sub {
                my $errText = defined $error ? "$error" : 'unknown error';
                if ($errText =~ /\b(401|403)\b/) {
                    Plugins::OmniFlow::Plugin::_log()->error("AudioMuse-AI authentication failed ($errText). Check your API token in General Settings.");
                    Plugins::OmniFlow::Plugin::_finalizeSelection($state);
                    return;
                }
                if ($errText =~ /\b(400|422)\b/) {
                    Plugins::OmniFlow::Plugin::_log()->error("AudioMuse-AI rejected request ($spec->{engine}): $errText");
                    $state->{attempt} = $state->{maxRetries};
                    Plugins::OmniFlow::Plugin::_finalizeSelection($state);
                    return;
                }
                if ($errText =~ /\b404\b/) {
                    if ($singleAttempt) {
                        Plugins::OmniFlow::Plugin::_log()->warn("AudioMuse-AI endpoint unavailable or seed not analyzed ($spec->{engine}): $errText");
                        $state->{attempt} = $state->{maxRetries};
                        Plugins::OmniFlow::Plugin::_finalizeSelection($state);
                        return;
                    }
                    $state->{am404Count} = ($state->{am404Count} || 0) + 1;
                    if ($spec->{engine} ne 'musicnn' && $state->{am404Count} == 1) {
                        Plugins::OmniFlow::Plugin::_log()->warn("AudioMuse-AI returned 404 ($spec->{engine}): seed not analyzed, or your AudioMuse-AI server version may not support this engine ($errText).");
                    }
                    else {
                        Plugins::OmniFlow::Plugin::_log()->info("AudioMuse-AI seed not analyzed or endpoint unavailable ($spec->{engine}): $errText");
                    }
                    if ($state->{am404Count} >= 3 && !$state->{amEverSucceeded}) {
                        Plugins::OmniFlow::Plugin::_log()->warn("Stopping AudioMuse-AI attempts after $state->{am404Count} consecutive 404 responses ($spec->{engine}).");
                        $state->{attempt} = $state->{maxRetries};
                        Plugins::OmniFlow::Plugin::_finalizeSelection($state);
                        return;
                    }
                    Plugins::OmniFlow::Plugin::_fetchNextMixBatch($state);
                    return;
                }
                my $retryDelay = 0;
                if ($errText =~ /\b429\b/) {
                    my $ra;
                    if ($response && blessed($response) && $response->can('header')) {
                        $ra = eval { $response->header('Retry-After') };
                    }
                    elsif ($httpObj && blessed($httpObj) && $httpObj->can('response') && $httpObj->response && $httpObj->response->can('header')) {
                        $ra = eval { $httpObj->response->header('Retry-After') };
                    }
                    if (defined $ra && "$ra" =~ /^\s*(\d+(?:\.\d+)?)\s*$/) {
                        $retryDelay = $1 + 0;
                    }
                    elsif (defined $ra && eval { require HTTP::Date; 1 }) {
                        my $ts = eval { HTTP::Date::str2time("$ra") };
                        $retryDelay = ($ts - time()) if defined $ts && $ts > time();
                    }
                    $retryDelay = 1.5 if !$retryDelay || $retryDelay <= 0;
                    $retryDelay = 1   if $retryDelay < 1;
                }
                _recordAudioMuseMixFailure(
                    $state,
                    $spec->{engine},
                    $singleAttempt,
                    ($errText =~ /\b429\b/ ? "AudioMuse-AI rate limited ($spec->{engine}): $errText" : "AudioMuse-AI request failed ($spec->{engine}): $errText"),
                    $retryDelay
                );
            });
        },
        {
            timeout => $timeout,
        }
    );

    if ($spec->{method} eq 'POST') {
        my $payload = _encodeJson($spec->{body});
        my @headers = _buildHeaders(1);
        $http->post($spec->{url}, @headers, $payload);
    }
    else {
        my @headers = _buildHeaders(0);
        $http->get($spec->{url}, @headers);
    }
}

my %AM_SIM_ARTIST_CACHE;
my $AM_SIM_POS_TTL = 3600;
my $AM_SIM_NEG_TTL = 300;

sub _clearSimilarArtistsCache { %AM_SIM_ARTIST_CACHE = (); }

sub _similarArtistsCacheKey {
    my ($base, $artistName, $artistId, $limit, $server) = @_;
    return join('|', $base || '', lc($artistName || ''), (defined $artistId ? "$artistId" : ''), int($limit || 25), $server || '');
}

sub _getCachedAudioMuseSimilarArtists {
    my ($artistName, $limit, $artistId) = @_;
    $limit = int($limit || 25);
    $limit = 1  if $limit < 1;
    $limit = 50 if $limit > 50;
    my $base   = _buildBaseUrl();
    my $server = _configuredServerId();
    my $cacheKey = _similarArtistsCacheKey($base, $artistName, $artistId, $limit, $server);
    my $now = time();
    if (my $cached = $AM_SIM_ARTIST_CACHE{$cacheKey}) {
        if (($cached->{expiresAt} || 0) > $now && ref $cached->{rows} eq 'ARRAY') {
            return $cached->{rows};
        }
        delete $AM_SIM_ARTIST_CACHE{$cacheKey};
    }
    return undef;
}

sub _fetchAudioMuseSimilarArtists {
    my ($artistName, $limit, $cb, $artistId, $opts) = @_;
    return $cb->([]) unless $cb;
    my $base = _buildBaseUrl();
    $limit = int($limit || 25);
    $limit = 1  if $limit < 1;
    $limit = 50 if $limit > 50;
    my @params;
    if (defined $artistId && length "$artistId") {
        push @params, 'artist_id=' . uri_escape_utf8("$artistId");
    }
    elsif (defined $artistName && length "$artistName") {
        push @params, 'artist=' . uri_escape_utf8("$artistName");
    }
    else {
        return $cb->([]);
    }
    push @params, 'n=' . $limit;
    my $server = _configuredServerId();
    push @params, 'server=' . uri_escape_utf8($server) if length $server;

    my $cacheKey = _similarArtistsCacheKey($base, $artistName, $artistId, $limit, $server);
    my $cachedRows = _getCachedAudioMuseSimilarArtists($artistName, $limit, $artistId);
    if (defined $cachedRows) {
        $cb->($cachedRows);
        return;
    }
    if ($opts && ref $opts eq 'HASH' && $opts->{cacheOnly}) {
        $cb->([]);
        return;
    }

    my $url = $base . '/api/similar_artists?' . join('&', @params);
    my $timeout = int(Plugins::OmniFlow::Plugin::_prefs()->get('httpTimeoutSec') || 10);
    my $http = Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $resp = shift;
            my $decoded = _decodeJson($resp ? $resp->content : '');
            my @out;
            if (ref $decoded eq 'ARRAY') {
                for my $row (@$decoded) {
                    next unless ref $row eq 'HASH' && defined $row->{artist} && length "$row->{artist}";
                    push @out, {
                        name       => "$row->{artist}",
                        artist_id  => (defined $row->{artist_id} ? "$row->{artist_id}" : ''),
                        divergence => (defined $row->{divergence} ? ($row->{divergence} + 0) : undef),
                    };
                }
            }
            if (scalar keys %AM_SIM_ARTIST_CACHE >= 500) {
                %AM_SIM_ARTIST_CACHE = ();
            }
            $AM_SIM_ARTIST_CACHE{$cacheKey} = {
                rows      => \@out,
                expiresAt => time() + (@out ? $AM_SIM_POS_TTL : $AM_SIM_NEG_TTL),
            };
            $cb->(\@out);
        },
        sub {
            my ($h, $err) = @_;
            Plugins::OmniFlow::Plugin::_log()->debug('AudioMuse-AI similar_artists failed: ' . ($err || 'unknown'));
            if (scalar keys %AM_SIM_ARTIST_CACHE >= 500) {
                %AM_SIM_ARTIST_CACHE = ();
            }
            $AM_SIM_ARTIST_CACHE{$cacheKey} = {
                rows      => [],
                expiresAt => time() + $AM_SIM_NEG_TTL,
            };
            $cb->([]);
        },
        { timeout => ($timeout > 0 ? $timeout : 10) }
    );
    $http->get($url, _buildHeaders(0));
}

sub _testAudioMuseConnection {
    my ($cb) = @_;
    return unless $cb;
    my $base   = _buildBaseUrl();
    my $server = _configuredServerId();
    my $url    = $base . '/api/models';
    $url .= '?server=' . uri_escape_utf8($server) if length $server;
    my $timeout = int(Plugins::OmniFlow::Plugin::_prefs()->get('httpTimeoutSec') || 10);
    $timeout = 5 if $timeout < 5;
    my $http = Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $resp = shift;
            my $decoded = _decodeJson($resp ? $resp->content : '');
            if (ref $decoded eq 'HASH' && ref $decoded->{models} eq 'HASH') {
                my %summary;
                for my $k (qw(musicnn clap lyrics neural-fingerprint)) {
                    my $m = $decoded->{models}{$k};
                    next unless ref $m eq 'HASH';
                    my $loc = ref $m->{local} eq 'HASH' ? $m->{local} : {};
                    $summary{$k} = {
                        enabled    => $m->{enabled} ? 1 : 0,
                        percentage => (defined $loc->{percentage} ? ($loc->{percentage} + 0) : undef),
                        count      => (defined $loc->{count} ? int($loc->{count}) : undef),
                    };
                }
                $cb->({
                    ok        => 1,
                    url       => $base,
                    server_id => ($decoded->{server_id} // ''),
                    models    => \%summary,
                });
                return;
            }
            $cb->({
                ok      => 0,
                url     => $base,
                error   => 'invalid_response',
                message => 'Unexpected /api/models response (invalid JSON or missing models object)',
            });
        },
        sub {
            my ($h, $err) = @_;
            my $errText = defined $err ? "$err" : 'Connection failed';
            if ($errText =~ /\b(401|403)\b/) {
                $cb->({ ok => 0, url => $base, error => 'auth_failed', message => $errText });
                return;
            }
            if ($errText !~ /\b(404|405)\b/) {
                my $code = ($errText =~ /\b(400|422)\b/) ? 'bad_request' : 'unreachable';
                $cb->({ ok => 0, url => $base, error => $code, message => $errText });
                return;
            }
            # Fallback to /api/version only when /api/models endpoint is absent (404/405).
            my $vHttp = Slim::Networking::SimpleAsyncHTTP->new(
                sub {
                    my $vResp = shift;
                    my $vd = _decodeJson($vResp ? $vResp->content : '');
                    if (ref $vd eq 'HASH' && defined $vd->{app_version} && length "$vd->{app_version}") {
                        $cb->({
                            ok      => 1,
                            url     => $base,
                            version => "$vd->{app_version}",
                            models  => {},
                        });
                        return;
                    }
                    $cb->({
                        ok      => 0,
                        url     => $base,
                        error   => 'invalid_response',
                        message => 'Unexpected /api/version response (invalid JSON or missing app_version)',
                    });
                },
                sub {
                    my ($vh, $vErr) = @_;
                    my $ve = defined $vErr ? "$vErr" : $errText;
                    my $code = ($ve =~ /\b(401|403)\b/) ? 'auth_failed' : 'unreachable';
                    $cb->({ ok => 0, url => $base, error => $code, message => $ve });
                },
                { timeout => $timeout }
            );
            $vHttp->get($base . '/api/version', _buildHeaders(0));
        },
        { timeout => $timeout }
    );
    $http->get($url, _buildHeaders(0));
}

sub _handleWebAudioMuseTest {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    if (Plugins::OmniFlow::Plugin::_isNonPostHttpRequest($httpClient, $response)) {
        return Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, { ok => 0, error => 'method_not_allowed' }, 405);
    }
    _testAudioMuseConnection(sub {
        my ($res) = @_;
        my $code = ($res && $res->{ok}) ? 200 : (($res && ($res->{error} || '') eq 'auth_failed') ? 401 : 502);
        Plugins::OmniFlow::Plugin::_sendJsonResponse($client, $params, $callback, $httpClient, $response, $res || { ok => 0, error => 'unreachable' }, $code);
    });
    return undef;
}

1;
