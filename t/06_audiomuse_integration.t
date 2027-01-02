#!/usr/bin/env perl
use strict;
use warnings;
use File::Basename qw(dirname);
use Cwd qw(abs_path);
use lib abs_path(dirname(__FILE__) . '/lib');
use OmniFlow::TestMocks;

my $tests = 0;
my $failures = 0;

sub ok {
    my ($cond, $name) = @_;
    $tests++;
    if ($cond) {
        print "ok $tests - $name\n";
    }
    else {
        $failures++;
        print "not ok $tests - $name\n";
    }
}

sub is {
    my ($got, $exp, $name) = @_;
    my $match = (!defined $got && !defined $exp) || (defined $got && defined $exp && "$got" eq "$exp");
    ok($match, $name);
    if (!$match) {
        my $g = defined $got ? "'$got'" : 'undef';
        my $e = defined $exp ? "'$exp'" : 'undef';
        print "#   got: $g\n#   expected: $e\n";
    }
}

package AMTest::Track;
sub new {
    my ($class, %args) = @_;
    return bless \%args, $class;
}
sub id { return $_[0]->{id}; }
sub url { return $_[0]->{url}; }
sub title { return $_[0]->{title}; }
sub artistName { return $_[0]->{artistName}; }
sub albumname { return $_[0]->{albumname}; }

package AMTest::Resp;
sub new {
    my ($class, $content, $headers) = @_;
    return bless { content => $content, headers => ($headers || {}) }, $class;
}
sub content { return $_[0]->{content}; }
sub header { my ($self, $name) = @_; return ($self->{headers} || {})->{$name}; }

package main;

my $am = 'Plugins::OmniFlow::MixSource::AudioMuse';
my $prefs = Plugins::OmniFlow::Plugin::_prefs();

# Reset defaults
$prefs->set('audiomuseHost', '127.0.0.1');
$prefs->set('audiomusePort', 8000);
$prefs->set('audiomuseUseHttps', 0);
$prefs->set('audiomuseApiToken', '');
$prefs->set('audiomuseServer', '');
$prefs->set('httpTimeoutSec', 10);

# Normalization helpers
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeEngine('CLAP'), 'clap', 'normalizeEngine lowercases valid engine');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeEngine('hyperbolic_niche'), 'hyperbolic_niche', 'normalizeEngine preserves hyperbolic_niche');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeEngine('bogus'), 'musicnn', 'normalizeEngine defaults invalid to musicnn');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeVocalMode('instrumental_only'), 'instrumental_only', 'normalizeVocalMode keeps instrumental_only');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeVocalMode('vocals_only'), 'vocals_only', 'normalizeVocalMode keeps vocals_only');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeVocalMode('invalid'), 'mixed', 'normalizeVocalMode defaults invalid to mixed');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeRadialSpread(0.01), 0.05, 'normalizeRadialSpread clamps low to 0.05');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeRadialSpread(2.0), 0.95, 'normalizeRadialSpread clamps high to 0.95');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeRadialSpread(0.45), 0.45, 'normalizeRadialSpread keeps in-range value');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeRadialSpread(undef), 0.35, 'normalizeRadialSpread defaults undef to 0.35');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeAlchemyTemp('1,4'), 1.4, 'normalizeAlchemyTemp accepts comma decimal');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeAlchemyTemp(0.01), 0.1, 'normalizeAlchemyTemp clamps low to 0.1');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeAlchemyTemp(5.0), 2.0, 'normalizeAlchemyTemp clamps high to 2.0');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeAlchemyTemp(undef), 1.0, 'normalizeAlchemyTemp defaults invalid to 1.0');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeAlchemySubtractDist('0,35'), 0.35, 'normalizeAlchemySubtractDist accepts comma decimal');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeAlchemySubtractDist(0.01), 0.05, 'normalizeAlchemySubtractDist clamps low to 0.05');
is(Plugins::OmniFlow::MixSource::AudioMuse::_normalizeAlchemySubtractDist(2.5), 1.0, 'normalizeAlchemySubtractDist clamps high to 1.0');

# MixSource normalization in Plugin.pm
is(Plugins::OmniFlow::Plugin::_normalizeMixSource('audiomuse'), 'audiomuse', 'Plugin::_normalizeMixSource accepts audiomuse');
is(Plugins::OmniFlow::Plugin::_normalizeMixSource('bliss'), 'bliss', 'Plugin::_normalizeMixSource accepts bliss');
is(Plugins::OmniFlow::Plugin::_normalizeMixSource('other'), 'musicip', 'Plugin::_normalizeMixSource defaults to musicip');
is(Plugins::OmniFlow::Plugin::_mixSourceLabel('audiomuse'), 'AudioMuse-AI', 'Plugin::_mixSourceLabel returns AudioMuse-AI');

# Base URL and Authorization header handling
is(Plugins::OmniFlow::MixSource::AudioMuse::_buildBaseUrl(), 'http://127.0.0.1:8000', 'buildBaseUrl builds HTTP base URL');
$prefs->set('audiomuseHost', 'https://am.local:9443/');
is(Plugins::OmniFlow::MixSource::AudioMuse::_buildBaseUrl(), 'https://am.local:9443', 'buildBaseUrl preserves explicit scheme/port and strips trailing slash');
$prefs->set('audiomuseHost', 'am.example.org');
$prefs->set('audiomusePort', 8443);
$prefs->set('audiomuseUseHttps', 1);
is(Plugins::OmniFlow::MixSource::AudioMuse::_buildBaseUrl(), 'https://am.example.org:8443', 'buildBaseUrl respects audiomuseUseHttps');
$prefs->set('audiomuseHost', '127.0.0.1');
$prefs->set('audiomusePort', 8000);
$prefs->set('audiomuseUseHttps', 0);

my @hdrsNoTok = Plugins::OmniFlow::MixSource::AudioMuse::_buildHeaders(0);
ok(!(grep { $_ eq 'Authorization' } @hdrsNoTok), 'buildHeaders omits Authorization when token empty');
$prefs->set('audiomuseApiToken', 'secret-token-xyz');
my %hdrsTok = Plugins::OmniFlow::MixSource::AudioMuse::_buildHeaders(1);
is($hdrsTok{Authorization}, 'Bearer secret-token-xyz', 'buildHeaders sets Bearer Authorization when token present');
is($hdrsTok{'Content-Type'}, 'application/json', 'buildHeaders sets JSON Content-Type when requested');
$prefs->set('audiomuseApiToken', '');

# Seed URL building for MusiCNN GET /api/similar_tracks
my $seed = AMTest::Track->new(id => 42, url => 'file:///music/a.flac', title => 'Seed Song', artistName => 'Seed Artist', albumname => 'Seed Album');
my $seedNoId = AMTest::Track->new(url => 'file:///music/b.flac', title => 'No ID', artistName => 'Artist B', albumname => 'Album B');
my $url1 = Plugins::OmniFlow::MixSource::AudioMuse::_buildSimilarTracksUrl($seed, 30, {
    audiomuseMoodSimilarity => 1,
    audiomuseVocalMode      => 'instrumental_only',
});
ok($url1 =~ m{/api/similar_tracks\?}, 'similar_tracks URL targets /api/similar_tracks');
ok($url1 =~ /item_id=42/, 'similar_tracks URL includes item_id=42');
ok($url1 =~ /eliminate_duplicates=false/, 'similar_tracks URL forces eliminate_duplicates=false');
ok($url1 =~ /mood_similarity=true/, 'similar_tracks URL includes mood_similarity=true');
ok($url1 =~ /vocal_mode=instrumental_only/, 'similar_tracks URL includes vocal_mode');
ok($url1 =~ /n=30/, 'similar_tracks URL includes n=30');
my $urlNoId = Plugins::OmniFlow::MixSource::AudioMuse::_buildSimilarTracksUrl($seedNoId, 25, {});
ok($urlNoId =~ /title=No%20ID/ && $urlNoId =~ /artist=Artist%20B/, 'similar_tracks URL falls back to title+artist when id missing');

# Request specs for all 7 engines + CLAP text query
my $specM = Plugins::OmniFlow::MixSource::AudioMuse::_buildRequestSpec({ seeds => [$seed] }, $seed, 30, { audiomuseEngine => 'musicnn', mixSize => 30 });
is($specM->{method}, 'GET', 'musicnn uses GET');
ok($specM->{url} =~ m{/api/similar_tracks}, 'musicnn hits /api/similar_tracks');

my $specC = Plugins::OmniFlow::MixSource::AudioMuse::_buildRequestSpec({ seeds => [$seed] }, $seed, 20, { audiomuseEngine => 'clap', audiomuseRadiusSimilarity => 1, mixSize => 20 });
is($specC->{method}, 'POST', 'clap song search uses POST');
ok($specC->{url} =~ m{/api/clap/search_by_song$}, 'clap song search hits /api/clap/search_by_song');
is($specC->{body}{item_id}, '42', 'clap song body includes item_id 42');
ok($specC->{body}{radius_similarity}, 'clap song body includes radius_similarity truthy');

my $specCT = Plugins::OmniFlow::MixSource::AudioMuse::_buildRequestSpec({ seeds => [$seed] }, $seed, 20, { audiomuseEngine => 'clap', audiomuseTextQuery => 'warm late night jazz', mixSize => 20 });
is($specCT->{method}, 'POST', 'clap text search uses POST');
ok($specCT->{url} =~ m{/api/clap/search$}, 'clap text search hits /api/clap/search');
is($specCT->{engine}, 'clap_text', 'clap text search sets engine clap_text');
ok($specCT->{singleAttempt}, 'clap_text sets singleAttempt');
is($specCT->{body}{query}, 'warm late night jazz', 'clap text body includes query');

my $specSG = Plugins::OmniFlow::MixSource::AudioMuse::_buildRequestSpec({ seeds => [$seed] }, $seed, 20, { audiomuseEngine => 'sem_grove', audiomuseTextQuery => 'leftover clap query', mixSize => 20 });
ok($specSG->{url} =~ m{/api/sem_grove/search$}, 'sem_grove hits /api/sem_grove/search even when leftover audiomuseTextQuery set');
is($specSG->{engine}, 'sem_grove', 'sem_grove keeps engine sem_grove when leftover audiomuseTextQuery set');

for my $mode (qw(similar roots niche)) {
    my $specH = Plugins::OmniFlow::MixSource::AudioMuse::_buildRequestSpec({ seeds => [$seed] }, $seed, 20, { audiomuseEngine => "hyperbolic_$mode", audiomuseRadialSpread => 0.6, mixSize => 20 });
    ok($specH->{url} =~ m{/api/hyperbolic/similar$}, "hyperbolic_$mode hits /api/hyperbolic/similar");
    is($specH->{body}{mode}, $mode, "hyperbolic_$mode passes mode");
    if ($mode eq 'similar') {
        ok(!exists $specH->{body}{radial_spread}, 'hyperbolic_similar omits radial_spread');
    }
    else {
        is($specH->{body}{radial_spread}, 0.6, "hyperbolic_$mode passes radial_spread");
    }
}

my $seed2 = AMTest::Track->new(id => 43, url => 'file:///music/c.flac', title => 'Seed 2', artistName => 'A2', albumname => 'Alb2');
my $specA = Plugins::OmniFlow::MixSource::AudioMuse::_buildRequestSpec({ seeds => [$seed, $seed2] }, $seed, 25, { audiomuseEngine => 'alchemy', audiomuseVocalMode => 'vocals_only', audiomuseAlchemyTemp => 1.35, mixSize => 25 });
ok($specA->{url} =~ m{/api/alchemy$}, 'alchemy hits /api/alchemy');
is($specA->{engine}, 'alchemy', 'alchemy sets engine alchemy');
ok($specA->{singleAttempt}, 'alchemy sets singleAttempt');
is(scalar @{$specA->{body}{items}}, 2, 'alchemy blends multiple seeds');
is($specA->{body}{items}[0]{op}, 'ADD', 'alchemy item op is ADD');
is($specA->{body}{vocal_mode}, 'vocals_only', 'alchemy passes vocal_mode');
is($specA->{body}{temperature}, 1.35, 'alchemy passes explicit audiomuseAlchemyTemp');
ok(!exists $specA->{body}{subtract_distance}, 'alchemy omits subtract_distance when no SUBTRACT items added');

my $specASub = Plugins::OmniFlow::MixSource::AudioMuse::_buildRequestSpec(
    { seeds => [$seed] },
    $seed,
    25,
    {
        audiomuseEngine                  => 'alchemy',
        audiomuseAlchemyTemp             => 0.75,
        audiomuseAlchemySubtractExcluded => 1,
        audiomuseAlchemySubtractDist     => 0.30,
        excludedArtists                  => "Coldplay, Nickelback
Coldplay",
        mixSize                          => 25,
    }
);
is(scalar @{$specASub->{body}{items}}, 3, 'alchemy adds deduplicated SUBTRACT artist items from excludedArtists');
is($specASub->{body}{items}[1]{op}, 'SUBTRACT', 'alchemy excluded artist op is SUBTRACT');
is($specASub->{body}{items}[1]{type}, 'artist', 'alchemy excluded artist type is artist');
is($specASub->{body}{items}[1]{id}, 'Coldplay', 'alchemy excluded artist id falls back to artist name when Contributor missing');
is($specASub->{body}{subtract_distance}, 0.3, 'alchemy passes subtract_distance when SUBTRACT items present');

{
    package AMTest::Contrib;
    sub new { my ($c, %a) = @_; return bless \%a, $c; }
    sub id   { return $_[0]->{id}; }
    sub name { return $_[0]->{name}; }
    package AMTest::ContribRS;
    sub new    { my ($c, $row) = @_; return bless { row => $row }, $c; }
    sub search { return $_[0]; }
    sub first  { return $_[0]->{row}; }
    package main;
    no warnings 'redefine';
    my $fakeContrib = AMTest::Contrib->new(id => 9999, name => "Bj\x{00F6}rk");
    local *Slim::Schema::rs = sub {
        my ($cls, $type) = @_;
        return AMTest::ContribRS->new($fakeContrib) if $type eq 'Contributor';
        return bless { type => $type, tracks => [] }, 'AMTest::RS';
    };
    my $specASubCanon = Plugins::OmniFlow::MixSource::AudioMuse::_buildRequestSpec(
        { seeds => [$seed] },
        $seed,
        25,
        {
            audiomuseEngine                  => 'alchemy',
            audiomuseAlchemySubtractExcluded => 1,
            excludedArtists                  => "bjork, Bj\x{00F6}rk",
            mixSize                          => 25,
        }
    );
    is(scalar @{$specASubCanon->{body}{items}}, 2, 'alchemy SUBTRACT deduplicates alias resolving to same canonical Contributor->name');
    is($specASubCanon->{body}{items}[1]{id}, "Bj\x{00F6}rk", 'alchemy SUBTRACT sends canonical Contributor->name instead of numeric LMS ID');
}

# Parsing root array vs wrapped results + distance/similarity scoring
my @rowsArr = Plugins::OmniFlow::MixSource::AudioMuse::_extractResultRows([{ item_id => 1, distance => 0.2 }]);
is(scalar @rowsArr, 1, 'extractResultRows handles root array');
my @rowsWrap = Plugins::OmniFlow::MixSource::AudioMuse::_extractResultRows({ count => 1, results => [{ item_id => 2, similarity => 0.9 }] });
is(scalar @rowsWrap, 1, 'extractResultRows handles wrapped { results } object');

my $simScore = Plugins::OmniFlow::MixSource::AudioMuse::_candidateScoreFromRow({ similarity => 0.8 }, 0, 5);
is($simScore, 80, 'candidateScoreFromRow scales similarity 0.8 to 80');
my $distClose = Plugins::OmniFlow::MixSource::AudioMuse::_candidateScoreFromRow({ distance => 0.1 }, 0, 5);
my $distFar   = Plugins::OmniFlow::MixSource::AudioMuse::_candidateScoreFromRow({ distance => 0.8 }, 1, 5);
ok($distClose > $distFar, 'candidateScoreFromRow scores smaller distance higher');

# Track resolution via ID (verified against title+artist) and exact titlesearch fallback
my $cand1 = AMTest::Track->new(id => 101, url => 'file:///music/101.flac', title => 'Hit One', artistName => 'Artist One', albumname => 'Album One');
my $cand2 = AMTest::Track->new(id => 102, url => 'file:///music/102.flac', title => 'Fallback Song', artistName => 'Author Two', albumname => 'Album Two');
my $cand3 = AMTest::Track->new(id => 103, url => 'file:///music/103.flac', title => "Don't Stop", artistName => "C\x{00E9}line Dion", albumname => 'Album Three');
my %trackById = (101 => $cand1);
my @allTracks = ($cand1, $cand2, $cand3);
my @searchConds;

no warnings 'redefine';
local *Slim::Schema::find = sub {
    my ($cls, $type, $id) = @_;
    return $type eq 'Track' ? $trackById{$id} : undef;
};
local *Slim::Schema::rs = sub {
    my ($cls, $type) = @_;
    return bless { type => $type, tracks => \@allTracks }, 'AMTest::RS';
};
{
    package AMTest::RS;
    sub search {
        my ($self, $cond) = @_;
        push @searchConds, $cond;
        my @m;
        if ($cond && ref $cond eq 'HASH' && ref $cond->{id} eq 'HASH' && ref $cond->{id}{-in} eq 'ARRAY') {
            my %want;
            $want{"$_"} = 1 for @{$cond->{id}{-in}};
            @m = grep { $want{"" . $_->id} } grep { $_->id && $trackById{$_->id} } @{$self->{tracks}};
        }
        elsif ($cond && ref $cond eq 'HASH' && exists $cond->{titlesearch}) {
            my $want = ref $cond->{titlesearch} eq 'HASH' ? '' : "$cond->{titlesearch}";
            my $key = Plugins::OmniFlow::MixSource::AudioMuse::_titleSearchKey($want);
            for my $t (@{$self->{tracks}}) {
                my $tk = Plugins::OmniFlow::MixSource::AudioMuse::_titleSearchKey($t->title);
                push @m, $t if length($key) && $tk eq $key;
            }
        }
        return bless { matches => \@m, idx => 0 }, 'AMTest::Res';
    }
    package AMTest::Res;
    sub all { return @{$_[0]->{matches}}; }
    sub next {
        my ($self) = @_;
        return undef if $self->{idx} >= scalar(@{$self->{matches}});
        return $self->{matches}[$self->{idx}++];
    }
}

is(Plugins::OmniFlow::MixSource::AudioMuse::_resolveTrackFromRow({ item_id => 101 })->url, 'file:///music/101.flac', 'resolveTrackFromRow resolves by item_id when metadata omitted');
is(Plugins::OmniFlow::MixSource::AudioMuse::_resolveTrackFromRow({ item_id => 101, title => 'Hit One', author => 'Artist One' })->url, 'file:///music/101.flac', 'resolveTrackFromRow resolves by item_id when title+artist match');
is(Plugins::OmniFlow::MixSource::AudioMuse::_resolveTrackFromRow({ item_id => 101, title => 'Fallback Song', author => 'Author Two' })->url, 'file:///music/102.flac', 'resolveTrackFromRow detects stale item_id mismatch and falls back to title+author');
is(Plugins::OmniFlow::MixSource::AudioMuse::_resolveTrackFromRow({ title => 'Fallback Song', author => 'Author Two' })->url, 'file:///music/102.flac', 'resolveTrackFromRow falls back to exact titlesearch+author');
is(Plugins::OmniFlow::MixSource::AudioMuse::_resolveTrackFromRow({ title => "Don\x{2019}t Stop", author => 'Celine Dion' })->url, 'file:///music/103.flac', 'resolveTrackFromRow matches punctuated title and accented artist via exact titlesearch');
ok(!Plugins::OmniFlow::MixSource::AudioMuse::_titlesMatchForVerify('???', 'Hit One'), 'titlesMatchForVerify rejects punctuation-only title mismatch');
ok(!Plugins::OmniFlow::MixSource::AudioMuse::_artistsMatchForVerify('...', 'Artist One'), 'artistsMatchForVerify rejects punctuation-only artist mismatch');
ok(scalar(@searchConds) > 0 && !ref($searchConds[0]{titlesearch}), 'resolveTrackFromRow uses exact scalar titlesearch instead of LIKE wildcard scan');

# Response handling skips is_seed and deduplicates URLs
my @evaluated;
local *Plugins::OmniFlow::Plugin::_evaluateCandidateTracks = sub {
    my ($state, $seedTr, $resolved, $label) = @_;
    @evaluated = ($state, $seedTr, $resolved, $label);
};
my $sampleJson = '[{"item_id":101,"title":"Seed","is_seed":true,"distance":0.0},{"item_id":101,"title":"Hit One","author":"Artist One","distance":0.2},{"item_id":101,"title":"Hit One","author":"Artist One","distance":0.3},{"title":"Fallback Song","author":"Author Two","similarity":0.75}]';
my $respState = { skipStats => {}, seenUrls => {} };
Plugins::OmniFlow::MixSource::AudioMuse::_handleAudioMuseResponse($respState, $seed, $sampleJson, 'musicnn');
is(scalar @{$evaluated[2]}, 2, 'handleAudioMuseResponse skips is_seed and deduplicates URLs');
is($evaluated[3], 'AudioMuse-AI', 'handleAudioMuseResponse labels source AudioMuse-AI');

# Async HTTP error handling: 401 abort, 404 skip seed, 3-error bailout
my @httpQueue;
my @httpCalls;
local *Slim::Networking::SimpleAsyncHTTP::new = sub {
    my ($cls, $onOk, $onErr, $opts) = @_;
    return bless { onOk => $onOk, onErr => $onErr, opts => $opts }, 'AMTest::HTTP';
};
{
    package AMTest::HTTP;
    sub get {
        my ($self, $url, @hdrs) = @_;
        push @httpCalls, { method => 'GET', url => $url, hdrs => \@hdrs };
        my $next = shift @httpQueue;
        return unless $next;
        if ($next->{ok}) { $self->{onOk}->(AMTest::Resp->new($next->{body}, $next->{headers})); }
        else { $self->{onErr}->($self, $next->{err}, $next->{resp}); }
    }
    sub post {
        my ($self, $url, @rest) = @_;
        push @httpCalls, { method => 'POST', url => $url, rest => \@rest };
        my $next = shift @httpQueue;
        return unless $next;
        if ($next->{ok}) { $self->{onOk}->(AMTest::Resp->new($next->{body}, $next->{headers})); }
        else { $self->{onErr}->($self, $next->{err}, $next->{resp}); }
    }
}

my $origFinalizeSelection = Plugins::OmniFlow::Plugin->can('_finalizeSelection');
my $finalized = 0;
local *Plugins::OmniFlow::Plugin::_finalizeSelection = sub { $finalized++; };
local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub { Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseMix($_[0]); };

@httpQueue = ({ ok => 0, err => '401 Unauthorized' });
my $st401 = { attempt => 0, maxRetries => 3, wanted => 2, selected => [], skipStats => {}, seenUrls => {}, triedSeeds => {}, seeds => [$seed], profile => { audiomuseEngine => 'musicnn' } };
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseMix($st401);
is($finalized, 1, 'fetchAudioMuseMix aborts immediately on 401');

$finalized = 0;
@httpQueue = (
    { ok => 0, err => '404 Not Found' },
    { ok => 1, body => '[{"item_id":101,"distance":0.1}]' },
);
my $st404 = { attempt => 0, maxRetries => 3, wanted => 2, selected => [], skipStats => {}, seenUrls => {}, triedSeeds => {}, seeds => [$seed, $seed2], profile => { audiomuseEngine => 'musicnn' } };
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseMix($st404);
is($finalized, 0, 'fetchAudioMuseMix skips seed on 404 and succeeds on next seed');

$finalized = 0;
@httpQueue = (
    { ok => 0, err => '500 boom' },
    { ok => 0, err => '500 boom' },
    { ok => 0, err => '500 boom' },
);
my $st3 = { attempt => 0, maxRetries => 5, wanted => 2, selected => [], skipStats => {}, seenUrls => {}, triedSeeds => {}, seeds => [$seed, $seed2], profile => { audiomuseEngine => 'musicnn' } };
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseMix($st3);
is($finalized, 1, 'fetchAudioMuseMix bails out after 3 consecutive errors');

# Strict JSON payload validation + singleAttempt transient retries + drift summary warning
ok(Plugins::OmniFlow::MixSource::AudioMuse::_isValidMixPayload([]), 'isValidMixPayload accepts array');
ok(Plugins::OmniFlow::MixSource::AudioMuse::_isValidMixPayload({ results => [] }), 'isValidMixPayload accepts { results }');
ok(!Plugins::OmniFlow::MixSource::AudioMuse::_isValidMixPayload({ error => 'bad', results => [] }), 'isValidMixPayload rejects error payload even with results array');
ok(!Plugins::OmniFlow::MixSource::AudioMuse::_isValidMixPayload({ detail => 'validation error', results => [] }), 'isValidMixPayload rejects FastAPI detail payload');
ok(!Plugins::OmniFlow::MixSource::AudioMuse::_isValidMixPayload({}), 'isValidMixPayload rejects empty hash');
ok(!Plugins::OmniFlow::MixSource::AudioMuse::_isValidMixPayload(undef), 'isValidMixPayload rejects undef');

$finalized = 0;
@httpQueue = (
    { ok => 1, body => '<html>502 Bad Gateway</html>' },
    { ok => 1, body => '{"not_results":true}' },
    { ok => 1, body => 'not-json' },
);
my $stBadJson = { attempt => 0, maxRetries => 5, wanted => 2, selected => [], skipStats => {}, seenUrls => {}, triedSeeds => {}, seeds => [$seed, $seed2], profile => { audiomuseEngine => 'musicnn' } };
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseMix($stBadJson);
is($finalized, 1, 'fetchAudioMuseMix treats HTTP 200 HTML/invalid JSON as consecutive errors and bails out after 3');

# Alchemy & clap_text retry after transient 500 even when maxRetries=1, and terminate immediately on 400
$finalized = 0;
@httpCalls = ();
@httpQueue = (
    { ok => 0, err => '500 temporary' },
    { ok => 1, body => '[{"item_id":101,"distance":0.1}]' },
);
my $stAlchRetry = { attempt => 0, maxRetries => 1, wanted => 2, selected => [], skipStats => {}, seenUrls => {}, triedSeeds => {}, seeds => [$seed, $seed2], profile => { audiomuseEngine => 'alchemy' } };
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseMix($stAlchRetry);
is(scalar @httpCalls, 2, 'alchemy retries transient 500 even when maxRetries=1');
is($stAlchRetry->{attempt}, 1, 'alchemy marks attempt = maxRetries after valid payload');

$finalized = 0;
@httpCalls = ();
@httpQueue = ({ ok => 0, err => '400 Bad Request' });
my $stAlch400 = { attempt => 0, maxRetries => 1, wanted => 2, selected => [], skipStats => {}, seenUrls => {}, triedSeeds => {}, seeds => [$seed, $seed2], profile => { audiomuseEngine => 'alchemy' } };
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseMix($stAlch400);
is(scalar @httpCalls, 1, 'alchemy does not retry 400 validation error');
is($finalized, 1, 'alchemy finalizes immediately after 400');

# Batch ID lookup via { id => { -in => ... } } + single summary warning on drift
{
    my @warnLogs;
    local *Plugins::OmniFlow::Plugin::_log = sub { return bless { warns => \@warnLogs }, 'AMTest::WarnLog'; };
    {
        package AMTest::WarnLog;
        sub info {}
        sub debug {}
        sub error {}
        sub warn { push @{$_[0]->{warns}}, $_[1]; }
    }
    my @batchConds;
    local *AMTest::RS::search = sub {
        my ($self, $cond) = @_;
        push @batchConds, $cond;
        my @m;
        if ($cond && ref $cond eq 'HASH' && ref $cond->{id} eq 'HASH' && ref $cond->{id}{-in} eq 'ARRAY') {
            my %want;
            $want{"$_"} = 1 for @{$cond->{id}{-in}};
            @m = grep { $want{"" . $_->id} } @{$self->{tracks}};
        }
        elsif ($cond && ref $cond eq 'HASH' && exists $cond->{titlesearch}) {
            my $want = ref $cond->{titlesearch} eq 'HASH' ? '' : "$cond->{titlesearch}";
            my $key = Plugins::OmniFlow::MixSource::AudioMuse::_titleSearchKey($want);
            for my $t (@{$self->{tracks}}) {
                my $tk = Plugins::OmniFlow::MixSource::AudioMuse::_titleSearchKey($t->title);
                push @m, $t if length($key) && $tk eq $key;
            }
        }
        return bless { matches => \@m, idx => 0 }, 'AMTest::Res';
    };
    my $driftJson = '[{"item_id":101,"title":"Fallback Song","author":"Author Two","distance":0.1},{"item_id":101,"title":"Dont Stop","author":"Celine Dion","distance":0.2}]';
    my $driftState = { skipStats => {}, seenUrls => {} };
    Plugins::OmniFlow::MixSource::AudioMuse::_handleAudioMuseResponse($driftState, $seed, $driftJson, 'musicnn');
    ok(scalar(grep { ref $_ eq 'HASH' && ref $_->{id} eq 'HASH' && ref $_->{id}{-in} eq 'ARRAY' } @batchConds) >= 1, 'handleAudioMuseResponse batches Track lookups via id => -in');
    my @driftWarns = grep { /AudioMuse-AI item_id mismatch on 2 track/ } @warnLogs;
    is(scalar @driftWarns, 1, 'handleAudioMuseResponse emits single summary drift warning for multiple mismatched IDs');

    # Zero-match batch lookup does NOT fall back to per-row Slim::Schema->find('Track', $id) (no N+1)
    my $findCalls = 0;
    local *Slim::Schema::find = sub { $findCalls++; return undef; };
    my $zeroMatchJson = '[{"item_id":9991,"distance":0.1},{"item_id":9992,"distance":0.2},{"item_id":9993,"distance":0.3}]';
    my $zeroState = { skipStats => {}, seenUrls => {} };
    Plugins::OmniFlow::MixSource::AudioMuse::_handleAudioMuseResponse($zeroMatchJson ? $zeroState : $zeroState, $seed, $zeroMatchJson, 'musicnn');
    is($findCalls, 0, 'zero-match batch ID lookup executes 0 per-row Slim::Schema->find N+1 calls');
}

# Non-singleAttempt 400/422 stops immediately, 3x consecutive 404 aborts, 429 uses timer backoff
$finalized = 0;
@httpCalls = ();
@httpQueue = ({ ok => 0, err => '422 Unprocessable Entity' });
my $st422 = { attempt => 0, maxRetries => 5, wanted => 2, selected => [], skipStats => {}, seenUrls => {}, triedSeeds => {}, seeds => [$seed, $seed2], profile => { audiomuseEngine => 'clap' } };
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseMix($st422);
is(scalar @httpCalls, 1, 'non-singleAttempt 422 aborts immediately without burning retries');
is($finalized, 1, 'non-singleAttempt 422 calls _finalizeSelection');

$finalized = 0;
@httpCalls = ();
@httpQueue = (
    { ok => 0, err => '404 Not Found' },
    { ok => 0, err => '404 Not Found' },
    { ok => 0, err => '404 Not Found' },
);
my $st3x404 = { attempt => 0, maxRetries => 8, wanted => 2, selected => [], skipStats => {}, seenUrls => {}, triedSeeds => {}, seeds => [$seed, $seed2], profile => { audiomuseEngine => 'sem_grove' } };
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseMix($st3x404);
is(scalar @httpCalls, 3, '3 consecutive 404s without prior success stop after 3 attempts');
is($finalized, 1, '3 consecutive 404s invoke _finalizeSelection cleanly');

{
    my @timerDelays;
    local *Slim::Utils::Timers::setTimer = sub {
        my ($obj, $when, $sub) = @_;
        push @timerDelays, ($when - time());
        $sub->($obj);
    };
    require Scalar::Util;
    my $weak429State;
    {
        $finalized = 0;
        @httpCalls = ();
        @httpQueue = (
            { ok => 0, err => '429 Too Many Requests', resp => AMTest::Resp->new('', { 'Retry-After' => '4' }) },
            { ok => 1, body => '[{"item_id":101,"distance":0.1}]' },
        );
        my $st429 = { attempt => 0, maxRetries => 3, wanted => 2, selected => [], skipStats => {}, seenUrls => {}, triedSeeds => {}, seeds => [$seed, $seed2], profile => { audiomuseEngine => 'musicnn' } };
        $weak429State = $st429;
        Scalar::Util::weaken($weak429State);
        Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseMix($st429);
        is(scalar @httpCalls, 2, '429 rate limit schedules delayed retry and succeeds on next response');
        ok(scalar(@timerDelays) == 1 && $timerDelays[0] >= 3 && $timerDelays[0] <= 5, '429 honors Retry-After header from 3rd callback arg ($response)');
        is(Plugins::OmniFlow::Plugin::_activeStateCount(), 0, '429 retry unregisters state timer from activeStates');
        @evaluated = ();
    }
    ok(!defined $weak429State, '429 timer closure does not leak state via circular self-reference');
}

# Multi-seed Alchemy attributes all blended seeds in albumTriedSeedKeys & seedHits without vote inflation
{
    my $seed3 = AMTest::Track->new(id => 44, url => 'file:///music/d.flac', title => 'Seed 3', artistName => 'A3', albumname => 'Seed Album');
    my $stAlchVotes = {
        attempt      => 0,
        maxRetries   => 1,
        albumMode    => 1,
        seedAlbumKey => 'title:seed album',
        seeds        => [$seed, $seed2, $seed3],
        selected     => [],
        skipStats    => {},
        seenUrls     => {},
        triedSeeds   => {},
        albumVotes   => {},
        profile      => { audiomuseEngine => 'alchemy', playbackMode => 'albums' },
    };
    local *Plugins::OmniFlow::Plugin::_evaluateCandidateTracks = sub {
        my ($s, $stTr, $res, $lbl) = @_;
        Plugins::OmniFlow::Albums::_collectAlbumVotes($s, $res, $stTr);
    };
    @httpQueue = ({ ok => 1, body => '[{"item_id":101,"distance":0.1}]' });
    Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseMix($stAlchVotes);
    is(scalar(keys %{$stAlchVotes->{albumTriedSeedKeys}}), 3, 'multi-seed Alchemy records all 3 blended seeds in albumTriedSeedKeys');
    my ($albCand) = values %{$stAlchVotes->{albumVotes}};
    ok($albCand && scalar(keys %{$albCand->{seedHits}}) == 3, 'multi-seed Alchemy attributes album seedHits to all 3 blended seeds');
    is(($albCand ? $albCand->{votes} : 0), 1, 'multi-seed Alchemy keeps track vote count at 1 (no 3x inflation)');
}

# Multi-server ID forwarding across GET and POST requests
$prefs->set('audiomuseServer', 'srv-two');
my $urlSrv = Plugins::OmniFlow::MixSource::AudioMuse::_buildSimilarTracksUrl($seed, 25, {});
ok($urlSrv =~ /server=srv-two/, 'similar_tracks URL includes configured audiomuseServer');
my $specSrvC = Plugins::OmniFlow::MixSource::AudioMuse::_buildRequestSpec({ seeds => [$seed] }, $seed, 20, { audiomuseEngine => 'clap', mixSize => 20 });
is($specSrvC->{body}{server}, 'srv-two', 'POST clap search_by_song body includes configured audiomuseServer');
my $specSrvA = Plugins::OmniFlow::MixSource::AudioMuse::_buildRequestSpec({ seeds => [$seed] }, $seed, 20, { audiomuseEngine => 'alchemy', mixSize => 20 });
is($specSrvA->{body}{server}, 'srv-two', 'POST alchemy body includes configured audiomuseServer');
my $specSrvH = Plugins::OmniFlow::MixSource::AudioMuse::_buildRequestSpec({ seeds => [$seed] }, $seed, 20, { audiomuseEngine => 'hyperbolic_roots', mixSize => 20 });
is($specSrvH->{body}{server}, 'srv-two', 'POST hyperbolic body includes configured audiomuseServer');
my $specSrvCT = Plugins::OmniFlow::MixSource::AudioMuse::_buildRequestSpec({ seeds => [$seed] }, $seed, 20, { audiomuseEngine => 'clap', audiomuseTextQuery => 'night', mixSize => 20 });
is($specSrvCT->{body}{server}, 'srv-two', 'POST clap text search body includes configured audiomuseServer');

# Similar artists (including server param and in-memory TTL cache)
Plugins::OmniFlow::MixSource::AudioMuse::_clearSimilarArtistsCache();
@httpCalls = ();
@httpQueue = ({ ok => 1, body => '[{"artist":"Boards of Canada","artist_id":9,"divergence":0.12}]' });
my $simArtists;
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseSimilarArtists('Aphex Twin', 5, sub { $simArtists = shift; });
is(scalar @$simArtists, 1, 'fetchAudioMuseSimilarArtists parses response');
is($simArtists->[0]{name}, 'Boards of Canada', 'fetchAudioMuseSimilarArtists returns normalized name');
ok($httpCalls[-1]{url} =~ /server=srv-two/, 'similar_artists GET includes configured audiomuseServer');

my $simCached;
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseSimilarArtists('Aphex Twin', 5, sub { $simCached = shift; });
is(scalar @httpCalls, 1, 'fetchAudioMuseSimilarArtists serves positive hit from TTL cache without 2nd HTTP call');
is($simCached->[0]{name}, 'Boards of Canada', 'fetchAudioMuseSimilarArtists cached result matches');

Plugins::OmniFlow::MixSource::AudioMuse::_clearSimilarArtistsCache();
@httpCalls = ();
@httpQueue = ({ ok => 0, err => '500 error' });
my $simErr1;
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseSimilarArtists('Unknown Artist', 5, sub { $simErr1 = shift; });
is(scalar @$simErr1, 0, 'fetchAudioMuseSimilarArtists returns empty array on HTTP error');
my $simErr2;
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseSimilarArtists('Unknown Artist', 5, sub { $simErr2 = shift; });
is(scalar @httpCalls, 1, 'fetchAudioMuseSimilarArtists negative-caches failed lookup to prevent retry storms');
$prefs->set('audiomuseHost', 'other-am.local');
@httpQueue = ({ ok => 1, body => '[{"artist":"Autechre","artist_id":10}]' });
my $simOtherHost;
Plugins::OmniFlow::MixSource::AudioMuse::_fetchAudioMuseSimilarArtists('Aphex Twin', 5, sub { $simOtherHost = shift; });
is(scalar @httpCalls, 2, 'similar_artists cache is isolated per AudioMuse base URL host/port');
$prefs->set('audiomuseHost', '127.0.0.1');
$prefs->set('audiomuseServer', '');

# Connection test: 200 models, 200 HTML invalid_response, 401 auth_failed, 400/422/500 no fallback, 404 /api/version fallback
@httpQueue = ({ ok => 1, body => '{"server_id":"main","models":{"musicnn":{"enabled":true,"local":{"percentage":95,"count":1000}}}}' });
my $testRes;
Plugins::OmniFlow::MixSource::AudioMuse::_testAudioMuseConnection(sub { $testRes = shift; });
ok($testRes->{ok} && $testRes->{models}{musicnn}{enabled}, 'testAudioMuseConnection parses /api/models');

@httpQueue = ({ ok => 1, body => '<html>login page</html>' });
Plugins::OmniFlow::MixSource::AudioMuse::_testAudioMuseConnection(sub { $testRes = shift; });
ok(!$testRes->{ok} && $testRes->{error} eq 'invalid_response', 'testAudioMuseConnection rejects HTTP 200 HTML/invalid JSON with invalid_response');

@httpQueue = ({ ok => 0, err => '401 Unauthorized' });
Plugins::OmniFlow::MixSource::AudioMuse::_testAudioMuseConnection(sub { $testRes = shift; });
ok(!$testRes->{ok} && $testRes->{error} eq 'auth_failed', 'testAudioMuseConnection reports auth_failed on 401');

@httpCalls = ();
@httpQueue = ({ ok => 0, err => '400 Bad Request' });
Plugins::OmniFlow::MixSource::AudioMuse::_testAudioMuseConnection(sub { $testRes = shift; });
ok(!$testRes->{ok} && $testRes->{error} eq 'bad_request' && scalar(@httpCalls) == 1, 'testAudioMuseConnection does not fall back to /api/version on 400');

@httpCalls = ();
@httpQueue = ({ ok => 0, err => '422 Unprocessable Entity' });
Plugins::OmniFlow::MixSource::AudioMuse::_testAudioMuseConnection(sub { $testRes = shift; });
ok(!$testRes->{ok} && $testRes->{error} eq 'bad_request' && scalar(@httpCalls) == 1, 'testAudioMuseConnection reports bad_request without fallback on 422');

@httpCalls = ();
@httpQueue = ({ ok => 0, err => '500 Internal Server Error' });
Plugins::OmniFlow::MixSource::AudioMuse::_testAudioMuseConnection(sub { $testRes = shift; });
ok(!$testRes->{ok} && $testRes->{error} eq 'unreachable' && scalar(@httpCalls) == 1, 'testAudioMuseConnection does not fall back to /api/version on 500');

@httpQueue = (
    { ok => 0, err => '404 Not Found' },
    { ok => 1, body => '{"app_version":"1.2.3"}' },
);
Plugins::OmniFlow::MixSource::AudioMuse::_testAudioMuseConnection(sub { $testRes = shift; });
ok($testRes->{ok} && $testRes->{version} eq '1.2.3', 'testAudioMuseConnection falls back to /api/version on 404');

@httpQueue = (
    { ok => 0, err => '404 Not Found' },
    { ok => 1, body => '{}' },
);
Plugins::OmniFlow::MixSource::AudioMuse::_testAudioMuseConnection(sub { $testRes = shift; });
ok(!$testRes->{ok} && $testRes->{error} eq 'invalid_response', 'testAudioMuseConnection rejects /api/version missing app_version');

# Async similar_artists fallback lifecycle in _finalizeSelection (survives callback throw cleanly)
{
    no warnings 'redefine';
    local *Plugins::OmniFlow::Plugin::_finalizeSelection = $origFinalizeSelection;
    my @cbCalls;
    my $fakeClient = bless { id => 'am-async-test' }, 'AMTest::Client';
    {
        package AMTest::Client;
        sub id { return $_[0]->{id}; }
        sub name { return 'AM Async Client'; }
    }
    Plugins::OmniFlow::MixSource::AudioMuse::_clearSimilarArtistsCache();
    @httpQueue = (); # hold response asynchronously without firing synchronously
    my $deferredSimCb;
    local *AMTest::HTTP::get = sub {
        my ($self, $url, @hdrs) = @_;
        $deferredSimCb = $self->{onOk};
    };
    my $asyncState = {
        client           => $fakeClient,
        cb               => sub { my ($c, $urls) = @_; push @cbCalls, $urls; },
        albumMode        => 1,
        albumSeedMode    => 'single',
        seeds            => [$seed],
        selected         => [],
        albumVotes       => {},
        skipStats        => {},
        seenUrls         => {},
        seedGenres       => [],
        profile          => {
            mixSource         => 'audiomuse',
            playbackMode      => 'albums',
            albumFallbackMode => 'auto_then_genre',
        },
    };
    Plugins::OmniFlow::Plugin::_finalizeSelection($asyncState);
    ok($asyncState->{pendingAsyncFinalize} && !$asyncState->{finalized}, 'async similar_artists fallback keeps state unfinalized while HTTP pending');
    ok(ref $deferredSimCb eq 'CODE', 'async similar_artists fallback issued HTTP GET');
    # Re-entry call while pendingAsyncFinalize is 1 MUST be ignored (no early sync finalization)
    Plugins::OmniFlow::Plugin::_finalizeSelection($asyncState);
    ok(!$asyncState->{finalized} && scalar(@cbCalls) == 0, 'duplicate _finalizeSelection call is blocked while pendingAsyncFinalize=1');
    # Normal empty-response completion resumes and marks state finalized
    $deferredSimCb->(AMTest::Resp->new('[]'));
    ok($asyncState->{finalized} && !$asyncState->{pendingAsyncFinalize}, 'empty similar_artists callback resumes cleanly and sets finalized');
    is(scalar @cbCalls, 1, 'empty similar_artists fallback triggers DSTM callback once');

    # Exception in async callback still rescues DSTM active flag
    Plugins::OmniFlow::MixSource::AudioMuse::_clearSimilarArtistsCache();
    $deferredSimCb = undef;
    my @errCbCalls;
    my $errState = {
        client           => $fakeClient,
        cb               => sub { my ($c, $urls) = @_; push @errCbCalls, $urls; },
        albumMode        => 1,
        albumSeedMode    => 'single',
        seeds            => [$seed],
        selected         => [],
        albumVotes       => {},
        skipStats        => {},
        seenUrls         => {},
        seedGenres       => [],
        profile          => {
            mixSource         => 'audiomuse',
            playbackMode      => 'albums',
            albumFallbackMode => 'auto_then_genre',
        },
    };
    Plugins::OmniFlow::Plugin::_finalizeSelection($errState);
    local *Plugins::OmniFlow::Albums::_finalizeAlbumSelection = sub { die "boom in async continuation\n"; };
    $deferredSimCb->(AMTest::Resp->new('[{"artist":"Boards of Canada"}]'));
    ok($errState->{finalized} && !$errState->{pendingAsyncFinalize}, 'async callback exception marks state finalized and clears pending flag');
    is(scalar @errCbCalls, 1, 'async callback exception still triggers DSTM callback once so DSTM active flag resets');

    # dryRun must NEVER issue a live similar_artists HTTP GET
    Plugins::OmniFlow::MixSource::AudioMuse::_clearSimilarArtistsCache();
    $deferredSimCb = undef;
    my $dryRunsFinalized = 0;
    local *Plugins::OmniFlow::Plugin::_finalizeDryRunRound = sub { $dryRunsFinalized++; };
    my $dryState = {
        client        => $fakeClient,
        dryRun        => 1,
        albumMode     => 1,
        albumSeedMode => 'single',
        seeds         => [$seed],
        selected      => [],
        albumVotes    => {},
        skipStats     => {},
        seenUrls      => {},
        seedGenres    => [],
        profile       => {
            mixSource         => 'audiomuse',
            playbackMode      => 'albums',
            albumFallbackMode => 'auto_then_genre',
        },
    };
    Plugins::OmniFlow::Plugin::_finalizeSelection($dryState);
    ok(!defined $deferredSimCb, 'dryRun similar_artists fallback performs zero network HTTP requests');
    ok($dryState->{finalized} && $dryRunsFinalized == 1, 'dryRun completes synchronously via _finalizeDryRunRound');
}

# Web handler: 405 on GET, 200 on POST
my ($sentPayload, $sentCode);
local *Plugins::OmniFlow::Plugin::_sendJsonResponse = sub {
    my ($c, $p, $cb, $hc, $r, $payload, $code) = @_;
    $sentPayload = $payload;
    $sentCode = $code;
};
local *Plugins::OmniFlow::Plugin::_isNonPostHttpRequest = sub { return 1; };
Plugins::OmniFlow::MixSource::AudioMuse::_handleWebAudioMuseTest(undef, {}, undef, undef, undef);
is($sentCode, 405, 'handleWebAudioMuseTest rejects non-POST with 405');

local *Plugins::OmniFlow::Plugin::_isNonPostHttpRequest = sub { return 0; };
@httpQueue = ({ ok => 1, body => '{"server_id":"srv","models":{}}' });
Plugins::OmniFlow::MixSource::AudioMuse::_handleWebAudioMuseTest(undef, {}, undef, undef, undef);
is($sentCode, 200, 'handleWebAudioMuseTest returns 200 on successful POST');
ok($sentPayload && $sentPayload->{ok}, 'handleWebAudioMuseTest payload reports ok');

print "1..$tests\n";
exit($failures ? 1 : 0);
